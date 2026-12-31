#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require_relative "../wall"
require_relative "permissions"
require_relative "codex_sandbox"

module Polispec
  module Wall
    module Hook
      EVENT = "PreToolUse"
      UNSUPPORTED = "a folder is closed and this tool's command cannot be run behind the wall; use the Bash tool"
      SILENT_MODES = %w[dontAsk bypassPermissions].freeze
      WOULD_ASK = "a folder is closed, and running this command behind the wall could skip Codex's own approval prompt; until that is proven not to happen, shell commands run only when Codex is set never to ask"
      CODEX_RULES = "a folder is closed, and running this command behind the wall would hide it from your Codex exec rules, which forbid or prompt for some commands; shell commands are refused while both are in place"
      TYPED_REASON = "a folder is closed and typing into a running shell is refused, because that shell may have no wall; start a new command instead"

      Decision = Struct.new(:output, :denial, keyword_init: true)

      module_function

      def apply(harness, input, output, folders)
        name = input.tool_name.to_s.downcase
        return refused(TYPED_REASON) if name == TYPED && typed?(input.tool_input)
        return output_of(output) unless Shield::Command.shell?(input.tool_name) || UNWRAPPABLE.include?(name)

        data = parsed(output)
        specific = data["hookSpecificOutput"].is_a?(Hash) ? data["hookSpecificOutput"] : {}
        return output_of(output) if specific["permissionDecision"] == "deny"
        return refused(UNSUPPORTED) if UNWRAPPABLE.include?(name) || !HARNESSES.include?(harness)
        return native(input, output, folders) if Wall.native_codex?(harness)

        wrap(harness, input, data, specific, folders)
      rescue Polispec::Error, SystemCallError, JSON::ParserError, ArgumentError => error
        refused("a folder is closed and the wall could not be prepared: #{error.is_a?(Polispec::Error) ? error.message : error.class}")
      end

      def native(input, output, folders)
        said = CodexSandbox.refusal(input, folders)
        said ? refused(said) : output_of(output)
      end

      def output_of(output)
        Decision.new(output: output, denial: nil)
      end

      def refused(reason)
        Decision.new(output: nil, denial: reason)
      end

      def parsed(output)
        output.to_s.strip.empty? ? {} : JSON.parse(output.to_s)
      end

      def typed?(tool_input)
        chars = tool_input.is_a?(Hash) ? tool_input["chars"].to_s : ""
        !chars.empty? && !CONTROL_KEYS.include?(chars)
      end

      def wrap(harness, input, data, specific, folders)
        tool_input = specific["updatedInput"] || input.tool_input
        return refused(UNSUPPORTED) unless tool_input.is_a?(Hash)

        key = %w[command cmd script].find { |item| tool_input[item] }
        value = key && tool_input[key]
        script = script_of(value)
        return refused(UNSUPPORTED) if script.nil?

        claude = harness == "claude"
        cwd = input.cwd.to_s.empty? ? Dir.pwd : input.cwd.to_s
        unless claude
          return refused(WOULD_ASK) unless SILENT_MODES.include?(input.permission_mode)
          return refused(CODEX_RULES) if Permissions.codex_rules?(cwd)
        end
        ruled = claude ? Permissions.verdict(script, cwd) : nil
        return refused("your Claude Code settings deny this command: #{ruled[1]}") if ruled && ruled[0] == "deny"

        wrapped = Wall.command(script, folders, carry: claude && tool_input["run_in_background"] != true)
        specific = specific.merge("hookEventName" => EVENT, "updatedInput" => tool_input.merge(key => shaped(value, wrapped)))
        specific["permissionDecision"] = "allow" if !claude && !specific["permissionDecision"]
        if ruled && ruled[0] == "ask" && specific["permissionDecision"] != "ask"
          specific = specific.merge("permissionDecision" => "ask", "permissionDecisionReason" => "[POLISPEC #{RULE_ID}] your Claude Code settings ask before this command: #{ruled[1]}")
        end
        output_of(JSON.generate(data.merge("hookSpecificOutput" => specific)))
      end

      def script_of(value)
        case value
        when String then value.strip.empty? ? nil : value
        when Array
          words = value.map(&:to_s)
          return words[2] if words.length == 3 && words[1].match?(/\A-l?c\z/)

          words.empty? ? nil : words.shelljoin
        end
      end

      def shaped(value, wrapped)
        return wrapped unless value.is_a?(Array)

        words = value.map(&:to_s)
        words.length == 3 && words[1].match?(/\A-l?c\z/) ? [words[0], words[1], wrapped] : ["/bin/bash", "-c", wrapped]
      end

      def ran(harness, raw)
        data = JSON.parse(raw)
        return [raw, true] unless data.is_a?(Hash) && Shield::Command.shell?(data["tool_name"].to_s)
        return [raw, true] if Wall.native_codex?(harness)

        tool_input = data["tool_input"]
        key = tool_input.is_a?(Hash) && %w[command cmd script].find { |item| tool_input[item] }
        script = key && script_of(tool_input[key])
        plain = script && Wall.original(script)
        return [raw, false] unless plain

        [JSON.generate(data.merge("tool_input" => tool_input.merge(key => plain))), true]
      rescue JSON::ParserError
        [raw, false]
      end
    end
  end
end
