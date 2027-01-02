#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

module Polispec
  module HostBackupVerbs
    INSTALL_VALUES = %w[--harness --scope --project --classifier --classifier-command --directives --delivery --catalog --keep].freeze
    VALUES = {
      "install" => INSTALL_VALUES,
      "uninstall" => INSTALL_VALUES,
      "restore" => %w[--mode],
      "pin" => %w[--ref --source],
      "apply" => %w[--repo --variant --param --from --confirm],
      "register" => %w[--id --kind --description --confirm],
      "unregister" => %w[--id --kind --description --confirm],
      "directives" => %w[--harness --scope --project --delivery --catalog --directives],
      "harness" => %w[--harness --scope --project --file --owner --state-home],
      "catalog" => %w[--from],
      "seal" => %w[--from --source],
      "agents" => %w[--from],
      "promote" => %w[--to],
      "contract" => %w[--surface --root --from --format --actor --role --out],
      "behavior" => %w[--surface --root --corpus --out],
      "code" => %w[--ref --repo --before --policy --spec --type --domain],
      "proof" => %w[--target --reason --owner --expires --ref --name]
    }.freeze

    Change = Struct.new(:op, :subject, :repos, keyword_init: true)
    Words = Struct.new(:positional, :switches, :values, keyword_init: true)

    module_function

    def change(verb, args)
      rule = "on_#{verb.tr('-', '_')}"
      return nil unless respond_to?(rule, true)

      words = words_of(verb, args)
      send(rule, words, args)
    end

    def words_of(verb, args)
      flags = VALUES.fetch(verb, [])
      queue = args.map { |item| item.to_s.dup.force_encoding(Encoding::UTF_8).scrub }
      found = Words.new(positional: [], switches: [], values: {})
      until queue.empty?
        arg = queue.shift
        name, inline = arg.start_with?("--") ? arg.split("=", 2) : [arg, nil]
        if flags.include?(name)
          found.values[name] = inline || queue.shift.to_s
        elsif arg.start_with?("-")
          found.switches << arg
        else
          found.positional << arg
        end
      end
      found
    end

    def dry?(words)
      words.switches.include?("--dry-run")
    end

    def help?(words)
      !(words.switches & %w[--help -h]).empty?
    end

    def make(op, subject, repos = [])
      Change.new(op: op, subject: subject.to_s, repos: repos.compact.reject(&:empty?))
    end

    def folder(value)
      return nil if value.nil? || value.empty?

      path = File.expand_path(value)
      File.directory?(path) ? path : nil
    rescue ArgumentError
      nil
    end

    def wiring(verb, words, default_scope)
      return nil if dry?(words) || help?(words) || words.switches.include?("--list-directives")

      directives = words.values.key?("--directives") || words.values.key?("--delivery") || words.switches.include?("--directives")
      scope = words.values.fetch("--scope", directives ? "project" : default_scope)
      project = words.values["--project"]
      repos = [folder(project)]
      repos << Dir.pwd if scope == "project" && project.nil?
      subject = words.switches.include?("--all") ? "all deployments" : "#{directives ? 'directives ' : ''}#{words.values['--harness']} #{scope}"
      make(verb, subject, repos)
    end

    def on_install(words, _args)
      wiring("install", words, "user")
    end

    def on_uninstall(words, _args)
      wiring("uninstall", words, "user")
    end

    def on_restore(words, _args)
      return nil if dry?(words) || help?(words) || words.switches.include?("--list") || words.positional.empty?

      make("restore", words.positional.first)
    end

    def on_pin(words, _args)
      return nil if dry?(words) || help?(words)

      make("pin", words.values["--ref"] || "the running release")
    end

    def on_steward(words, _args)
      return nil unless (words.switches - ["--json"]).empty? && words.positional.empty?

      make("steward", "stewardship", [Dir.pwd])
    end

    def on_apply(words, _args)
      return nil if dry?(words) || help?(words) || words.positional.empty?

      make("apply", words.positional.first, [folder(words.values["--repo"])])
    end

    def on_register(words, _args)
      return nil if dry?(words) || help?(words) || words.positional.empty?

      make("register", words.positional.first)
    end

    def on_unregister(words, _args)
      return nil if dry?(words) || help?(words) || words.positional.empty?

      make("unregister", words.positional.first)
    end

    def on_settings(words, args)
      verb, key = args.reject { |item| item == "--json" }
      return nil unless %w[set unset].include?(verb) && !key.nil? && !words.positional.empty?

      make("settings #{verb}", key)
    end

    def on_ledger(words, _args)
      return nil unless words.positional.first == "init" && !dry?(words) && !help?(words)

      make("ledger init", "starter ledger")
    end

    def on_harness(words, _args)
      verb = words.positional.first
      return nil unless %w[install uninstall].include?(verb) && !dry?(words) && !help?(words)

      make("harness #{verb}", words.values["--harness"] || words.positional[1], [folder(words.values["--project"])])
    end

    def on_seal(words, _args)
      return nil if dry?(words) || help?(words) || (words.values["--from"].nil? && words.values["--source"].nil?)

      make("seal", "sealed plane")
    end

    def on_plane(words, _args)
      verb = words.positional.first
      return nil unless %w[activate rollback].include?(verb) && !dry?(words) && !help?(words)

      make("plane #{verb}", words.positional.drop(1).join(" "))
    end

    def on_catalog(words, _args)
      verb = words.positional.first
      return nil unless %w[activate deactivate provision].include?(verb) && !dry?(words) && !help?(words)

      make("catalog #{verb}", words.positional[1])
    end

    def on_exceptions(words, _args)
      verb = words.positional.first
      return nil unless %w[add promote remove].include?(verb)

      make("exceptions #{verb}", "the exceptions shelf")
    end

    def on_directives(words, _args)
      verb = words.positional.first
      return nil unless %w[install uninstall].include?(verb) && !dry?(words) && !help?(words)

      scope = words.values.fetch("--scope", "project")
      repos = [folder(words.values["--project"])]
      repos << Dir.pwd if scope == "project" && words.values["--project"].nil?
      make(verb, "directives #{words.values['--harness']} #{scope}", repos)
    end

    def on_no_entry(words, _args)
      verb = words.positional.first
      return nil unless %w[close open].include?(verb) && words.positional.length == 2

      make("no-entry #{verb}", words.positional[1])
    end

    def on_agents(words, _args)
      return nil unless words.positional.first == "render" && words.positional.length == 2 && !words.switches.include?("--check")

      make("agents render", words.positional[1], [folder(words.positional[1])])
    end

    def on_hook(_words, args)
      return nil unless args[0] == "git" && %w[install uninstall].include?(args[1].to_s) && !args.include?("--dry-run") && args.length >= 4

      make("hook git #{args[1]}", args.drop(2).join(" "))
    end

    def on_specs(words, _args)
      verb = words.positional.first
      return nil unless %w[link promote].include?(verb) && !dry?(words) && !help?(words)

      make("specs #{verb}", "code specs")
    end

    def on_promote(words, _args)
      return nil if dry?(words) || help?(words) || words.positional.empty?

      make("promote", "#{words.positional.first} to #{words.values['--to']}")
    end

    def on_delegate(words, _args)
      verb = words.positional.first
      return nil unless %w[grant revoke].include?(verb) && !help?(words)

      make("delegate #{verb}", words.positional[1])
    end

    def on_contract(words, _args)
      verb = words.positional.first
      return nil unless verb == "approve" || (verb == "render" && words.switches.include?("--write"))

      make("contract #{verb}", words.positional[1], [folder(words.values["--root"]) || Dir.pwd])
    end

    def on_behavior(words, _args)
      return nil unless words.positional.first == "render" && words.switches.include?("--write")

      make("behavior render", words.positional[1], [folder(words.values["--root"]) || Dir.pwd])
    end

    def on_code(words, _args)
      verb = words.positional.first
      return nil unless verb == "baseline" || (verb == "generate" && !words.switches.include?("--stdout"))

      make("code #{verb}", words.positional[1], [folder(words.positional[1]), folder(words.values["--repo"]), Dir.pwd])
    end

    def on_proof(words, _args)
      return nil unless words.positional.first == "except"

      make("proof except", words.positional[1], [Dir.pwd])
    end

    def on_manifest(words, _args)
      write = words.switches.include?("--write")
      index = words.switches.include?("--publish") || words.switches.include?("--unpublish")
      return nil unless write || index

      make("manifest", words.positional.first.to_s)
    end

    def on_deployments(words, _args)
      return nil unless words.switches.include?("--scan")

      make("deployments scan", "deployments manifest")
    end

    private_class_method :words_of, :dry?, :help?, :make, :folder, :wiring
  end
end
