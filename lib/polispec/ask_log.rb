#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require "fileutils"
require "json"
require "time"
require_relative "sessions"

module Polispec
  module AskLog
    SCHEMA = "polispec.ask/v1"
    STREAM = "asks"
    OPEN = "asks.open"
    LOCK = "asks.lock"
    KEY = "polispec.asks.outcomes"
    BUDGET_KEY = "polispec.asks.budget_per_1000"
    ROTATE_BYTES = 8 * 1024 * 1024
    KEEP_ROTATED = 3
    EXPIRY_SECONDS = 1800
    OPEN_SECONDS = 86_400
    ID_FORMAT = /\A[A-Za-z0-9_.:-]{1,128}\z/
    COMPOSITE = /\Aask_[0-9a-f]{64}\z/
    TIERS = %w[live onboarding].freeze
    FAILURES = [Polispec::Error, SystemCallError, ArgumentError, TypeError, IOError, JSON::JSONError].freeze

    module_function

    def enabled?
      Engine::Settings.text(KEY, "on").downcase != "off"
    rescue Polispec::Error, SystemCallError, ArgumentError
      false
    end

    def budget
      value = Float(Engine::Settings.text(BUDGET_KEY, "1"))
      value.positive? ? value : 1.0
    rescue Polispec::Error, SystemCallError, ArgumentError, TypeError
      1.0
    end

    def path
      State.log_path(STREAM)
    end

    def open_path
      File.join(State.home, OPEN)
    end

    def lock_path
      File.join(State.home, LOCK)
    end

    def rotated_files
      Dir.glob(File.join(State.home, "asks.*.jsonl")).sort
    end

    def files
      rotated_files + (File.file?(path) ? [path] : [])
    end

    def records
      list = []
      files.each do |file|
        File.foreach(file) do |line|
          parsed = State.parse_line(line)
          list << parsed if parsed && parsed["schema"] == SCHEMA
        end
      end
      list
    end

    def tally(seconds, now: Time.now)
      cutoff = now - seconds
      calls = Sessions.tail_judgments(cutoff).length
      asks = records.count { |row| row["event"] == "asked" && (at = Sessions.stamp(row["ts"])) && at >= cutoff }
      [calls, asks]
    end

    def last_report
      file = State.log_path("asks_reports")
      return nil unless File.file?(file)

      File.foreach(file).filter_map { |line| State.parse_line(line) }.filter_map { |row| Sessions.stamp(row["ts"]) }.max
    end

    def first_ask
      records.filter_map { |row| row["event"] == "asked" ? Sessions.stamp(row["ts"]) : nil }.min
    end

    def tool_use_id(raw)
      data = JSON.parse(raw.to_s)
      return nil unless data.is_a?(Hash)

      value = (data["tool_use_id"] || data["toolUseId"]).to_s
      ID_FORMAT.match?(value) ? value : nil
    rescue JSON::ParserError
      nil
    end

    def asked(judgment:, tool_use_id:, ledger:, cwd:, now: Time.now, placement: nil)
      return nil unless enabled? && judgment.is_a?(Hash)

      outcome = judgment["outcome"].is_a?(Hash) ? judgment["outcome"] : {}
      queued = outcome["allow_once_id"]
      return nil unless outcome["rendered"] == "ask" || queued

      action = judgment["action"].is_a?(Hash) ? judgment["action"] : {}
      project, tier = placement || AskLog.placement(judgment, ledger, cwd)
      row = {
        "schema" => SCHEMA, "event" => "asked", "ts" => now.utc.iso8601(3), "judgment_id" => judgment["id"],
        "session_id" => action["session_id"], "tool_use_id" => tool_use_id, "harness" => action["harness"],
        "agent_type" => action["agent_type"], "tool" => action["tool"], "project" => project, "tier" => tier,
        "rules" => rules_of(judgment), "rendered" => outcome["rendered"], "allow_once_id" => queued,
        "call_digest" => action["call_digest"]
      }
      track = tool_use_id && !queued && action["harness"] == "claude" && judgment["id"].to_s.match?(/\Ajdg_[0-9a-f]{12}\z/)
      with_lock do
        rotate!
        State.append_jsonl(STREAM, row)
        write_open(read_open(now) + [{ id: tool_use_id, epoch: now.to_i, ts: row["ts"], judgment: judgment["id"] }]) if track
      end
      row
    end

    def settle(data, now: Time.now)
      return nil unless enabled? && data.is_a?(Hash)

      id = (data["tool_use_id"] || data["toolUseId"]).to_s
      return nil unless ID_FORMAT.match?(id) && File.file?(open_path)

      with_lock do
        pending = read_open(now)
        entry = pending.find { |item| item[:id] == id }
        next nil unless entry

        asked_at = Time.iso8601(entry[:ts])
        duration = data["duration_ms"]
        known = duration.is_a?(Numeric) && duration >= 0
        elapsed = ((now - asked_at) * 1000).round - (known ? duration.round : 0)
        row = {
          "schema" => SCHEMA, "event" => "settled", "ts" => now.utc.iso8601(3), "judgment_id" => entry[:judgment],
          "tool_use_id" => id, "session_id" => data["session_id"], "outcome" => "ran", "latency_ms" => [elapsed, 0].max,
          "upper_bound" => !known, "basis" => "post_tool", "hook_event" => data["hook_event_name"]
        }
        rotate!
        State.append_jsonl(STREAM, row)
        write_open(pending - [entry])
        row
      end
    rescue ArgumentError
      nil
    end

    def placement(judgment, ledger, cwd)
      targets = Array(judgment["targets"])
      chosen = targets.find { |target| target["verdict"] == "warn" } || targets.first
      id = chosen && chosen["project"]
      project = ledger && id ? ledger.project(id) : nil
      project ||= (located = ledger && ledger.locate(cwd)) ? located.project : nil
      [project ? project.id : id, project && TIERS.include?(project.status) ? project.status : "unledgered"]
    rescue Polispec::Error, SystemCallError, ArgumentError
      [id, "unledgered"]
    end

    def rules_of(judgment)
      outcome = judgment["outcome"].is_a?(Hash) ? judgment["outcome"] : {}
      list = []
      list << outcome["rule_id"] if outcome["verdict"] == "warn"
      list.concat(Array(judgment.dig("control", "ask_ids")))
      Array(judgment["targets"]).each do |target|
        list << target["rule_id"] if target["verdict"] == "warn"
        Array(target["rows"]).each { |row| list << row["rule_id"] if row["verdict"] == "warn" }
      end
      list = list.compact.map(&:to_s).reject(&:empty?).uniq
      concrete = list.reject { |id| COMPOSITE.match?(id) }
      concrete.empty? ? list : concrete
    end

    def with_lock
      State.ensure_dirs
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        yield
      end
    end

    def rotate!
      file = path
      return unless File.file?(file) && File.size(file) > ROTATE_BYTES

      File.rename(file, File.join(State.home, "asks.#{Time.now.utc.strftime('%Y%m%dT%H%M%S%LZ')}.jsonl"))
      old = rotated_files
      old.first([old.length - KEEP_ROTATED, 0].max).each { |stale| File.delete(stale) }
    rescue SystemCallError => failure
      Trace.info("ask log not rotated", error: "#{failure.class}: #{failure.message}") if Trace.on?
    end

    def read_open(now)
      return [] unless File.file?(open_path)

      File.readlines(open_path, chomp: true).filter_map do |line|
        id, epoch, stamp, judgment = line.split(" ", 4)
        next unless ID_FORMAT.match?(id.to_s) && epoch.to_s.match?(/\A\d+\z/) && stamp && now.to_i - epoch.to_i <= OPEN_SECONDS

        { id: id, epoch: epoch.to_i, ts: stamp, judgment: judgment }
      end
    end

    def write_open(entries)
      if entries.empty?
        File.delete(open_path) if File.file?(open_path)
        return
      end

      temp = "#{open_path}.#{Process.pid}.tmp"
      File.write(temp, entries.map { |item| "#{item[:id]} #{item[:epoch]} #{item[:ts]} #{item[:judgment]}\n" }.join, perm: 0o600)
      File.rename(temp, open_path)
    end
  end
end
