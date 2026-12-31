#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "timeout"
require_relative "../exfil"
require_relative "../exfil/session"
require_relative "../exfil/sinks"
require_relative "../exfil/payload"
require_relative "../exfil/classifier"
require_relative "../operator/tty"

module Polispec
  class ExfilCommand
    USAGE = "usage: polispec exfil status [--json] | scan [--json] FILE|- | routes [--json] TOOL INPUT | classifier test [--json] | clear SESSION"
    SCAN_LIMIT = 4 * 1024 * 1024
    PROBE = "Confidential, internal only. Patient Jordan Example, born 2 May 1990, was prescribed a daily inhaler for asthma after the March visit."
    SEND_ONLY_NOTE = "other harnesses: the send side only, with sensitive paths; nothing reads tool results"

    def self.run(args)
      new.run(args)
    end

    def run(args)
      words = args.dup
      @json = !words.delete("--json").nil?
      case words.shift
      when "status" then words.empty? ? status : usage
      when "scan" then words.length == 1 ? scan(words.first) : usage
      when "routes" then words.length == 2 ? routes(*words) : usage
      when "classifier" then words == ["test"] ? classifier_test : usage
      when "clear" then words.length == 1 ? clear(words.first) : usage
      when "--help", "-h"
        puts USAGE
        0
      else usage
      end
    end

    private

    def usage
      warn USAGE
      2
    end

    def status
      report = { "switch" => Exfil.enabled? ? "on" : "off", "locked_on" => Exfil.switch_locked?, "classifier" => classifier_health, "sessions" => sessions,
                 "key" => Exfil::Session.key_problem || "usable", "trusted" => Exfil.trusted, "harnesses" => harnesses, "recent_failures" => Exfil.health }
      return emit(report) if @json

      puts "exfil: #{report['switch']}#{report['locked_on'] ? ' (this edition keeps it on)' : ''}"
      health = report["classifier"]
      puts "classifier: #{health['id']} (#{health['health']})"
      puts "classified: #{health['texts']} texts, #{health['partial']} in part, #{health['share']}% of their characters sent" if health["texts"].positive?
      puts "not classified: #{health['skipped']} texts, because #{Exfil::Classifier::RUNNING_LIMIT} classifiers were already running for the session" if health["skipped"].positive?
      marked = report["sessions"]
      puts "marked sessions: #{marked['marked']}#{marked['categories'].empty? ? '' : " (#{marked['categories'].map { |name, count| "#{name} #{count}" }.join(', ')})"}"
      puts "records that cannot be verified: #{marked['unverifiable']}" if marked["unverifiable"].positive?
      puts "key: #{report['key']}"
      puts "trusted destinations: #{report['trusted'].empty? ? 'none' : report['trusted'].join(', ')}"
      report["harnesses"].each { |line| puts line }
      report["recent_failures"].each { |kind, row| puts "#{kind}: #{row['count']} in the last 7 days; #{row['detail']}" }
      0
    end

    def emit(report)
      puts JSON.generate(report)
      0
    end

    def harnesses
      ["#{Exfil::POSTTOOL_HARNESSES.join(', ')}: what tools return is read, and sends are judged", SEND_ONLY_NOTE]
    end

    def classifier_health
      id = Exfil::Classifier.adapter_id
      health = if id == Exfil::Classifier::NONE
                 "heuristics only"
               else
                 begin
                   adapter = Exfil::Classifier.adapter
                   adapter.program if id == Exfil::Classifier::COMMAND
                   "available"
                 rescue Polispec::Error => error
                   error.message
                 end
               end
      counts = { "texts" => 0, "partial" => 0, "chars" => 0, "sent" => 0, "skipped" => 0 }
      Exfil::Session.all.each do |_, data|
        next if data == :corrupt

        counts.each_key { |name| counts[name] += data["classifier"][name].to_i }
      end
      share = counts["chars"].positive? ? (counts["sent"] * 100.0 / counts["chars"]).round : 100
      { "id" => id, "health" => health, "texts" => counts["texts"], "partial" => counts["partial"], "share" => share, "skipped" => counts["skipped"] }
    end

    def sessions
      categories = Hash.new(0)
      marked = 0
      unverifiable = 0
      Exfil::Session.all.each do |_, data|
        view = Exfil::Session::View.new(data: data == :corrupt ? nil : data, broken: data == :corrupt)
        unverifiable += 1 if view.broken
        next unless view.marked?

        marked += 1
        (view.findings + view.paths + view.files).map { |row| row["category"] }.compact.uniq.each { |category| categories[category] += 1 }
      end
      { "marked" => marked, "unverifiable" => unverifiable, "categories" => categories.sort.to_h }
    end

    def scan(name)
      text = name == "-" ? $stdin.read(SCAN_LIMIT + 1).to_s : File.open(name, "rb") { |file| file.read(SCAN_LIMIT + 1).to_s }
      truncated = text.bytesize > SCAN_LIMIT
      data = text.byteslice(0, SCAN_LIMIT).to_s.b
      key = Exfil::Session.read_key || SecureRandom.random_bytes(Exfil::Session::KEY_BYTES)
      path = name == "-" ? nil : name
      found, cut = Exfil::Payload.findings(data.dup.force_encoding(Encoding::UTF_8).scrub("?"), path: path, key: key)
      hits, = Exfil::Detect.values(data, path: path)
      bounded = Exfil::Detect.bounded(data).first
      rows = found.group_by(&:kind).flat_map do |kind, group|
        lines = hits.select { |hit| hit.entry.kind == kind }.map { |hit| bounded.byteslice(0, hit.from).count("\n") + 1 }.uniq
        lines = [nil] if lines.empty?
        lines.map { |line| { "kind" => kind, "category" => group.first.category, "line" => line, "confidence" => group.map(&:confidence).max } }
      end
      return emit({ "findings" => rows, "truncated" => truncated || cut }) if @json

      rows.each { |row| puts "#{row['line'] ? "line #{row['line']}" : 'encoded or decoded form'}: #{row['kind']} (#{row['category']}, confidence #{row['confidence']})" }
      puts "no findings" if rows.empty?
      puts "part of the input was not inspected" if truncated || cut
      0
    rescue SystemCallError => error
      warn "polispec: #{name} could not be read (#{error.class})"
      1
    end

    def routes(tool, input)
      data = input.lstrip.start_with?("{") ? JSON.parse(input) : { "command" => input }
      analysis = Exfil::Sinks.analyze([[tool, data]], Dir.pwd)
      sends = analysis.sends.map do |item|
        { "route" => printable(item.route), "destination" => ([item.destination] + item.hosts).any? { |text| Exfil.carries_data?(text) } ? printable(nil) : printable(item.destination),
          "trusted" => item.trusted, "quiet" => item.quiet, "inspectable" => item.inspectable,
          "files" => item.parts.reject { |part| part.type == :text || part.type == :git }.map { |part| printable(part.value) } }
      end
      writes = analysis.writes.map { |write| { "target" => printable(write.target), "exposed" => Exfil::Sinks.exposure(write, Exfil.trusted) } }
      reads = analysis.reads.map { |path| printable(path) }
      return emit({ "sends" => sends, "writes" => writes, "reads" => reads }) if @json

      sends.each do |item|
        notes = [item["trusted"] && "trusted", item["quiet"] && "denied only on a match", !item["inspectable"] && "partly not inspectable"].select { |note| note }
        puts "send #{item['route']} to #{item['destination']}#{notes.empty? ? '' : " (#{notes.join(', ')})"}"
        item["files"].each { |file| puts "  file #{file}" }
      end
      writes.each { |write| puts "write #{write['target']}: #{write['exposed'] ? "exposed, #{write['exposed']}" : 'not exposed'}" }
      reads.each { |path| puts "read #{path}" }
      puts "no send, write, or read found" if sends.empty? && writes.empty? && reads.empty?
      0
    rescue JSON::ParserError
      warn "polispec: INPUT is not a JSON object or a command line"
      2
    end

    def printable(value)
      return "(withheld: it carries data)" if value.nil? || Exfil.carries_data?(value)

      Exfil.scrubbed(value)
    end

    def classifier_test
      id = Exfil::Classifier.adapter_id
      if id == Exfil::Classifier::NONE
        report = { "adapter" => id, "seconds" => 0.0, "findings" => [] }
        return emit(report) if @json

        puts "no second classifier is configured; heuristics only"
        return 0
      end

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      answer = Timeout.timeout(Exfil::Classifier::SECONDS) do
        Exfil::Classifier.ask({ "text" => PROBE, "labels" => Exfil::Classifier::LABELS })
      end
      seconds = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(2)
      found = answer.map { |finding| { "category" => finding["category"], "confidence" => finding["confidence"] } }
      return emit({ "adapter" => id, "seconds" => seconds, "findings" => found }) if @json

      puts "classifier #{id} answered in #{seconds} s"
      found.each { |finding| puts "  #{finding['category']} #{finding['confidence']}" }
      puts "  no findings at or above #{Exfil::Classifier::CUTOFF}" if found.empty?
      0
    rescue Polispec::Error, Timeout::Error => error
      warn "polispec: classifier #{id} failed: #{error.message}"
      1
    end

    def clear(session)
      label = Exfil::Session.digest_of(session)
      label = session if session.match?(/\A[0-9a-f]{64}\z/)
      Operator::Tty.confirm!("clear #{label[0, 12]}", prompt: "This forgets what session #{label[0, 12]} read. Its later sends are judged as if it had read nothing sensitive.")
      unless Exfil::Session.remove(session)
        warn "polispec: no exfil record for that session"
        return 1
      end

      puts "cleared"
      0
    end
  end
end

Polispec::CLI.register("exfil", Polispec::ExfilCommand, summary: "show and check the data-loss guard: status, scan, routes, classifier test, clear")
