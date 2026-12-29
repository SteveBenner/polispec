#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

module Polispec
  class DigestCommand
    USAGE = "usage: polispec digest [--since 24h] [--json]"
    UNITS = { "m" => 60, "h" => 3600, "d" => 86_400 }.freeze

    def self.run(args)
      new.run(args)
    end

    def run(args)
      args = args.dup
      json = args.delete("--json")
      since = option(args, "--since") || "24h"
      seconds = window_seconds(since)
      return usage unless seconds && args.empty?

      ledger = Polispec::Trace.step("load ledger") { Ledger.load }
      cutoff = Time.now - seconds
      report = Polispec::Trace.step("read judgments", window: since) do
        built = build(ledger, cutoff)
        Polispec::Trace.info("digest built", projects: built.length) if Polispec::Trace.on?
        built
      end
      json ? puts(JSON.generate("since" => since, "projects" => report)) : print_text(since, report)
      0
    end

    private

    def build(ledger, cutoff)
      report = Hash.new { |hash, key| hash[key] = { "deny" => [], "warn" => [], "pauses" => [], "allow_once" => [] } }
      Judgments.records.each do |record|
        outcome = record["outcome"] || {}
        next unless recent?(record["ts"], cutoff) && %w[deny warn].include?(outcome["verdict"])

        action = record["action"] || {}
        Array(record["targets"]).each do |target|
          next unless %w[deny warn].include?(target["verdict"])

          report[target["project"].to_s][target["verdict"]] << {
            "ts" => record["ts"], "id" => record["id"], "env" => target["env"], "action_class" => Array(target["rows"]).map { |row| row["action_class"] }.compact.uniq.join(","),
            "rule_id" => target["rule_id"], "harness" => action["harness"], "tool" => action["tool"], "call_digest" => action["call_digest"],
            "enforced" => outcome["enforced"], "verdict" => target["verdict"]
          }
        end
        control_entries(record).each { |project, entry| report[project][entry["verdict"]] << entry }
      end
      Engine::Logs.read(ledger.pauses_log).each do |record|
        report[record["project"].to_s]["pauses"] << record if recent?(record["started_at"], cutoff)
      end
      Engine::Logs.read(ledger.allow_once_log).each do |record|
        stamp = record["issued_at"] || record["redeemed_at"] || record["consumed_at"]
        report[record["project"].to_s]["allow_once"] << record.slice("event", "id") if recent?(stamp, cutoff)
      end
      report.to_h
    end

    def control_entries(record)
      control = record["control"]
      return [] unless control.is_a?(Hash) && %w[deny warn].include?(control["verdict"])

      outcome = record["outcome"] || {}
      targets = Array(record["targets"])
      verdict = control["verdict"]
      ids = verdict == "warn" ? Array(control["ask_ids"]) : [outcome["rule_id"]]
      ids = ids.compact.map(&:to_s).reject(&:empty?).uniq
      ids -= targets.select { |target| target["verdict"] == verdict }.map { |target| target["rule_id"].to_s } if verdict == "deny"
      project = (targets.find { |target| target["verdict"] == verdict } || targets.first || {})["project"].to_s
      action = record["action"] || {}
      ids.map do |id|
        [project, {
          "ts" => record["ts"], "id" => record["id"], "env" => nil, "action_class" => "control", "rule_id" => id, "harness" => action["harness"],
          "tool" => action["tool"], "call_digest" => action["call_digest"], "enforced" => outcome["enforced"], "verdict" => verdict
        }]
      end
    end

    def recent?(stamp, cutoff)
      stamp && Time.parse(stamp.to_s) >= cutoff
    rescue ArgumentError
      false
    end

    def window_seconds(text)
      match = text.to_s.match(/\A(\d+)([mhd])\z/)
      match ? match[1].to_i * UNITS[match[2]] : nil
    end

    def option(args, flag)
      index = args.index(flag)
      return nil unless index

      value = args[index + 1]
      args.slice!(index, 2)
      value
    end

    def print_text(since, report)
      puts "polispec digest, last #{since}"
      return puts("  nothing recorded") if report.empty?

      report.each do |project, data|
        puts "#{project.empty? ? '(unknown)' : project}: deny #{data['deny'].length}, warn #{data['warn'].length}, pauses #{data['pauses'].length}, allow-once events #{data['allow_once'].length}"
        rule_counts(data).each { |rule, count| puts "  #{rule} x#{count}" }
        data["pauses"].each { |pause| puts "  pause #{pause['minutes']}m by #{pause['actor']}: #{pause['reason']}" }
      end
    end

    def rule_counts(data)
      (data["deny"] + data["warn"]).group_by { |record| "#{record['verdict']} #{record['rule_id']}#{record['enforced'] ? '' : ' (advise)'}" }.map { |rule, list| [rule, list.length] }
    end

    def usage
      warn USAGE
      2
    end
  end
end

Polispec::CLI.register("digest", Polispec::DigestCommand, summary: "warns, denies, pauses and allow-once over a time window")
