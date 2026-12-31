#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "zlib"
require_relative "../shield"
require_relative "command"
require_relative "index"
require_relative "seen"
require_relative "formats"
require_relative "decode"
require_relative "media"

module Polispec
  module Shield
    class Unfinished < Polispec::Error; end

    class Scanner
      LEVELS = 3
      BYTES = 8 * 1024 * 1024
      DERIVED_BYTES = 40 * 1024 * 1024
      NOISE_FLOOR = 512
      NOISE_SAMPLE = 2048
      CONTROL_BYTES = "\x01-\x08\x0B\x0C\x0E-\x1F\x7F".b.freeze
      SECONDS = 4.5
      WORK_BYTES = 64 * 1024 * 1024
      RUNS = 200_000
      SHORTEST = 8
      DECODABLE = 16
      BASE64_RUN = %r{[A-Za-z0-9+/_-]{16,}={0,2}}.freeze
      HEX_RUN = /(?:\h\h){8,}/.freeze
      WRAPPED = %r{(?<=[A-Za-z0-9+/]{16})\r?\n(?=[A-Za-z0-9+/=])}.freeze

      def initialize(folders)
        @indexes = folders.to_h { |folder| [folder, Index.for(folder)] }
        @deadline = nil
        @partial = false
        @live = {}
        @known = {}
      end

      def self.matched?(found)
        found && (found[:whole] || !found[:tokens].empty? || found[:runs].length >= 2)
      end

      def self.touched?(found)
        found && (found[:whole] || !found[:tokens].empty? || !found[:runs].empty?)
      end

      def self.merge(into, found)
        found.each do |folder, row|
          target = (into[folder] ||= { tokens: {}, runs: {}, whole: false })
          target[:tokens].merge!(row[:tokens])
          target[:runs].merge!(row[:runs])
          target[:whole] ||= row[:whole]
        end
        into
      end

      def restart(seconds = SECONDS)
        @deadline = Index.clock + seconds
        @partial = false
        @worked = 0
      end

      def media(item)
        restart unless @deadline
        found = {}
        return found if @indexes.empty?

        [item.bytes, item.bytes.byteslice(0, item.extent)].uniq.each { |bytes| wholes(bytes, found) }
        item.texts.each { |text| Scanner.merge(found, scan(text)) }
        @partial = true if item.unread
        found
      end

      def partial?
        @partial
      end

      def scan(value)
        restart unless @deadline
        found = {}
        return found if @indexes.empty?

        queue = [[value.to_s.b, 0, false]]
        seen = {}
        taken = 0
        until queue.empty?
          text, level, turned = queue.shift
          next if text.empty? || seen[text]
          next if text.bytesize < SHORTEST && !text.start_with?("x", "\x1F".b)

          seen[text] = true
          taken += text.bytesize
          if taken > DERIVED_BYTES && level.positive?
            @partial = true
            break
          end

          spend(text.bytesize)
          check(text, found)
          break if @indexes.keys.all? { |folder| Scanner.matched?(found[folder]) }

          decode(text, level, turned) { |next_text, next_turned| queue << [next_text, level + 1, next_turned] } if level < LEVELS
        end
        found
      end

      private

      def late!
        raise Unfinished, "the text could not be checked in time" if Index.clock > @deadline
      end

      def spend(bytes)
        @worked += bytes
        raise Unfinished, "the text is too large to check" if @worked > WORK_BYTES
      end

      def row(found, folder)
        found[folder] ||= { tokens: {}, runs: {}, whole: false }
      end

      def check(bytes, found)
        late!
        wholes(bytes, found)
        text = Decode.clean(bytes)
        probe(text, found, Prints::TOKEN_KIND, :tokens) { |emit| Prints.each_token(text, &emit) }
        runs(text, found) unless noise?(bytes)
      end

      def noise?(bytes)
        size = bytes.bytesize
        return false if size < NOISE_FLOOR

        sample = [0, size / 2, size - NOISE_SAMPLE].map { |offset| bytes.byteslice([offset, 0].max, NOISE_SAMPLE).to_s }.join.b
        sample.count(CONTROL_BYTES) * 25 > sample.bytesize
      end

      def live(kind)
        @live[kind] ||= @indexes.reject { |_, index| index.empty?(kind) }
      end

      def wholes(bytes, found)
        return if bytes.bytesize < Prints::WHOLE_FLOOR - 1

        forms = [bytes, bytes.chomp, "#{bytes}\n".b].uniq.map { |form| Digest::SHA256.hexdigest(form) }
        @indexes.each do |folder, index|
          next if index.empty?(Prints::WHOLE_KIND)

          prefix = index.prefix(Prints::WHOLE_KIND)
          row(found, folder)[:whole] = true if forms.any? { |form| index.hit?(Prints::WHOLE_KIND, Prints.number(prefix, form)) }
        end
      end

      def probe(text, found, kind, slot)
        live = live(kind)
        return if live.empty? || text.count("0-9") < Prints::TOKEN_DIGITS

        prefix = live.values.first.prefix(kind)
        count = 0
        yield(lambda do |piece|
          count += 1
          late! if (count % 2000).zero?
          value = Prints.number(prefix, piece)
          live.each { |folder, index| row(found, folder)[slot][value] = true if index.hit?(kind, value) }
        end)
      end

      def runs(text, found)
        live = live(Prints::RUN_KIND)
        return if live.empty? || text.bytesize < (Prints::RUN * 2) - 1

        prefix = live.values.first.prefix(Prints::RUN_KIND)
        word_prefix = live.values.first.prefix(Prints::WORD_KIND)
        words = Prints.words(text)
        return if words.length < Prints::RUN

        held = lambda do |at|
          word = words[at]
          @known.fetch(word) do
            value = Prints.number(word_prefix, word)
            @known[word] = live.values.any? { |index| index.hit?(Prints::WORD_KIND, value) }
          end
        end
        done = 0
        (Prints::RUN - 1).step(words.length - 1, Prints::RUN).each_with_index do |anchor, count|
          late! if (count % 1000).zero?
          next if anchor < done || !held.call(anchor)

          first = anchor
          first -= 1 while first > done && held.call(first - 1)
          last = anchor
          last += 1 while last + 1 < words.length && held.call(last + 1)
          (first + Prints::RUN - 1).upto(last) do |at|
            late! if (at % 1000).zero?
            value = Prints.number(prefix, words[at - Prints::RUN + 1, Prints::RUN].join(" "))
            live.each { |folder, index| row(found, folder)[:runs][value] = true if index.hit?(Prints::RUN_KIND, value) }
          end
          done = last + 2
        end
      end

      def decode(bytes, level, turned)
        late!
        text = Decode.clean(bytes)
        unless turned || noise?(bytes)
          yield text.reverse.b, true
          yield text.tr("A-Za-z", "N-ZA-Mn-za-m").b, true
        end
        if bytes.start_with?("\x1F\x8B".b)
          inflated = Formats.inflate(bytes, Zlib::MAX_WBITS + 16, BYTES)
        elsif bytes.start_with?("x\x01".b, "x^".b, "x\x9C".b, "x\xDA".b)
          inflated = Formats.inflate(bytes, Zlib::MAX_WBITS, BYTES)
        end
        if inflated
          @partial = true if inflated.bytesize >= BYTES
          yield inflated.b, turned
        end
        yield Decode.percent(text).b, turned if text.match?(Decode::PERCENT)
        joined = text.gsub(WRAPPED, "")
        yield joined.b, turned if level.zero? && joined != text
        encoded(joined) { |decoded| yield decoded, turned }
      end

      def encoded(text)
        count = 0
        text.scan(HEX_RUN) do
          next @partial = true if (count += 1) > RUNS

          yield [Regexp.last_match(0)].pack("H*")
        end
        text.scan(BASE64_RUN) do
          next @partial = true if (count += 1) > RUNS

          late! if (count % 1000).zero?
          Decode.base64(Regexp.last_match(0)).each { |decoded| yield decoded.b if decoded.bytesize >= 8 }
        end
      end
    end

    class Leak
      GIT_REMOTE = %w[push fetch pull clone ls-remote].freeze
      ADDRESS = %r{://|\A[\w.-]+@[\w.-]+:|\A[\w-]+\.[\w.-]+:[\w./~-]}.freeze
      PUBLISHERS = { "docker" => "push", "podman" => "push", "npm" => "publish", "pnpm" => "publish", "yarn" => "publish", "gem" => "push" }.freeze
      SOCKET_DEVICE = %r{/dev/(?:tcp|udp)/}.freeze
      WEB_TOOLS = /\A(?:web_?fetch|web_?search|google_web_search|webrun|web_run|web)\z/i.freeze
      WRITERS = (Classify::Tool::WRITE_TOOLS + %w[apply_patch applypatch patch]).freeze
      WRITING_PROGRAMS = %w[tee dd].freeze
      FILE_COUNT = 1000
      FILE_BYTES = 2 * 1024 * 1024
      TOTAL_BYTES = 4 * 1024 * 1024
      FILE_SECONDS = 4.0
      SEND_SECONDS = 5.0
      WALK_LIMIT = 20_000
      TRANSFERS = %w[tar zip 7z scp rsync rclone aws gsutil].freeze
      DEPTH_LIMIT = 8
      DELEGATES = /\A(?:agent|task|.*spawn_?agent|sendmessage|delegate.*|subagent)\z/i.freeze
      OUTSIDE = %r{\b(?:https?|ftp|sftp|ssh|wss?)://(?!127\.|localhost|\[::1\])|\b[\w.+-]+@[\w-]+\.[a-z]{2,}\b|(?<![\w\-])(?:curl|wget|scp|rsync|sendmail|netcat)(?![\w\-])}i.freeze

      def initialize(folders, calls, cwd, session)
        @folders = folders.select { |folder| folder.kinds.include?(LEAK) }
        @calls = calls
        @cwd = cwd
        @session = session
        @found = {}
      end

      def run
        return @found if @folders.empty?

        @calls.each { |tool, data| call(tool.to_s, data) }
        @found
      end

      def self.sends?(cmd)
        name = cmd.name
        args = cmd.args.map(&:to_s)
        return true if SENDERS.include?(name)
        return args.any? { |arg| arg.start_with?("rsync://") || arg.include?("::") || arg.match?(%r{\A[^/]+:}) } if name == "rsync"
        return args.any? { |arg| GIT_REMOTE.include?(arg) } && args.any? { |arg| arg.match?(ADDRESS) } if name == "git"

        PUBLISHERS.key?(name) && args.include?(PUBLISHERS[name])
      end

      private

      def hit(folder, note)
        @found[folder] ||= note
      end

      def call(tool, data)
        workdir = Command.workdir(data, @cwd)
        if Command.judged?(tool)
          command = Command.read(tool, data, workdir)
          return unless command

          shell(command, workdir)
        else
          other(tool, data, workdir)
        end
      end

      def shell(command, workdir)
        outward = outward_sends(command.text, workdir)
        sends = command.commands.any? { |cmd| Leak.sends?(cmd) } || command.text.match?(SOCKET_DEVICE) || outward != []
        @sent = sends ? [command.text, workdir] : nil
        unindexed if sends
        programs = command.commands.any? { |cmd| Command.runs_code?(cmd) }
        session(sends || programs)
        writes = command.commands.any? { |cmd| WRITING_PROGRAMS.include?(cmd.name) || cmd.redirects.any? { |redirect| writing?(redirect, cmd.cwd) } }
        return unless sends || writes

        words = command.commands.flat_map { |cmd| [cmd.argv.map(&:to_s).join(" "), *cmd.redirects.select(&:here?).map { |redirect| redirect.body.to_s }] }
        carried = sends ? carried_by(Array(outward)) : [[], [], true]
        input([command.text, words.join("\n"), *carried[0]], @folders, sends)
        return unless sends

        list, whole, nearby = named(command, workdir)
        files(list | carried[1], whole && carried[2], nearby)
      end

      def outward_sends(text, workdir)
        require_relative "../exfil/sinks"
        @known = Exfil::Sinks.of([["Bash", { "command" => text }]], workdir, trusted: [])
        @known.reject { |send| send.gate || (!Array(send.hosts).empty? && send.hosts.all? { |host| Exfil::Sinks.loopback?(host) }) }
      rescue StandardError, ScriptError => error
        warn "polispec: where a command sends could not be told (#{error.class})"
        @known = nil
      end

      def carried_by(sends)
        require_relative "../exfil/payload"
        texts = []
        list = []
        whole = true
        sends.flat_map(&:parts).each do |part|
          case part.type
          when :text then texts << part.value.to_s
          when :file then list << part.value
          when :dir
            found, complete = walk(part.value)
            list.concat(found)
            whole &&= complete
          when :git
            text, complete = Exfil::Payload.outgoing_text(part.value, TOTAL_BYTES)
            texts << text
            whole &&= complete
          end
        end
        [texts, list.uniq.reject { |path| closed?(File.dirname(path)) }, whole]
      end

      def remote?
        return @sent == true unless @sent.is_a?(Array)

        @known.nil? || @known.empty? || @known.any? { |send| Array(send.hosts).empty? || !send.hosts.all? { |host| Exfil::Sinks.loopback?(host) } }
      end

      def unfinished(folders, note)
        folders.each { |folder| hit(folder, note) } if remote?
      end

      def unindexed
        faulty = @folders.select { |folder| Index.fault(folder) }
        gone, unready = faulty.partition { |folder| Shield.absent?(folder) }
        unfinished(gone, :absent) unless gone.empty?
        unfinished(unready, :index) unless unready.empty?
      end

      def usable(folders)
        folders.reject { |folder| ![nil, "incomplete", "missing"].include?(Index.fault(folder)) }
      end

      def writing?(redirect, cwd)
        return false unless redirect.write?

        target = redirect.target.to_s
        !(redirect.op == ">&" && target.match?(/\A(?:\d+|-)\z/)) && !Classify::Support.discard?(Shield.absolute(target, cwd))
      end

      def other(tool, data, workdir)
        name = tool.downcase
        strings = []
        collect(data) { |value| strings << value }
        sends = name.start_with?("mcp") || WEB_TOOLS.match?(name) || (DELEGATES.match?(name) && strings.any? { |value| value.scrub("?").match?(OUTSIDE) })
        writes = WRITERS.include?(name)
        @sent = sends ? true : nil
        unindexed if sends
        session(sends)
        return unless sends || writes

        outside = writes ? @folders.reject { |folder| inside_target?(folder, data, workdir) } : @folders
        input([strings.join("\n")], outside, sends)
        return unless sends

        named = strings.select { |value| value.bytesize <= 4096 && !value.include?("\0") && !value.empty? }
        files(named.map { |value| Shield.absolute(value.sub(%r{\Afile://(?:localhost)?(?=/)}i, "").sub(/\A@/, ""), workdir) })
      end

      def inside_target?(folder, data, workdir)
        path = data.is_a?(Hash) && Classify::Tool::PATH_KEYS.map { |key| data[key] }.grep(String).first
        path ? folder.inside?(Shield.absolute(path, workdir)) : false
      end

      def collect(value, depth = 0, &block)
        case value
        when String then yield Decode.clean(value)
        when Numeric then yield value.to_s
        when Hash then value.each_value { |item| collect(item, depth + 1, &block) } if depth < DEPTH_LIMIT
        when Array then value.each { |item| collect(item, depth + 1, &block) } if depth < DEPTH_LIMIT
        end
      end

      def session(applies)
        return unless applies

        @folders.each { |folder| hit(folder, :leak_session) if Seen.met?(@session, folder.id) && !Shield.absent?(folder) }
      end

      def open_folders(folders)
        folders.reject { |folder| @found[folder] }
      end

      def input(texts, folders, sends)
        remaining = usable(open_folders(folders))
        return if remaining.empty?

        scanner = Scanner.new(remaining)
        scanner.restart(left(Scanner::SECONDS))
        total = {}
        texts.each { |text| Scanner.merge(total, scanner.scan(text)) }
        total.each { |folder, row| hit(folder, :leak_text) if Scanner.matched?(row) }
        unfinished(remaining, :unfinished) if sends && scanner.partial?
      rescue Unfinished
        unfinished(remaining, :unfinished)
      rescue StandardError, ScriptError => error
        failed(remaining, sends, error)
      end

      def failed(folders, sends, error)
        warn "polispec: the text of a call could not be checked (#{error.class})"
        raise error unless sends

        unfinished(folders.to_a, :unfinished)
      end

      def named(command, workdir)
        list = []
        whole = true
        command.words.each do |word, base|
          Command.candidates(word).each do |value|
            next if value.bytesize > 4096

            Command.expansions(value, base).each do |item|
              matches, complete = matching(Shield.absolute(item, base))
              list.concat(matches)
              whole &&= complete
            end
          end
        end
        list.concat(command.followed)
        list.concat(command.sourced)
        sent = command.commands.flat_map { |cmd| transferred(cmd) }.uniq
        sent.each do |dir|
          found, complete = walk(dir)
          list.concat(found)
          whole &&= complete
        end
        [list, whole, beside(command, list, workdir) - list]
      end

      def matching(path)
        return [[path], true] unless path.match?(/[*?\[]/) && !File.exist?(path)
        return [[], true] if @folders.any? { |folder| Command.reaches?(path, folder) }

        start = Command.literal_dir(path)
        @unread = true if File.directory?(start) && !File.readable?(start)

        found = []
        Dir.glob(path.gsub(/\*{2,}/, "*")) do |match|
          found << match
          break if found.length > FILE_COUNT
        end
        [found, found.length <= FILE_COUNT]
      end

      def transferred(cmd)
        return [] unless TRANSFERS.include?(cmd.name)

        args = cmd.args.map(&:to_s)
        return [] if cmd.name == "tar" && args.first.to_s.match?(/\A(?:-?[a-wyz]*[xt]|--extract|--get|--list)/)

        args.reject { |arg| arg.start_with?("-") }.map { |arg| Shield.absolute(arg, cmd.cwd) }.select { |path| File.directory?(path) }
      end

      def walk(dir)
        found = []
        queue = [dir]
        visited = 0
        until queue.empty?
          current = queue.shift
          next if closed?(current)

          begin
            names = Dir.children(current)
          rescue SystemCallError => error
            unread(error)
            next
          end
          names.sort.each do |name|
            visited += 1
            return [found, false] if found.length > FILE_COUNT || visited > WALK_LIMIT

            path = File.join(current, name)
            next if File.symlink?(path)

            File.directory?(path) ? queue << path : found << path
          end
        end
        [found, found.length <= FILE_COUNT]
      end

      def beside(command, list, workdir)
        directories = list.select { |path| File.directory?(path) && path != workdir }
        directories.concat(command.commands.map { |cmd| cmd.cwd.to_s }) if command.commands.any? { |cmd| Command.runs_code?(cmd) } || !command.followed.empty?
        directories.uniq.first(8).flat_map { |dir| ordinary(dir) }
      end

      def closed?(dir)
        @folders.any? { |folder| folder.inside?(dir) }
      end

      def ordinary(dir)
        return [] if closed?(dir)

        found = []
        Dir.each_child(dir) do |name|
          next if name.start_with?(".")

          file = File.join(dir, name)
          found << file if File.file?(file) && !File.symlink?(file)
          break if found.length >= FILE_COUNT
        end
        found
      rescue SystemCallError => error
        unread(error)
        []
      end

      def unread(error)
        @unread = true unless ABSENT.include?(error.class)
        nil
      end

      def files(list, whole = true, nearby = [])
        remaining = usable(open_folders(@folders))
        return if remaining.empty?

        @scanned = 0
        @total = 0
        scanner = Scanner.new(remaining)
        scanner.restart(left(FILE_SECONDS))
        short = list.uniq.filter_map { |path| checked(scanner, remaining, path) }.first
        short ||= :too_many unless whole
        short ||= :too_large if scanner.partial?
        nearby.uniq.each { |path| checked(scanner, remaining, path) }
        short ||= :unfinished if @unread
        unfinished(remaining, short) if short
      rescue Unfinished
        unfinished(remaining, short || :too_large)
      rescue StandardError, ScriptError => error
        failed(remaining, true, error)
      end

      def left(most)
        @until ||= Index.clock + SEND_SECONDS
        [most, @until - Index.clock].min
      end

      def attached(path, size)
        return nil if size > Media::LIMIT || !Media.signature?(File.binread(path, Media::HEAD_BYTES).to_s)

        Media.read(File.binread(path))
      end

      def attachment(scanner, item)
        @scanned += 1
        found = scanner.media(item)
        found.each { |folder, row| hit(folder, :leak_file) if Scanner.matched?(row) }
        item.unread ? :too_large : nil
      end

      def checked(scanner, folders, path)
        return nil if folders.any? { |folder| folder.inside?(path) }
        return nil unless File.stat(path).file?
        return :too_many if @scanned >= FILE_COUNT

        size = File.size(path)
        item = attached(path, size)
        return attachment(scanner, item) if item
        return :too_large if size > FILE_BYTES
        return :too_many if @total + size > TOTAL_BYTES

        bytes = File.open(path, "rb") { |io| io.read(FILE_BYTES + 1).to_s }
        return :too_large if bytes.bytesize > FILE_BYTES

        @scanned += 1
        @total += bytes.bytesize
        found = scanner.scan(bytes)
        cut = false
        text = Formats.text(path, bytes) { cut = true }
        Scanner.merge(found, scanner.scan(text)) if text && text.b != bytes
        found.each { |folder, row| hit(folder, :leak_file) if Scanner.matched?(row) }
        cut ? :too_large : nil
      rescue SystemCallError => error
        unread(error)
      end
    end
  end
end
