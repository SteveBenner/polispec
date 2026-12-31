#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "catalog"
require_relative "layers"
require_relative "classify/tool"
require_relative "classify/commands/fs_walk"

module Polispec
  module NoEntry
    SPEC = "no-entry"
    SUBSPEC = "marked"
    ACTION_CLASS = "fs.access"
    SCAN_DIRS = 4_000
    SCAN_SECONDS = 0.15
    SCAN_CLOCK_EVERY = 256
    SCAN_SKIP = %w[.git node_modules].freeze
    MAX_PATH = 4_096
    MAX_TEXT = 262_144
    MAX_ACTIONS = 16
    MAX_VALUES = 2_000
    MAX_LINK_HOPS = 8
    SESSION_LINE = "POLISPEC: this session started in a folder that is closed to agents, so every tool call from here is denied. Ask the operator.".freeze

    TREE_KEYS = %w[cwd Cwd workdir working_directory directory directory_path dir dir_path root root_path folder].freeze
    WORKDIR_KEYS = %w[workdir working_directory cwd Cwd].freeze
    KEYS = (Classify::Tool::PATH_KEYS + Classify::Tool::PATH_LIST_KEYS + TREE_KEYS).freeze
    URL_KEYS = %w[url uri].freeze
    FILE_TOOLS = (Classify::Tool::WRITE_TOOLS + Classify::Tool::DELETE_TOOLS + Classify::Tool::READ_TOOLS + Classify::Tool::PATCH_TOOLS).freeze
    SEARCH_TOOLS = %w[grep search_file_content search_files read_many_files].freeze
    TREE_OPERATION = /search|grep|glob|tree|walk|find|recurs|copy|move|delete|remove|archive|zip|compress/i.freeze

    REMOTE_PROGRAMS = %w[ssh scp sftp rsync].freeze
    PIPE_READERS = %w[rg grep egrep fgrep ag ack pt].freeze
    GIT_TREE_VERBS = %w[grep clean archive].freeze
    GIT_VALUE_OPTS = %w[-c --git-dir --work-tree --namespace --config-env --exec-path].freeze

    GLOB_CHARS = /[*?\[{]/.freeze
    CODE_HINT = /[\s'"`(]/.freeze
    QUOTED = /'((?:[^'\\\n]|\\.){1,4096})'|"((?:[^"\\\n]|\\.){1,4096})"|`([^`\n]{1,4096})`/.freeze
    BARE = %r{(?<![\w.$\-:/])(~?/[^\s'"`()<>;,|&=\[\]\{\}]*)}.freeze
    TOKEN = /'([^']*)'|"((?:[^"\\]|\\.)*)"|([^\s;|&<>()'"`]+)/.freeze
    COMMENT = /(?<=\s|\A)#[^\n]*/.freeze
    ENTER = /(?:\A|[\n;&|({]|\b(?:then|do|else)\s)[ \t]*(?:(?:builtin|command)[ \t]+)?(cd|pushd|source|\.)[ \t]+(?:(?:-[LPe@]+|--)[ \t]+)*("[^"\n]*"|'[^'\n]*'|[^\s;&|()<>"'`]+)/.freeze

    module_function

    def active?
      Catalog.active?(SPEC, SUBSPEC)
    rescue Polispec::Error, SystemCallError => error
      warn "polispec: no-entry activation could not be read, so the spec counts as active (#{error.class}: #{error.message.to_s[0, 200]})"
      finding("no_entry_error", "the no-entry activation could not be read (#{error.class}: #{error.message.to_s[0, 200]}); the spec counts as active")
      true
    end

    def actions(calls, cwd)
      return [] unless active?

      walk = Walk.new(settings, cwd.to_s)
      walk.run(calls)
      note_truncated(walk)
      walk.hits.first(MAX_ACTIONS).map { |path, why| action(path, why) }
    rescue StandardError, SystemStackError => error
      finding("no_entry_error", "the no-entry check failed (#{error.class}: #{error.message.to_s[0, 200]}); the call is denied")
      [action(cwd.to_s, "the no-entry check failed: #{error.message.to_s[0, 200]}")]
    end

    def session_line(cwd)
      return nil unless active?

      Walk.new(settings, cwd.to_s).barred(cwd.to_s, cwd.to_s) ? SESSION_LINE : nil
    rescue StandardError => error
      warn "polispec: no-entry session line failed for #{cwd} (#{error.class})"
      finding("no_entry_error", "the no-entry check failed at session start (#{error.class}: #{error.message.to_s[0, 200]})")
    end

    def settings
      listed = Layers.no_entry_union(shelf_docs)
      shipped = Layers.shipped_no_entry
      { "markers" => (shipped["markers"] + listed["markers"]).uniq, "paths" => (shipped["paths"] + listed["paths"]).uniq }
    end

    def shelf_docs
      shelf = Layers.store
      return [] unless shelf

      doc = shelf.global_doc || salvage(shelf, "global.yml") || {}
      includes = Array(doc["includes"]) + shelf.profiles_map.values.flat_map { |list| Array(list) }
      [doc] + Layers::Shelf.new(nil, shelf).expand(includes, []).map(&:doc) + broken_modules(shelf, includes)
    end

    def broken_modules(shelf, includes)
      queue = includes.dup
      seen = {}
      docs = []
      until queue.empty?
        name = include_name(queue.shift)
        next if name.nil? || seen[name]

        seen[name] = true
        found = shelf.find_module(name)
        next if found.nil?
        doc = found.is_a?(String) ? salvage(shelf, "modules/#{name}.yml") : found.doc
        next unless doc

        docs << doc if found.is_a?(String)
        queue.concat(Array(doc["includes"]))
      end
      docs
    end

    def include_name(entry)
      name = entry.is_a?(Hash) ? entry["module"] : entry
      name if name.is_a?(String) && Layers::MODULE_NAME.match?(name)
    end

    def salvage(shelf, relative)
      text = shelf.read(relative)
      return nil unless text && text.match?(/no_entry|includes/)

      doc = Schema::Document.parse(text, relative)
      listed = doc.is_a?(Hash) ? doc["no_entry"] : nil
      return doc.is_a?(Hash) ? doc : nil if listed.nil?
      raise Polispec::Error, "#{relative} is not valid and its no_entry list cannot be read" unless listed.is_a?(Hash) && (listed["paths"].nil? || listed["paths"].is_a?(Array))

      paths = Array(listed["paths"]).select { |path| path.is_a?(String) && path.start_with?("/", "~") }
      finding("no_entry_list_invalid", "#{relative} is not valid, so its rules do not apply; its no_entry list still closes #{paths.size} of #{Array(listed['paths']).size} listed paths")
      doc.merge("no_entry" => listed.merge("paths" => paths))
    end

    def action(path, why)
      Classify::Support.act(ACTION_CLASS, "#{ACTION_CLASS} #{path}", "path" => path, "barred" => why)
    end

    def note_truncated(walk)
      return if walk.truncated.empty?

      finding("no_entry_scan_truncated", "the search for a marker below #{walk.truncated.first} stopped at its limit, so the call was not barred for it; list a path that must hold against a search from far above it")
    end

    def finding(kind, detail)
      Events.emit("polispec.finding", project: nil, kind: kind, detail: detail[0, 400], policy_source: nil)
      nil
    rescue StandardError => error
      warn "polispec: #{kind} finding could not be recorded (#{error.class})"
      nil
    end

    class Walk
      attr_reader :hits, :truncated

      def initialize(settings, cwd)
        @cwd = cwd.empty? ? Dir.pwd : cwd
        @markers = settings["markers"]
        @listed = settings["paths"].flat_map { |entry| forms(entry, "/") }.uniq
        @marked = {}
        @scans = {}
        @hits = {}
        @truncated = []
      end

      def run(calls)
        touch(@cwd, @cwd)
        Array(calls).each do |tool, data|
          name = tool.to_s.downcase
          next shell(name, data) if Classify::Support::BASH_TOOLS.include?(name)

          tool_call(name, data)
        end
      end

      def touch(word, base)
        why = barred(word, base)
        @hits[why.first] ||= why.last if why
      end

      def barred(word, base)
        forms(word, base).each do |path|
          entry = @listed.find { |listed| path == listed || under?(path, listed) }
          return [path, "#{path} is on the closed list"] if entry

          holder = marked(path)
          return [path, "#{path} lies in a folder marked #{@markers.join(' or ')} (#{holder})"] if holder
        end
        nil
      end

      private

      def forms(word, base)
        text = word.to_s
        return [] if text.empty? || text.bytesize > MAX_PATH || text.include?("\0") || !text.valid_encoding?

        lexical = Classify::Support.expand(Classify::Support.unproc(text, base), base)
        list = [lexical, resolve(lexical)]
        list << resolve(text.start_with?("/") ? text : File.join(base, text)) if text.include?("..") && !text.start_with?("~")
        list.uniq
      end

      def resolve(path, hops = 0)
        existing = path
        rest = []
        until existing == "/" || existing == "." || File.exist?(existing) || File.symlink?(existing)
          rest.unshift(File.basename(existing))
          existing = File.dirname(existing)
        end
        if File.symlink?(existing) && !File.exist?(existing) && hops < MAX_LINK_HOPS
          target = File.expand_path(File.readlink(existing), File.dirname(existing))
          return resolve(rest.empty? ? target : File.join(target, *rest), hops + 1)
        end
        real = File.realpath(existing)
        rest.empty? ? real : File.join(real, *rest)
      rescue SystemCallError, ArgumentError
        path
      end

      def under?(path, root)
        root == "/" ? path != "/" && path.start_with?("/") : path.start_with?("#{root}/")
      end

      def marked(path)
        chain = []
        current = path
        until @marked.key?(current)
          chain << current
          parent = File.dirname(current)
          break if parent == current

          current = parent
        end
        holder = @marked[current]
        chain.reverse_each do |dir|
          holder ||= dir if marker_in?(dir)
          @marked[dir] = holder
        end
        @marked[path]
      end

      def marker_in?(dir)
        @markers.any? do |marker|
          file = File.join(dir, marker)
          File.exist?(file) || File.symlink?(file)
        end
      end

      def below(word, base)
        roots = forms(word, base)
        roots.each do |root|
          entry = @listed.find { |listed| under?(listed, root) }
          return @hits[root] ||= "#{root} holds the closed path #{entry}" if entry
        end
        root = roots.map { |path| resolve(path) }.find { |path| File.directory?(path) }
        return unless root

        found = scan(root)
        @hits[root] ||= "#{root} holds a marked folder (#{found})" if found
      end

      def scan(root)
        return @scans[root] if @scans.key?(root)

        @scans[root] = search(root)
      end

      def search(root)
        deadline = clock + SCAN_SECONDS
        queue = [root]
        head = 0
        entries = 0
        cut = false
        while head < queue.length
          if head >= SCAN_DIRS || clock > deadline
            cut = true
            break
          end
          dir = queue[head]
          head += 1
          return dir if marker_in?(dir)

          begin
            Dir.each_child(dir) do |name|
              entries += 1
              if (entries % SCAN_CLOCK_EVERY).zero? && clock > deadline
                cut = true
                break
              end
              next if SCAN_SKIP.include?(name)

              child = File.join(dir, name)
              next unless File.lstat(child).directory?

              queue.length < SCAN_DIRS ? queue << child : (cut = true)
            end
          rescue Errno::EACCES, Errno::EPERM, Errno::ENOENT, Errno::ENOTDIR, ArgumentError, EncodingError
            next
          end
        end
        @truncated << root if cut
        nil
      end

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def shell(name, data)
        base = workdir(data)
        touch(base, @cwd)
        script = Classify::Support.script_for(name, data, base)
        return unless script

        known = {}
        script.commands.each { |cmd| command(cmd, known) }
        Array(script.sourced).each { |path| touch(path, base) }
        entered(script.text, base, known)
        leftover(script, base, known)
        loose(script.text, base) unless script.unparsed.empty? && !script.opaque
      end

      def workdir(data)
        value = data.is_a?(Hash) ? WORKDIR_KEYS.map { |key| data[key] }.find { |item| item.is_a?(String) && !item.empty? } : nil
        value ? Classify::Support.expand(value, @cwd) : @cwd
      end

      def command(cmd, known)
        dir = cmd.cwd.to_s.empty? ? @cwd : cmd.cwd.to_s
        touch(dir, dir)
        remote = REMOTE_PROGRAMS.include?(cmd.name.to_s)
        words = cmd.argv + cmd.env.to_h.values + Array(cmd.reads)
        words.each do |word|
          known[word.to_s] = true
          word_paths(word, dir, remote)
        end
        cmd.redirects.each do |redirect|
          next code(redirect.body || redirect.target, dir) if redirect.here?

          known[redirect.target.to_s] = true
          word_paths(redirect.target, dir, false)
        end
        Array(Classify::Shell.inline_code(cmd)).each { |text| code(text, dir) } if inline?(cmd)
        recursive_starts(cmd, dir).each { |start| expand(start, dir).each { |path| below(path, dir) } }
      end

      def inline?(cmd)
        Classify::Shell::INTERPRETERS.include?(cmd.name) || Classify::Shell::AWKS.include?(cmd.name)
      end

      def word_paths(word, dir, remote)
        return code(word.to_s, dir) if Classify::Support.dynamic?(word)

        expand(word, dir).each do |item|
          candidates(item.to_s, remote).each { |candidate| touch(candidate, dir) }
        end
        code(word.to_s, dir) if word.to_s.match?(CODE_HINT)
      end

      def expand(word, dir)
        return [] if Classify::Support.dynamic?(word)

        found = Classify::Shell.expand_word(word, dir)
        return found if found

        below(literal_dir(word.to_s), dir)
        [word]
      end

      def literal_dir(pattern)
        head = pattern.split(GLOB_CHARS, 2).first.to_s
        return head if head.length == pattern.length
        return "." if head.empty?

        head.end_with?("/") ? head : File.dirname(head)
      end

      def candidates(text, remote)
        list = [text]
        list << text[(text.index("=") + 1)..-1] if text.include?("=")
        if text.start_with?("-")
          cut = text.index(%r{[/~]})
          list << text[cut..-1] if cut
          list << text[2..-1] if text.length > 2 && !text.start_with?("--")
        end
        list.concat(text.split(/[:,]/)) if !remote && text.include?("/") && !text.include?("://") && text.match?(/[:,]/)
        list.map { |item| item.to_s.sub(/\A[@<]+/, "") }.reject(&:empty?).uniq
      end

      def code(text, base)
        body = text.to_s
        body = body.byteslice(0, MAX_TEXT).scrub("?") if body.bytesize > MAX_TEXT
        return unless body.valid_encoding?

        quoted(body, base, 0)
        body.scan(BARE) { touch(Regexp.last_match(1), base) }
      end

      def quoted(body, base, depth)
        body.scan(QUOTED) do
          inner = Regexp.last_match.captures.compact.first.to_s
          touch(inner, base)
          quoted(inner, base, depth + 1) if depth.zero? && inner.match?(/['"`]/)
        end
      end

      def entered(text, base, known)
        dir = base
        text.to_s.byteslice(0, MAX_TEXT).scrub("?").scan(ENTER) do
          verb = Regexp.last_match(1)
          word = Regexp.last_match(2).gsub(/\A["']|["']\z/, "")
          known[word] = true
          word = word.gsub(/\$\{HOME\}|\$HOME\b/, Dir.home).gsub(/\$\{PWD\}|\$PWD\b/, dir)
          next if word.include?("$") || word == "-"

          touch(word, dir)
          next unless %w[cd pushd].include?(verb)

          target = Classify::Support.expand(word, dir)
          dir = target if File.directory?(target)
        end
      end

      def leftover(script, base, known)
        text = script.text.to_s.byteslice(0, MAX_TEXT).scrub("?")
        script.commands.each do |cmd|
          cmd.redirects.each { |redirect| text = text.sub(redirect.body.to_s, " ") if redirect.here? && !redirect.body.to_s.empty? }
        end
        tokens(text.gsub(COMMENT, " "), base) { |word| !known[word] }
      end

      def loose(text, base)
        code(text, base)
        tokens(text.to_s.byteslice(0, MAX_TEXT).scrub("?"), base) { true }
      end

      def tokens(text, base)
        seen = {}
        text.scan(TOKEN) do
          word = Regexp.last_match.captures.compact.first.to_s
          next if word.empty? || seen.key?(word) || seen.size >= MAX_VALUES || !yield(word)

          seen[word] = true
          hits = word.match?(GLOB_CHARS) && word.bytesize <= MAX_PATH ? Classify::Shell.glob_hits(word, base) : nil
          ([word] + Array(hits)).each { |item| candidates(item.to_s, false).each { |candidate| touch(candidate, base) } }
        end
      end

      def recursive_starts(cmd, dir)
        walked = Classify::FsWalk.raw_starts(cmd)
        return here(cmd, walked) if walked

        args = cmd.args
        plain = args.reject { |arg| arg.start_with?("-") }
        case cmd.name
        when "ag", "ack", "pt" then here(cmd, plain.drop(1))
        when "eza", "exa", "lsd" then flagged?(args, "RT", %w[--recurse --recursive --tree]) ? or_dot(plain) : []
        when "ncdu" then or_dot(plain)
        when "cp" then flagged?(args, "rRa", %w[--recursive --archive]) ? sources(args, plain) : []
        when "mv" then sources(args, plain)
        when "rsync" then flagged?(args, "ra", %w[--recursive --archive]) ? sources(args, plain) : []
        when "scp" then flagged?(args, "r", []) ? sources(args, plain) : []
        when "rm" then flagged?(args, "rR", %w[--recursive]) ? plain : []
        when "chmod", "chown", "chgrp", "setfacl" then flagged?(args, "R", %w[--recursive]) ? plain : []
        when "diff" then flagged?(args, "r", %w[--recursive]) ? plain : []
        when "gzip", "gunzip", "zstd" then flagged?(args, "r", %w[--recursive]) ? plain : []
        when "zip" then flagged?(args, "rR", %w[--recurse-paths]) ? plain.drop(1) : []
        when "7z", "7za", "7zr" then %w[a u].include?(plain.first.to_s) ? plain.drop(2) : []
        when "tar", "bsdtar" then tar_starts(args, dir)
        when "rclone" then rclone_starts(plain)
        when "git" then git_starts(args, dir)
        else []
        end
      end

      def here(cmd, starts)
        return starts unless starts.empty?

        stdin = PIPE_READERS.include?(cmd.name) && (cmd.piped_in? || cmd.redirects.any? { |redirect| redirect.read? || redirect.here? })
        stdin ? [] : ["."]
      end

      def or_dot(starts)
        starts.empty? ? ["."] : starts
      end

      def flagged?(args, letters, long)
        args.any? do |arg|
          text = arg.to_s
          long.include?(text) || (text.match?(/\A-[A-Za-z0-9]+\z/) && text[1..-1].count(letters).positive?)
        end
      end

      def sources(args, plain)
        targeted = args.any? { |arg| arg.start_with?("-t") || arg.start_with?("--target-directory") }
        !targeted && plain.length > 1 ? plain[0...-1] : plain
      end

      def rclone_starts(plain)
        verb = plain.first.to_s
        return plain[1...-1].to_a if %w[copy sync move check].include?(verb)

        %w[ls lsl lsf lsd tree size md5sum delete purge].include?(verb) ? plain.drop(1) : []
      end

      def tar_starts(args, dir)
        words = args.map(&:to_s)
        clusters = words.each_with_index.select { |word, index| word.match?(/\A-[A-Za-z]+\z/) || (index.zero? && word.match?(/\A[A-Za-z]+\z/)) }
        return [] if clusters.map(&:first).join.match?(/[xt]/) || words.include?("--extract") || words.include?("--list") || words.include?("--get")

        at = words.index { |word| word == "-C" || word == "--directory" }
        root = at ? words[at + 1] : words.map { |word| word[/\A--directory=(.+)\z/, 1] }.compact.first
        plain = args.reject { |arg| arg.start_with?("-") }
        return plain unless root

        base = Classify::Support.expand(root, dir)
        plain.reject { |arg| arg.to_s == root }.map { |arg| Classify::Support.expand(arg.to_s, base) }
      end

      def git_starts(args, dir)
        rest = args.dup
        base = dir
        verb = nil
        until rest.empty?
          arg = rest.shift.to_s
          if arg == "-C"
            base = Classify::Support.expand(rest.shift.to_s, base)
          elsif GIT_VALUE_OPTS.include?(arg)
            rest.shift
          elsif !arg.start_with?("-")
            verb = arg
            break
          end
        end
        return [] unless GIT_TREE_VERBS.include?(verb)

        named = rest.reject { |arg| arg.start_with?("-") }.map { |arg| Classify::Support.expand(arg.to_s, base) }.select { |path| File.directory?(path) }
        named.empty? ? [base] : named
      end

      def tool_call(name, data)
        return unless data.is_a?(Hash)

        input = data.each_with_object({}) { |(key, value), memo| memo[key.to_s] = value }
        named = keyed(input)
        named.each { |path| touch(path, @cwd) }
        URL_KEYS.each do |key|
          match = Classify::Tool::FILE_URL.match(input[key].to_s.strip)
          touch(Classify::Tool.percent_decoded(match[1]), @cwd) if match
        end
        return glob_call(input) if name == "glob"

        absolute = FILE_TOOLS.include?(name) ? [] : strings(input).select { |value| value.start_with?("/", "~") && !value.include?("\n") }
        absolute.each { |path| touch(path, @cwd) }
        return unless tree_call?(name, input)

        starts = named + absolute
        starts = [@cwd] if starts.empty? && SEARCH_TOOLS.include?(name)
        starts.each { |path| expand(path, @cwd).each { |start| below(start, @cwd) } }
        Array(input["include"]).grep(String).each { |pattern| glob_pattern(pattern, @cwd) } if name == "read_many_files"
      end

      def tree_call?(name, input)
        return true if SEARCH_TOOLS.include?(name) || Classify::Tool::DELETE_TOOLS.include?(name) || input["recursive"] == true

        name.start_with?("mcp__") && name.split("__").last.to_s.match?(TREE_OPERATION)
      end

      def keyed(input)
        entries = [input]
        entries.concat(input["edits"].grep(Hash)) if input["edits"].is_a?(Array)
        entries.flat_map { |entry| KEYS.flat_map { |key| Array(entry[key]).grep(String) } }.reject(&:empty?).uniq.first(MAX_VALUES)
      end

      def strings(value, found = [])
        return found if found.length >= MAX_VALUES

        case value
        when String then found << value
        when Array then value.each { |item| strings(item, found) }
        when Hash then value.each_value { |item| strings(item, found) }
        end
        found
      end

      def glob_call(input)
        base = %w[path dir_path directory].map { |key| input[key] }.find { |value| value.is_a?(String) && !value.empty? }
        base = base ? Classify::Support.expand(base, @cwd) : @cwd
        pattern = input["pattern"].to_s
        return below(base, @cwd) if pattern.empty?

        glob_pattern(pattern, base)
      end

      def glob_pattern(pattern, base)
        head = literal_dir(pattern)
        touch(head, base)
        below(head, base) if pattern.match?(GLOB_CHARS)
      end
    end
  end
end
