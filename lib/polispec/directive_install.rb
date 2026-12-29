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
    DELIVERY = %w[prose hooks both].freeze
    USAGE = "polispec install --directives OPCODE[,OPCODE...]|all --harness claude|codex --delivery prose|hooks|both [--scope project|user] [--project ID|DIR] [--dry-run] [--json]"

    def initialize(web: false, remove: false)
      @ledger = Ledger.load
      @catalog = DirectiveCatalog.new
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
        if apply && !result["changes"].empty?
          before = Changes.epoch
          files.apply
          Changes.record(kind: @remove ? "uninstall" : "install", subject: { "harness" => @harness, "scope" => @scope },
                         epoch_before: before, details: result.slice("delivery", "opcodes", "changes"))
        end
        result.merge("applied" => apply)
      end
    rescue SystemCallError, IOError => e
      raise Error, "cannot access the directive target (#{e.class}). Check ownership, symlinks, and permissions."
    end

    private

    def validate(options)
      raise Error, "invalid installation parameters" unless options.is_a?(Hash) && (options.keys - OPTIONS).empty?
      raise Error, "choose a harness" unless NativeInstall::HARNESSES.include?(options["harness"])
      raise Error, "choose project or user scope" unless NativeInstall::SCOPES.include?(options.fetch("scope", "project"))
      raise Error, "choose prose, hooks, or both" unless DELIVERY.include?(options["delivery"])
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
      entries = @ids.to_h { |id| [id, @catalog.rows.fetch(id).fetch(:body)] }
      warnings = []
      prose = @delivery != "hooks"
      if prose
        name = @harness == "claude" ? "CLAUDE.md" : "AGENTS.md"
        files.prose(File.join(@root, name), entries)
      end
      bindings = {}
      if @delivery != "prose"
        @ids.each do |id|
          route = @catalog.binding_for(id, @harness)
          if route
            bindings[id] = route
          else
            warnings << "#{id}: no compatible standalone hook for #{@harness}"
          end
        end
        raise Error, "no compatible hooks for this selection" if !prose && bindings.empty?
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
        "target" => @root, "changes" => files.changes, "warnings" => warnings,
        "hooks" => bindings.keys.group_by { |id| bindings.fetch(id) }.map do |(event, matcher, cmd), ids|
          { "opcode" => ids.join(","), "event" => event, "matcher" => matcher, "command" => cmd }
        end }
    end

    def command(options)
      args = ["polispec", @remove ? "uninstall" : "install", "--directives", @ids.join(","), "--harness", @harness, "--delivery", @delivery, "--scope", @scope]
      args += ["--project", options["project"] || @root] if @scope == "project"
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
            items.each { |row| out.puts "#{h} #{row['opcode']} #{row['hook'] || 'prose only'}  #{row['rule']}" }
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
