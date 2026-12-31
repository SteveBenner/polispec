#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "json"
require "timeout"

module Polispec
  module Shield
    OWNER_STEP = "Only the owner of the folder decides. Do not look for another way."

    module Unchecked
      LIMIT = 33_554_432
      SECONDS = 2.0
      DEPTH_LIMIT = 16
      NUMBER_DIGITS = 8
      KEPT = %w[type filePath file_path media_type mimeType].freeze
      KEPT_LENGTH = 512
      FILE_SHAPES = %w[image pdf notebook parts].freeze
      FAILURE_EVENT = "PostToolUseFailure"
      REASON = "[POLISPEC] This output was withheld: it could not be checked for protected text. #{OWNER_STEP}".freeze

      module_function

      def output(harness, data)
        return JSON.generate("decision" => "block", "reason" => REASON) if harness == "codex"

        failed = data["hook_event_name"] == FAILURE_EVENT
        return specific(failed ? FAILURE_EVENT : "PostToolUse", "additionalContext" => REASON) if failed || !data.key?("tool_response")

        specific("PostToolUse", "updatedToolOutput" => response(data["tool_name"], data["tool_response"]))
      end

      def specific(event, fields)
        JSON.generate("hookSpecificOutput" => { "hookEventName" => event }.merge(fields))
      end

      def response(tool, value)
        return replace(value) unless tool == "Read" && value.is_a?(Hash) && FILE_SHAPES.include?(value["type"])

        name = value["file"].is_a?(Hash) ? value["file"]["filePath"].to_s[0, KEPT_LENGTH] : ""
        { "type" => "text", "file" => { "filePath" => name, "content" => REASON, "numLines" => 1, "startLine" => 1, "totalLines" => 1 } }
      end

      def kept?(key, value)
        KEPT.include?(key) && value.bytesize <= KEPT_LENGTH && !value.include?("\n")
      end

      def replace(value, key = nil, depth = 0)
        case value
        when String then kept?(key, value) ? value : REASON
        when Numeric then value.to_s.length >= NUMBER_DIGITS ? 0 : value
        when Hash
          return REASON if depth >= DEPTH_LIMIT
          return { "type" => "text", "text" => REASON } if value["type"] == "image" && (value.key?("source") || value.key?("data"))

          value.to_h { |name, item| [name, replace(item, name.to_s, depth + 1)] }
        when Array then depth >= DEPTH_LIMIT ? [] : value.map { |item| replace(item, key, depth + 1) }
        else value
        end
      end

      def run(harness)
        Timeout.timeout(SECONDS) do
          raw = $stdin.read(LIMIT + 1).to_s
          next 1 if raw.bytesize > LIMIT

          data = JSON.parse(raw.force_encoding(Encoding::UTF_8).scrub)
          next 1 unless data.is_a?(Hash)

          $stdout.write(output(harness, data))
          0
        end
      rescue StandardError => error
        warn "polispec: the result could not be rebuilt (#{error.class})"
        1
      end
    end
  end
end

exit Polispec::Shield::Unchecked.run(ARGV[0].to_s) if $PROGRAM_NAME == __FILE__
