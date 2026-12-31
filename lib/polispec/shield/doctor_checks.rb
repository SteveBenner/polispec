#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "json"
require_relative "../shield"
require_relative "notices"
require_relative "decode"

module Polispec
  module Shield
    module DoctorChecks
      POSTTOOL_COMMAND = /\bposttool\b/.freeze
      PROMPT_COMMAND = /\bpolispec-guard['"]?\s+prompt\b/.freeze
      GUARD_COMMAND = /polispec-guard['"]?\s+posttool\b/.freeze

      private

      def check_effect(findings)
        findings.concat(Effect.doctor_findings)
        findings.concat(Effect.coverage_findings(findings))
      end

      def check_shield(ledger, findings)
        folders, broken = Shield.load(ledger)
        Shield.unloaded(ledger).each do |id, known, why|
          findings << finding(id, known ? "shield_module_broken" : "path_module_broken", "path entry #{id} does not load; #{Notices::STATES[known]}: #{why}")
        end
        findings << finding(nil, "shield_records_damaged", "#{Shield.entries_path} is damaged or over its size limit") unless Shield.records
        findings << finding(nil, "shield_unread", "the ledger cannot be read while #{Shield.marker_path} exists; calls that name a known protected path are refused") if Shield.marked? && (ledger.digest.nil? || broken.include?(Shield::UNREAD))
        if NoEntry.active?
          findings << finding(nil, "shield_marker_unrecorded", "a folder that you mark by hand with .no-agents is hidden from shell commands only after a call has named it; record it at once with polispec no-entry close PATH (polispec no-entry status lists what is recorded)").merge("severity" => "warn")
        end
        return if folders.empty?

        require_relative "index"
        folders.each { |folder| check_shield_folder(folder, findings) }
        check_shield_hooks(findings)
        require_relative "../wall"
        walled = !Wall.closed(folders).empty?
        findings << finding(nil, "shield_wall_missing", Wall::INSTALL_HINT) if walled && !Wall.available?
        findings << finding(nil, "shield_wall_daemons", Wall::DAEMON_LIMIT).merge("severity" => "warn") if walled && Wall.available? && !File.executable?(Wall::TOOLS.first)
        check_shield_codex(folders, findings) if walled
        check_shield_places(ledger, findings) if walled
      rescue StandardError => error
        findings << finding(nil, "shield_unreadable", "#{error.class}: #{error.message}")
      end

      def check_shield_codex(folders, findings)
        require_relative "../wall/codex_profile"
        path = Wall::CodexProfile.config_path
        return unless File.directory?(File.dirname(path))

        findings << finding(nil, "shield_codex_entry", Wall::CodexProfile::STANCE).merge("severity" => "warn")
        plan = Wall::CodexProfile.plan_for(Wall::CodexProfile.read(path), Wall.closed(folders).flat_map(&:roots).uniq, Wall::CodexProfile.recorded)
        return if plan.changes.empty? && !plan.manual
        if !plan.manual && plan.changes.none? { |change| change.include?("\"deny\"") }
          findings << finding(nil, "shield_codex_settings", "the Codex permission profile in #{path} leaves the project's .claude settings writable; run polispec install --harness codex at your own terminal").merge("severity" => "warn")
          return
        end

        findings << finding(nil, "shield_codex_profile", "the Codex permission profile in #{path} does not deny every closed folder, so Codex shell commands are refused; run polispec install --harness codex at your own terminal").merge("severity" => "warn")
      end

      def check_shield_places(ledger, findings)
        require_relative "../wall/guarded"
        projects = ledger.projects.filter_map { |project| project.repo && File.expand_path(project.repo) }
        projects << Wall::Guarded.project_of(Dir.pwd)
        projects.uniq.each do |project|
          Wall::Guarded::PROJECT_FILES.each { |name| check_shield_off(File.join(project, ".claude", name), findings) }
        end
        return if Wall::Guarded.mac? || !Wall.available?

        found = Wall::Guarded.unheld(Wall::Guarded.paths(Dir.pwd, prepare: false))
        found.each { |link, target| findings << finding(nil, "shield_link_unheld", "#{link} -> #{target} is a symbolic link that the Linux wall cannot hold, so shell commands are refused; remove the link and move what it points to into its place") }
      end

      def check_shield_off(path, findings)
        return unless File.file?(path)

        bytes, = bounded_settings(path)
        data = bytes && JSON.parse(bytes)
        return unless data.is_a?(Hash)

        plugins = data["enabledPlugins"]
        off = data["disableAllHooks"] == true || (plugins.is_a?(Hash) && plugins.any? { |name, on| name.start_with?("polispec@") && on == false })
        findings << finding(nil, "shield_hooks_off", "#{path} turns polispec's hooks off in that project, so closed folders are not protected there").merge("severity" => "error") if off
      rescue JSON::ParserError, SystemCallError => error
        findings << finding(nil, "shield_settings_unreadable", "#{path} cannot be read (#{error.class})").merge("severity" => "warn")
      end

      def check_shield_folder(folder, findings)
        gone = Shield.absent?(folder)
        findings << finding(folder.id, "shield_folder_missing", gone ? "the closed folder #{folder.path} of entry #{folder.id} does not exist, so every send is refused; create the folder or remove the entry" : "#{folder.path} does not exist") unless folder.real
        folder.stray.each { |id| findings << finding(folder.id, "shield_rule_scoped", "rule #{id} carries match.path and never applies; a shield rule covers the whole folder") }
        index = Shield::Index.new(folder)
        fault = index.fault
        if fault && !gone
          code, text = { "missing" => ["shield_index_missing", "no index"], "incomplete" => ["shield_index_incomplete", "the index is incomplete"] }.fetch(fault, ["shield_index_unreadable", "the index cannot be read"])
          findings << finding(folder.id, code, "#{text}, so every send is refused and every result is withheld; run polispec no-entry index #{folder.id}")
        end
        report = index.status
        report["left_out"].each { |item| findings << finding(folder.id, "shield_file_left_out", "#{item['file']}: #{item['why']}; its text is not recognized").merge("severity" => "warn") }
        extra = report["left_out_count"] - report["left_out"].length
        findings << finding(folder.id, "shield_file_left_out", "#{extra} more files are left out").merge("severity" => "warn") if extra.positive?
      end

      def check_shield_hooks(findings)
        { "claude" => Stewardship.claude_home, "codex" => File.dirname(Effect::CodexWiring.config_path) }.each do |harness, home|
          next unless File.directory?(home)

          wired, problem = harness == "codex" ? codex_posttool : claude_posttool(File.join(home, "settings.json"))
          if problem
            findings << finding(nil, "shield_settings_unreadable", "the #{harness} settings cannot be checked for a PostToolUse hook: #{problem}")
          elsif !wired
            findings << finding(nil, "shield_posttool_missing", "no PostToolUse hook of #{harness} reaches polispec, so text of a protected folder is not withheld there").merge("severity" => "warn")
          end
          check_shield_prompt(File.join(home, "settings.json"), findings) if harness == "claude" && wired
        end
      end

      def check_shield_prompt(path, findings)
        wired, = claude_posttool(path, "UserPromptSubmit")
        findings << finding(nil, "shield_prompt_missing", "no UserPromptSubmit hook of claude reaches polispec, so a file attached with @ is not judged; run polispec install --harness claude").merge("severity" => "warn") unless wired
      end

      def bounded_settings(path)
        bytes = File.open(path, "rb") { |file| file.read(DoctorCommand::FILE_LIMIT + 1).to_s }
        bytes.bytesize > DoctorCommand::FILE_LIMIT ? [nil, "#{path} is over #{DoctorCommand::FILE_LIMIT} bytes and would be read truncated"] : [bytes, nil]
      rescue Errno::ENOENT
        [nil, nil]
      rescue SystemCallError => error
        [nil, "#{path} cannot be read (#{error.class})"]
      end

      def codex_posttool
        config = Effect::CodexWiring.config_path
        bytes, problem = bounded_settings(config)
        return [false, problem] unless bytes

        text = Shield::Decode.clean(bytes)
        hooks, = Effect::CodexWiring.parse(text, config)
        wired = hooks.any? do |item|
          item[:event] == "PostToolUse" && Effect::CodexWiring.reaches?(item[:command]) && item[:command].to_s.match?(POSTTOOL_COMMAND)
        end
        [wired || text.match?(/^\[plugins\."polispec@[^"]*"\]\s*\n\s*enabled\s*=\s*true/), nil]
      end

      def claude_posttool(path, event = "PostToolUse")
        bytes, problem = bounded_settings(path)
        return [false, problem] unless bytes

        data = JSON.parse(bytes)
        return [false, "#{path} is not a JSON object"] unless data.is_a?(Hash)

        hooks = data["hooks"]
        return [false, "hooks in #{path} is not an object"] unless hooks.nil? || hooks.is_a?(Hash)

        plugin = data["enabledPlugins"].is_a?(Hash) && data["enabledPlugins"].any? { |name, on| name.start_with?("polispec@") && on == true }
        groups = Array(hooks && hooks[event]).grep(Hash)
        commands = groups.flat_map { |group| Array(group["hooks"]).grep(Hash).map { |hook| hook["command"].to_s } }
        [plugin || commands.any? { |command| command.match?(event == "PostToolUse" ? GUARD_COMMAND : PROMPT_COMMAND) }, nil]
      rescue JSON::ParserError
        [false, "#{path} is not valid JSON"]
      end
    end
  end
end
