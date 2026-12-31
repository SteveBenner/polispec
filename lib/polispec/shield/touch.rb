#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "timeout"
require_relative "../shield"
require_relative "../classify/tool"
require_relative "decode"
require_relative "command"
require_relative "recursion"
require_relative "index"
require_relative "reach"
require_relative "walks"
require_relative "history"

module Polispec
  module Shield
    class Touch
      include Reach

      DEPTH_LIMIT = 64
      STRING_LIMIT = 4096
      GLOB_LIMIT = 2000
      GLOB_SECONDS = 0.5
      FILE_SECONDS = 1.0
      FILES_PER_DIR = 200
      FILE_BYTES = 256 * 1024
      TOTAL_BYTES = 4 * 1024 * 1024
      ENTRY_LIMIT = 5000
      RANK = { touch: 3, judge: 3, recursive: 2, unfinished: 1 }.freeze
      CODE_WORD = /;\s|\)\{|->|=>|\s=\s/.freeze
      CONTENT_KEYS = %w[content new_string old_string new_source new_str old_str file_text text contents newText oldText new_text old_text].freeze
      WRITERS = (Classify::Tool::WRITE_TOOLS + %w[apply_patch applypatch patch delete delete_file remove_file]).freeze
      AGENT_TOOLS = /\A(?:agent|task|.*spawn_?agent|sendmessage|delegate.*|subagent)\z/i.freeze
      SEARCH_TOOLS = /\A(?:websearch|web_search|google_web_search|webrun)\z/i.freeze
      GREP_TOOLS = %w[grep search_file_content search_files].freeze
      GLOB_TOOLS = %w[glob read_many_files].freeze

      attr_reader :folders, :discovered

      def initialize(folders, calls, cwd, tool_name, finder: nil, kinds: [])
        @folders = folders.dup
        @finder = finder
        @walker = finder || NoEntry::Finder.new([])
        @kinds = kinds
        @discovered = []
        @calls = calls
        @cwd = cwd
        @tool_name = tool_name.to_s
        @found = {}
        @read_seconds = 0.0
        @read_bytes = 0
        @patterns = Hash.new { |held, folder| held[folder] = Decode.patterns(folder) }.compare_by_identity
      end

      def run
        @calls.each { |tool, data| call(tool.to_s, data) }
        @found
      end

      private

      def hit(folder, note = :touch)
        @found[folder] = note unless @found[folder] && RANK[@found[folder]] >= RANK[note]
      end

      def call(tool, data)
        workdir = Command.workdir(data, @cwd)
        [@cwd, workdir].uniq.each { |dir| path(dir, "/") }
        if Command.judged?(tool)
          shell(tool, data, workdir)
        else
          other(tool, data, workdir)
        end
      end

      def path(value, base)
        absolute = Shield.absolute(value, base)
        meet(absolute)
        @folders.each { |folder| hit(folder) if folder.inside?(absolute) || protected_state?(absolute) }
        linked(absolute)
      end

      def protected_state?(absolute)
        physical = Shield.physical(absolute)
        [Shield.state_dir, Shield.marker_path].any? { |root| physical == root || physical.start_with?("#{root}/") }
      end

      def linked(absolute)
        stat = Shield.stat(absolute)
        return unless stat && stat.file? && stat.nlink > 1

        @folders.each { |folder| hit(folder) if Index.for(folder).inode?(stat.dev, stat.ino) }
      end

      def mention(text)
        @folders.each { |folder| hit(folder) if Decode.mention?(text, @patterns[folder]) }
      end

      def shell(tool, data, workdir)
        command = Command.read(tool, data, workdir)
        return unless command

        skip = {}.compare_by_identity
        spans = []
        command.messages.each do |word|
          skip[word] = true
          spans << message_span(word)
        end
        command.commands.each do |cmd|
          judge(cmd)
          history(cmd)
          recursion(cmd, alone?(command, cmd)).each { |item| item.is_a?(Regexp) ? spans << item : skip[item] = true }
        end
        command.cwds.each { |dir| path(dir, "/") }
        command.words.each { |word, base| word_path(word, base) unless skip[word] }
        command.sourced.each { |file| path(file, workdir) }
        plain = spans.reduce(command.text) { |text, span| text.gsub(span) { " " } }
        reach(command, plain, workdir)
        mention(plain)
        local_code(command, skip)
      end

      def message_span(word)
        value = word.to_s.sub(/\A(?:--message=|-m)/, "")
        Regexp.new("(?<![\\w-])(?:--message|-[A-Za-z]*m)(?:=|\\s*)[\"']?#{Regexp.escape(value)}[\"']?")
      end

      def history(cmd)
        reads = History.reads(cmd)
        reads.files.each { |file| path(file, "/") }
        reads.trees.each do |top, roots|
          under(top)
          @folders.each do |folder|
            next unless folder.above?(top) && roots.any? { |root| folder.above?(root) || folder.inside?(root) }

            hit(folder, :recursive) if History.tracked?(top, folder)
          end
        end
      end

      def recursion(cmd, alone = false)
        plan = Recursion.plan(cmd)
        return [] unless plan

        used = []
        plan.roots.each do |root|
          spread(Command.plain(root, cmd.cwd), cmd.cwd).each do |absolute|
            meet(absolute)
            under(absolute)
            linked_below(absolute) if follows?(cmd)
            @folders.each do |folder|
              next unless folder.above?(absolute)
              next if alone && plan.short?(folder, absolute)

              if plan.excluded?(folder, root, absolute)
                used.concat(plan.arguments)
              else
                hit(folder, :recursive)
              end
            end
          end
        end
        used
      end

      def word_path(word, base)
        return if word.bytesize > STRING_LIMIT || word.empty?

        Command.candidates(word).each do |candidate|
          Command.expansions(candidate, base).each do |value|
            value.match?(/[*?\[]/) && !value.include?("\n") ? glob(value, base) : path(value, base)
          end
        end
      end

      def glob(value, base)
        absolute = File.expand_path(Shield.absolute(value, base))
        @folders.each { |folder| hit(folder) if Command.reaches?(absolute, folder) }
        return if value.match?(CODE_WORD) || @folders.any? { |folder| Command.reaches?(absolute, folder) }

        matches = []
        Timeout.timeout(GLOB_SECONDS) do
          Dir.glob(absolute.gsub(/\*{2,}/, "*")) do |found|
            matches << found
            break if matches.length > GLOB_LIMIT
          end
        end
        if matches.length > GLOB_LIMIT
          @folders.each { |folder| hit(folder, :unfinished) if folder.above?(Command.literal_dir(absolute)) }
        end
        matches.first(GLOB_LIMIT).each { |found| path(found, "/") }
      rescue Timeout::Error
        @folders.each { |folder| hit(folder, :unfinished) }
      rescue SystemCallError, ArgumentError
        path(value, base)
      end

      def other(tool, data, workdir)
        name = tool.downcase
        if name.start_with?("mcp")
          tree(name, data, workdir)
          return mcp(name, data, workdir)
        end

        search(name, data, workdir)
        tree(name, data, workdir)
        each_string(data) do |value, key|
          next if skipped?(name, key)

          strings_path(value, workdir)
        end
      end

      def skipped?(name, key)
        return true if WRITERS.include?(name) && (CONTENT_KEYS.include?(key) || (%w[input patch command diff].include?(key) && name.include?("patch")))
        return true if AGENT_TOOLS.match?(name) && %w[prompt description message].include?(key)
        return true if SEARCH_TOOLS.match?(name) && %w[query q].include?(key)

        (GREP_TOOLS.include?(name) || GLOB_TOOLS.include?(name)) && %w[pattern glob include exclude query].include?(key)
      end

      def mcp(name, data, workdir)
        each_string(data) do |value, key|
          query = query?(name, key)
          strings_path(value, workdir) if !query || value.include?("/")
          mention(value) unless query
        end
      end

      def strings_path(value, workdir)
        return if value.empty? || value.include?("\0")

        text = value.sub(%r{\Afile://(?:localhost)?(?=/)}i, "")
        text = Classify::Tool.percent_decoded(text) unless text == value
        text = Command.plain(text.sub(/\A@/, ""), workdir)
        text = shortened(text, workdir) if text.bytesize > STRING_LIMIT
        path(text, workdir) if text
      end

      def shortened(text, workdir)
        return nil if text.include?("\n") || !text.include?("/") || text.include?("://")

        short = File.expand_path(Shield.absolute(text, workdir))
        return short if short.bytesize <= STRING_LIMIT

        @folders.each { |folder| hit(folder, :unfinished) }
        nil
      end

      def each_string(value, depth = 0, key = nil, &block)
        case value
        when String then yield Decode.clean(value), key
        when Hash, Array
          return @folders.each { |folder| hit(folder, :unfinished) } if depth >= DEPTH_LIMIT
          return value.each { |item| each_string(item, depth + 1, key, &block) } if value.is_a?(Array)

          value.each do |name, item|
            yield Decode.clean(name.to_s), nil
            each_string(item, depth + 1, name.to_s, &block)
          end
        end
      end

      def search(name, data, workdir)
        return unless data.is_a?(Hash) && (GREP_TOOLS.include?(name) || GLOB_TOOLS.include?(name))

        root = data["path"] || data["dir_path"] || data["directory"] || workdir
        absolute = Shield.absolute(root.to_s, workdir)
        if GREP_TOOLS.include?(name)
          grep_search(data, absolute)
        else
          patterns = [data["pattern"], data["glob"], *Array(data["paths"]), *Array(data["include"])].grep(String)
          patterns.each { |pattern| glob_search(pattern, absolute) }
        end
      end

      def grep_search(data, root)
        globs = [data["glob"], data["exclude"]].grep(String)
        meet(root)
        under(root)
        @folders.each do |folder|
          next unless folder.above?(root)

          name = File.basename(folder.path)
          left_out = globs.any? { |glob| glob.start_with?("!") && Recursion.covers?(glob[1..], folder, root) }
          hit(folder, :recursive) unless left_out && !name.empty?
        end
      end

      def glob_search(pattern, root)
        list = Classify::Shell.braces(pattern) || [pattern]
        list.each do |item|
          anchored = item.start_with?("/", "~") || item.include?("/")
          absolute = File.expand_path(Shield.absolute(item, root))
          start = anchored ? Command.literal_dir(absolute) : root
          meet(start)
          under(start) if item.match?(/[*?\[{]/) || !anchored
          @folders.each do |folder|
            if anchored
              hit(folder) if Command.reaches?(absolute, folder)
            elsif folder.above?(root)
              hit(folder, :recursive)
            end
          end
        end
      rescue ArgumentError
        nil
      end

      def alone?(command, cmd)
        !command.text.include?("$(") && !command.text.include?("`") && !command.text.include?("<(") &&
          command.commands.all? { |other| other.equal?(cmd) || NARROWING.include?(other.name) }
      end

      def judge(cmd)
        words = cmd.argv.map(&:to_s)
        at = words.first(4).index { |word| File.basename(word) == "polispec" }
        return unless at && (at.zero? || File.basename(words.first).start_with?("ruby"))
        return unless words[at + 1] == "judge" && %w[serve stop].include?(words[at + 2])

        @folders.each { |folder| hit(folder, :judge) }
      end

      def local_code(command, skip)
        files = []
        dirs = []
        command.commands.each do |cmd|
          next unless Command.runs_code?(cmd)

          cmd.argv.each do |word|
            next if skip[word]

            Command.candidates(word.to_s).each { |value| files << Shield.absolute(Command.plain(value, cmd.cwd), cmd.cwd) if value.bytesize <= STRING_LIMIT }
          end
          dirs << cmd.cwd
          dirs.concat(Command.directories(cmd))
        end
        files.concat(command.followed)
        files.concat(dirs.uniq.first(8).flat_map { |dir| ordinary(dir) })
        files.uniq.each { |file| break unless scan(file) }
      end

      def ordinary(dir)
        return [] if @folders.any? { |folder| folder.inside?(dir) }

        seen = 0
        found = []
        Dir.each_child(dir) do |name|
          seen += 1
          break if seen > ENTRY_LIMIT
          next if name.start_with?(".") && name != ".justfile"

          file = File.join(dir, name)
          found << file if File.file?(file) && !File.symlink?(file)
          break if found.length >= FILES_PER_DIR
        end
        found
      rescue SystemCallError => error
        unread(error)
        []
      end

      def unread(error)
        @folders.each { |folder| hit(folder, :unfinished) } unless ABSENT.include?(error.class)
      end

      def scan(file)
        return true unless File.stat(file).file?

        size = File.size(file)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if @read_seconds >= FILE_SECONDS
          @folders.each { |folder| hit(folder, :unfinished) }
          return false
        end
        return true if size > FILE_BYTES && @read_bytes >= TOTAL_BYTES

        text = File.open(file, "rb") { |io| io.read([FILE_BYTES, TOTAL_BYTES - @read_bytes].min).to_s }
        @read_bytes += text.bytesize
        mention(Decode.clean(text))
        @read_seconds += Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        @read_bytes < TOTAL_BYTES
      rescue SystemCallError => error
        unread(error)
        true
      end
    end
  end
end
