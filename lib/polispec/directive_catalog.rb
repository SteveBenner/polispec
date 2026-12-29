# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "shellwords"
require_relative "native_install"

module Polispec
  class DirectiveCatalog
    ID = /\A[A-Z][A-Z0-9_]{1,31}\z/
    LIMIT = 256
    EVENTS = %w[PreToolUse PostToolUse Stop SessionStart SubagentStart SubagentStop SessionEnd].freeze
    BUILTINS = {
      "POLISPEC" => ["polispec.md", "Apply project policy to tool calls.", "PreToolUse * pretool"],
      "STEWARDSHIP" => ["polispec-stewardship.md", "Load policy context when starting a session.", "SessionStart * session"]
    }.freeze

    attr_reader :rows, :source

    def initialize
      folder = ENV["POLISPEC_DIRECTIVES"]
      @source = folder ? "operator" : "built-in"
      @rows = folder ? custom(folder) : builtins
    rescue SystemCallError => e
      raise Error, "cannot read directive catalog (#{e.class})"
    end

    def list(harness)
      @rows.filter_map do |id, row|
        next unless row[:harnesses].include?(harness)

        hook = binding_for(id, harness)
        { "opcode" => id, "rule" => row[:rule], "hook" => hook && hook.first(2).join(" ") }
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
        raise Error, "missing guard executable" unless File.executable?(guard)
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

    def builtins
      BUILTINS.to_h do |id, (name, rule, route)|
        body = read(File.join(ROOT, "rules", name))
        [id, { rule: rule, body: body, harnesses: NativeInstall::HARNESSES,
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
        header, _, body = read(path).partition("\n---\n")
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
        pointer = "Read `$POLISPEC_DIRECTIVES/#{name}` when applicable. Honor its harness, model, and environment restrictions."
        rows[id] = { rule: rule, harnesses: harnesses, routes: routes, body: [summary, pointer].join("\n") }
      end
      raise Error, "empty directive catalog" if rows.empty?
      rows.sort.to_h
    end
  end
end
