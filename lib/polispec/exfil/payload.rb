#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "securerandom"
require_relative "../exfil"
require_relative "../git_safe"
require_relative "../predicates"
require_relative "../shield"
require_relative "detect"
require_relative "decode"
require_relative "fingerprint"
require_relative "sinks"

module Polispec
  module Exfil
    module Payload
      FILE_LIMIT = 4 * 1024 * 1024
      DIR_ENTRIES = 2000
      GIT_SECONDS = 1.0
      SOURCES_SHOWN = 3
      LOOSE_KINDS = (Patterns::ALL.select(&:generic).map(&:kind) + %w[url_password email_address]).uniq.freeze
      SYSTEM_ROOTS = %w[/usr/bin/ /usr/sbin/ /usr/lib/ /usr/lib64/ /usr/libexec/ /bin/ /sbin/ /System/].freeze
      LFS_POINTER = "version https://git-lfs.github.com/spec/"

      Result = Struct.new(:hits, :findings, :inspectable, :truncated, keyword_init: true) do
        def match?
          !hits.empty?
        end
      end

      module_function

      def findings(text, path: nil, key:, expanded: nil)
        expansions, truncated = expanded || Decode.expand(text)
        found = expansions.flat_map do |label, expanded|
          list, capped = Detect.scan(expanded, path: path, key: key)
          list = list.reject { |finding| LOOSE_KINDS.include?(finding.kind) } if altered?(label)
          truncated ||= capped
          list
        end
        [found, truncated]
      end

      def outgoing_args(spec, mark)
        revisions = []
        revisions << "--branches" if spec["all"]
        revisions << "--tags" if spec["tags"]
        spec["refs"].each do |ref|
          source = ref.sub(/\A\+/, "").split(":", 2).first.to_s
          revisions << source unless source.empty? || source.start_with?("-")
        end
        revisions << "HEAD" if revisions.empty? && spec["refs"].empty?
        return nil if revisions.empty?

        remote = spec["remote"].to_s
        known = remote.empty? || remote.include?("/") || remote.include?(":") ? "--remotes" : "--remotes=#{remote}"
        ["log", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames", "--cc", "-U0",
                "--format=#{mark}%n%an <%ae>%n%cn <%ce>%n%B%n#{mark}", *revisions, "--not", known, "--"]
      end

      def outgoing_text(spec, limit)
        top = Predicates.toplevel(spec["dir"])
        mark = SecureRandom.hex(16)
        args = top && outgoing_args(spec, mark)
        return ["", !top.nil?] unless args

        output, complete = bounded_git(top, args, limit)
        lines = output.dup.force_encoding(Encoding::UTF_8).scrub("?").each_line(chomp: true).reject { |line| line == mark || line.start_with?("@@", "index ", "--- ", "+++ ") }
        [lines.map { |line| line.sub(/\A[ +-]{1,2}(?=\S)/, "") }.join("\n"), complete]
      end

      def bounded_git(top, args, limit)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + GIT_SECONDS
        reader, writer = IO.pipe
        pid = Process.spawn(GitSafe.env, *GitSafe.argv(top, *args), in: File::NULL, out: writer, err: File::NULL)
        writer.close
        data = String.new(encoding: Encoding::BINARY)
        complete = true
        loop do
          left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if left <= 0 || data.bytesize >= limit || !IO.select([reader], nil, nil, left)
            complete = false
            break
          end
          chunk = reader.read_nonblock(65_536, exception: false)
          break if chunk.nil?

          data << chunk unless chunk == :wait_readable
        end
        Process.kill("KILL", pid) unless complete
        _, status = Process.wait2(pid)
        pid = nil
        [data, complete && status.success?]
      rescue SystemCallError
        ["", false]
      ensure
        reader.close if reader && !reader.closed?
        writer.close if writer && !writer.closed?
        if pid
          Process.kill("KILL", pid)
          Process.wait(pid)
        end
      end

      def system_file?(path, stat)
        return false unless stat.uid.zero? && (stat.mode & 0o004).positive? && (stat.mode & 0o022).zero?

        real = Sinks.real_path(path)
        SYSTEM_ROOTS.any? { |root| real.start_with?(root) }
      end

      def altered?(label)
        !(label.split(">") & Decode::ONCE).empty?
      end

      class Scanner
        attr_reader :tainted

        def initialize(view:, key:)
          @view = view
          @key = key
          @tainted = {}
          (view.paths + view.files).each { |row| @tainted[row["path"]] = row }
          @known = []
        end

        def taint(path, row)
          @tainted[key_of(path)] = row.merge("path" => key_of(path))
        end

        def key_of(path)
          Exfil.scrubbed(Sinks.real_path(path))
        end

        def carries?(text)
          return true if Exfil.carries_data?(text)

          values = (@view.values + @known).uniq
          !values.empty? && !!Fingerprint.overlap(Exfil.scrubbed(text), { "values" => values, "shingles" => [] }, key: @key)[:value]
        end

        def file_mark(path)
          real = Sinks.real_path(path)
          row = @tainted[Exfil.scrubbed(real)]
          return { "category" => row["category"], "kind" => row["kind"], "from" => row["from"] || Exfil.scrubbed(real), "read" => true } if row

          found = Detect.sensitive_path?(real) || Detect.sensitive_path?(path)
          found && { "category" => found[0], "kind" => found[1], "from" => Exfil.scrubbed(path) }
        end

        def scan(parts, label, deadline: nil)
          state = { hits: [], findings: [], inline: [], documents: [], inspectable: true, truncated: false, room: FILE_LIMIT, deadline: deadline, expanded: {} }
          parts.each { |part| gather(part, state) }
          inline = state[:inline].reject(&:empty?).join("\n")
          heuristics(inline, nil, label, state) unless inline.empty?
          state[:documents].each do |path, text|
            break if late?(state)

            heuristics(text, path, path, state)
          end
          overlap([inline] + state[:documents].map(&:last), state)
          Result.new(hits: state[:hits].uniq, findings: state[:findings], inspectable: state[:inspectable] && !state[:truncated], truncated: state[:truncated])
        end

        private

        def late?(state)
          return false unless state[:deadline] && Fingerprint.clock > state[:deadline]

          state[:truncated] = true
        end

        def gather(part, state)
          case part.type
          when :text then state[:inline] << part.value.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?")
          when :file then file(part.value, state)
          when :dir then directory(part.value, state)
          when :git then git(part.value, state)
          end
        end

        def file(path, state)
          mark = file_mark(path)
          return state[:hits] << mark if mark

          stat = File.stat(path)
          return state[:inspectable] = false unless stat.file? && !Shield.sealed?(path)
          return if Payload.system_file?(path, stat)

          document(path, stat.size, state)
        rescue SystemCallError
          state[:inspectable] = false
        end

        def document(path, size, state)
          return if late?(state)

          if state[:room] <= 0
            state[:truncated] = true
            return
          end

          data = File.open(path, File::RDONLY | File::NONBLOCK) { |io| io.binmode.read(state[:room]) } || +""
          state[:truncated] = true if size > data.bytesize
          state[:room] -= data.bytesize
          state[:documents] << [path, data.force_encoding(Encoding::UTF_8).scrub("?")]
        end

        def directory(path, state)
          root = Sinks.real_path(path)
          prefix = "#{Exfil.scrubbed(root)}/"
          @tainted.each_value { |row| state[:hits] << file_mark(row["path"]) if row["path"].start_with?(prefix) }
          seen = 0
          queue = [root]
          until queue.empty?
            current = queue.shift
            next state[:inspectable] = false if Shield.sealed?(current)

            Dir.children(current).sort.each do |name|
              next if name == ".git"

              seen += 1
              return state[:truncated] = true if seen > DIR_ENTRIES || state[:room] <= 0

              entry = File.join(current, name)
              stat = File.lstat(entry)
              if stat.directory?
                queue << entry
              elsif stat.file?
                mark = file_mark(entry)
                mark ? state[:hits] << mark : document(entry, stat.size, state)
              end
            end
          end
        rescue SystemCallError
          state[:inspectable] = false
        end

        def git(spec, state)
          dir = spec["dir"]
          top = Predicates.toplevel(dir)
          return state[:inspectable] = false unless top

          mark = SecureRandom.hex(16)
          args = Payload.outgoing_args(spec, mark)
          return unless args

          output, complete = Payload.bounded_git(top, args, state[:room])
          state[:truncated] = true unless complete
          added(top, output, state, mark)
        end

        def added(top, output, state, mark)
          lines = []
          message = false
          hunk = false
          output.dup.force_encoding(Encoding::UTF_8).scrub("?").each_line(chomp: true) do |line|
            if line == mark
              message = !message
            elsif message
              lines << line
            elsif line.start_with?("@@")
              hunk = true
            elsif hunk && line.start_with?("+++ ")
              state[:inspectable] = false
              lines << line[1..]
            elsif line.start_with?("+++ b/", "diff --git ")
              hunk = false
              path = File.join(top, line.sub(%r{\A(?:\+\+\+ b/|diff --git a/.* b/)}, ""))
              row = @tainted[key_of(path)]
              lines << path.delete_prefix("#{top}/")
              state[:hits] << file_mark(path) if row
            elsif line.start_with?("Binary files ")
              state[:inspectable] = false
            elsif line.start_with?("+", " +") && !line.start_with?("+++ ")
              state[:inspectable] = false if line.include?(LFS_POINTER)
              lines << line.sub(/\A[ +]{1,2}/, "")
            end
          end
          state[:room] -= output.bytesize
          state[:inline] << lines.join("\n")
        end

        def heuristics(text, path, from, state)
          expanded = Decode.expand(text)
          state[:expanded] = { text => expanded }
          found, cut = Payload.findings(text, path: path, key: @key, expanded: expanded)
          state[:truncated] = true if cut
          found.each do |finding|
            state[:findings] << finding
            @known.concat(finding.digests)
            state[:hits] << { "category" => finding.category, "kind" => finding.kind }.merge(origin(finding, from)) if finding.severity == "high"
          end
        end

        def origin(finding, fallback)
          wanted = finding.digests.to_h { |digest| [digest, true] }
          row = @view.findings.find { |item| Array(item["digests"]).any? { |digest| wanted[digest] } }
          row ? { "from" => row["from"], "read" => true } : { "from" => fallback }
        end

        def overlap(texts, state)
          stored = { "values" => @view.values, "shingles" => @view.shingles }
          return if !state[:hits].empty? || (stored["values"].empty? && stored["shingles"].empty?)

          joined = texts.reject(&:empty?).join("\n")
          return if joined.empty? || late?(state)

          seconds = state[:deadline] ? [state[:deadline] - Fingerprint.clock, Fingerprint::PROBE_SECONDS].min : Fingerprint::PROBE_SECONDS
          found = Fingerprint.overlap(joined, stored, key: @key, seconds: seconds, expanded: state[:expanded][joined])
          state[:truncated] = true if found[:truncated]
          return unless found[:value] || found[:shingles] >= 3

          rows = @view.findings
          rows = [{ "category" => "confidential", "kind" => "text_read_earlier", "from" => "this session" }] if rows.empty?
          rows.last(SOURCES_SHOWN).each { |row| state[:hits] << { "category" => row["category"], "kind" => row["kind"], "from" => row["from"], "read" => true } }
        end
      end
    end
  end
end
