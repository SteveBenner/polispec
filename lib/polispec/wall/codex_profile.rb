#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "rbconfig"
require "fileutils"
require_relative "../wall"
require_relative "../ledger"
require_relative "../effect"
require_relative "../operator/tty"

module Polispec
  module Wall
    module CodexProfile
      READ_LIMIT = 1024 * 1024
      OWN = "polispec"
      STANCE = if RbConfig::CONFIG["host_os"].include?("darwin")
                 "With Codex on a Mac, an agent can enter the folder, but it cannot list or read it."
               else
                 "With Codex on Linux, an agent cannot enter, list, or read the folder."
               end
      PHRASE = "deny"
      ROOTS = ":workspace_roots"
      SETTINGS_LINE = "\".claude\" = \"read\""

      Plan = Struct.new(:text, :changes, :paths, :manual, :settings, keyword_init: true)

      module_function

      def config_path
        Effect::CodexWiring.config_path
      end

      def record_path
        File.join(State.home, "codex-deny.json")
      end

      def recorded
        data = JSON.parse(File.open(record_path, "rb") { |file| file.read(READ_LIMIT).to_s })
        data.is_a?(Hash) ? data["paths"].to_a.grep(String) : []
      rescue Errno::ENOENT, JSON::ParserError
        []
      end

      def recorded_settings?
        data = JSON.parse(File.open(record_path, "rb") { |file| file.read(READ_LIMIT).to_s })
        data.is_a?(Hash) && data["project_settings"] == true
      rescue Errno::ENOENT, JSON::ParserError
        false
      end

      def closed_paths
        folders, = Shield.load(Ledger.load)
        Wall.closed(folders).flat_map(&:roots).uniq
      end

      def offer(dry_run: false, out: $stdout, wanted: closed_paths)
        path = config_path
        text = read(path)
        plan = plan_for(text, wanted, recorded, settings_held: recorded_settings?)
        out.puts "Codex: add #{SETTINGS_LINE} to the #{quoted(ROOTS)} table of the active profile in #{path}, so that a Codex command cannot change a project's Claude Code settings." unless plan.settings || plan.manual || wanted.empty?
        if plan.manual
          out.puts "Codex: #{path} cannot be changed safely (#{plan.manual}). Add these lines to the filesystem table of its active permission profile: #{wanted.map { |dir| entry(dir) }.join('; ')}"
          return false
        end
        if plan.changes.empty?
          out.puts "Codex: #{path} needs no change. #{STANCE}" unless wanted.empty?
          return true
        end
        out.puts "Codex: proposed change to #{path}"
        plan.changes.each { |line| out.puts "  #{line}" }
        out.puts STANCE unless wanted.empty?
        return false if dry_run

        Operator::Tty.confirm!(PHRASE, prompt: "This writes the change above to #{path}.")
        store(path, text, plan)
        out.puts "Codex: written. Start a new Codex session so that it applies."
        true
      rescue Operator::Tty::NotTty, Operator::Tty::PhraseMismatch => error
        out.puts "Codex: #{path} was not changed (#{error.message}). Run `polispec install --harness codex` at your own terminal. Until the active profile denies every closed folder, Codex shell commands are refused."
        false
      end

      def read(path)
        return "" unless File.exist?(path)
        raise Polispec::Error, "#{path} is too large to change" if File.size(path) > READ_LIMIT

        File.read(path, encoding: "UTF-8")
      end

      def store(path, before, plan)
        FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
        backup = "#{path}.before-polispec"
        File.write(backup, before, perm: 0o600) unless File.exist?(backup)
        temp = "#{path}.#{Process.pid}.tmp"
        File.write(temp, plan.text, perm: File.exist?(path) ? File.stat(path).mode & 0o777 : 0o600)
        File.rename(temp, path)
        FileUtils.mkdir_p(State.home, mode: 0o700)
        File.write(record_path, "#{JSON.generate('paths' => plan.paths, 'project_settings' => plan.settings)}\n", perm: 0o600)
      end

      def quoted(text)
        "\"#{text.to_s.gsub('\\') { '\\\\' }.gsub('"') { '\\"' }}\""
      end

      def entry(dir)
        "#{quoted(dir)} = \"deny\""
      end

      def key_of(line)
        match = line.strip.match(/\A(?:"((?:[^"\\]|\\.)*)"|'([^']*)')\s*=\s*(.*)\z/)
        return nil unless match

        [match[1] ? match[1].gsub(/\\(["\\])/) { Regexp.last_match(1) } : match[2], match[3]]
      end

      def header?(line, *names)
        match = line.strip.match(/\A\[([^\[\]]*(?:"[^"]*"[^\[\]]*)*)\]\s*(?:#.*)?\z/)
        !match.nil? && match[1].scan(/"[^"]*"|'[^']*'|[^."'\s]+/).map { |part| part.delete_prefix('"').delete_suffix('"').delete_prefix("'").delete_suffix("'") } == names
      end

      def body_end(lines, start)
        ((start + 1)...lines.length).find { |index| lines[index].lstrip.start_with?("[") } || lines.length
      end

      def top_value(lines, key)
        limit = lines.index { |line| line.lstrip.start_with?("[") } || lines.length
        index = (0...limit).find { |at| lines[at].match?(/\A\s*#{key}\s*=/) }
        index ? [index, lines[index][/=\s*["']([^"']*)["']/, 1]] : nil
      end

      def plan_for(text, wanted, held, settings_held: false)
        lines = text.lines.map(&:chomp)
        changes = []
        drop_stale(lines, held - wanted, changes)
        if wanted.empty?
          drop_settings(lines, changes) if settings_held
          return Plan.new(text: joined(lines), changes: changes, paths: [], manual: nil, settings: false)
        end

        name = select_profile(lines, changes)
        start = lines.index { |line| header?(line, "permissions", name, "filesystem") }
        unless start
          manual = missing_table(lines, name, text)
          return Plan.new(text: text, changes: [], paths: held, manual: manual, settings: settings_held) if manual

          lines << "" unless lines.empty? || lines.last.strip.empty?
          lines << "[permissions.#{name.match?(/\A[\w-]+\z/) ? name : quoted(name)}.filesystem]"
          changes << "+ #{lines.last}"
          start = lines.length - 1
        end
        added = fill(lines, start, wanted, changes)
        wrote = keep_settings(lines, name, start, changes)
        Plan.new(text: joined(lines), changes: changes, paths: (held & wanted) | added, manual: nil, settings: settings_held || wrote)
      end

      def roots_table(lines, name)
        lines.index { |line| header?(line, "permissions", name, "filesystem", ROOTS) }
      end

      def keep_settings(lines, name, filesystem, changes)
        start = roots_table(lines, name)
        if start
          return false if lines[(start + 1)...body_end(lines, start)].any? { |line| key_of(line)&.first == ".claude" }

          lines.insert(start + 1, SETTINGS_LINE)
          changes << "+ #{SETTINGS_LINE}"
          return true
        end
        return false if lines[(filesystem + 1)...body_end(lines, filesystem)].any? { |line| line.include?(ROOTS) }

        lines << "" unless lines.empty? || lines.last.strip.empty?
        lines << "[permissions.#{name.match?(/\A[\w-]+\z/) ? name : quoted(name)}.filesystem.#{quoted(ROOTS)}]"
        lines << SETTINGS_LINE
        changes.push("+ #{lines[-2]}", "+ #{lines[-1]}")
        true
      end

      def drop_settings(lines, changes)
        start = lines.index { |line| line.include?(ROOTS) && line.lstrip.start_with?("[permissions.") }
        return unless start

        at = ((start + 1)...body_end(lines, start)).find { |index| lines[index].strip == SETTINGS_LINE }
        return unless at

        lines.delete_at(at)
        changes << "- #{SETTINGS_LINE}"
        lines.delete_at(start) if lines[(start + 1)...body_end(lines, start)].all? { |line| line.strip.empty? }
      end

      def joined(lines)
        lines.empty? ? "" : "#{lines.join("\n")}\n"
      end

      def drop_stale(lines, stale, changes)
        lines.reject! do |line|
          key, value = key_of(line)
          gone = key && stale.include?(key) && value.to_s.start_with?("\"deny\"")
          changes << "- #{line.strip}" if gone
          gone
        end
      end

      def select_profile(lines, changes)
        chosen = top_value(lines, "default_permissions")
        legacy = top_value(lines, "sandbox_mode")
        name = chosen && chosen[1].to_s
        custom = name && !name.empty? && !name.start_with?(":")
        unless custom
          base = name == ":read-only" || (name.nil? && legacy && legacy[1] == "read-only") ? ":read-only" : ":workspace"
          unless lines.any? { |line| header?(line, "permissions", OWN) }
            lines << "" unless lines.empty? || lines.last.strip.empty?
            lines.push("[permissions.#{OWN}]", "extends = \"#{base}\"")
            changes.push("+ [permissions.#{OWN}]", "+ extends = \"#{base}\"")
          end
          line = "default_permissions = \"#{OWN}\""
          if chosen
            changes.push("- #{lines[chosen[0]].strip}", "+ #{line}")
            lines[chosen[0]] = line
          else
            lines.unshift(line)
            changes << "+ #{line}"
          end
          name = OWN
        end
        legacy = top_value(lines, "sandbox_mode")
        if legacy
          changes << "- #{lines[legacy[0]].strip}"
          lines.delete_at(legacy[0])
        end
        name
      end

      def missing_table(lines, name, text)
        parent = lines.index { |line| header?(line, "permissions", name) }
        return "the profile #{name} is not defined in this file" unless parent || name == OWN
        return "the profile #{name} writes its filesystem table on one line" if parent && lines[(parent + 1)...body_end(lines, parent)].any? { |line| line.match?(/\A\s*filesystem\b/) }
        return "the profile is written with dotted keys" if text.match?(/^\s*permissions\./)

        nil
      end

      def fill(lines, start, wanted, changes)
        added = []
        stop = body_end(lines, start)
        wanted.each do |dir|
          at = ((start + 1)...stop).find { |index| key_of(lines[index])&.first == dir }
          if at
            next if key_of(lines[at])[1].start_with?("\"deny\"")

            changes.push("- #{lines[at].strip}", "+ #{entry(dir)}")
            lines[at] = entry(dir)
          else
            lines.insert(start + 1, entry(dir))
            stop += 1
            changes << "+ #{entry(dir)}"
          end
          added << dir
        end
        added
      end
    end
  end
end
