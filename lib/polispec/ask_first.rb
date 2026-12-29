#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require_relative "attempts"

module Polispec
  module AskFirst
    KEY = "polispec.asks.deny_first_rules"
    FEATURE = "asks.deny_first"
    RULE_FORMAT = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/
    MAX_RULES = 64
    WAY_FORWARD = "Send the call in the form this rule accepts.".freeze
    REPEAT_NOTE = "If the identical call is sent once more in this session, it is put to the user.".freeze

    module_function

    def rule_ids
      text = Engine::Settings.text(KEY, "")
      text.to_s.split(/[\s,]+/).select { |id| RULE_FORMAT.match?(id) }.uniq.first(MAX_RULES)
    rescue Polispec::Error, SystemCallError, ArgumentError
      []
    end

    def covered?(outcomes, ids)
      rows = warn_rows(outcomes)
      return false if rows.empty? || ids.empty?
      return false unless rows.all? { |row| ids.include?(row.verdict.rule_id.to_s) }

      Array(outcomes).all? { |outcome| outcome.verdict.allow? || (outcome.verdict.warn? && ids.include?(outcome.verdict.rule_id.to_s)) }
    end

    def warn_rows(outcomes)
      Array(outcomes).flat_map { |outcome| Array(outcome.rows) }.select { |row| row.verdict.warn? }
    end

    def first?(session_id, digest, explain: false)
      return true if explain

      value = digest.respond_to?(:call) ? digest.call : digest
      Attempts.sighting(session_id, value) == :first
    rescue Attempts::Unavailable
      false
    end

    def verdict(outcomes)
      verdicts = warn_rows(outcomes).map(&:verdict)
      Verdict.new(
        level: "deny", rule_id: verdicts.first.rule_id,
        reason: verdicts.map { |item| item.reason.to_s }.reject(&:empty?).uniq.join("; "),
        next_step: "#{WAY_FORWARD} #{REPEAT_NOTE}"
      )
    end
  end
end
