#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require_relative "../ask_queue"
require_relative "../harness_controls/plane"
require_relative "../harness_controls/authorizations"

module Polispec
  class QueueCommand
    USAGE = "usage: polispec queue [--json] [--all]".freeze

    def self.run(args)
      new.run(args)
    end

    def run(args)
      values = args.dup
      json = values.delete("--json")
      all = values.delete("--all")
      return usage unless values.empty?

      plane = Trace.step("check sealed plane") { HarnessControls::Plane.resolve }
      raise Polispec::Error, "sealed authority is broken" if plane["status"] == "broken"

      ledger = plane["status"] == "active" ? nil : Trace.step("load ledger") { Ledger.load }
      entries = Trace.step("read queued authorizations") { AskQueue.entries(ledger, all: !all.nil?) }
      json ? puts(JSON.generate("mode" => AskQueue.mode, "ttl" => AskQueue.ttl, "queue" => entries)) : print_text(entries, all)
      0
    rescue HarnessControls::Authorizations::Failure, HarnessControls::Authority::Failure => error
      code = error.respond_to?(:code) ? error.code : "authorization_failure"
      warn "polispec: queue: #{code}: #{error.message}"
      code == "operator_required" || code.include?("unavailable") ? 3 : 1
    end

    private

    def print_text(entries, all)
      if entries.empty?
        puts(all ? "polispec: no queued authorizations in the last 24 hours" : "polispec: no queued authorizations are waiting")
        return
      end
      entries.each do |entry|
        puts "#{entry['id']}  #{entry['state']}  #{entry['project']} (#{entry['env']}, #{entry['action_class']}, rule #{entry['rule_id']})  issued #{entry['issued_at']}, #{entry['state'] == 'issued' ? 'expires' : 'settled'} #{entry['state'] == 'issued' ? entry['expires_at'] : entry['settled_at']}"
        report = entry["reported"]
        next puts("  nothing reported by the session") unless report

        puts "  reported by the session, not verified: tool #{AskQueue.display(report['tool'])}, agent #{AskQueue.display(report['agent_type'])}, cwd #{AskQueue.display(report['cwd'])}"
        puts "  reported command: #{AskQueue.display(report['command'])}"
      end
    end

    def usage
      warn USAGE
      2
    end
  end
end

Polispec::CLI.register("queue", Polispec::QueueCommand, summary: "list the authorizations waiting for the operator")
