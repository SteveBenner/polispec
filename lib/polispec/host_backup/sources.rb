#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "error"
require_relative "../state"
require_relative "../layers"
require_relative "../ledger"
require_relative "../exceptions"
require_relative "../native_settings"
require_relative "../native_pin"
require_relative "../stewardship"
require_relative "../catalog"
require_relative "../delegate"
require_relative "../deployments"
require_relative "../code/paths"

module Polispec
  module HostBackup
    module Sources
      Set = Struct.new(:label, :base, :picks, :required, :report, keyword_init: true)

      TOP = [:top, "."].freeze
      POINTER_BYTES = 4096
      GIT_CONFIG_BYTES = 1024 * 1024
      MAX_PROJECTS = 500

      CLAUDE = [
        TOP, [:top, "plugins"], [:file, ".claude.json"],
        *%w[hooks rules agents commands skills output-styles memory memories agent-memory workflows themes scheduled-tasks cron].map { |name| [:tree, name] },
        [:each, "projects", [[:tree, "memory"]]]
      ].freeze
      CODEX = [
        TOP, [:top, "plugins"],
        *%w[hooks rules agents prompts commands skills memories automations cron].map { |name| [:tree, name] }
      ].freeze
      HERMES_PROFILE = [TOP, *%w[hooks skills memories cron].map { |name| [:tree, name] }].freeze
      HERMES = [
        *HERMES_PROFILE, [:top, "plugins"],
        [:each, "plugins", [[:top, "."]]],
        [:each, "profiles", HERMES_PROFILE]
      ].freeze
      ANTIGRAVITY = [
        TOP,
        *%w[config config/plugins antigravity antigravity-cli antigravity-cli/plugins].map { |name| [:top, name] },
        *%w[commands skills agents rules hooks config/skills config/agents config/hooks antigravity/skills antigravity/global_workflows antigravity-cli/skills].map { |name| [:tree, name] },
        [:each, "extensions", [[:top, "."]]]
      ].freeze
      PI = [
        TOP, [:top, "agent"],
        *%w[agent/skills agent/extensions agent/prompts agent/agents agent/themes skills .agents/skills].map { |name| [:tree, name] }
      ].freeze
      DEEPSEEK = [
        TOP, [:top, "plugins"],
        *%w[skills agents hooks rules memory memories commands .agents/skills].map { |name| [:tree, name] }
      ].freeze
      SHARED = [TOP, [:top, "plugins"], [:tree, "skills"], [:tree, "rules"]].freeze

      HARNESSES = [
        ["claude-code", %w[.claude], nil, CLAUDE],
        ["codex", %w[.codex], "CODEX_HOME", CODEX],
        ["hermes", %w[.hermes], "HERMES_HOME", HERMES],
        ["antigravity", %w[.gemini], "RPLUGIN_ANTIGRAVITY_HOME", ANTIGRAVITY],
        ["pi", %w[.pi], "PI_HOME", PI],
        ["deepseek-tui", %w[.dsh .deepseek], "DSH_HOME", DEEPSEEK],
        ["shared-agents", %w[.agents], nil, SHARED]
      ].freeze

      SYSTEM = [
        ["claude-code managed", "/etc/claude-code"],
        ["claude-code managed", "/Library/Application Support/ClaudeCode"],
        ["codex managed", "/etc/codex"],
        ["hermes managed", "/etc/hermes"],
        ["antigravity managed", "/etc/gemini-cli"],
        ["polispec managed", "/etc/polispec"]
      ].freeze

      PROJECT = [
        *%w[specs/polispec .claude/hooks .claude/rules .claude/agents .claude/commands .claude/skills .codex/rules .agents/directives .agents/skills .polispec].map { |name| [:tree, name] },
        *%w[.claude/settings.json .claude/settings.local.json .claude/CLAUDE.md .codex/config.toml .codex/hooks.json .agents/hooks.json .mcp.json AGENTS.md AGENTS.override.md CLAUDE.md .git].map { |name| [:file, name] }
      ].freeze

      module_function

      def all(repos: [])
        harnesses + system + polispec + projects(repos)
      end

      def set(label, base, picks, required: false, report: true)
        Set.new(label: label, base: File.expand_path(base), picks: picks, required: required, report: report)
      end

      def single(label, path)
        return nil if path.nil? || path.to_s.empty?

        set(label, File.dirname(path), [[:file, File.basename(path)]])
      end

      def env_path(name)
        value = name ? ENV[name].to_s : ""
        value.empty? ? nil : File.expand_path(value)
      end

      def homes_of(label, names, variable)
        chosen = label == "claude-code" ? Stewardship.claude_home : env_path(variable)
        [chosen, *names.map { |name| File.join(Dir.home, name) }].compact.map { |path| File.expand_path(path) }.uniq
      end

      def harnesses
        found = HARNESSES.flat_map do |label, names, variable, picks|
          homes_of(label, names, variable).map { |home| set(label, home, picks, required: true) }
        end
        found << set("claude-code", Dir.home, [[:file, ".claude.json"]], required: true)
      end

      def system
        SYSTEM.map { |label, base| set(label, base, [[:tree, "."]], report: false) }
      end

      def config_home
        base = ENV["XDG_CONFIG_HOME"].to_s
        base.empty? ? File.join(Dir.home, ".config") : base
      end

      def state_base
        base = ENV["XDG_STATE_HOME"].to_s
        base.empty? ? File.join(Dir.home, ".local", "state") : base
      end

      def polispec
        found = [
          set("polispec config", File.join(config_home, "polispec"), [[:tree, "."]]),
          set("rplugin settings", File.join(config_home, "rplugin"), [[:tree, "."]]),
          set("rplugin resolved settings", File.join(state_base, "rplugin", "polispec"), [[:file, "settings.resolved.json"]]),
          set("polispec state", State.home, [[:file, "deployments.json"], [:file, "pinned-tags.json"], [:file, "shield/closed.json"], [:tree, "installs"], [:tree, "git-hooks"]]),
          single("ledger", attempt("ledger path") { Ledger.default_path }),
          single("polispec settings", attempt("settings path") { NativeSettings.path }),
          single("exceptions", attempt("exceptions path") { Exceptions.path }),
          single("delegate grants", attempt("delegate grants") { Delegate.grants_path }),
          single("runtime pin", NativePin.current_link),
          single("command link", NativePin.bin_link),
          single("code specs link", attempt("code specs link") { Code::Paths.specs_link })
        ]
        shelf = attempt("global shelf") { shelf_dir }
        found << set("global shelf", shelf, [[:tree, "."]]) if shelf
        catalog = attempt("catalog state") { Catalog.state_dir }
        found << set("catalog state", catalog, [[:tree, "."]]) if catalog
        specs = attempt("code specs repository") { Code::Paths.specs_repo }
        found << set("code specs", specs, [[:tree, "specs"], [:tree, "enforcers"]]) if specs
        found.compact
      end

      def shelf_dir
        source = Layers.source
        return nil unless source

        source.kind == :repo ? File.join(source.repo, source.path.to_s) : source.root
      end

      def attempt(what)
        yield
      rescue Polispec::Error, Psych::Exception, SystemCallError => e
        warn "polispec: harness backup: #{what} cannot be located (#{e.class}); it is not included by that route"
        nil
      end

      def ledger_rows
        ledger = Ledger.load
        [ledger.projects.map { |project| [project.id.to_s, project.repo.to_s] }, ledger.envs_root]
      rescue Polispec::Error, Psych::Exception, SystemCallError => e
        raw_ledger_rows(e)
      end

      def raw_ledger_rows(cause)
        path = Ledger.default_path
        return [[], nil] unless File.file?(path)

        data = YAML.safe_load(File.read(path), permitted_classes: [Date, Time], aliases: true)
        rows = Array(data.is_a?(Hash) ? data["projects"] : nil).grep(Hash).map { |item| [item["id"].to_s, item["repo"].to_s] }
        warn "polispec: harness backup: the ledger does not load (#{cause.class}); the #{rows.length} project folders it names are included from its plain text"
        [rows.map { |id, repo| [id, repo.empty? ? repo : File.expand_path(repo)] }, nil]
      rescue Psych::Exception, SystemCallError, ArgumentError => e
        warn "polispec: harness backup: the ledger cannot be read (#{e.class}); project folders are not included"
        [[], nil]
      end

      def projects(extra)
        rows, envs_root = ledger_rows
        raise Failed, "more than #{MAX_PROJECTS} projects in the ledger" if rows.length > MAX_PROJECTS

        repos = (rows.map { |_, repo| repo }.reject(&:empty?) + extra).map { |repo| File.expand_path(repo) }.uniq
        found = repos.flat_map { |repo| [set("project", repo, PROJECT)] + git_sets(repo) }
        return found unless envs_root

        rows.each do |id, _|
          ENVIRONMENTS.each do |name|
            checkout = File.join(envs_root, id, name)
            found.concat(git_sets(checkout)) if File.directory?(checkout)
          end
        end
        found
      end

      def git_sets(repo)
        dot = File.join(repo, ".git")
        private_dir = File.directory?(dot) ? dot : pointed(dot, /\Agitdir:[ \t]*([^\r\n]+)/, repo)
        return [] unless private_dir

        common = pointed(File.join(private_dir, "commondir"), /\A([^\r\n]+)/, private_dir) || private_dir
        found = [set("git", common, [[:file, "config"], [:hooks, "hooks"]])]
        found << set("git", private_dir, [[:file, "config.worktree"]])
        hooks_paths(File.join(common, "config"), repo).each { |dir| found << set("git hooks path", dir, [[:hooks, "."]]) }
        found
      end

      def pointed(file, pattern, from)
        return nil unless File.file?(file)

        match = pattern.match(File.binread(file, POINTER_BYTES).to_s)
        match && File.expand_path(match[1].strip.force_encoding(Encoding::UTF_8), from)
      rescue SystemCallError, ArgumentError => e
        warn "polispec: harness backup: #{file} cannot be followed (#{e.class})"
        nil
      end

      def hooks_paths(config, repo)
        return [] unless File.file?(config)

        text = File.binread(config, GIT_CONFIG_BYTES).to_s.force_encoding(Encoding::UTF_8).scrub
        text.scan(/^[ \t]*(?:hooksPath|previousHooksPath)[ \t]*=[ \t]*([^\r\n#;]+)/i).flatten.map { |value| value.strip.delete('"') }.reject(&:empty?).map { |value| File.expand_path(value, repo) }.select { |dir| File.directory?(dir) }.uniq
      rescue SystemCallError, ArgumentError => e
        warn "polispec: harness backup: #{config} cannot be read for its hooks path (#{e.class})"
        []
      end
    end
  end
end
