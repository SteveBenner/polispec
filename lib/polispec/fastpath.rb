#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require "fileutils"
require_relative "layers"
require_relative "native_settings"
require_relative "protected_state"
require_relative "harness/base"
require_relative "classify/tool"
require_relative "no_entry"
require_relative "exfil"
require_relative "path_forms"

module Polispec
  module Fastpath
    module_function

    def path
      File.join(State.home, "fastpath.txt")
    end

    WATCH_CAP = 200
    LIVE_MARK = "!live"
    LIVE_JUDGED = %w[grep glob search_file_content list_directory search_files read_many_files webfetch web_fetch].freeze
    FORMAT = 3

    def watch_path
      File.join(State.home, "fastpath.watch")
    end

    def tools_path
      File.join(State.home, "fastpath.tools")
    end

    def refresh(ledger, context = {})
      return unless stale?(ledger, context)

      write_files(ledger, key(ledger, context))
    rescue SystemCallError
      nil
    end

    def write_files(ledger, key_line)
      FileUtils.mkdir_p(State.home, mode: 0o700)
      FileUtils.mkdir_p(Catalog.state_dir, mode: 0o700)
      expectation = expected(ledger)
      write_atomic(watch_path, expectation["watch"].join("\n") + "\n")
      write_atomic(tools_path, expectation["tools"].join("\n") + "\n")
      write_atomic(path, ([key_line] + expectation["needles"]).join("\n") + "\n")
    end

    def write_atomic(target, text)
      temp = "#{target}.#{Process.pid}"
      File.write(temp, text)
      File.rename(temp, target)
    end

    def expected(ledger)
      tools = live?(ledger) ? (skippable - LIVE_JUDGED) + [LIVE_MARK] : skippable
      tools = [] if NoEntry.active? || shielded?(ledger)
      { "watch" => watched(ledger), "tools" => tools, "needles" => needles(ledger) }
    end

    def shielded?(ledger)
      return false if Layers.live_path_entries(ledger).empty?

      require_relative "shield"
      !Shield.folders(ledger).empty?
    end

    def live?(ledger)
      ledger.projects.any? { |project| project.status == "live" }
    end

    def check(ledger)
      return nil unless File.file?(path) && File.file?(tools_path) && File.file?(watch_path)

      listed = lines_of(watch_path)
      stamp = File.mtime(path)
      want = expected(ledger)
      return "stale" if listed.any? { |file| !File.exist?(file) || File.mtime(file) > stamp }
      return "stale" if want["watch"].any? { |file| File.mtime(file) > stamp }

      have ={ "watch" => listed, "tools" => lines_of(tools_path), "needles" => lines_of(path).drop(1) }
      same = %w[watch tools needles].all? { |name| have[name].sort == want[name].reject(&:empty?).sort }
      same ? "ok" : "mismatch"
    rescue SystemCallError
      nil
    end

    def repair!(ledger)
      status = check(ledger)
      return false unless %w[mismatch stale].include?(status)

      key_line = File.open(path, &:gets).to_s.chomp
      write_files(ledger, key_line)
      status == "mismatch"
    rescue SystemCallError
      false
    end

    def lines_of(file)
      File.readlines(file, chomp: true).reject(&:empty?)
    end

    def watched(ledger)
      list = [ledger.path.to_s]
      list.concat(global_files)
      config = ENV["XDG_CONFIG_HOME"].to_s
      config = File.join(Dir.home, ".config") if config.empty?
      list << File.join(config, "rplugin", "polispec", "settings.yml")
      list << NativeSettings.path
      list << "/etc/polispec/active.json"
      list << Catalog.state_dir
      list.reject(&:empty?).map { |file| File.expand_path(file) }.select { |file| File.exist?(file) }.uniq
    end

    def global_files
      source = Layers.source
      return [] unless source

      if source.kind == :dir
        Dir.glob(File.join(source.root, "**", "*")).sort.select { |file| File.file?(file) }.first(WATCH_CAP)
      else
        git = File.join(source.repo, ".git")
        git = source.repo unless File.directory?(git)
        [File.join(git, "refs", "heads", source.ref.to_s), File.join(git, "packed-refs")]
      end
    rescue StandardError
      []
    end

    def stale?(ledger, context = {})
      return true unless File.file?(path) && File.file?(tools_path)
      return true if ledger.path && File.file?(ledger.path) && File.mtime(ledger.path) > File.mtime(path)

      stamp = File.mtime(path)
      return true if watched(ledger).any? { |file| (File.mtime(file) > stamp rescue false) }

      File.open(path, &:gets).to_s.chomp != key(ledger, context)
    end

    def key(ledger, context = {})
      global = Layers.fingerprint
      plane = context["plane"].is_a?(Hash) ? context["plane"] : { "status" => "unsealed" }
      material = [FORMAT, Exfil.enabled?, ledger.digest.to_s, global, plane["status"], plane["generation"], context["control_digest"], context["edition"], context["fail_mode"], context["root_guard"], context["mcp_default"]]
      Digest::SHA256.hexdigest(material.map(&:to_s).join("\0"))
    end

    def skippable
      names = baseline_skippable
      return names unless Exfil.enabled?

      names = declared_tools.flatten + Exfil::SILENT_TOOLS + Exfil::LOCAL_READ_TOOLS if names == ["*"]
      never = Exfil::FETCH_TOOLS + Exfil::SEARCH_WEB_TOOLS + Exfil::PUBLISH_TOOLS
      names.uniq.reject { |name| never.include?(name) || name.start_with?("mcp__") }
    rescue StandardError => error
      warn "polispec: fast path tool list could not be built (#{error.class})"
      []
    end

    def baseline_skippable
      return [] if NoEntry.active?
      return ["*"] unless Layers.baseline?

      internal, reads = declared_tools
      names = internal + (reads_governed?(reads) ? [] : reads)
      blanket = global_rules.any? do |match|
        match["tool"].to_s.empty? && (Array(match["class"]) & %w[tool.internal tool.read]).any?
      end
      names = [] if blanket
      (names - global_rules.map { |match| match["tool"].to_s.downcase }).uniq
    rescue StandardError
      []
    end

    def declared_tools
      rules = tool_rules.select { |rule| rule["verdict"] == "allow" && !rule.dig("match", "tool").to_s.empty? }
      %w[tool.internal tool.read].map do |klass|
        rules.select { |rule| Array(rule.dig("match", "class")) == [klass] }.map { |rule| rule.dig("match", "tool").to_s.downcase }
      end
    end

    def tool_rules
      return [] unless Catalog.active?("tools", "declared") || !Catalog.gate?("unknown_tool")

      Catalog.shipped_rules_of("tools", "declared")
    end

    def global_rules
      doc = Layers.global || {}
      rules = Array(doc["rules"]) + (doc["modules"] || {}).values.flat_map { |mod| Array(mod.is_a?(Hash) ? mod["rules"] : nil) }
      rules.map { |rule| rule.is_a?(Hash) ? (rule["match"] || {}) : {} }
    end

    def text_rules?
      global_rules.any? { |match| match.key?("text_matches") }
    rescue StandardError
      false
    end

    def reads_governed?(read_tools = declared_tools[1])
      global_rules.any? do |match|
        classes = match["class"]
        (classes.nil? && match["shape"].nil?) || Array(classes).include?("secrets.read") || read_tools.include?(match["tool"].to_s.downcase)
      end
    rescue StandardError
      true
    end

    def tool_needles
      names = Harness::Base::SHELL_TOOLS + Harness::Base::EDIT_TOOLS + Harness::Base::WRITE_TOOLS + Harness::Base::PATCH_TOOLS + Classify::Tool::WRITE_TOOLS + Classify::Tool::PATCH_TOOLS
      names.map { |name| "\"#{name}\"" }
    end

    def needles(ledger)
      root = File.expand_path(ledger.envs_root)
      linked = PathForms.of(root).drop(1)
      live = ledger.projects.select { |project| project.status == "live" }
      guarded = protected_needles(ledger)
      list = tool_needles.dup
      unless live.empty?
        list << root << File.join(File.basename(File.dirname(root)), File.basename(root))
        list.concat(linked)
        live.each do |project|
          list << project.id << File.basename(project.repo.to_s)
          list.concat(roots(project.repo))
          list.concat(Array(project.worktree_globs).flat_map { |glob| PathForms.globs(glob) }.map { |glob| glob.split("*").first.to_s })
        end
      end
      list.concat(Exfil::SENSITIVE_NEEDLES + ["\"remote\"", "bridge:"]) if Exfil.enabled?
      (list.map { |needle| needle.to_s.downcase } + guarded).reject(&:empty?).uniq
    end

    def protected_needles(ledger)
      ProtectedState.needles(ledger)
    rescue StandardError
      []
    end

    def roots(repo)
      expanded = File.expand_path(repo.to_s)
      real = File.exist?(expanded) ? File.realpath(expanded) : nil
      [expanded, real].compact.uniq
    end
  end
end
