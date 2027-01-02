# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "directive_catalog"
require_relative "directive_files"
require_relative "changes"
require_relative "harness_controls/plane"

module Polispec
  class DirectiveInstall
    class Conflict < Error; end
    OPTIONS = %w[harness scope project delivery directives].freeze
    DELIVERY = %w[auto prose hooks both].freeze
    USAGE = "polispec install --directives OPCODE[,OPCODE...]|all --harness claude|codex --delivery auto|prose|hooks|both [--scope project|user] [--project ID|DIR] [--dry-run] [--json]"

    def initialize(web: false, remove: false, catalog: nil)
      @ledger = Ledger.load
      @catalog = catalog || DirectiveCatalog.new
      @explicit_catalog = catalog
      @web = web
      @remove = remove
    end

    def choices
      projects = @ledger.projects.reject { |p| p.status == "retired" }.map(&:id)
      current = @ledger.project_for(Dir.pwd)&.id
      { "source" => @catalog.source, "projects" => projects, "project" => projects.include?(current) ? current : nil,
        "harnesses" => NativeInstall::HARNESSES.to_h { |h| [h, @catalog.list(h)] } }
    end

    def run(options, apply: false, confirm: nil)
      validate(options)
      @harness = options.fetch("harness")
      @scope = options.fetch("scope", "project")
      @delivery = options.fetch("delivery")
      @root = target(options["project"])
      @ids = selection(options.fetch("directives"))
      lock = @scope == "user" ? File.dirname(@root) : @root
      File.open(lock, File::RDONLY) do |dir|
        raise Conflict, "another installation is in progress" unless dir.flock((apply ? File::LOCK_EX : File::LOCK_SH) | File::LOCK_NB)
        raise Conflict, "directory changed" unless dir.stat.directory? && File.identical?(dir, lock)
        identity = File.stat(@root) if File.directory?(@root)
        files = DirectiveFiles.new(@root, @harness, @remove)
        result = plan(files)
        result["command"] = command(options)
        token = Digest::SHA256.hexdigest(JSON.generate([result, files.fingerprint, dir.stat.dev, dir.stat.ino, identity&.dev, identity&.ino]))
        result["digest"] = token
        if @web && apply && confirm != token
          raise Conflict, "preview changed, review the current files before installing"
        end
        write(files, result) if apply && !result["changes"].empty?
        result.merge("applied" => apply)
      end
    rescue SystemCallError, IOError => e
      raise Error, "cannot access the directive target (#{e.class}). Check ownership, symlinks, and permissions."
    end

    private

    def write(files, result)
      require_relative "host_backup"
      kind = @remove ? "uninstall" : "install"
      HostBackup.around(kind, "directives #{@harness} #{@scope}", repos: @scope == "project" ? [@root] : []) do
        before = Changes.epoch
        files.apply
        Changes.record(kind: kind, subject: { "harness" => @harness, "scope" => @scope },
                       epoch_before: before, details: result.slice("delivery", "opcodes", "changes"))
      end
    end

    def validate(options)
      raise Error, "invalid installation parameters" unless options.is_a?(Hash) && (options.keys - OPTIONS).empty?
      raise Error, "choose a harness" unless NativeInstall::HARNESSES.include?(options["harness"])
      raise Error, "choose project or user scope" unless NativeInstall::SCOPES.include?(options.fetch("scope", "project"))
      raise Error, "choose auto, prose, hooks, or both" unless DELIVERY.include?(options["delivery"])
      raise Error, "select directives" unless options.key?("directives")
      raise Error, "omit project for user scope" if options["scope"] == "user" && options.key?("project")
      raise Error, "sealed authority is broken" if HarnessControls::Plane.resolve["status"] == "broken"
    end

    def target(name)
      if @scope == "user"
        home = @catalog.harness_home(@harness)
        raise Error, "unsafe harness directory" if home == "/" || File.symlink?(home) || (File.exist?(home) && !File.directory?(home))
        return File.join(File.realpath(File.dirname(home)), File.basename(home))
      end
      name ||= Dir.pwd unless @web
      raise Error, "choose a project" unless name.is_a?(String) && name.bytesize.between?(1, 4096) && !name.match?(/[[:cntrl:]]/)
      project = @ledger.project(name)
      raise Error, "unknown project" if (@web && !project) || project&.status == "retired"
      path = File.expand_path(project ? project.repo : name)
      root = File.realpath(path)
      raise Error, "choose a development project directory" if root == "/" || root == Dir.home || !File.directory?(root)
      raise Error, "environment checkouts cannot be modified" if @ledger.locate(root)&.kind == :env_checkout
      raise Error, "project directory changed" if @web && (root != path || @ledger.project_for(root)&.id != name)
      root
    end

    def selection(input)
      available = @catalog.list(@harness).map { |r| r.fetch("opcode") }
      ids = input == "all" ? available : input
      unless ids.is_a?(Array) && ids.length.between?(1, DirectiveCatalog::LIMIT) &&
             ids.all? { |id| id.is_a?(String) && id.bytesize <= 32 && available.include?(id) }
        raise Error, "unknown or incompatible opcode, see install --list-directives"
      end
      ids.uniq.sort
    end

    def plan(files)
      entries = {}
      bindings = {}
      outcomes = {}
      warnings = []
      catalog = @catalog.list(@harness).to_h { |item| [item["opcode"], item] }
      @ids.each do |id|
        item = catalog.fetch(id)
        intent = @delivery == "auto" ? item["delivery"] : @delivery
        fallback = intent == "hook" && item["status"] != "verified"
        if %w[prose both].include?(intent) || fallback || (@remove && @delivery == "auto")
          entries[id] = @catalog.rows.fetch(id).fetch(:body)
        end
        warnings << "#{id}: keeping guidance until a matching probe passes" if fallback && !@remove
        unless intent == "prose"
          route = @catalog.binding_for(id, @harness)
          if !@remove && %w[verified configured].include?(item["status"]) && !(item["managed"] && @scope == "user")
            warnings << "#{id}: using existing #{item['status']} harness route"
          elsif route
            bindings[id] = route
          else
            warnings << "#{id}: #{item['standalone']}"
          end
        end
        outcomes[id] = if fallback
                         "fallback"
                       elsif entries.key?(id)
                         bindings.key?(id) ? "both" : "prose"
                       elsif bindings.key?(id)
                         "hook"
                       else
                         "skipped"
                       end
      end
      unless entries.empty?
        name = @harness == "claude" ? "CLAUDE.md" : "AGENTS.md"
        files.prose(File.join(@root, name), entries)
      end
      if @delivery != "prose"
        if @delivery == "hooks" && bindings.empty? && !@ids.any? { |id| %w[verified configured].include?(catalog[id]["status"]) }
          raise Error, "no compatible hooks for this selection"
        end
        unless bindings.empty?
          path = NativeInstall.target_file(@harness, @scope, @root)
          path = File.join(@root, File.basename(path)) if @scope == "user"
          if !@remove && bindings.values.any? { |_, _, cmd| cmd.include?(NativeInstall::HOOK_MARKER) }
            if @harness == "claude"
              files.check_plugin(File.join(Stewardship.claude_home, "settings.json")) if @scope == "project"
              files.check_plugin(path)
            else
              NativeInstall.double_guard_codex(false)
            end
          end
          files.hooks(path, bindings)
          warnings << NativeInstall::TRUST_NOTE if @harness == "codex" && !@remove
        end
      end
      { "scope" => @scope, "harness" => @harness, "delivery" => @delivery, "opcodes" => @ids,
        "target" => @root, "changes" => files.changes, "warnings" => warnings, "outcomes" => outcomes,
        "hooks" => bindings.keys.group_by { |id| bindings.fetch(id) }.map do |(event, matcher, cmd), ids|
          { "opcode" => ids.join(","), "event" => event, "matcher" => matcher, "command" => cmd }
        end }
    end

    def command(options)
      args = ["polispec", @remove ? "uninstall" : "install", "--directives", @ids.join(","), "--harness", @harness, "--delivery", @delivery, "--scope", @scope]
      args += ["--project", options["project"] || @root] if @scope == "project"
      if @explicit_catalog
        args.insert(1, "directives")
        args += ["--catalog", @catalog.folder || "builtin"]
      end
      Shellwords.join(args)
    end

    public

    def cli(args, out: $stdout)
      queue = args.dup
      json = queue.delete("--json")
      preview = queue.delete("--dry-run")
      if queue == ["--list-directives"]
        report = choices
        if json
          out.puts JSON.generate(report)
        else
          report["harnesses"].each do |h, items|
            items.each do |row|
              out.puts [h, row["opcode"], row["delivery"], row["mode"] || "-", row["status"], row["route"] || "-", row["rule"]].join("  ")
              next if row["delivery"] == "prose"
              evidence = row["status"] == "verified" ? "Probe passed" : "Unverified"
              detail = row["detail"] unless row["detail"] == row["route"]
              out.puts "  #{[evidence, detail, row['standalone']].compact.uniq.join(' · ')}"
            end
          end
        end
        return 0
      end
      options = {}
      until queue.empty?
        flag = queue.shift
        key = flag.delete_prefix("--")
        value = queue.shift
        unless flag.start_with?("--") && OPTIONS.include?(key) && !options.key?(key) && value && !value.start_with?("--")
          raise Error, USAGE
        end
        options[key] = key == "directives" && value != "all" ? value.split(",", -1).map(&:upcase) : value
      end
      report = run(options, apply: !preview)
      if json
        out.puts JSON.generate(report)
      else
        out.puts "#{preview ? 'Preview' : 'Complete'}: #{report.fetch('command')}"
        report["changes"].each { |change| out.puts "#{change['action']} #{change['path']}" }
        report["hooks"].each { |hook| out.puts "#{hook['opcode']} #{hook['event']} #{hook['command']}" }
        out.puts report["warnings"]
        out.puts "No changes" if report["changes"].empty?
      end
      0
    end
  end
end
