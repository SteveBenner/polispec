# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "shellwords"
require_relative "native_install"
require_relative "directive_evidence"
require_relative "directive_files"

module Polispec
  class DirectiveCatalog
    ID = /\A[A-Z][A-Z0-9_]{1,31}\z/
    LIMIT = 256
    EVENTS = %w[PreToolUse PostToolUse Stop SessionStart SubagentStart SubagentStop SessionEnd].freeze
    BUILTINS = {
      "POLISPEC" => ["polispec.md", "Apply project policy to tool calls.", "PreToolUse * pretool"],
      "STEWARDSHIP" => ["polispec-stewardship.md", "Load policy context when starting a session.", "SessionStart * session"]
    }.freeze

    attr_reader :rows, :source, :folder

    def self.configured_folder
      ENV["POLISPEC_DIRECTIVES"]
    end

    def self.resolve(selection)
      default = File.join(Dir.home, ".ai/directives")
      folder = selection || configured_folder || (default if File.directory?(default))
      return new(nil) if selection == "builtin" || !folder
      raise Error, "invalid catalog path" if folder.empty? || folder.match?(/[`[:cntrl:]]/)
      new(selection ? File.expand_path(folder) : folder, local: true)
    end

    def initialize(folder = self.class.configured_folder, local: false)
      @local = local
      @source = folder ? "operator" : "built-in"
      @rows = folder ? custom(folder) : builtins
      @folder = folder
      @evidence = DirectiveEvidence.new(folder)
      @settings = {}
    rescue SystemCallError => e
      raise Error, "cannot read directive catalog (#{e.class})"
    end

    def list(harness)
      @rows.filter_map do |id, row|
        next unless row[:harnesses].include?(harness)

        hook = binding_for(id, harness)
        route = row[:routes][harness]
        home = harness_home(harness)
        path = File.join(home, harness == "claude" ? "settings.json" : "config.toml")
        state, detail = capability(row, route, hook, home)
        evidence = @evidence.lookup(harness, id, row, path) unless row[:delivery] == "prose"
        managed = !!(hook && configured?(path, harness, id, hook))
        if !evidence && managed
          evidence = ["configured", "Managed user hook present. Harness trust is separate."]
        end
        status, reason = evidence || [state, detail]
        { "opcode" => id, "rule" => row[:rule], "hook" => hook && hook.first(2).join(" "),
          "delivery" => row[:delivery], "mode" => row[:mode], "route" => route, "probe" => row[:probe],
          "status" => status, "detail" => reason, "standalone" => detail, "managed" => managed,
          "permission_warning" => state == "installed" }
      end
    end

    def binding_for(id, harness)
      route = @rows.fetch(id)[:routes][harness]
      return unless route

      event, matcher, handler, *args = route.split
      return unless EVENTS.include?(event) && matcher&.match?(/\A(?:\*|[a-zA-Z0-9_|-]+)\z/) && handler

      mode =
        case handler
        when "plugin:polispec" then args.first if args.length == 1
        when "bridge:polispec-guard.sh" then "pretool"
        when "bridge:code-hook", "polispec-guard" then "code-stop" if event == "Stop" && %w[stop code-stop].include?(args.first)
        when "pretool", "session" then handler if args.empty?
        end
      if mode && { "pretool" => "PreToolUse", "session" => "SessionStart", "code-stop" => "Stop" }[mode] == event
        guard = File.join(NativeInstall.wired_root, "bin", "polispec-guard")
        return unless File.executable?(guard)
        flag = harness == "claude" ? "claude-code" : harness
        return [event, matcher, Shellwords.join([guard, mode, "--harness", flag])]
      end
      return unless handler.match?(/\A[a-zA-Z0-9_-]+\.sh\z/) && args.all? { |a| a.match?(/\A[a-zA-Z0-9_-]+\z/) }

      script = File.join(harness_home(harness), "hooks", handler)
      return unless File.file?(script) && File.executable?(script) && trusted?(script)

      [event, matcher, Shellwords.join([File.realpath(script), *args])]
    end

    def harness_home(harness)
      harness == "claude" ? Stewardship.claude_home : NativeInstall.codex_home
    end

    private

    def configured?(path, harness, id, hook)
      return false unless File.file?(path)
      settings = @settings[path] ||= begin
        text = read(File.realpath(path))
        harness == "codex" ? text : JSON.parse(text)
      end
      event, matcher, command = hook
      if harness == "codex"
        _, pattern = DirectiveFiles.codex_block(event, matcher, command)
        return settings.scan(pattern).flatten.any? { |ids| ids.split(",").include?(id) }
      end
      return false unless settings.is_a?(Hash) && settings["hooks"].is_a?(Hash) && !settings["disableAllHooks"]
      Array(settings["hooks"][event]).any? do |group|
        next false unless group.is_a?(Hash) && group["matcher"] == matcher
        NativeInstall.group_hooks(group).any? do |item|
          next false unless item.is_a?(Hash) && item["type"] == "command" && !item["disabled"]
          match = item["command"].to_s.match(/\Aenv POLISPEC_DIRECTIVE=([A-Z0-9_,]+) #{Regexp.escape(command)}\z/)
          match && match[1].split(",").include?(id)
        end
      end
    rescue JSON::ParserError, Error, SystemCallError, IOError
      false
    end

    def capability(row, route, hook, home)
      return ["declared", "Agent guidance"] if row[:delivery] == "prose"
      return ["incompatible", "No route for this harness"] unless route
      return ["supported", "Standalone hook available"] if hook
      handler = route.split[2].to_s
      return ["declared", "Managed by #{handler.split(':').first} adapter"] if handler.include?(":")
      if handler.match?(/\A[\w-]+\.sh\z/)
        path = File.join(home, "hooks", handler)
        return ["missing", "Hook script missing"] unless File.file?(path)
        return ["installed", "Script present, permissions prevent standalone installation"] unless trusted?(path) && File.executable?(path)
      end
      ["incompatible", "Unsupported standalone binding"]
    end

    def builtins
      BUILTINS.to_h do |id, (name, rule, route)|
        body = read(File.join(ROOT, "rules", name))
        [id, { rule: rule, body: body, harnesses: NativeInstall::HARNESSES, delivery: "both",
               mode: route.start_with?("SessionStart") ? "inject" : "guard",
               routes: NativeInstall::HARNESSES.to_h { |h| [h, route] } }]
      end
    end

    def trusted?(path)
      stat = File.stat(path)
      (stat.owned? || stat.uid.zero?) && (stat.mode & 0o022).zero?
    end

    def read(path)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        raise Error, "invalid directive file" unless file.stat.file? && file.size <= 131_072
        text = (file.read(131_073) || +"").force_encoding("UTF-8")
        raise Error, "invalid directive text" unless text.valid_encoding? && text.bytesize <= 131_072 && !text.include?("\0")
        text
      end
    end

    def custom(folder)
      raise Error, "POLISPEC_DIRECTIVES must name an absolute directory" unless folder.start_with?("/") && File.directory?(folder)
      rows = {}
      Dir.each_child(folder) do |name|
        next unless name.end_with?(".md")
        raise Error, "too many directives" if rows.size >= LIMIT
        path = File.join(folder, name)
        markdown = read(path)
        header, _, body = markdown.partition("\n---\n")
        raise Error, "expected Markdown directive front matter" unless header.start_with?("---\n") && !body.strip.empty?
        fields = {}
        header.lines.drop(1).each do |line|
          key, sep, value = line.chomp.partition(": ")
          raise Error, "invalid or duplicate directive field" if sep.empty? || fields.key?(key)
          fields[key] = value.strip
        end
        id = fields["id"].to_s
        rule = fields["rule"].to_s
        raise Error, "invalid directive identity" unless id.match?(ID) && name == "#{id.downcase}.md" && !rows.key?(id)
        raise Error, "invalid rule for #{id}" unless rule.bytesize.between?(1, 1024) && !rule.match?(/[[:cntrl:]]/)
        scope = fields.fetch("harness", "[all]")
        raise Error, "invalid harnesses for #{id}" unless scope.match?(/\A\[[a-z, ]+\]\z/)
        harnesses = scope[1...-1].split(",").map(&:strip)
        harnesses = NativeInstall::HARNESSES if harnesses.include?("all")
        routes = harnesses.to_h { |h| [h, fields["route_#{h}"]] }
        conditions = %w[when unless model env].filter_map { |k| "#{k} #{fields[k]}" if fields[k] && fields[k] != "[all]" }
        summary = ["[#{id}] #{rule}", *conditions].join(" · ")
        location = @local ? folder : "$POLISPEC_DIRECTIVES"
        location = location.sub(/\A#{Regexp.escape(Dir.home)}\//, "~/") if @local
        pointer = "Read `#{location}/#{name}` when applicable. Honor its harness, model, and environment restrictions."
        delivery = fields.fetch("delivery", routes.values.compact.all? { |r| r.start_with?("file ") } ? "prose" : "both")
        mode = fields["mode"]
        raise Error, "invalid delivery for #{id}" unless %w[prose both hook].include?(delivery)
        if mode && !%w[guard capture inject review transform].include?(mode)
          raise Error, "invalid hook mode for #{id}"
        end
        if fields.key?("delivery") && (delivery == "prose" ? mode || routes.values.compact.any? { |r| !r.start_with?("file ") } : !mode || routes.values.compact.empty?)
          raise Error, "inconsistent delivery for #{id}"
        end
        raise Error, "invalid probe for #{id}" if fields["probe"] && !fields["probe"].match?(/\A[\w-]{1,64}\z/)
        rows[id] = { rule: rule, harnesses: harnesses, routes: routes, body: [summary, pointer].join("\n"),
                     delivery: delivery, mode: mode, probe: fields["probe"], digest: Digest::SHA256.hexdigest(markdown) }
      end
      raise Error, "empty directive catalog" if rows.empty?
      rows.sort.to_h
    end
  end
end
