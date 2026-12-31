#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../shield"
require_relative "../classify/shell"
require_relative "../classify/tool"
require_relative "command"

module Polispec
  module Shield
    module Reach
      ROOT_LIMIT = 200
      WORD_LIMIT = 2000
      LIST_BYTES = 64 * 1024
      LIST_LINES = 500
      SUBSTITUTION = /\$\(([^()]{1,1024})\)|`([^`]{1,1024})`/.freeze
      QUOTED = /'((?:[^'\\\n]|\\.){1,4096})'|"((?:[^"\\\n]|\\.){1,4096})"/.freeze
      BARE = %r{(?<![\w.$\-:/])(~?/[^\s'"`()<>;,|&=\[\]\{\}]*)}.freeze
      TOKEN = /[^\s;|&<>()'"`=]+/.freeze
      ECHOES = (%w[echo printf test :] + ["["]).freeze
      NARROWING = %w[grep head tail sort].freeze
      WALKS = /os\.walk|\.rglob\(|\.glob\(\s*['"]\*\*|Find\.find|Dir\.glob\([^)]*\*\*|Dir\[[^\]]*\*\*|walkdir|readdir(?:Sync)?\([^)]*recursive|(?:cp|rm)Sync\([^)]*recursive|shutil\.(?:copytree|rmtree|make_archive)|FileUtils\.(?:cp_r|rm_r|rm_rf)/.freeze
      HERE_WORDS = /getcwd|Dir\.pwd|process\.cwd|os\.curdir/.freeze
      CONTAINERS = %w[docker podman nerdctl].freeze
      FOLLOW = {
        "find" => %w[-L -follow], "du" => %w[L --dereference], "ls" => %w[L --dereference], "grep" => %w[R --dereference-recursive],
        "egrep" => %w[R --dereference-recursive], "fgrep" => %w[R --dereference-recursive], "rg" => %w[L --follow], "fd" => %w[L --follow],
        "fdfind" => %w[L --follow], "cp" => %w[L --dereference], "rsync" => %w[L --copy-links], "tar" => %w[h --dereference],
        "bsdtar" => %w[h --dereference], "gtar" => %w[h --dereference], "tree" => %w[l], "zip" => :always
      }.freeze
      TREE_OPERATION = /search|grep|glob|tree|walk|find|recurs|copy|move|delete|remove|archive|zip|compress/i.freeze
      TREE_TOOLS = %w[search_file_content search_files read_many_files].freeze
      TREE_KEYS = %w[cwd Cwd workdir working_directory directory directory_path dir dir_path root root_path folder].freeze

      private

      def meet(absolute)
        return unless @finder

        [File.expand_path(absolute), Shield.physical(absolute)].uniq.each do |candidate|
          holder = @finder.holder(candidate)
          adopt(holder) if holder
        end
      rescue ArgumentError
        nil
      end

      def adopt(dir)
        real = Shield.physical(dir)
        return if @folders.any? { |folder| folder.under?(real) && (@kinds - folder.kinds).empty? }

        @folders << Shield.catalog_folder(real, :marked, @kinds)
        @discovered << real
      end

      def under(absolute)
        return unless @finder

        found = @finder.below(Shield.physical(absolute))
        adopt(found) if found
      end

      def wide(value, base, follow: false)
        spread(value, base).each do |absolute|
          meet(absolute)
          under(absolute)
          @folders.each { |folder| hit(folder, :recursive) if folder.above?(absolute) }
          linked_below(absolute) if follow
        end
      end

      def spread(value, base)
        text = value.to_s
        return [] if text.empty? || text.bytesize > 4096 || text.include?("\0")

        Command.expansions(text, base).flat_map do |item|
          absolute = Shield.absolute(item, base)
          next [absolute] unless item.match?(/[*?\[]/)

          Dir.glob(File.expand_path(absolute)).first(ROOT_LIMIT)
        end
      rescue ArgumentError
        []
      end

      def linked_below(absolute)
        @walker.links(Shield.physical(absolute)).each do |link|
          target = Shield.physical(link)
          meet(target)
          under(target)
          @folders.each { |folder| hit(folder, :recursive) if folder.inside?(link) || folder.above?(target) }
        end
      end

      def follows?(cmd)
        flags = FOLLOW[cmd.name]
        return false unless flags
        return true if flags == :always

        args = cmd.args.map(&:to_s)
        flags.any? do |flag|
          flag.start_with?("-") ? args.include?(flag) : args.any? { |arg| arg.match?(/\A-[A-Za-z]*#{flag}[A-Za-z]*\z/) }
        end
      end

      def reach(command, text, workdir)
        substitutions(command, text, workdir)
        command.cwds.first(8).each do |dir|
          literals(text, dir)
          walks(text, dir)
        end
        command.commands.each do |cmd|
          volumes(cmd) if CONTAINERS.include?(cmd.name)
          fed(cmd, command.text, workdir) if cmd.xargs
        end
      end

      def quoted(text, depth = 0)
        found = []
        text.scan(QUOTED) { found << Regexp.last_match.captures.compact.first.to_s }
        return found if depth.positive?

        found + found.flat_map { |inner| quoted(inner.gsub(/\\(["'])/, '\1'), depth + 1) }
      end

      def literals(text, workdir)
        found = quoted(text)
        text.scan(BARE) { found << Regexp.last_match(1) }
        text.scan(TOKEN) { found << Regexp.last_match(0) if Regexp.last_match(0).include?("/") }
        found.uniq.first(WORD_LIMIT).each do |word|
          next if word.empty? || word.bytesize > 4096 || word.include?("\0") || word.include?("://")

          path(Command.plain(word, workdir), workdir)
        end
      end

      def substitutions(command, text, workdir)
        text.to_enum(:scan, SUBSTITUTION).map { Regexp.last_match }.first(16).each do |match|
          inner = (match[1] || match[2]).to_s
          lead = text[0...match.begin(0)].split(/[;&|\n(]/).last.to_s.strip.split.first.to_s
          next if ECHOES.include?(lead)

          value = computed(inner, workdir)
          next value.split.first(32).each { |word| word_path(word, workdir) } if value

          listing(inner, workdir)
        end
      end

      def computed(inner, cwd)
        commands = Classify::Shell.parse(inner, cwd).commands
        return nil if commands.empty? || commands.length > 4

        commands.each_with_index.reduce(nil) do |value, (cmd, index)|
          step = transform(cmd, value, index)
          return nil unless step

          step
        end
      end

      def transform(cmd, value, index)
        args = cmd.args.map(&:to_s)
        return nil if cmd.argv.any? { |word| Classify::Support.dynamic?(word) }

        value ||= cmd.redirects.find { |redirect| redirect.op == "<<<" }&.target&.to_s if index.zero?
        case cmd.name
        when "echo" then index.zero? ? args.drop_while { |arg| arg.match?(/\A-[neE]+\z/) }.join(" ") : nil
        when "printf" then index.zero? && !args.empty? ? (args.length == 1 ? args.first : (args.first == "%s" ? args.drop(1).join : nil)) : nil
        when "tr" then value && args.length == 2 && args.none? { |arg| arg.start_with?("-") } ? value.tr(args[0], args[1]) : nil
        when "rev" then value&.reverse
        when "base64" then value && !(args & %w[-d --decode -D]).empty? ? Decode.clean(value.unpack1("m")) : nil
        when "xxd" then value && args.include?("-r") ? Decode.clean([value.strip].pack("H*")) : nil
        end
      rescue ArgumentError
        nil
      end

      def listing(inner, workdir)
        commands = Classify::Shell.parse(inner, workdir).commands
        first = commands.first
        return unless first && first.name == "ls" && commands.drop(1).all? { |cmd| NARROWING.include?(cmd.name) }

        named = first.args.map(&:to_s).reject { |arg| arg.start_with?("-") }
        (named.empty? ? ["."] : named).each { |start| wide(start, workdir) }
      end

      def walks(text, workdir)
        return unless text.match?(WALKS)

        roots = quoted(text)
        roots << "." if text.match?(HERE_WORDS)
        roots.uniq.first(ROOT_LIMIT).each do |root|
          next if root.empty? || root.bytesize > 4096 || root.include?("\0")

          walked(root, workdir)
        end
      end

      def walked(root, base)
        literal = root[/\A[^*?\[{]*/].to_s
        literal = literal.end_with?("/") || literal == root ? literal : File.dirname(literal)
        literal = "." if literal.empty?
        start = Command.plain(literal, base)
        wide(start, base) if File.directory?(Shield.absolute(start, base))
      end

      def volumes(cmd)
        args = cmd.args.map(&:to_s)
        values = []
        args.each_with_index do |arg, index|
          case arg
          when "-v", "--volume", "--mount" then values << args[index + 1].to_s
          when /\A(?:--volume|--mount)=(.*)\z/m, /\A-v(.+)\z/m then values << Regexp.last_match(1)
          end
        end
        values.each do |value|
          host = value[/(?:\A|,)(?:source|src)=([^,]+)/, 1] || (value.include?("=") ? nil : value.split(":").first)
          host = Command.plain(host.to_s, cmd.cwd)
          next unless host.start_with?("/", ".", "~")

          path(host, cmd.cwd)
          wide(host, cmd.cwd)
        end
      end

      def fed(cmd, text, workdir)
        text.scan(/\bxargs\b[^|;&\n]*?(?:\s-a|\s--arg-file)(?:\s+|=)?([^\s;|&]+)/) { listed(Regexp.last_match(1), workdir) }
        cmd.upstream.each do |stage|
          named = stage.args.map(&:to_s).reject { |arg| arg.start_with?("-") }
          case stage.name
          when "cat" then named.each { |file| listed(file, stage.cwd) }
          when "ls" then (named.empty? ? ["."] : named).each { |start| wide(start, stage.cwd) }
          end
        end
      end

      def listed(file, workdir)
        absolute = Shield.absolute(Command.plain(file.delete("'\""), workdir), workdir)
        return unless File.file?(absolute)

        bytes = File.open(absolute, "rb") { |io| io.read(LIST_BYTES) } || +""
        Decode.clean(bytes).each_line.first(LIST_LINES).map(&:strip).reject(&:empty?).each { |line| path(line, workdir) }
      rescue SystemCallError => error
        warn "polispec: the list file of xargs cannot be read (#{error.class})"
        @folders.each { |folder| hit(folder, :unfinished) }
      end

      def tree(name, data, workdir)
        return unless data.is_a?(Hash)

        operation = name.start_with?("mcp__") && name.split("__").last.to_s.match?(TREE_OPERATION)
        return unless operation || TREE_TOOLS.include?(name) || Classify::Tool::DELETE_TOOLS.include?(name) || data["recursive"] == true

        keys = Classify::Tool::PATH_KEYS + Classify::Tool::PATH_LIST_KEYS + TREE_KEYS
        starts = keys.flat_map { |key| Array(data[key] || data[key.to_sym]).grep(String) }
        starts += data.values.grep(String).select { |value| value.start_with?("/", "~") && !value.include?("\n") }
        starts = [workdir] if starts.empty? && TREE_TOOLS.include?(name)
        starts.uniq.first(ROOT_LIMIT).each { |start| wide(start, workdir) }
      end
    end
  end
end
