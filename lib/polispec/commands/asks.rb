#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require_relative "../ask_log"
require_relative "../incidents"
require_relative "../sessions"

module Polispec
  class AsksCommand
    USAGE = "usage: polispec asks report [--since 60d] [--json]"
    UNITS = { "m" => 60, "h" => 3600, "d" => 86_400 }.freeze
    CONVERT_ASKS = 20
    CONVERT_SHARE = 0.95
    QUICK_MS = 10_000
    REPORTS = "asks_reports"

    def self.run(args)
      new.run(args)
    end

    def run(args)
      args = args.dup
      json = args.delete("--json")
      verb = args.shift
      since = option(args, "--since") || "60d"
      seconds = window_seconds(since)
      return usage unless verb == "report" && seconds && args.empty?

      report = build(since, seconds, Time.now)
      State.append_jsonl(REPORTS, "schema" => "polispec.asks_report/v1", "ts" => report["generated_at"], "since" => since, "calls" => report["calls"],
                                  "asks" => report["asks"], "asks_per_1000" => report["asks_per_1000"], "budget_per_1000" => report["budget_per_1000"],
                                  "over_budget" => report["over_budget"])
      json ? puts(JSON.generate(report)) : print_text(report)
      0
    end

    private

    def build(since, seconds, now)
      cutoff = now - seconds
      ledger = Ledger.load
      judgments = Sessions.tail_judgments(cutoff)
      rows = AskLog.records
      asked = rows.select { |row| row["event"] == "asked" && at(row) && at(row) >= cutoff }
      settled = rows.select { |row| row["event"] == "settled" }.to_h { |row| [row["judgment_id"], row] }
      passes = authorizations(ledger)
      resolved = asked.map { |row| [row, resolve(row, settled[row["judgment_id"]], passes, now)] }
      calls = judgments.length
      per_thousand = calls.positive? ? (asked.length * 1000.0 / calls).round(2) : nil
      budget = AskLog.budget
      prompted = asked.count { |row| row["rendered"] == "ask" }
      observed = rows.count { |row| row["event"] == "settled" && row["basis"] == "post_tool" && at(row) && at(row) >= cutoff }
      {
        "prompted" => prompted, "post_tool_settled" => observed, "outcome_evidence" => prompted.positive? && observed.zero? ? "none" : "observed",
        "since" => since, "generated_at" => now.utc.iso8601(3), "calls" => calls, "asks" => asked.length, "asks_per_1000" => per_thousand,
        "budget_per_1000" => budget, "over_budget" => !per_thousand.nil? && per_thousand > budget,
        "outcomes" => counts(resolved.map(&:last)),
        "by_rule" => grouped(resolved) { |row| Array(row["rules"]).empty? ? ["(unknown)"] : Array(row["rules"]) },
        "by_tier" => grouped(resolved) { |row| [row["tier"] || "unledgered"] },
        "by_project" => grouped(resolved) { |row| [row["project"] || "(none)"] },
        "convert" => convert_list(resolved),
        "retire" => retire_list(ledger, judgments),
        "incidents" => Incidents.summary(since: cutoff.utc.to_date)
      }
    end

    def at(row)
      Sessions.stamp(row["ts"])
    end

    def authorizations(ledger)
      Engine::Passes.fold(ledger)
    rescue *AskLog::FAILURES => failure
      Trace.info("authorization records unavailable", error: "#{failure.class}: #{failure.message}") if Trace.on?
      {}
    end

    def resolve(ask, settle, passes, now)
      return { "outcome" => "ran", "latency_ms" => settle["latency_ms"], "basis" => settle["basis"] } if settle

      queued = ask["allow_once_id"] && passes[ask["allow_once_id"]]
      if queued && queued["consumed_at"]
        issued = Sessions.stamp(queued["issued_at"])
        consumed = Sessions.stamp(queued["consumed_at"])
        latency = issued && consumed ? [((consumed - issued) * 1000).round, 0].max : nil
        return { "outcome" => "ran", "latency_ms" => latency, "basis" => "authorization" }
      end
      return { "outcome" => "not_run", "latency_ms" => nil, "basis" => "expired" } if now - at(ask) > AskLog::EXPIRY_SECONDS

      { "outcome" => "open", "latency_ms" => nil, "basis" => nil }
    end

    def counts(resolutions)
      %w[ran not_run open].to_h { |name| [name, resolutions.count { |item| item["outcome"] == name }] }
    end

    def grouped(resolved)
      table = Hash.new { |hash, key| hash[key] = [] }
      resolved.each { |row, resolution| yield(row).each { |key| table[key.to_s] << resolution } }
      table.map { |key, list| stats(list).merge("key" => key) }.sort_by { |item| [-item["asks"], item["key"]] }
    end

    def stats(list)
      counted = counts(list)
      done = counted["ran"] + counted["not_run"]
      latencies = list.select { |item| item["outcome"] == "ran" && item["latency_ms"] }.map { |item| item["latency_ms"] }.sort
      quick = list.count { |item| item["outcome"] == "ran" && item["latency_ms"] && item["latency_ms"] <= QUICK_MS }
      {
        "asks" => list.length, "ran" => counted["ran"], "not_run" => counted["not_run"], "open" => counted["open"],
        "ran_share" => done.positive? ? (counted["ran"].to_f / done).round(4) : nil,
        "median_ms" => percentile(latencies, 50), "p90_ms" => percentile(latencies, 90),
        "within_10s_share" => done.positive? ? (quick.to_f / done).round(4) : nil
      }
    end

    def percentile(sorted, point)
      return nil if sorted.empty?

      sorted[[(point / 100.0 * sorted.length).ceil - 1, 0].max]
    end

    def convert_list(resolved)
      grouped(resolved) { |row| Array(row["rules"]) }.select { |item| item["asks"] >= CONVERT_ASKS && item["ran_share"] && item["ran_share"] >= CONVERT_SHARE }
    end

    def retire_list(ledger, judgments)
      hit = judgments.flat_map { |record| rule_ids_of(record) }.uniq
      (composed_rule_ids(ledger) - hit).sort
    end

    def rule_ids_of(record)
      ids = [record.dig("outcome", "rule_id")]
      ids.concat(Array(record.dig("control", "ask_ids")))
      Array(record["targets"]).each do |target|
        ids << target["rule_id"]
        Array(target["rows"]).each { |row| ids << row["rule_id"] }
      end
      ids.compact.map(&:to_s)
    end

    def composed_rule_ids(ledger)
      ids = layer_ids(Layers.load(nil, nil, ledger: ledger))
      ledger.projects.select { |project| project.status == "live" }.each do |project|
        loaded = PolicySource.resolve(project, ledger: ledger)
        ids.concat(layer_ids(Layers.load(project, nil, policy: loaded.policy, digest: loaded.digest, ledger: ledger, policy_source: loaded.source)))
      rescue Polispec::Error, SystemCallError, ArgumentError, TypeError, KeyError => failure
        Trace.info("project rules unavailable", project: project.id, error: "#{failure.class}: #{failure.message}") if Trace.on?
      end
      ids.uniq
    rescue Polispec::Error, SystemCallError, ArgumentError, TypeError, KeyError => failure
      Trace.info("composed rules unavailable", error: "#{failure.class}: #{failure.message}") if Trace.on?
      []
    end

    def layer_ids(chain)
      chain.layers.flat_map { |layer| Array(layer.rules).filter_map { |rule| rule["id"].to_s if rule.is_a?(Hash) && !rule["id"].to_s.empty? } }
    end

    def print_text(report)
      per = report["asks_per_1000"]
      puts "polispec asks report, last #{report['since']}"
      puts "  calls #{report['calls']}, asks #{report['asks']}, #{per.nil? ? 'no calls to rate' : "#{per} asks per 1,000 calls"} against a budget of #{report['budget_per_1000']}#{report['over_budget'] ? ' (over budget)' : ''}"
      puts "  outcomes: ran #{report['outcomes']['ran']}, not run #{report['outcomes']['not_run']}, open #{report['outcomes']['open']}"
      puts "  no post-tool event settled an ask in this window, so not run does not show that an ask was declined; check that the post-tool hook is installed" if report["outcome_evidence"] == "none"
      { "by_rule" => "rule", "by_tier" => "tier", "by_project" => "project" }.each do |name, label|
        puts "by #{label}:"
        puts "  none" if report[name].empty?
        report[name].each { |item| puts "  #{item['key']}  asks #{item['asks']}  ran #{share(item['ran_share'])}  median #{seconds(item['median_ms'])}  p90 #{seconds(item['p90_ms'])}  within 10s #{share(item['within_10s_share'])}" }
      end
      puts "rules to convert (#{CONVERT_ASKS} or more asks, #{(CONVERT_SHARE * 100).round} percent or more ran):"
      puts "  none" if report["convert"].empty?
      report["convert"].each { |item| puts "  #{item['key']}  asks #{item['asks']}  ran #{share(item['ran_share'])}" }
      puts "rules to retire (composed, no hit in the window):"
      puts "  none" if report["retire"].empty?
      report["retire"].each { |id| puts "  #{id}" }
      print_incidents(report["incidents"])
    end

    def print_incidents(summary)
      severities = summary["by_severity"].map { |name, count| "#{name} #{count}" }.join(", ")
      puts "incidents: #{summary['count']} (#{severities}), escaped #{summary['escaped']}"
      summary["caught_by"].each { |rule, count| puts "  caught by #{rule} x#{count}" }
    end

    def share(value)
      value.nil? ? "-" : "#{(value * 100).round}%"
    end

    def seconds(value)
      value.nil? ? "-" : format("%.1fs", value / 1000.0)
    end

    def option(args, flag)
      index = args.index(flag)
      return nil unless index

      value = args[index + 1]
      args.slice!(index, 2)
      value
    end

    def window_seconds(text)
      match = text.to_s.match(/\A(\d+)([mhd])\z/)
      match && match[1].to_i.positive? ? match[1].to_i * UNITS[match[2]] : nil
    end

    def usage
      warn USAGE
      2
    end
  end
end

Polispec::CLI.register("asks", Polispec::AsksCommand, summary: "report the asks the guard raised, their outcomes and the rules to convert or retire")
