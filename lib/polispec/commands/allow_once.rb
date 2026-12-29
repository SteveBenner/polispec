#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require_relative "../harness_controls/plane"
require_relative "../harness_controls/authorizations"
require_relative "../ask_queue"

module Polispec
  class AllowOnceCommand
    USAGE = "usage: polispec allow-once <alo_id> [<alo_id> ...]"
    ID = /\Aalo_[0-9a-f]{12}\z/

    def self.run(args)
      new.run(args)
    end

    def run(args)
      ids = args.dup
      return usage unless !ids.empty? && ids.all? { |id| ID.match?(id.to_s) } && ids.uniq.length == ids.length

      plane = Trace.step("check sealed plane") { HarnessControls::Plane.resolve }
      Trace.info("plane status", status: plane["status"])
      raise Polispec::Error, "sealed authority is broken" if plane["status"] == "broken"
      return settle(ids.first, plane) if ids.length == 1

      codes = []
      ids.each do |id|
        code = settle_among(id, plane)
        codes << code
        break if @no_terminal
      end
      codes.length == ids.length && codes.all?(&:zero?) ? 0 : 1
    end

    private

    def settle_among(id, plane)
      settle(id, plane)
    rescue Polispec::Error, HarnessControls::Authorizations::Failure => e
      warn "polispec: #{id}: #{e.message}"
      1
    end

    def settle(id, plane)
      print_reported(id)
      if plane["status"] == "active"
        result = Trace.step("redeem protected authorization", id: id) { HarnessControls::Authorizations.redeem(id) }
        puts "polispec: #{id} redeemed through protected authorization records"
        return result ? 0 : 1
      end
      ledger = nil
      entry = nil
      Trace.step("load allow-once entry", id: id) do
        ledger = Ledger.load
        entry = Engine::Passes.fold(ledger)[id]
        raise Polispec::Error, "unknown allow-once id #{id}" unless entry
        raise Polispec::Error, "#{id} was already consumed" if entry["consumed_at"]
        raise Polispec::Error, "#{id} has expired" if Engine::Passes.lapsed?(entry)
      end
      Trace.info("entry found", project: entry["project"], env: entry["env"], action_class: entry["action_class"], rule: entry["rule_id"])

      Operator::Tty.confirm!("allow-once #{id}", prompt: describe(entry))
      Trace.step("redeem allow-once", id: id) { Engine::Passes.redeem!(ledger, id) }
      Events.emit("polispec.allow_once", project: entry["project"], id: id, action_class: entry["action_class"], rule_id: entry["rule_id"], redeemed_at: Time.now.utc.iso8601, consumed_by_session: nil)
      puts "polispec: #{id} redeemed; the matching call is allowed once within #{Engine::Passes.ttl / 60} minutes"
      0
    rescue Operator::Tty::NotTty => e
      warn "polispec: not_tty: #{e.message}"
      @no_terminal = true
      1
    rescue Operator::Tty::PhraseMismatch => e
      warn "polispec: confirmation_failed: #{e.message}"
      1
    end

    def print_reported(id)
      row = AskQueue.reported(id)
      return unless row

      puts "#{id} as reported by the session, not verified by polispec:"
      puts "  tool #{AskQueue.display(row['tool'])}, agent #{AskQueue.display(row['agent_type'])}, session #{AskQueue.display(row['session_id'])}, cwd #{AskQueue.display(row['cwd'])}"
      puts "  rules #{AskQueue.display(Array(row['rule_ids']).join(', '))}"
      puts "  reason #{AskQueue.display(row['reason'])}"
      puts "  command #{AskQueue.display(row['command'])}"
    end

    def describe(entry)
      "Allow one call for #{entry['project']} (#{entry['env']}, #{entry['action_class']}, rule #{entry['rule_id']}):\n  #{entry['raw']}"
    end

    def usage
      warn USAGE
      2
    end
  end
end

Polispec::CLI.register("allow-once", Polispec::AllowOnceCommand, summary: "redeem an allow-once id (terminal and typed phrase)")
