#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "securerandom"
require "timeout"
require_relative "../exfil"
require_relative "../types"
require_relative "session"
require_relative "sinks"
require_relative "payload"
require_relative "remotes"
require_relative "classifier"

module Polispec
  module Exfil
    module Guard
      BUDGET = 3.0
      LOCAL_SECONDS = 0.4
      READ_BUDGET = 5.0
      PENDING_WAIT = 1.0
      HALF_READ = 1024 * 1024
      READ_TOTAL = 8 * 1024 * 1024
      STRINGS = 20_000
      EXPOSURE_SECONDS = 1.0
      FROM_LIMIT = 200
      MATCH_NEXT = "Take the value out of what is sent. A destination that should receive it goes into polispec.exfil.trusted, which the operator sets, not an agent."
      UNCLEAR_NEXT = "Approve only if this destination should receive data from this session."

      module_function

      def none
        Outcome.new(verdict: nil, commit: nil)
      end

      def pretool(calls:, cwd:, session_id:, parent: nil)
        analysis = nil
        wait_for_classifier(calls, cwd, session_id, parent)
        load_readers(cwd)
        Timeout.timeout(BUDGET) do
          analysis = Sinks.analyze(calls, cwd)
          Check.new(analysis, session_id, parent).tap { |check| check.remember_remotes(cwd) }.run
        end
      rescue Timeout::Error, StandardError, ScriptError => error
        unavailable(calls, analysis, error)
      end

      def load_readers(cwd)
        Sinks.analyze([["Bash", { "command" => "true" }]], cwd)
      end

      def wait_for_classifier(calls, cwd, session_id, parent)
        return unless !Session.record_files.empty? && Session.view(session_id, parent).pending?
        return if Sinks.of(calls, cwd).reject(&:trusted).empty?

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + PENDING_WAIT
        while Session.view(session_id, parent).pending?
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            Exfil.note("exfil_classifier_pending", "a send went on before the classifier answered")
            break
          end
          sleep 0.05
        end
      rescue StandardError => error
        Exfil.note("exfil_check_failed", "a send could not wait for the classifier (#{error.class})")
      end

      def unavailable(calls, analysis, error)
        Exfil.note("exfil_check_failed", "the send check failed (#{error.class})")
        sending = analysis ? sending?(analysis) : Exfil.send_capable?(calls)
        return none unless sending

        cause = error.is_a?(Timeout::Error) ? "it ran out of its #{BUDGET} s" : error.class.name
        Outcome.new(verdict: Exfil.unavailable(cause), commit: nil)
      end

      def sending?(analysis)
        return true if analysis.sends.any? { |item| !item.trusted }

        Timeout.timeout(EXPOSURE_SECONDS) { analysis.writes.any? { |write| Sinks.exposure(write, Exfil.trusted) } }
      rescue Timeout::Error, StandardError, ScriptError => error
        warn "polispec: exfil could not tell whether a write is exposed (#{error.class})"
        true
      end

      def verdict(level, rule, reason, next_step)
        Verdict.new(level: level, rule_id: rule, reason: reason, next_step: next_step)
      end

      class Check
        def initialize(analysis, session_id, parent)
          @analysis = analysis
          @session_id = session_id.to_s
          @parent = parent
        end

        def remember_remotes(cwd)
          owner = @parent.to_s.empty? ? @session_id : @parent.to_s
          Remotes.record(owner, cwd) unless owner.empty? || Session.view(@session_id, @parent).marked?
        rescue Polispec::Error, SystemCallError => error
          Exfil.note("exfil_check_failed", "the remotes of the session could not be recorded (#{error.class})")
        end

        def run
          sensitive = sensitive_reads
          live = @analysis.sends.reject(&:trusted)
          return Guard.none if sensitive.empty? && live.empty? && @analysis.writes.empty?

          open_session
          @rows = { paths: sensitive, files: [], findings: [] }
          sensitive.each { |row| @scanner.taint(row["path"], row) }
          @local_deadline = Fingerprint.clock + LOCAL_SECONDS
          exposed = @analysis.writes.map { |write| judge_write(write) }.compact.first
          judged = exposed || judge_sends(live)
          Outcome.new(verdict: judged, commit: commit)
        end

        private

        def sensitive_reads
          @analysis.reads.map do |path|
            real = Sinks.real_path(path)
            found = Detect.sensitive_path?(path) || Detect.sensitive_path?(real)
            found && { "path" => Exfil.scrubbed(real), "category" => found[0], "kind" => found[1], "from" => Exfil.scrubbed(path), "at" => Time.now.to_f }
          end.compact
        end

        def open_session
          @view = Session.view(@session_id, @parent)
          begin
            @key = Session.key
          rescue Session::KeyUnusable => error
            Exfil.note("exfil_key_unusable", error.message)
            @key = SecureRandom.random_bytes(Session::KEY_BYTES)
            @view = Session::View.new(data: @view.data, broken: true)
          end
          @scanner = Payload::Scanner.new(view: @view, key: @key)
        end

        def marked?
          @view.marked? || !@rows[:paths].empty? || !@rows[:files].empty? || !@rows[:findings].empty?
        end

        def commit
          return nil if @session_id.empty? || @rows.values.all?(&:empty?)

          rows = @rows
          session_id = @session_id
          lambda do
            Session.update(session_id) do |data|
              rows[:paths].each { |row| Session.add_path(data, row) }
              rows[:files].each { |row| Session.add_path(data, row, "files") }
              rows[:findings].each { |row| Session.add_finding(data, row) }
            end
          end
        end

        def shown(path)
          text = Exfil.scrubbed(path)
          return "a path that itself carries data" if @scanner.carries?(text)

          text.length > FROM_LIMIT ? "...#{text[-FROM_LIMIT..-1]}" : text
        end

        def named_route(route)
          @scanner.carries?(route) ? "a call whose name itself carries data" : Exfil.scrubbed(route)
        end

        def named_destination(destination, hosts = [])
          return "a destination that itself carries data" if ([destination] + hosts).any? { |text| @scanner.carries?(text.to_s) }

          Exfil.scrubbed(destination)
        end

        def judge_write(write)
          sources = write.sources.map { |path| Sinks::Part.new(type: File.directory?(path) ? :dir : :file, value: path) }
          sources.reject! { |part| part.type == :file && !File.exist?(part.value) && !@scanner.file_mark(part.value) }
          result = @scanner.scan(write.parts + sources, "the content written", deadline: @local_deadline)
          if !result.match? && Fingerprint.clock > @local_deadline
            if Sinks.exposure(write, Exfil.trusted)
              result = @scanner.scan(write.parts + sources, "the content written")
            elsif result.truncated
              Exfil.note("exfil_scan_truncated", "a copy that stays on this computer was not read to its end")
            end
          end
          return nil unless result.match?

          lead = result.hits.first
          taint = { "path" => Exfil.scrubbed(Sinks.real_path(write.target)), "category" => lead["category"], "kind" => lead["kind"], "from" => lead["from"], "at" => Time.now.to_f }
          @scanner.taint(write.target, taint)
          where = Sinks.exposure(write, Exfil.trusted)
          unless where
            @rows[:files] << taint
            remember(result.findings, write.target)
            return nil
          end

          match(result.hits, "file write", "#{where}: #{shown(write.target)}")
        end

        def remember(findings, from)
          findings.uniq(&:kind).each do |finding|
            @rows[:findings] << { "kind" => finding.kind, "category" => finding.category, "severity" => finding.severity, "confidence" => finding.confidence,
                                  "source" => finding.source, "count" => finding.count, "digests" => finding.digests, "from" => from, "at" => Time.now.to_f }
          end
        end

        def judge_sends(live)
          unclear = nil
          scanned = {}
          live.each do |item|
            result = scanned[item.parts] ||= @scanner.scan(item.parts, "the #{item.route} call")
            next if item.gate && (result.match? || marked?) && !item.gate.call
            return match(result.hits, named_route(item.route), named_destination(item.destination, item.hosts)) if result.match?
            next if item.quiet

            if marked?
              next if result.inspectable && item.inspectable && settled?(item)

              unclear ||= unclear_verdict(item, result)
            elsif !(result.inspectable && item.inspectable)
              Exfil.note("exfil_scan_truncated", "route #{item.route}: part of a send could not be inspected")
            end
          end
          unclear
        end

        def settled?(item)
          return verified? && item.complete && recorded?(item) if item.parts.any? { |part| part.type == :git }

          intact? && Exfil.ask_level == "warn"
        end

        def recorded?(item)
          owner = @parent.to_s.empty? ? @session_id : @parent.to_s
          item.parts.select { |part| part.type == :git }.all? { |part| Remotes.recorded?(owner, part.value) }
        end

        def verified?
          intact? && !@view.unverified?
        end

        def intact?
          !@view.broken && !(@view.data && @view.data["tampered"] == true)
        end

        def match(hits, route, destination)
          lead = hits.first
          others = hits.map { |hit| hit["kind"] }.uniq - [lead["kind"]]
          also = others.empty? ? "" : " (also #{others.first(3).join(', ')})"
          where = lead["read"] ? "read from" : "found in"
          reason = "the send carries #{lead['category']} data (#{lead['kind']})#{also} #{where} #{shown(lead['from'])}; route #{route} to #{destination}"
          Guard.verdict("deny", MATCH_RULE, reason, MATCH_NEXT)
        end

        def unclear_verdict(item, result)
          rows = @rows[:paths] + @rows[:files] + @view.findings + @view.paths + @view.files
          categories = rows.map { |row| row["category"] }.compact.uniq
          sources = rows.map { |row| row["from"] }.compact.uniq.last(2).map { |from| shown(from) }
          why = result.inspectable && item.inspectable ? "what it sends does not match that data" : "part of what it sends cannot be inspected"
          reason = "#{held(categories, sources)}; route #{named_route(item.route)} to #{named_destination(item.destination, item.hosts)}, and #{why}"
          Guard.verdict(Exfil.ask_level, UNCLEAR_RULE, reason, UNCLEAR_NEXT)
        end

        def held(categories, sources)
          return "this session holds #{categories.join(', ')} data read from #{sources.join(' and ')}" unless categories.empty?
          return "a read in this session could not be checked, so what it holds is not known" if @view.unverified?

          "this session holds data that cannot be listed, because the session record cannot be verified"
        end
      end

      def posttool(tool_name:, calls:, cwd:, session_id:, response:, input: nil)
        return if Exfil.silent_tool?(tool_name)

        job = nil
        Timeout.timeout(READ_BUDGET) do
          job = Reading.new(tool_name, calls, cwd, session_id, input).record(strings(response).join("\n"))
        end
        Classifier.start(job) if job
      rescue Timeout::Error, StandardError, ScriptError => error
        Exfil.note("exfil_posttool_failed", "what a tool returned could not be checked (#{error.class})")
        unverified(session_id)
        nil
      end

      def unverified(session_id)
        Session.mark_unverified(session_id)
      rescue StandardError, ScriptError => error
        Exfil.note("exfil_record_failed", "a read that was not checked could not be recorded (#{error.class})")
      end

      def strings(value, found = [])
        return found if found.length >= STRINGS

        case value
        when String then found << value.dup.force_encoding(Encoding::UTF_8).scrub("?") unless value.empty?
        when Array then value.each { |item| strings(item, found) }
        when Hash then value.each_value { |item| strings(item, found) }
        end
        found
      end

      class Reading
        def initialize(tool_name, calls, cwd, session_id, input)
          @tool = tool_name.to_s
          @calls = calls
          @cwd = cwd
          @session_id = session_id.to_s
          @input = input
        end

        def record(response)
          return nil if @session_id.empty?

          reads = paths
          sensitive = sensitive_rows(reads)
          documents = contents(reads)
          from = label(reads)
          documents.unshift([from, response, reads.length == 1 ? reads.first : nil]) unless response.empty?
          return nil if documents.empty? && sensitive.empty?

          @key = Session.key
          found = documents.map { |name, text, path| [name, text, *Payload.findings(text, path: path, key: @key)] }
          classify = classifiable?(response, found)
          return nil if found.all? { |_, _, findings, _| findings.empty? } && sensitive.empty? && !classify

          persist(found, sensitive, classify && response, from)
        rescue Session::KeyUnusable => error
          Exfil.note("exfil_key_unusable", error.message)
          nil
        end

        private

        def paths
          Sinks.analyze(@calls, @cwd).reads
        rescue StandardError => error
          Exfil.note("exfil_posttool_failed", "what a call read could not be listed (#{error.class})")
          Guard.unverified(@session_id)
          []
        end

        def sensitive_rows(reads)
          reads.map do |path|
            real = Sinks.real_path(path)
            found = Detect.sensitive_path?(path) || Detect.sensitive_path?(real)
            found && { "path" => Exfil.scrubbed(real), "category" => found[0], "kind" => found[1], "from" => Exfil.scrubbed(path), "at" => Time.now.to_f }
          end.compact
        end

        def contents(reads)
          room = READ_TOTAL
          reads.map do |path|
            next if room <= 0
            next unless File.file?(path)

            text = File.open(path, File::RDONLY | File::NONBLOCK) { |io| head_and_tail(io.binmode, room) }
            room -= text.bytesize
            [path, text.force_encoding(Encoding::UTF_8).scrub("?"), path]
          rescue SystemCallError => error
            Exfil.note("exfil_posttool_failed", "a file the call read could not be read (#{error.class})")
            Guard.unverified(@session_id)
            nil
          end.compact
        end

        def head_and_tail(io, room)
          head = io.read([HALF_READ, room].min) || +""
          left = [HALF_READ, room - head.bytesize].min
          size = io.stat.size
          return head if left <= 0 || size <= head.bytesize

          io.seek([size - left, head.bytesize].max)
          "#{head}\n#{io.read(left)}"
        end

        def label(reads)
          return Exfil.scrubbed(reads.first) if reads.length == 1

          command = @input.is_a?(Hash) ? (@input["url"] || @input["uri"]) : nil
          host = command && Sinks.host_of(command.to_s)
          host ? "#{@tool} of #{Sinks.display_host(host)}" : "the output of #{@tool}"
        end

        def classifiable?(response, found)
          return false if response.strip.empty? || Classify::Tool::WRITE_TOOLS.include?(@tool.downcase) || Classify::Tool::PATCH_TOOLS.include?(@tool.downcase)
          return false unless Classifier.on?

          !Classifier.labels(found.flat_map { |_, _, findings, _| findings }).empty?
        end

        def persist(found, sensitive, response, from)
          job = nil
          Session.update(@session_id) do |data|
            sensitive.each { |row| Session.add_path(data, row) }
            found.each do |name, text, findings, truncated|
              Exfil.note("exfil_scan_truncated", "route posttool #{@tool}: part of what was read could not be inspected") if truncated
              next if findings.empty?

              findings.each do |finding|
                Session.add_finding(data, { "kind" => finding.kind, "category" => finding.category, "severity" => finding.severity, "confidence" => finding.confidence,
                                            "source" => finding.source, "count" => finding.count, "digests" => finding.digests, "from" => name, "at" => Time.now.to_f })
              end
              data["shingles"].concat(Fingerprint.shingles(Detect.bounded(text).first, key: @key))
            end
            job = Classifier.pend(data, response, @key) if response
            job&.merge!("session" => @session_id, "from" => from, "labels" => Classifier.labels(found.flat_map { |_, _, findings, _| findings }))
          end
          job
        end
      end
    end
  end
end
