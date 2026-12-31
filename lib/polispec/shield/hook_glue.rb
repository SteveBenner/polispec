#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "json"
require "digest"
require "timeout"
require_relative "../shield"
require_relative "notices"

module Polispec
  module Shield
    module HookGlue
      POST_LIMIT = Unchecked::LIMIT
      WARNINGS = 3
      PROMPT_LIMIT = 4_194_304

      private

      def shield_posttool(harness)
        @deadline = clock + HookCommand::HOOK_BUDGET
        raw = $stdin.read(POST_LIMIT + 1).to_s
        if raw.bytesize > POST_LIMIT
          unverified_read(raw.byteslice(0, HookCommand::INPUT_LIMIT))
          return 1
        end

        plain, wrapped = as_written(harness, raw)
        output = withholding(harness, plain, raw.bytesize > HookCommand::INPUT_LIMIT, wrapped)
        $stdout.write(output) if output
        $stdout.flush
        observe(harness, plain.byteslice(0, HookCommand::INPUT_LIMIT + 1))
        0
      rescue StandardError, ScriptError => error
        warn "polispec: the result could not be checked (#{error.class})"
        unverified_read(raw) if raw
        1
      end

      def shield_prompt(args)
        _harness, = parse_options(args)
        @deadline = clock + HookCommand::HOOK_BUDGET
        raw = $stdin.read(PROMPT_LIMIT + 1).to_s
        raise Polispec::Error, "the prompt is over #{PROMPT_LIMIT} bytes" if raw.bytesize > PROMPT_LIMIT

        output = Timeout.timeout(HookCommand::HOOK_BUDGET - 1) do
          require_relative "prompt"
          Shield::Prompt.new(raw, enforce: enforce_mode == "enforce").output
        end
        $stdout.write(output) if output
        $stdout.flush
        0
      rescue StandardError, ScriptError => error
        warn "polispec: the files named in the prompt could not be checked (#{error.class}: #{error.message[0, 200]})"
        require_relative "prompt"
        $stdout.write(Shield::Prompt.refusal("[POLISPEC] This prompt was not sent: the files it names with @ could not be checked against the closed folders. #{OWNER_STEP}")) if Shield.marked? && enforce_mode == "enforce"
        0
      ensure
        flush_events
      end

      def closed_after_call(harness, raw)
        return nil unless Exfil::POSTTOOL_HARNESSES.include?(harness)

        @deadline = clock + HookCommand::HOOK_BUDGET
        plain, wrapped = as_written(harness, raw)
        output = withholding(harness, plain, false, wrapped)
        observe(harness, plain)
        answer = output ? "withheld\n#{output}" : "clean\n"
        [0, "checked #{Polispec.version} #{Digest::SHA256.hexdigest(raw.b)} #{answer}"]
      rescue StandardError, ScriptError => error
        warn "polispec: the result could not be checked (#{error.class})"
        nil
      ensure
        flush_events
      end

      def as_written(harness, raw)
        require_relative "../wall/hook"
        return [raw, true] unless Wall::HARNESSES.include?(harness) && raw.bytesize <= HookCommand::INPUT_LIMIT

        Wall::Hook.ran(harness, readable_input(raw))
      end

      def withholding(harness, raw, oversize, wrapped)
        Timeout.timeout(HookCommand::HOOK_BUDGET - 1) do
          require_relative "post"
          Shield::Post.new(harness, readable_input(raw), oversize: oversize, enforce: enforce_mode == "enforce", wrapped: wrapped).output
        end
      end

      def observe(harness, raw)
        within_budget { returned(harness, raw) }
      rescue StandardError, ScriptError => error
        Exfil.note("exfil_posttool_failed", "what a tool returned could not be checked (#{error.class})")
        unverified_read(raw)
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
        lines = [failed, *lines, wall_warning(ledger)].compact
        lines.empty? ? nil : lines.first(WARNINGS).join(" ")
      rescue StandardError, ScriptError => error
        "POLISPEC: the protected folders could not be checked (#{error.class}). Tell the user and run polispec doctor."
      end

      def wall_warning(ledger)
        require_relative "../wall"
        return nil if Wall.available? || Wall.closed(Shield.load(ledger).first).empty?

        "POLISPEC: #{Wall::INSTALL_HINT}. Tell the user."
      end
    end
  end
end
