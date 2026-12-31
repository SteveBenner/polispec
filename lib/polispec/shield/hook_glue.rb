#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "json"
require "timeout"
require_relative "../shield"
require_relative "notices"

module Polispec
  module Shield
    module HookGlue
      POST_LIMIT = Unchecked::LIMIT
      WARNINGS = 3

      private

      def posttool(args)
        index = args.index("--harness")
        harness = index && args[index + 1]
        return shield_posttool(harness) if Shield.marked? && %w[claude codex].include?(harness)
        return 0 unless harness == "claude"

        raw = $stdin.read(HookCommand::INPUT_LIMIT + 1).to_s
        return 0 if raw.bytesize > HookCommand::INPUT_LIMIT

        settle_ask(raw)
      end

      def settle_ask(raw)
        AskLog.settle(JSON.parse(readable_input(raw)))
        0
      rescue *AskLog::FAILURES => failure
        Trace.info("ask not settled", error: "#{failure.class}: #{failure.message}") if Trace.on?
        0
      end

      def shield_posttool(harness)
        raw = $stdin.read(POST_LIMIT + 1).to_s
        return 1 if raw.bytesize > POST_LIMIT

        oversize = raw.bytesize > HookCommand::INPUT_LIMIT
        output = Timeout.timeout(HookCommand::HOOK_BUDGET - 1) do
          require_relative "post"
          Shield::Post.new(harness, readable_input(raw), oversize: oversize, enforce: enforce_mode == "enforce").output
        end
        $stdout.write(output) if output
        $stdout.flush
        settle_ask(raw) if harness == "claude" && !oversize
        0
      rescue StandardError, ScriptError => error
        warn "polispec: the result could not be checked (#{error.class})"
        1
      end

      def shield_finding(detail)
        Events.emit("polispec.finding", project: nil, kind: "shield_error", detail: detail, policy_source: nil)
      end

      def note_shield(shield)
        errors = shield.findings.to_a
        standing = shield.standing.to_a
        @judged["error"] ||= "shield" unless errors.empty?
        if @explain
          @judged["standing"] = standing
          raise Polispec::Error, errors.first unless errors.empty?

          return
        end
        Shield.note_mode(enforce_mode == "enforce")
        errors.each { |detail| shield_finding(detail) }
        standing.each { |detail| shield_finding(detail) } if Notices.due?(standing, !shield.failure.nil?)
      end

      def refuse_shield(adapter, reason, ledger)
        return nil unless reason

        verdict = Verdict.new(level: "deny", rule_id: Judgments::INTERNAL_RULE, reason: reason)
        refresh_fastpath(ledger) unless @explain || ledger.nil?
        @judged["governed"] = true
        @judged["verdict"] = verdict
        enforce_mode == "enforce" ? adapter.render(verdict) : nil
      end

      def mark_shield(ledger)
        failed = Shield.mark_failure(*Shield.load(ledger))
        Shield.note_mode(enforce_mode == "enforce")
        return nil unless failed

        shield_finding(failed)
        "POLISPEC: #{failed}, so the folder protection may be out of date or missing. Tell the user and run polispec doctor."
      rescue StandardError, ScriptError => error
        shield_finding("shield records: #{error.class}")
        "POLISPEC: the protected folders could not be recorded (#{error.class}). Tell the user and run polispec doctor."
      end

      def shield_warning(ledger, failed)
        lines = Shield.unloaded(ledger).map do |id, known, why|
          "POLISPEC: path entry #{id} does not load (#{why.to_s[0, 160]}); #{Notices::STATES[known]}. Tell the user and run polispec doctor."
        end
        lines = [failed, *lines].compact
        lines.empty? ? nil : lines.first(WARNINGS).join(" ")
      rescue StandardError, ScriptError => error
        "POLISPEC: the protected folders could not be checked (#{error.class}). Tell the user and run polispec doctor."
      end
    end
  end
end
