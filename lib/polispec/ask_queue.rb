#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require "json"
require "fileutils"
require "time"

module Polispec
  module AskQueue
    MODE_KEY = "polispec.asks.mode".freeze
    TTL_KEY = "polispec.asks.queue_ttl".freeze
    MODES = %w[native queue].freeze
    DEFAULT_TTL = 600
    MIN_TTL = 60
    MAX_TTL = 86_400
    SIDECAR = "asks/queue".freeze
    ROTATED = "queue.1.jsonl".freeze
    ROTATE_BYTES = 4 * 1024 * 1024
    FIELD_LIMIT = 2048
    SETTLED_WINDOW = 86_400
    SCHEMA = "polispec.ask_queue/v1".freeze
    ID = /\Aalo_[0-9a-f]{12}\z/

    module_function

    def mode
      value = Engine::Settings.text(MODE_KEY, "native").downcase
      MODES.include?(value) ? value : "native"
    rescue StandardError
      "native"
    end

    def queue?
      mode == "queue"
    end

    def ttl
      Integer(Engine::Settings.text(TTL_KEY, DEFAULT_TTL.to_s), 10).clamp(MIN_TTL, MAX_TTL)
    rescue StandardError
      DEFAULT_TTL
    end

    def lapsed?(entry, now = Time.now)
      issued = parse(entry["issued_at"])
      !issued.nil? && issued + ttl <= now && queue?
    end

    def path
      State.log_path(SIDECAR)
    end

    def rotated_path
      File.join(File.dirname(path), ROTATED)
    end

    def clip(value)
      text = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?")
      text.length > FIELD_LIMIT ? text[0, FIELD_LIMIT] : text
    end

    def row(id:, session_id:, harness:, agent_type:, cwd:, project:, tool:, rule_ids:, reason:, command:, now: Time.now)
      {
        "schema" => SCHEMA, "ts" => now.utc.iso8601(3), "id" => id.to_s, "session_id" => session_id.to_s, "harness" => harness.to_s,
        "agent_type" => agent_type.to_s, "cwd" => cwd.to_s, "project" => project.to_s, "tool" => tool.to_s,
        "rule_ids" => Array(rule_ids).map(&:to_s).reject(&:empty?).uniq, "reason" => clip(reason), "command" => clip(command)
      }
    end

    def record(entry)
      return { "recorded" => false, "reason" => "invalid_id" } unless ID.match?(entry["id"].to_s)
      return { "recorded" => false, "reason" => "known" } if rows.any? { |existing| existing["id"] == entry["id"] }

      File.rename(path, rotated_path) if File.file?(path) && File.size(path) > ROTATE_BYTES
      State.append_jsonl(SIDECAR, entry)
      { "recorded" => true }
    rescue SystemCallError, JSON::JSONError => error
      { "recorded" => false, "reason" => error.class.name }
    end

    def rows
      [rotated_path, path].flat_map do |file|
        next [] unless File.file?(file)

        File.foreach(file).filter_map { |line| State.parse_line(line) }
      end
    end

    def reported(id)
      rows.reverse.find { |entry| entry["id"] == id.to_s }
    end

    def display(text)
      text.to_s.scrub("?").gsub(/[^[:print:]]/) { |char| char.bytes.map { |byte| format("\\x%02x", byte) }.join }
    end

    def entries(ledger, now: Time.now, all: false)
      limit = ttl
      side = rows.each_with_object({}) { |entry, memo| memo[entry["id"]] = entry }
      found = Engine::Passes.fold(ledger).filter_map do |id, entry|
        standing = standing(entry, limit, now)
        next unless all ? shown?(standing, now) : standing[:state] == "issued"

        describe(id, entry, standing, side[id])
      end
      found.sort_by { |item| [item["issued_at"].to_s, item["id"]] }
    end

    def shown?(standing, now)
      return true if standing[:state] == "issued"

      standing[:settled_at] && now - standing[:settled_at] <= SETTLED_WINDOW
    end

    def standing(entry, limit, now)
      issued = parse(entry["issued_at"])
      request_expires = parse(entry["request_expires_at"]) || (issued && issued + limit)
      consumed = parse(entry["consumed_at"])
      redeemed = parse(entry["redeemed_at"])
      redeemed_expires = parse(entry["expires_at"])
      if consumed
        { state: "consumed", settled_at: consumed, expires_at: redeemed_expires }
      elsif redeemed
        expired = redeemed_expires && redeemed_expires <= now
        { state: expired ? "expired" : "redeemed", settled_at: expired ? redeemed_expires : redeemed, expires_at: redeemed_expires }
      elsif request_expires && request_expires <= now
        { state: "expired", settled_at: request_expires, expires_at: request_expires }
      else
        { state: "issued", settled_at: nil, expires_at: request_expires }
      end
    end

    def describe(id, entry, standing, reported)
      context = entry["context"].is_a?(Hash) ? entry["context"] : {}
      {
        "id" => id, "state" => standing[:state], "issued_at" => entry["issued_at"],
        "expires_at" => standing[:expires_at] && standing[:expires_at].utc.iso8601(3),
        "settled_at" => standing[:settled_at] && standing[:settled_at].utc.iso8601(3),
        "project" => context["project"] || entry["project"], "env" => context["env"] || entry["env"],
        "rule_id" => context["rule_id"] || entry["rule_id"], "action_class" => context["action_class"] || entry["action_class"],
        "harness" => context["harness"], "session_id" => context["session_id"],
        "reported" => reported && reported.reject { |key, _| %w[schema id].include?(key) }
      }
    end

    def parse(value)
      return Time.iso8601(value.to_s).utc unless value.to_s.empty?

      nil
    rescue ArgumentError
      nil
    end
  end
end
