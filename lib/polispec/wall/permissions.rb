#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require_relative "../classify/shell"

module Polispec
  module Wall
    module Permissions
      LEVELS = %w[deny ask].freeze
      MANAGED = ["/Library/Application Support/ClaudeCode/managed-settings.json", "/etc/claude-code/managed-settings.json"].freeze
      SPLIT = /&&|\|\||[;|&\n]/.freeze
      LEADING = /\A(?:(?:[A-Za-z_]\w*=\S*|env|nohup|nice|time|command|sudo|timeout\s+\S+)\s+)+/.freeze
      ALL = ["Bash", "Bash(*)", "Bash(:*)"].freeze
      PARENTS = 40
      CODEX_HELD = /\bdecision\s*=\s*["'](?:forbidden|prompt)["']/.freeze
      SETTINGS_LIMIT = 1_048_576

      module_function

      def verdict(script, cwd, config: ENV["CLAUDE_CONFIG_DIR"])
        found = rules(cwd, config)
        return ["ask", "a Claude settings file that cannot be read"] if found.nil?

        parts = parts_of(script, cwd)
        LEVELS.each do |level|
          rule = found.fetch(level).find { |item| parts.any? { |part| matches?(item, part) } }
          return [level, rule] if rule
        end
        nil
      end

      def codex_rules?(cwd, home: ENV["CODEX_HOME"])
        user = home.to_s.empty? ? File.join(Dir.home, ".codex") : home
        folders = [File.join(user, "rules"), "/etc/codex/rules"]
        dir = File.expand_path(cwd.to_s.empty? ? "." : cwd.to_s)
        PARENTS.times do
          folders << File.join(dir, ".codex", "rules")
          break if dir == "/"

          dir = File.dirname(dir)
        end
        folders.uniq.any? do |folder|
          next false unless File.directory?(folder)

          Dir.children(folder).any? { |name| name.end_with?(".rules") && File.read(File.join(folder, name), SETTINGS_LIMIT, encoding: "UTF-8").to_s.scrub.match?(CODEX_HELD) }
        end
      rescue SystemCallError, ArgumentError => error
        warn "polispec: a Codex rules folder cannot be read (#{error.class})"
        true
      end

      def files(cwd, config)
        user = config.to_s.empty? ? File.join(Dir.home, ".claude") : config
        list = [File.join(user, "settings.json"), File.join(user, "settings.local.json"), *MANAGED]
        dir = File.expand_path(cwd.to_s.empty? ? "." : cwd.to_s)
        PARENTS.times do
          list << File.join(dir, ".claude", "settings.json") << File.join(dir, ".claude", "settings.local.json")
          break if dir == "/"

          dir = File.dirname(dir)
        end
        list.uniq
      end

      def rules(cwd, config)
        found = LEVELS.to_h { |level| [level, []] }
        files(cwd, config).each do |file|
          next unless File.file?(file)

          data = JSON.parse(File.read(file, SETTINGS_LIMIT, encoding: "UTF-8").to_s)
          permissions = data.is_a?(Hash) ? data["permissions"] : nil
          next unless permissions.is_a?(Hash)

          LEVELS.each { |level| found[level].concat(Array(permissions[level]).grep(String).select { |rule| rule == "Bash" || rule.start_with?("Bash(") }) }
        end
        found
      rescue JSON::ParserError, SystemCallError, ArgumentError => error
        warn "polispec: a Claude settings file cannot be read (#{error.class})"
        nil
      end

      def parts_of(script, cwd)
        parsed = Classify::Shell.parse(script, cwd.to_s).commands.map { |cmd| cmd.argv.join(" ") }
        parts = [script, *script.split(SPLIT), *parsed].map(&:strip).reject(&:empty?)
        (parts + parts.map { |part| part.sub(LEADING, "") }).uniq
      end

      def matches?(rule, part)
        return true if ALL.include?(rule)

        inner = rule[/\ABash\((.*)\)\z/m, 1]
        return false unless inner

        if inner.end_with?(":*")
          prefix = inner[0...-2]
          part == prefix || part.start_with?("#{prefix} ")
        elsif inner.include?("*")
          pattern = Regexp.escape(inner).gsub("\\ \\*") { "(?: .*)?" }.gsub("\\*") { ".*" }
          Regexp.new("\\A#{pattern}\\z", Regexp::MULTILINE).match?(part)
        else
          part == inner
        end
      end
    end
  end
end
