# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../directive_install"

module Polispec
  class DirectivesCommand
    USAGE = <<~TEXT
      polispec directives [list|doctor|probe] [OPCODES] [--harness claude|codex|all] [--verbose] [--problems]
      polispec directives install|uninstall OPCODES|all --harness claude|codex [--delivery auto|prose|hooks|both] [--scope project|user] [--project ID|DIR] [--dry-run]
      All commands accept --catalog DIR|builtin and --json. Separate opcodes with commas.
      Probe refreshes the entire operator report. Filters apply to the output.
    TEXT
    TIMEOUT = 90

    def initialize(out: $stdout, err: $stderr)
      @out = out
      @err = err
    end

    def run(args)
      args = args.dup
      return @out.puts(USAGE) || 0 if args.include?("--help")
      @json = args.delete("--json")
      @action = args.empty? || args.first.start_with?("-") ? "list" : args.shift
      selection = option(args, "--catalog")
      catalog = DirectiveCatalog.resolve(selection)
      return change(args, catalog) if %w[install uninstall].include?(@action)
      raise Error, USAGE unless %w[list doctor probe].include?(@action)
      @details = args.delete("--details") || args.delete("--verbose")
      @problems = args.delete("--problems") || @action == "doctor"
      harness = option(args, "--harness") || "all"
      @names = NativeInstall::HARNESSES.select { |h| harness == "all" || h == harness }
      raise Error, USAGE if @names.empty? || args.size > 1
      @ids = args.first&.upcase&.split(",", -1) unless args.empty? || args.first == "all"
      rows = collect(catalog)
      if @action == "probe"
        refresh(catalog.folder)
        rows = collect(DirectiveCatalog.resolve(selection))
      end
      report(rows, catalog.source)
    rescue Error, SystemCallError, IOError => e
      @json ? @out.puts(JSON.generate("error" => e.message)) : @err.puts("polispec: #{e.message}")
      2
    end

    private

    def option(args, key)
      i = args.index(key)
      return unless i
      raise Error, USAGE if args.count(key) != 1 || !args[i + 1] || args[i + 1].start_with?("-")
      args.slice!(i, 2).last
    end

    def change(args, catalog)
      args.unshift("--directives") if args.first && !args.first.start_with?("-")
      raise Error, USAGE unless args.include?("--directives")
      args.push("--delivery", "auto") unless args.include?("--delivery")
      args << "--json" if @json
      DirectiveInstall.new(remove: @action == "uninstall", catalog: catalog).cli(args, out: @out)
    end

    def refresh(folder)
      raise Error, "probe requires an operator catalog" unless folder
      folder = File.realpath(folder)
      provider = File.join(Dir.home, ".local/libexec/polispec/directives")
      stat = File.lstat(provider) if File.exist?(provider)
      unless stat&.file? && stat.owned? && stat.executable? && (stat.mode & 0o022).zero?
        raise Error, "install a private, owner-controlled probe provider at #{provider}"
      end
      path = DirectiveEvidence.path(folder)
      previous = File.lstat(path).ino if File.exist?(path)
      pid = Process.spawn(provider, folder, chdir: Dir.home, in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true)
      waiter = Process.detach(pid)
      unless waiter.join(TIMEOUT)
        Process.kill("KILL", -pid)
        waiter.join(2)
        raise Error, "probe provider timed out"
      end
      unless [0, 1].include?(waiter.value.exitstatus) && File.file?(path) && File.lstat(path).ino != previous
        raise Error, "provider did not publish new evidence for this catalog"
      end
    end

    def collect(catalog)
      rows = {}
      @names.each do |name|
        catalog.list(name).each do |entry|
          id = entry.fetch("opcode")
          next if @ids && !@ids.include?(id)
          row = rows[id] ||= entry.slice("opcode", "rule", "mode", "delivery").merge("harnesses" => {})
          row["harnesses"][name] = entry.except("opcode", "rule", "mode", "delivery")
        end
      end
      raise Error, "unknown opcode or unavailable harness selection" if rows.empty? || (@ids && !(@ids - rows.keys).empty?)
      rows.sort.to_h.values
    end

    def report(rows, source)
      hooks = rows.reject { |r| r["delivery"] == "prose" }
      routes = hooks.flat_map { |r| r["harnesses"].values }
      problems = hooks.select { |r| r["harnesses"].values.any? { |v| v["status"] != "verified" || v["permission_warning"] } }
      summary = { "total" => rows.size, "delivery" => rows.map { |r| r["delivery"] }.tally,
                  "routes" => routes.size, "verified" => routes.count { |r| r["status"] == "verified" },
                  "permission_warnings" => routes.count { |r| r["permission_warning"] }, "problems" => problems.size }
      shown = @problems ? problems : rows
      if @json
        @out.puts JSON.generate(source: source, summary: summary, directives: shown)
      else
        render(shown, source, summary)
      end
      @action != "list" && !problems.empty? ? 1 : 0
    end

    def render(rows, source, summary)
      both, prose, hook = summary["delivery"].values_at("both", "prose", "hook").map(&:to_i)
      noun = summary["total"] == 1 ? "directive" : "directives"
      @out.puts "#{summary['total']} #{noun} (#{source}) · #{both} both · #{prose} prose · #{hook} hook-only"
      @out.puts "#{summary['verified']}/#{summary['routes']} hook routes verified · permission warnings #{summary['permission_warnings']} · directives needing attention #{summary['problems']}"
      return if rows.empty?
      table = rows.map do |r|
        cells = @names.map do |h|
          route = r["harnesses"][h]
          next "-" unless route
          next "prose" if r["delivery"] == "prose"
          label = route["status"] == "supported" ? "available" : route["status"]
          route["permission_warning"] ? "#{label}!" : label
        end
        [r["opcode"], r["delivery"], r["mode"] || "-", *cells]
      end
      table.unshift(["OPCODE", "DELIVERY", "MODE", *@names.map(&:upcase)])
      widths = table.transpose.map { |col| col.map(&:size).max }
      table.each_with_index do |cells, i|
        @out.puts cells.each_with_index.map { |cell, j| cell.ljust(widths[j]) }.join("  ").rstrip
        next if i.zero?
        row = rows[i - 1]
        @out.puts "  #{row['rule']}" if @details
        next unless @details || @action == "doctor"
        row["harnesses"].each do |name, route|
          next if row["delivery"] == "prose"
          text = route.values_at("route", "detail", "standalone").compact.uniq.join(" · ")
          @out.puts "  #{name}  #{text}"
        end
      end
      @out.puts "! Check script ownership and execute permission. Remove group and other write access." if summary["permission_warnings"].positive?
      @out.puts "Available means installable. Only verified routes passed a probe." if table.flatten.include?("available")
      if @action == "doctor" && summary["problems"].positive?
        @out.puts source == "operator" ? "Run polispec directives probe to refresh behavioral evidence." : "Behavioral probes require an operator catalog."
      end
    end
  end
end

Polispec::CLI.register("directives", Polispec::DirectivesCommand, summary: "list, diagnose, probe, install, or remove agent guidance and hooks")
