#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require "json"
require_relative "../native_install"
require_relative "../changes"
require_relative "../directive_install"
require_relative "../exfil"
require_relative "../exfil/classifier"
require_relative "../wall"

module Polispec
  class InstallCommand
    USAGE = "usage: polispec install --harness claude|codex|all [--scope user|project] [--project <dir>] [--force] [--dry-run] [--json] [--classifier none|command|<id>] [--classifier-command ARGV]"
    VERB = "install"
    CLASSIFIER_ID = /\A[a-z0-9][a-z0-9_-]{0,63}\z/.freeze

    def self.run(args)
      new.run(args)
    end

    def run(args)
      if args == ["--help"] || args == ["-h"]
        puts self.class::USAGE, DirectiveInstall::USAGE.sub("polispec install", "polispec #{self.class::VERB}"), "polispec install --list-directives [--json]"
        return 0
      end
      if args.include?("--directives") || args.include?("--delivery") || args.include?("--list-directives")
        return DirectiveInstall.new(remove: self.class::VERB == "uninstall").cli(args)
      end
      options = parse(args)
      return usage unless options

      plans = []
      status = 0
      before = options[:dry_run] ? nil : Changes.epoch
      options[:harnesses].each do |harness|
        begin
          plans << perform(harness, options)
          record_change(plans.last, before) unless options[:dry_run] || plans.last.changes.empty?
        rescue Polispec::Error => e
          warn "polispec: #{e.message}"
          status = 1
        end
      end
      options[:json] ? puts(JSON.generate(plans.map(&:to_h))) : plans.each { |plan| report(plan, options[:dry_run]) }
      codex_deny(options) if status.zero? && options[:harnesses].include?("codex")
      choose_classifier(options) if self.class::VERB == "install" && status.zero?
      status
    end

    private

    def codex_deny(options)
      return unless Wall.native_codex?("codex")

      require_relative "../wall/codex_profile"
      out = options[:json] ? $stderr : $stdout
      if self.class::VERB == "uninstall"
        Wall::CodexProfile.offer(dry_run: options[:dry_run], out: out, wanted: [])
      else
        Wall::CodexProfile.offer(dry_run: options[:dry_run], out: out)
      end
    rescue Polispec::Error, SystemCallError => error
      warn "polispec: the Codex permission profile could not be checked: #{error.message}"
    end

    def record_change(plan, before)
      Changes.record(kind: "install", subject: { "harness" => plan.harness, "scope" => plan.scope }, epoch_before: before)
    end

    def perform(harness, options)
      Trace.step("#{self.class::VERB} #{harness}", scope: options[:scope], project: Trace.on? ? Trace.path(options[:project]) : nil, force: options[:force], dry_run: options[:dry_run]) do
        NativeInstall.install(harness, scope: options[:scope], project: options[:project], force: options[:force], dry_run: options[:dry_run])
      end
    end

    def parse(args)
      options = { harness: nil, scope: "user", project: Dir.pwd, force: false, dry_run: false, json: false, classifier: nil, command: nil }
      queue = args.dup
      until queue.empty?
        arg = queue.shift
        case arg
        when "--harness" then options[:harness] = queue.shift
        when "--scope" then options[:scope] = queue.shift
        when "--project" then options[:project] = queue.shift
        when "--force" then options[:force] = true
        when "--dry-run" then options[:dry_run] = true
        when "--json" then options[:json] = true
        when "--classifier" then options[:classifier] = queue.shift.to_s
        when "--classifier-command" then options[:command] = queue.shift.to_s
        else
          warn "polispec: unknown argument #{arg}"
          return nil
        end
      end
      return nil unless valid?(options)

      options[:harnesses] = options[:harness] == "all" ? NativeInstall::HARNESSES : [options[:harness]]
      options
    end

    def classifier_valid?(options)
      given = options[:classifier]
      return true if given.nil? && options[:command].nil?

      if self.class::VERB != "install"
        warn "polispec: --classifier and --classifier-command belong to install"
        return false
      end
      return true if given.to_s.match?(CLASSIFIER_ID) && (options[:command].nil? || (given == Exfil::Classifier::COMMAND && !options[:command].strip.empty?))

      warn "polispec: --classifier takes none, command, or an extension id, and --classifier-command goes with --classifier command"
      false
    end

    def choose_classifier(options)
      return if options[:dry_run] || !Exfil.enabled?

      if options[:classifier]
        store_classifier(options, options[:classifier], options[:command])
      elsif Engine::Settings.lookup(Exfil::CLASSIFIER_KEY).to_s.strip.empty?
        ask_classifier(options)
      end
    end

    def ask_classifier(options)
      if NativeSettings.sealed?
        say(options, "exfil classifier: heuristics only; nothing written, because this host is sealed and the operator must seal #{Exfil::CLASSIFIER_KEY}")
      elsif options[:json] || !($stdin.tty? && $stdout.tty?)
        say(options, "exfil classifier: heuristics only; change it with `polispec settings set #{Exfil::CLASSIFIER_KEY} <command|extension id>`")
      else
        extensions = Exfil::Classifier.extensions
        choices = [Exfil::Classifier::NONE, Exfil::Classifier::COMMAND] + extensions
        puts "A second classifier for what agents read. The built-in heuristics always run."
        puts "  1) heuristics only (default)"
        puts "  2) a local model command"
        extensions.each_with_index { |id, index| puts "  #{index + 3}) the rplugin extension #{id}" }
        print "Choice [1]: "
        number = $stdin.gets.to_s.strip
        chosen = number.match?(/\A[1-9]\d?\z/) ? choices[number.to_i - 1] : Exfil::Classifier::NONE
        command = nil
        if chosen == Exfil::Classifier::COMMAND
          print "Command and arguments (it reads a JSON request on stdin and prints the answer): "
          command = $stdin.gets.to_s.strip
          chosen = Exfil::Classifier::NONE if command.empty?
        end
        store_classifier(options, chosen || Exfil::Classifier::NONE, command)
      end
    end

    def store_classifier(options, chosen, command)
      if NativeSettings.sealed?
        say(options, "exfil classifier: nothing written; this host is sealed, so the operator must seal #{Exfil::CLASSIFIER_KEY}=#{chosen}")
        return
      end

      data = NativeSettings.read
      if chosen == Exfil::Classifier::COMMAND && command.to_s.empty? && data[Exfil::COMMAND_KEY].to_s.empty?
        warn "polispec: exfil classifier not set; --classifier command needs --classifier-command"
        return
      end

      before = Changes.epoch
      data[Exfil::CLASSIFIER_KEY] = chosen
      data[Exfil::COMMAND_KEY] = command unless command.to_s.empty?
      NativeSettings.write(data)
      Changes.record(kind: "settings.set", subject: { "key" => Exfil::CLASSIFIER_KEY }, epoch_before: before)
      say(options, "exfil classifier: #{chosen == Exfil::Classifier::NONE ? 'heuristics only' : chosen}")
    rescue Polispec::Error, SystemCallError => error
      warn "polispec: exfil classifier not set (#{error.class})"
    end

    def say(options, line)
      options[:json] ? warn(line) : puts(line)
    end

    def valid?(options)
      return false unless classifier_valid?(options)

      unless (NativeInstall::HARNESSES + ["all"]).include?(options[:harness])
        warn "polispec: --harness claude|codex|all is required"
        return false
      end
      unless NativeInstall::SCOPES.include?(options[:scope])
        warn "polispec: --scope must be user or project"
        return false
      end
      return true unless options[:project].to_s.empty?

      warn "polispec: --project needs a directory"
      false
    end

    def report(plan, dry_run)
      puts "#{dry_run ? 'dry run: ' : ''}#{self.class::VERB} #{plan.harness} (#{plan.scope}) -> #{plan.target}"
      plan.changes.each { |change| puts "  #{change['action']}  #{change['file']}" }
      puts "  no changes" if plan.changes.empty?
      if dry_run && plan.preview
        puts "--- before"
        plan.preview["before"].each_line { |line| puts "- #{line.chomp}" }
        puts "+++ after"
        plan.preview["after"].each_line { |line| puts "+ #{line.chomp}" }
      end
      plan.messages.each { |message| puts message }
    end

    def usage
      warn USAGE
      2
    end
  end
end

Polispec::CLI.register("install", Polispec::InstallCommand, summary: "wire the guard hooks, skill and rules into Claude Code or Codex without rplugin")
