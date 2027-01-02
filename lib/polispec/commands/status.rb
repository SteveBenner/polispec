#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../operator/git"
require_relative "../directory_pauses"
require_relative "../global_pause"

module Polispec
  class StatusCommand
    USAGE = "usage: polispec status [<project>] [--json] | polispec status DIR [--json]"

    def self.run(args, **streams)
      new(args, **streams).run
    end

    def initialize(args, stdout: $stdout, stderr: $stderr)
      @args = args
      @out = stdout
      @err = stderr
    end

    def run
      args = @args
      if args == ["--help"] || args == ["-h"]
        @out.puts USAGE
        return 0
      end
      args = args.dup
      json = args.delete("--json")
      return usage unless args.length <= 1

      @err.puts GlobalPause.notice if GlobalPause.notice

      ledger = Polispec::Trace.step("load ledger") { Ledger.load }
      return directory_status(ledger, args.first, json) if DirectoryPauses.operand?(args.first)

      projects = args.empty? ? ledger.projects : [ledger.project(args.first)].compact
      raise Polispec::Operator::Failure.new("unknown_project", "#{args.first} is not in the ledger") if projects.empty? && !args.empty?

      report = { "ledger" => ledger.path, "enforce" => Engine::Settings.enforce_mode, "projects" => projects.map { |project| Polispec::Trace.step("describe project", project: project.id) { describe(ledger, project) } } }
      json ? @out.puts(JSON.generate(report)) : print_text(report)
      0
    rescue Polispec::Operator::Failure => e
      e.report(json: json, out: @out, err: @err)
      1
    rescue Polispec::Error => e
      Polispec::Operator::Failure.new("error", e.message).report(json: json, out: @out, err: @err)
      1
    end

    private

    def directory_status(ledger, name, json)
      path = DirectoryPauses.directory(name)
      scope = DirectoryPauses.scope(path, ledger)
      project = ledger.project_for(path)
      timed = project && Engine::Pauses.active(ledger, project.id)
      if json
        @out.puts JSON.generate(directory: path, directory_paused: !scope.nil?, paused_at: scope, project: project&.id, timed_pause: timed)
      else
        @out.puts "#{path}: #{scope ? "paused until manual resume at #{scope}" : "no directory pause"}"
        @out.puts "Project #{project.id} also has a timed pause until #{timed['expires_at']}" if timed
      end
      0
    end

    def describe(ledger, project)
      entry = { "id" => project.id, "status" => project.status, "trust_ref" => project.trust_ref, "repo" => project.repo }
      entry["packages"] = project.packages.map { |item| item.slice("name", "variant", "version", "applied_at") } unless project.packages.empty?
      return entry if project.status == "retired"

      loaded = PolicySource.resolve(project, ledger: ledger)
      pause = Engine::Pauses.active(ledger, project.id)
      windows = %w[promote.to_stable desk.dispatch].flat_map { |scope| Freeze.active(loaded.policy, scope, project: project) }
      gap = project.status == "live" && loaded.source != "defaults" ? Proof::Gate.upkeep(policy: loaded.policy, repo: project.repo) : nil
      entry["proof_gap"] = gap if gap
      entry.merge(
        "policy_source" => loaded.source, "policy_digest" => loaded.digest, "finding" => loaded.finding || semantic_finding(loaded, project, ledger) || unreachable_finding(loaded),
        "pause" => pause, "freezes" => windows.map(&:to_h), "pending_allow_once" => pending(ledger, project.id),
        "deployments" => deployments(project.id)
      )
    end

    def semantic_finding(loaded, project, ledger)
      return nil if loaded.source == "defaults" || !loaded.policy.is_a?(Hash)

      problems = Operator::Gates.health_required_errors(loaded.policy) + Operator::Gates.env_names_errors(loaded.policy) + ValidateProfiles.errors(loaded.policy, project, ledger: ledger)
      problems.empty? ? nil : { "kind" => "policy_invalid", "detail" => problems.join("; ") }
    end

    def unreachable_finding(loaded)
      return nil if loaded.source == "defaults" || !loaded.policy.is_a?(Hash)

      problems = Operator::Gates.unreachable_errors(loaded.policy)
      problems.empty? ? nil : { "kind" => "gate_unreachable", "detail" => problems.join("; ") }
    end

    def deployments(project_id)
      data = File.file?(State.state_file) ? Schema::Document.parse(File.read(State.state_file), State.state_file) : {}
      saved = data.is_a?(Hash) ? data["deployments"] : nil
      receipts = saved.is_a?(Hash) ? saved[project_id] : nil
      receipts = {} unless receipts.is_a?(Hash)
      attempts = State.read_jsonl("deploys").select { |row| row["project"] == project_id }.group_by { |row| row["env"] }
      (receipts.keys + attempts.keys).uniq.to_h do |env|
        receipt = receipts[env].is_a?(Hash) ? receipts[env].slice("record_id", "sha", "tag", "health", "pinned_behind", "at") : nil
        latest = attempts[env]&.last&.slice("id", "sha", "tag", "health", "pinned_behind", "at")
        verified = receipt && latest && !receipt["record_id"].to_s.empty? && receipt["record_id"] == latest["id"] &&
          receipt["sha"] == latest["sha"] && receipt["tag"] == latest["tag"] && receipt["health"] == "ok" &&
          latest["health"] == "ok" && receipt["pinned_behind"] == false && latest["pinned_behind"] == false
        [env, { "receipt" => receipt, "latest_attempt" => latest, "verified" => !!verified }]
      end
    rescue Polispec::Error, SystemCallError, TypeError
      {}
    end

    def pending(ledger, project_id)
      Engine::Passes.fold(ledger).values.count { |entry| entry["project"] == project_id && entry["consumed_at"].nil? }
    end

    def print_text(report)
      @out.puts "ledger #{report['ledger']}; guard mode #{report['enforce']}"
      health = GuardHealth.line
      @out.puts health if health
      report["projects"].each do |entry|
        @out.puts "#{entry['id']}: #{entry['status']} trust_ref=#{entry['trust_ref']}"
        Array(entry["packages"]).each { |item| @out.puts "  package #{item['name']} #{item['version']}#{item['variant'] ? " (#{item['variant']})" : ''} applied #{item['applied_at']}" }
        next unless entry["policy_source"]

        @out.puts "  policy #{entry['policy_source']} #{entry['policy_digest']}"
        @out.puts "  finding #{entry['finding']['kind']}: #{entry['finding']['detail']}" if entry["finding"]
        @out.puts "  finding #{entry['proof_gap']['kind']}: #{entry['proof_gap']['detail']}" if entry["proof_gap"]
        @out.puts "  paused until #{entry['pause']['expires_at']} (#{entry['pause']['reason']})" if entry["pause"]
        entry["freezes"].each { |window| @out.puts "  frozen #{window['id']} until #{window['until']}" }
        @out.puts "  allow-once ids outstanding or unconsumed: #{entry['pending_allow_once']}"
      end
    end

    def usage
      @err.puts USAGE
      2
    end
  end
end

Polispec::CLI.register("status", Polispec::StatusCommand, summary: "directory pause status or policy, pause, freeze, and allow-once state per project")
