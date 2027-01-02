#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "timeout"
require_relative "../global_pause"
require_relative "../harness/hermes"
require_relative "../directory_pauses"
require_relative "../harness/antigravity"
require_relative "../harness_controls/plane"
require_relative "../harness_controls/lifecycle"
require_relative "../harness_controls/evaluate"
require_relative "../harness_controls/authorizations"
require_relative "../judgments"
require_relative "../exceptions"
require_relative "../editions"
require_relative "../effect"
require_relative "../sessions"
require_relative "../notice"
require_relative "../rewrite"
require_relative "../ask_log"
require_relative "../ask_first"
require_relative "../fastpath"
require_relative "../no_entry"
require_relative "../protected_state"
require_relative "../shadow"
require_relative "../exfil"
require_relative "../classify/benign"
require_relative "../classify/shapes"
require_relative "../shield/hook_glue"

module Polispec
  module DeferredEvents
    SLOT = :polispec_deferred_events

    class << self
      def state
        Thread.current[SLOT] ||= { active: false, queue: [] }
      end

      def active
        state[:active]
      end

      def active=(value)
        state[:active] = value
      end

      def queue
        state[:queue]
      end
    end

    def emit(type, fields = {})
      return super unless DeferredEvents.active

      DeferredEvents.queue << [type, fields]
      nil
    end
  end
  Events.singleton_class.prepend(DeferredEvents)

  class InputTooLarge < Polispec::Error; end

  class HookCommand
    include Shield::HookGlue
    HARNESSES = %w[claude codex hermes pi deepseek antigravity].freeze
    ADAPTERS = { "claude" => :Claude, "codex" => :Codex, "hermes" => :Hermes, "antigravity" => :Antigravity }.freeze
    SESSION_LIMIT = 1200
    INPUT_LIMIT = 8_388_608
    HOOK_BUDGET = 7.0
    AUTH_MATERIAL_LIMIT = 262_144
    BUSY_REASON = "[POLISPEC internal] guard unavailable: it is busy and did not answer in time. This is not a policy decision. Wait 5 seconds and send the same call again, unchanged. If it fails three times, stop and tell the user."
    FAILED_REASON = "[POLISPEC internal] guard unavailable: it could not start or it failed. This is not a policy decision. Send the same call once more, unchanged. If it fails again, stop and tell the user, who can run polispec doctor."
    OVERSIZE_REASON = "hook input exceeds 8 MiB; call denied. Split the change into smaller calls."
    DENIAL_SHAPES = {
      "claude" => ["{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"%s\"}}\n", 0],
      "codex" => ["{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"%s\"}}\n", 0],
      "hermes" => ["{\"action\":\"block\",\"message\":\"%s\"}\n", 2],
      "antigravity" => ["{\"decision\":\"deny\",\"reason\":\"%s\"}\n", 0],
      "pi" => ["{\"decision\":\"block\",\"reason\":\"%s\"}\n", 0],
      "deepseek" => ["{\"decision\":\"block\",\"reason\":\"%s\"}\n", 0]
    }.freeze
    FIXED_DENIALS = DENIAL_SHAPES.to_h do |harness, (shape, status)|
      texts = { busy: BUSY_REASON, failed: FAILED_REASON, oversize: "[POLISPEC internal] #{OVERSIZE_REASON}" }
      [harness, texts.to_h { |kind, text| [kind, [format(shape, text).freeze, status].freeze] }.freeze]
    end.freeze
    USAGE = "usage: polispec hook pretool|session|posttool|prompt --harness <claude|codex|hermes|pi|deepseek|antigravity>\n       polispec hook git <pre-commit|pre-push|reference-transaction|install|uninstall> [args...]"

    attr_reader :pending_record

    def self.run(args)
      new.run(args)
    end

    def run(args)
      return 0 if GlobalPause.since && !(args.first == "git" && %w[install uninstall].include?(args[1]))

      Judgments.hold_settle!
      sub = args.shift
      return GitHook.run(args) if sub == "git"

      @subcommand = sub
      return posttool(args) if sub == "posttool"
      return shield_prompt(args) if sub == "prompt"

      indexes = args.each_index.select { |index| args[index] == "--harness" }
      named = indexes.map { |index| args[index + 1].to_s }.select { |name| HARNESSES.include?(name) }.uniq
      @native_harness = named.first if named.length == 1
      harness, options = parse_options(args)
      unless %w[pretool session].include?(sub) && HARNESSES.include?(harness) && !$stdin.tty?
        return hard_deny(@native_harness, Polispec::Error.new("invalid hook invocation")) if sub == "pretool" && HARNESSES.include?(@native_harness)
        return usage
      end
      @native_harness = harness
      @deadline = clock + HOOK_BUDGET
      adapter = Harness.const_get(ADAPTERS.fetch(harness, :Generic)).new(harness)
      DeferredEvents.active = true
      PolicySource.memoize { sub == "pretool" ? pretool(adapter, options) : within_budget { session(adapter) } }
    rescue StandardError, ScriptError => error
      hard_deny(@native_harness, error)
    ensure
      flush_events
    end

    def judge_request(mode, harness, raw)
      raise Polispec::Error, "unknown hook mode #{mode}" unless %w[pretool session posttool posttool-closed].include?(mode)
      raise Polispec::Error, "unknown harness #{harness}" unless HARNESSES.include?(harness)
      Judgments.hold_settle!
      @recorder = true
      return after_call(harness, raw) if mode == "posttool"
      return closed_after_call(harness, raw) if mode == "posttool-closed"

      @subcommand = mode
      @native_harness = harness
      @deadline = clock + HOOK_BUDGET
      adapter = Harness.const_get(ADAPTERS.fetch(harness, :Generic)).new(harness)
      DeferredEvents.active = true
      within_budget do
        if mode == "pretool"
          output, status = pretool_result(adapter, { "controls_file" => nil, "controls_project" => nil }, readable_input(raw))
          [status, output.to_s]
        else
          begin
            text, status = session_result(adapter, readable_input(raw))
            [status, text.to_s]
          rescue Errno::EPIPE, IOError, Polispec::Error
            [1, ""]
          end
        end
      end
    rescue Timeout::Error
      rendered_in_time(adapter) || raise
    ensure
      flush_events
    end

    def persist(record)
      DeferredEvents.active = true
      Judgments.persist(record)
    ensure
      @deadline = clock + HOOK_BUDGET
      flush_events
    end

    private

    def rendered_in_time(adapter)
      return nil unless @recorder && @rendered

      record_judgment(adapter, @input, @started, @rendered.first) unless @pending_record
      [adapter.exit_status.to_i, @rendered.first.to_s]
    end

    def usage
      warn USAGE
      1
    end

    public

    def explain(harness, raw, options = {})
      raise Polispec::Error, "unknown harness #{harness}" unless HARNESSES.include?(harness)
      @explain = true
      @subcommand = "pretool"
      @deadline = clock + HOOK_BUDGET
      DeferredEvents.active = true
      klass = Harness.const_get(ADAPTERS.fetch(harness, :Generic))
      adapter = Class.new(klass) { def ask?; true; end }.new(harness)
      within_budget do
        PolicySource.memoize do
          input = adapter.parse(raw)
          @input = input
          @diagnostic_read = diagnostic_input?(adapter, input)
          @judged = { "targets" => [], "raw" => nil, "control" => nil, "fastpath_key" => nil, "governed" => false, "mode" => nil, "verdict" => nil, "error" => nil }
          @explain_state = nil
          judge(adapter, input, { "controls_file" => options["controls_file"], "controls_project" => options["controls_project"] })
          raise Polispec::Error, "judgment failed: #{@judged['error']}" if @judged["error"]
          explained(input)
        end
      end
    ensure
      DeferredEvents.queue.clear
      DeferredEvents.active = false
      @explain = false
    end

    private

    def explained(input)
      verdict = @judged["verdict"]
      state = @explain_state || { "actions" => [], "documents" => [] }
      trusted = state["ledger"] ? trusted_declaration(state["ledger"], state["cwd"], state["baseline"], input) : nil
      {
        "verdict" => verdict ? verdict.level.to_s : "allow"
      }.merge(Shield::Notices.field(@judged["standing"])).merge(
        "rule_id" => verdict ? verdict.rule_id : nil,
        "reason" => verdict ? verdict.reason : nil,
        "governed" => @judged["governed"] == true,
        "control" => @judged["control"] && { "verdict" => @judged["control"]["verdict"], "ask_ids" => @judged["control"]["ask_ids"] },
        "actions" => Array(state["actions"]).map do |action|
          declared = nil
          if action.action_class == "mcp.call"
            declared = HarnessControls::Evaluate.declared_action?(state["documents"], action, input, state["control_context"] || { "actions" => state["actions"] }, protected_only: true)
            declared ||= trusted ? trusted.call(action) == true : false
          end
          { "class" => action.action_class, "server" => action.env_hint["server"], "operation" => action.env_hint["operation"], "declared" => declared }
        end
      )
    end

    def flush_events
      return DeferredEvents.queue.clear if @explain
      return keep_events if @recorder
      queue = DeferredEvents.queue.dup
      DeferredEvents.queue.clear
      DeferredEvents.active = false
      return if queue.empty?
      remaining = remaining_budget
      return unless remaining.positive?
      Timeout.timeout(remaining) do
        $stdout.flush
        detached(queue)
      end
    rescue StandardError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      nil
    end

    def keep_events
      queue = DeferredEvents.queue.dup
      DeferredEvents.queue.clear
      DeferredEvents.active = false
      return if queue.empty?

      @pending_record ||= spool_record(nil, nil)
      @pending_record["events"].concat(queue)
      nil
    end

    def spool_record(body, ask)
      { "schema" => Judgments::Spool::SCHEMA, "body" => body, "events" => [], "ask" => ask }
    end

    def detached(queue)
      return false unless Process.respond_to?(:fork)

      pid = fork do
        begin
          $stdin.reopen(File::NULL)
          $stdout.reopen(File::NULL, "w")
          $stderr.reopen(File::NULL, "w")
          Process.setsid
          emit_all(queue)
        ensure
          exit!(0)
        end
      end
      Process.detach(pid) if pid
      !pid.nil?
    rescue NotImplementedError, SystemCallError
      false
    end

    def emit_all(queue)
      queue.each { |type, fields| Events.emit(type, fields) }
    end

    def parse_options(args)
      values = { "controls_file" => nil, "controls_project" => nil }
      list = args.dup
      harness = nil
      until list.empty?
        flag = list.shift
        value = list.shift
        return [nil, values] unless %w[--harness --controls-file --controls-project].include?(flag) && value && !value.start_with?("--")
        key = flag.delete_prefix("--").tr("-", "_")
        return [nil, values] if key == "harness" ? harness : values[key]
        if key == "harness"
          harness = value
        else
          return [nil, values] unless value.start_with?("/") && !value.include?("\0")
          values[key] = File.expand_path(value)
        end
      end
      return [nil, values] if values["controls_project"] && !values["controls_file"]
      [harness, values]
    end

    def clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def remaining_budget
      return 0.0 unless @deadline
      [@deadline - clock, 0.0].max
    end

    def within_budget(&block)
      remaining = remaining_budget
      raise Timeout::Error, "hook budget exhausted" unless remaining.positive?
      Timeout.timeout(remaining, &block)
    end

    def pretool(adapter, options)
      within_budget do
        output, status = pretool_result(adapter, options, bounded_input)
        $stdout.write(output) if output
        status
      end
    end

    def pretool_result(adapter, options, raw)
      started = clock
      @started = started
      input = adapter.parse(raw)
      @input = input
      @raw_input = raw
      @diagnostic_read = diagnostic_input?(adapter, input)
      output = decide(adapter, input, started, options)
      Shadow.handoff(harness: adapter.name, raw: raw, entry: @judgment, verdict: @judged && @judged["verdict"]) unless @exfil && @exfil.verdict
      [output, adapter.exit_status.to_i]
    end

    def decide(adapter, input, started, options)
      @judged = { "targets" => [], "raw" => nil, "control" => nil, "fastpath_key" => nil, "governed" => false, "mode" => nil, "verdict" => nil, "error" => nil }
      @rule_lifts = []
      Shield.unseal
      @exfil = exfil_check(adapter, input)
      output = judge(adapter, input, options)
      output = exfil_compose(adapter, input, output)
      output = walled(adapter, input, output)
      output = noticed(adapter, input, output)
      @rendered = [output]
      @recorder = false if @recorder && shadowed?
      @judgment = record_judgment(adapter, input, started, output)
      note_ask(input)
      output
    end

    def shadowed?
      ENV["POLISPEC_SHADOW"] != Shadow::OFF && File.file?(Shadow.config_path)
    end

    def keep_record
      return Judgments.record { yield } unless @recorder

      body = Judgments.body(yield)
      @pending_record = spool_record(body, pending_ask(body))
      nil
    rescue StandardError => error
      Judgments.unrecorded(error)
    end

    def pending_ask(body)
      outcome = body["outcome"]
      return nil unless outcome["rendered"] == "ask" || outcome["allow_once_id"]

      project, tier = AskLog.placement(body, @ledger, working_directory(@input))
      { "tool_use_id" => AskLog.tool_use_id(@raw_input), "project" => project, "tier" => tier }
    rescue *AskLog::FAILURES => failure
      Trace.info("ask not logged", error: "#{failure.class}: #{failure.message}") if Trace.on?
      nil
    end

    def note_ask(input)
      return nil if @explain || !@judgment.is_a?(Hash)

      cwd = input.cwd.to_s.empty? ? Dir.pwd : input.cwd.to_s
      AskLog.asked(judgment: @judgment, tool_use_id: AskLog.tool_use_id(@raw_input), ledger: @ledger, cwd: cwd)
    rescue *AskLog::FAILURES => failure
      Trace.info("ask not logged", error: "#{failure.class}: #{failure.message}") if Trace.on?
      nil
    end

    def posttool(args)
      index = args.index("--harness")
      harness = index && args[index + 1]
      return 0 unless Exfil::POSTTOOL_HARNESSES.include?(harness)
      return shield_posttool(harness) if Shield.marked?

      @deadline = clock + HOOK_BUDGET
      raw = $stdin.read(INPUT_LIMIT + 1).to_s
      within_budget { returned(harness, raw) }
      0
    rescue StandardError, ScriptError => error
      Exfil.note("exfil_posttool_failed", "what a tool returned could not be checked (#{error.class})")
      unverified_read(raw)
      0
    end

    def after_call(harness, raw)
      return [0, ""] unless Exfil::POSTTOOL_HARNESSES.include?(harness)

      @deadline = clock + HOOK_BUDGET
      within_budget { returned(harness, raw) }
      [0, ""]
    rescue StandardError, ScriptError => error
      Exfil.note("exfil_posttool_failed", "what a tool returned could not be checked (#{error.class})")
      unverified_read(raw)
      [0, ""]
    ensure
      flush_events
    end

    def returned(harness, raw)
      data = raw.bytesize > INPUT_LIMIT ? nil : hook_data(raw)
      settle_ask(data) if harness == "claude" && data
      return unless Exfil.enabled?

      require_relative "../exfil/guard"
      adapter = Harness.const_get(ADAPTERS.fetch(harness, :Generic)).new(harness)
      return unread(raw) unless data

      input = Harness::Input.new(tool_name: data["tool_name"].to_s, tool_input: data["tool_input"], cwd: data["cwd"], session_id: data["session_id"].to_s,
                                 agent_type: data["agent_type"], event: data["hook_event_name"])
      Exfil::Guard.posttool(tool_name: input.tool_name, calls: read_calls(adapter, input), cwd: working_directory(input), session_id: input.session_id,
                            response: [data["tool_response"], data["tool_output"], data["error"]].compact, input: input.tool_input)
    end

    def unverified_read(raw)
      return unless raw && Exfil.enabled?

      session = raw.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?")[/"session_id"\s*:\s*"([A-Za-z0-9._\-]{1,200})"/, 1]
      return unless session

      require_relative "../exfil/guard"
      Exfil::Guard.unverified(session)
    rescue StandardError, ScriptError => error
      Exfil.note("exfil_record_failed", "a read that was not checked could not be recorded (#{error.class})")
    end

    def hook_data(raw)
      data = JSON.parse(readable_input(raw))
      data.is_a?(Hash) ? data : nil
    rescue JSON::ParserError, EncodingError
      nil
    end

    def unread(raw)
      text = raw.dup.force_encoding(Encoding::UTF_8).scrub("?")
      session = text[/"session_id"\s*:\s*"([A-Za-z0-9._\-]{1,200})"/, 1]
      Exfil.note("exfil_scan_truncated", "route posttool: a tool result was too large or unreadable to take apart")
      Exfil::Guard.posttool(tool_name: "tool", calls: [], cwd: Dir.pwd, session_id: session, response: [text]) if session
    end

    def read_calls(adapter, input)
      adapter.calls(input)
    rescue Polispec::Error, ArgumentError, TypeError => error
      Exfil.note("exfil_posttool_failed", "the call behind a result could not be read (#{error.class})")
      []
    end

    def settle_ask(data)
      AskLog.settle(data)
    rescue *AskLog::FAILURES => failure
      Trace.info("ask not settled", error: "#{failure.class}: #{failure.message}") if Trace.on?
    end

    def working_directory(input)
      input.cwd.to_s.empty? ? Dir.pwd : input.cwd.to_s
    end

    def exfil_check(adapter, input)
      return nil unless Exfil.enabled?

      require_relative "../exfil/guard"
      parent = hook_data(@raw_input.to_s).to_h.values_at("parent_session_id", "parentSessionId").compact.first
      Exfil::Guard.pretool(calls: adapter.calls(input), cwd: working_directory(input), session_id: input.session_id, parent: parent)
    rescue StandardError, ScriptError => error
      Exfil.note("exfil_check_failed", "the send check could not start (#{error.class})")
      return nil unless Exfil.send_capable?([[input.tool_name, input.tool_input]])

      Exfil::Outcome.new(verdict: Exfil.unavailable(error.class.name), commit: nil)
    end

    def walled(adapter, input, output)
      return output if Array(@closed).empty? || (@judged["mode"] || enforce_mode) != "enforce"

      require_relative "../wall/hook"
      folders = Wall.closed(@closed)
      return output if folders.empty?

      decision = Wall::Hook.apply(adapter.name.to_s, input, output, folders)
      return decision.output unless decision.denial

      verdict = Verdict.new(level: "deny", rule_id: Wall::RULE_ID, reason: decision.denial)
      @judged["mode"] = "enforce"
      @judged["governed"] = true
      @judged["verdict"] = verdict
      adapter.render(verdict)
    end

    def exfil_compose(adapter, input, output)
      outcome = @exfil
      return output unless outcome

      mode = @judged["mode"] || enforce_mode
      verdict = outcome.verdict
      verdict = nil if verdict && verdict.warn? && exfil_paused?(working_directory(input))
      verdict = exfil_pass(adapter, input, verdict, mode) if verdict
      current = @judged["verdict"]
      final = exfil_worst(current, verdict)
      exfil_commit(outcome) unless mode == "enforce" && final && final.deny?
      return output unless verdict

      @judged["raw"] = nil
      @judged["governed"] = true
      return output if final.equal?(current)

      kept = current && final.rule_id == current.rule_id && final.severity == current.severity
      @judged["mode"] = mode
      @judged["verdict"] = final
      return output if kept && mode != "enforce"

      mode == "enforce" ? adapter.render(final) : nil
    end

    def exfil_worst(current, verdict)
      return current unless verdict
      return verdict if current.nil? || current.allow?

      first, second = verdict.severity > current.severity ? [verdict, current] : [current, verdict]
      return first if second.allow?

      Verdict.new(level: first.level, rule_id: first.rule_id, reason: "#{first.reason}; also #{second.rule_id}: #{second.reason}", next_step: first.next_step, allow_once_id: first.allow_once_id)
    end

    def exfil_commit(outcome)
      outcome.commit&.call
    rescue Polispec::Error, SystemCallError, JSON::GeneratorError, EncodingError => error
      Exfil.note("exfil_record_failed", "the session record could not be written (#{error.class})")
    end

    def exfil_paused?(cwd)
      ledger = @ledger || Ledger.load
      project = ledger.project_for(cwd)
      !project.nil? && !Engine::Pauses.active(ledger, project.id, Time.now).nil?
    rescue Polispec::Error, SystemCallError => error
      Exfil.note("exfil_check_failed", "a project pause could not be read (#{error.class})")
      false
    end

    def exfil_pass(adapter, input, verdict, mode)
      return verdict unless verdict.warn? && mode == "enforce" && !native_ask?(adapter) && @ledger && @plane && @plane["status"] != "active"

      cwd = working_directory(input)
      project = @ledger.project_for(cwd)
      project_id = project ? project.id : GLOBAL_ID
      action = Action.new(class: "shell.exec", env_hint: {}, raw: "exfil #{verdict.rule_id} #{Judgments.call_digest(input.tool_name, input.tool_input, cwd)}")
      rows = [Engine::Row.new(action, "dev", verdict)]
      return nil if Engine::Passes.consume!(@ledger, project_id, Engine::Passes.digest(project_id, rows), input.session_id, Time.now)

      verdict.allow_once_id = Engine::Passes.issue!(@ledger, project_id, rows, verdict, Time.now)
      verdict
    rescue Polispec::Error, SystemCallError => error
      Exfil.note("exfil_record_failed", "an allow-once request could not be recorded (#{error.class})")
      verdict
    end

    def noticed(adapter, input, output)
      @epoch = Effect.epoch(@ledger)
      line = Notice.line_for(input.session_id, @epoch)
      line ? adapter.with_notice(output, line, input.event) : output
    rescue StandardError, ScriptError
      output
    end

    def judge(adapter, input, options)
      cwd = input.cwd.to_s.empty? ? Dir.pwd : input.cwd.to_s
      calls = adapter.calls(input)
      begin
        @plane = HarnessControls::Plane.resolve
        raise Polispec::Error, "sealed authority is broken" if @plane["status"] == "broken"
        @exceptions_active = exceptions_active?
        @exceptions_used = []
        @exception_asks = []
        @exception_entries = nil
        ledger = Ledger.load
        @ledger = ledger
        actions = calls.flat_map { |tool, data| Array(Classify.call(tool, data, cwd)) }
        baseline = Layers.baseline?
        option_applies = options["controls_file"] && (!options["controls_project"] || project_applies?(options["controls_project"], cwd, actions))
        control_gate = @plane["status"] == "active" || option_applies || HarnessControls::Features.enabled?("harness_controls")
        actions.concat(HarnessControls::RootGuard.classify(input.tool_name, input.tool_input, cwd)) if control_gate
        sourced = calls.flat_map { |tool, data| Classify.sourced_reads(tool, data, cwd) }
        governed = baseline || relevant?(ledger, cwd, actions + sourced) || @plane["status"] == "active" || option_applies
        guarded_paths = control_gate ? ProtectedState.paths(ledger) : []
        unparsed = control_gate ? unparsed_actions(calls, cwd) + unresolved_push_actions(actions, ledger, cwd) : []
        governed ||= !unparsed.empty? || actions.any? { |action| action.env_hint["settings_change"] == true || (action.raw.is_a?(Hash) && action.raw["remote_change"]) || HarnessControls::Evaluate.guard_hit?(action, guarded_paths) }
        opaque = control_gate && governed && calls.any? { |tool, data| Classify.opaque_shell?(tool, data, cwd) }
        if control_gate && actions.empty? && governed
          known = calls.flat_map { |tool, data| Classify.positive(tool, data, cwd) }
          actions.concat(known)
          actions << unknown_action(input, cwd, calls, false, opaque) if known.empty? && !(calls.any? && calls.all? { |tool, data| Classify.benign?(tool, data, cwd) || Classify.parsed_shell?(tool, data, cwd) })
        end
        if opaque && actions.none? { |action| action.raw.is_a?(Hash) && action.raw["unknown_tool"] }
          actions << unknown_action(input, cwd, calls, true, true)
        end
        actions.concat(unparsed)
        actions.concat(sourced)
        shield = Shield.pretool(input, calls, cwd, ledger, explain: @explain == true)
        @closed = shield.folders
        note_shield(shield)
        return refuse_shield(adapter, shield.failure, ledger) if shield.failure

        entered, closed = Shield.split(shield.actions)
        actions.concat(entered)
        governed ||= !shield.actions.empty?
        groups = with_closed(group(actions, ledger, cwd, baseline), closed, ledger, cwd)
        @explain_state = { "actions" => actions + closed, "ledger" => ledger, "cwd" => cwd, "baseline" => baseline, "documents" => [] } if @explain
        mode = enforce_mode
        @judged["mode"] = mode
        @policy_digests = []
        @outcome_authority = {}
        outcomes = groups.map do |kind, project, list|
          if kind == :live
            evaluate(adapter, input, ledger, cwd, project, list, mode)
          else
            evaluate_baseline(adapter, input, ledger, cwd, project, list, mode)
          end
        end
      rescue StandardError, ScriptError => error
        raise unless @diagnostic_read

        @judged["error"] = error.class.name
        return refuse_shield(adapter, Shield.unjudged(input, cwd, error), nil)
      end
      @judged["raw"] = nil if Shield.annotate(outcomes, shield)
      legacy = outcomes.max_by { |outcome| outcome.verdict.severity }
      unless control_gate
        refresh_fastpath(ledger) unless @explain
        @judged["governed"] = governed || !legacy.nil?
        @judged["verdict"] = legacy && legacy.verdict
        stamp_exceptions({})
        return mode == "enforce" && legacy ? adapter.render(legacy.verdict) : nil
      end
      documents = control_documents(adapter, input, cwd, actions, options)
      @explain_state["documents"] = documents if @explain
      governed ||= !documents.empty?
      @judged["governed"] = governed
      return nil unless governed

      edition = HarnessControls::Plane.requested_edition
      scan = HarnessControls::Environment.guard_state(plane: @plane)
      explicit_root_guard = Engine::Settings.root_guard
      effective_digest = HarnessControls::Evaluate.effective_digest(documents)
      fast_context = { "plane" => @plane, "control_digest" => effective_digest, "edition" => edition,
                       "fail_mode" => "closed_mutations", "root_guard" => scan["root_guard"] == true || explicit_root_guard,
                       "mcp_default" => Editions.included?("mcp_default.ask", edition) ? "ask" : "deny" }
      Fastpath.refresh(ledger, fast_context) unless @explain
      @judged["fastpath_key"] = fastpath_key(ledger, fast_context)
      protected_paths = HarnessControls::Evaluate.protected_paths(@plane, documents, ledger)
      target_for = control_target_resolver(ledger, cwd, baseline)
      control_context = {
        "actions" => actions, "documents" => documents, "edition" => edition,
        "root_guard" => !Editions.allowed?("root_guard.optional", edition) || explicit_root_guard || scan["root_guard"] == true,
        "protected_paths" => protected_paths, "guarded_paths" => guarded_paths, "role" => input.agent_type,
        "env" => legacy && legacy.env, "target" => nil, "target_for" => target_for,
        "engine_context" => { cwd: cwd, ledger: ledger, predicate_memo: {}, findings: [] },
        "trusted_declaration" => trusted_declaration(ledger, cwd, baseline, input),
        "excepted" => control_lifter(input, cwd),
        "session_id" => input.session_id, "attempt_digest" => attempt_digest(input, cwd), "explain" => @explain == true
      }
      @explain_state["control_context"] = control_context if @explain
      control = Controls.evaluate(input, control_context)
      worst = ask_first(control, input, outcomes, edition, mode, cwd) || compose_ask_authority(control, adapter, input, actions, documents, edition, outcomes, ledger, cwd)
      @judged["control"] = { "control_digest" => effective_digest, "edition" => edition, "verdict" => control["verdict"] ? control["verdict"].level.to_s : "allow", "ask_ids" => Array(control["ask_ids"]).map(&:to_s) }
      stamp_exceptions(control)
      propose_exceptions(worst, outcomes, input, cwd)
      @judged["verdict"] = worst
      emit_control_events(control, adapter, input, cwd)
      output = mode == "enforce" ? adapter.render(worst) : nil
      output = rewrite_output(adapter, input, options, mode, control, worst, outcomes, ledger, cwd) || output
      if output.nil? && worst.allow? && !control["injections"].empty?
        output = adapter.render_context(control["injections"].map { |item| item.dig("effect_params", "text") }.compact.join("\n"), input.event)
      end
      output
    end

    def attempt_digest(input, cwd)
      -> { Judgments.call_digest(input.tool_name, input.tool_input, cwd) }
    end

    def ask_first(control, input, outcomes, edition, mode, cwd)
      return nil unless mode == "enforce" && Editions.included?(AskFirst::FEATURE, edition)
      return nil if control["verdict"] && !control["verdict"].allow?
      return nil unless AskFirst.covered?(outcomes, AskFirst.rule_ids)
      return nil unless AskFirst.first?(input.session_id, attempt_digest(input, cwd), explain: @explain == true)

      AskFirst.verdict(outcomes)
    end

    def bounded_input
      bytes = +""
      loop do
        chunk = $stdin.readpartial(4096)
        raise Polispec::InputTooLarge, "hook input exceeds #{INPUT_LIMIT} bytes" if chunk.bytesize > INPUT_LIMIT - bytes.bytesize
        bytes << chunk
      end
    rescue EOFError
      raise Polispec::Error, "hook input is empty" if bytes.empty?
      readable_input(bytes)
    end

    def readable_input(raw)
      raw.to_s.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD")
    end

    def hard_deny(harness, error)
      return usage unless @subcommand == "pretool" && HARNESSES.include?(harness)
      kind = case error
             when Polispec::InputTooLarge then :oversize
             when Timeout::Error then :busy
             else :failed
             end
      bytes, status = FIXED_DENIALS.fetch(harness).fetch(kind)
      $stdout.write(bytes)
      record_failure(harness, error, bytes)
      status
    rescue Errno::EPIPE, IOError
      1
    end

    def control_documents(adapter, input, cwd, actions, options)
      rows = []
      key = adapter.name == "claude" ? "claude-code" : adapter.name
      if @plane["status"] == "active"
        path = @plane.dig("controls", key)
        rows << load_control_document(path, true, "managed", "/") if path
        overlays = HarnessControls::Lifecycle.effective_receipts(harness: key, cwd: cwd)
        rows.concat(Array(overlays["receipts"]))
      elsif options["controls_file"]
        project = options["controls_project"]
        unless project && !project_applies?(project, cwd, actions)
          scope = project ? "project" : "user"
          root = project || File.join(Dir.home, ".config", "polispec")
          expected = project ? File.join(root, ".polispec", "harness", key, "controls.json") : File.join(root, "harness", key, "controls.json")
          raise Polispec::Error, "control document path is not the canonical #{scope} target" unless canonical_path(options["controls_file"]) == canonical_path(expected)
          boundary = project || File.dirname(options["controls_file"])
          rows << load_control_document(options["controls_file"], false, scope, boundary)
        end
        overlays = HarnessControls::Lifecycle.effective_receipts(harness: key, cwd: cwd)
        rows.concat(Array(overlays["receipts"]))
      end
      rows
    end

    def load_control_document(path, protected, scope, boundary)
      raise Polispec::Error, "control document path is unavailable" unless path.is_a?(String) && path.start_with?("/") && File.file?(path) && !File.symlink?(path)
      bytes = File.binread(path, 1_048_577)
      raise Polispec::Error, "control document exceeds 1 MiB" if bytes.bytesize > 1_048_576
      document = JSON.parse(bytes)
      errors = Controls.validate(document)
      raise Polispec::Error, "control document is invalid: #{errors.first && errors.first['message']}" unless errors.empty?
      digest = Digest::SHA256.hexdigest(JSON.generate(canonical_value(document)))
      { "document" => document, "control_digest" => digest, "scope" => scope, "boundary" => boundary, "protected" => protected, "owned_paths" => [path] }
    rescue JSON::ParserError => error
      raise Polispec::Error, "control document JSON is invalid: #{error.message}"
    end

    def project_applies?(root, cwd, actions)
      boundary = canonical_path(root)
      candidates = [cwd] + actions.map { |action| action.env_hint["path"] }.compact
      candidates.any? do |path|
        value = canonical_path(path)
        value == boundary || value.start_with?("#{boundary}/")
      end
    end

    def control_target_resolver(ledger, cwd, baseline)
      cache = {}
      lambda do |action|
        key = action.__id__
        next cache[key] if cache.key?(key)
        owner = Engine::Envs.owner(action, ledger, cwd)
        if owner && owner.status == "live"
          loaded = PolicySource.resolve(owner, ledger: ledger)
          env = Engine::Envs.cwd_env(loaded.policy, ledger, owner.id, cwd)
          target = Target.new(project: owner.id, env: env, policy: loaded.policy, roster: nil, policy_source: loaded.source, digest: loaded.digest)
          target.env = Engine::Envs.for_action(action, target, { cwd: cwd, ledger: ledger })
          cache[key] = target
        elsif baseline
          id = owner ? owner.id : (Engine::Envs.path_entry(action, ledger, cwd) || GLOBAL_ENTRY).id
          path = !owner && id != GLOBAL_ID
          env = id == GLOBAL_ID || path ? "dev" : Engine::Envs.cwd_env({}, ledger, id, cwd)
          target = Target.new(project: id, env: env, policy: { "rules" => [] }, roster: nil, policy_source: path ? "path" : "global", digest: Layers.fingerprint)
          target.env = Engine::Envs.for_action(action, target, { cwd: cwd, ledger: ledger })
          cache[key] = target
        else
          cache[key] = Target.new(project: GLOBAL_ID, env: "dev", policy: { "rules" => [] }, roster: nil, policy_source: "controls", digest: nil)
        end
      end
    end

    def trusted_declaration(ledger, cwd, baseline, input)
      target_for = control_target_resolver(ledger, cwd, baseline)
      lambda do |action|
        target = target_for.call(action)
        next false unless target && target.policy.is_a?(Hash)
        matcher = lambda do |candidate|
          match = candidate["match"] || {}
          next false unless declares?(match, action)
          context = { cwd: cwd, ledger: ledger, predicate_memo: {}, findings: [], tool: input.tool_name.to_s, role: input.agent_type.to_s }
          matched = Engine::Match.rule?(match, action, target.env, target, context)
          raise Polispec::Error, "policy declaration predicate evidence is unavailable" unless context[:findings].empty?
          matched
        end
        rule = if target.policy_source == "controls"
                 action.action_class == "mcp.call" ? nil : Layers.shipped_rules.find(&matcher)
               else
                 Layers.pick(target, { cwd: cwd, ledger: ledger }, &matcher).first
               end
        note_relaxed(rule, ledger, cwd)
        !rule.nil?
      end
    end

    def declares?(match, action)
      hint = action.env_hint || {}
      raw = action.raw.is_a?(Hash) ? action.raw : {}
      if action.action_class == "mcp.call"
        exact = match["server"].to_s == hint["server"].to_s && match["operation"].to_s == hint["operation"].to_s
        exact && !match["server"].to_s.empty? && !match["operation"].to_s.empty?
      elsif raw["opaque"] == true
        Array(match["shape"]).include?("opaque_shell")
      elsif raw["unknown_tool"] == true
        !match["tool"].to_s.empty? && match["tool"].to_s.casecmp?(hint["tool"].to_s)
      else
        false
      end
    end

    def note_relaxed(rule, ledger, cwd)
      return unless @judged && rule.is_a?(Hash) && rule.dig("match", "in_development") == true

      @judged["relaxed"] = [{ "rule" => "POLISPEC-TOOL-UNKNOWN", "reason" => "development", "projects" => ledger.development(cwd) }]
    end

    def compose_ask_authority(control, adapter, input, actions, documents, edition, outcomes, ledger, cwd)
      verdict = compose_ask_verdict(control, adapter, input, actions, documents, edition, outcomes, ledger, cwd)
      note_queued(verdict, control, adapter, input, outcomes, ledger, cwd)
      verdict
    end

    def compose_ask_verdict(control, adapter, input, actions, documents, edition, outcomes, ledger, cwd)
      legacy_verdicts = Array(outcomes).map(&:verdict).compact
      control_verdict = control["verdict"]
      independent = legacy_verdicts + [control_verdict]
      return Verdict.worst(independent) if independent.any?(&:deny?)
      return Verdict.worst(independent) if native_ask?(adapter)
      warning_rows = environment_warning_rows(outcomes)
      legacy_warn = !warning_rows.empty?
      control_warn = control_verdict.warn?
      return Verdict.worst(independent) unless legacy_warn || control_warn
      return Verdict.worst(independent) if !Editions.included?("legacy_warn", edition) && (control_warn || !legacy_warn)
      return Verdict.worst(independent) if @plane["status"] != "active" && !control_warn

      ask_set = warning_rows.map { |row| ["environment", *row] }
      ask_set.concat(Array(control["ask_ids"]).map { |id| ["control", id.to_s] }) if control_warn
      ask_set = ask_set.uniq.sort_by { |row| row.map(&:to_s) }
      control_digest = HarnessControls::Evaluate.effective_digest(documents)
      policy_digests = Array(@policy_digests).compact.map(&:to_s).uniq.sort
      rule_id = "ask_#{Digest::SHA256.hexdigest(JSON.generate([ask_set, policy_digests, control_digest]))}"
      session = input.session_id.to_s
      return authorization_denial(rule_id, "protected authorization requires an actual nonempty session identity") if session.empty?
      target_pairs = warning_rows.map { |row| row.values_at(0, 1) }.uniq.sort
      project, env = authorization_target(target_pairs, documents)
      action_material = canonical_value({
        "tool" => input.tool_name.to_s, "arguments" => input.tool_input, "cwd" => canonical_path(cwd),
        "actions" => actions.map { |action| material_action(action) }, "asks" => ask_set, "policy_digests" => policy_digests,
        "control_digest" => control_digest, "harness" => adapter.name, "session" => session,
        "governed_targets" => target_pairs
      })
      material_bytes = JSON.generate(action_material)
      raise Polispec::Error, "authorization material exceeds its bounded representation" if material_bytes.bytesize > AUTH_MATERIAL_LIMIT
      action_digest = Digest::SHA256.hexdigest(material_bytes)
      return authorization_denial(rule_id, "exact operator authorization requires an active protected plane") unless @plane["status"] == "active"
      context = {
        "generation" => @plane["generation"].to_s, "project" => project, "action_digest" => action_digest,
        "rule_id" => rule_id, "session_id" => session, "harness" => adapter.name,
        "action_class" => actions.map(&:action_class).uniq.sort.join(","),
        "env" => env
      }
      return Verdict.new(level: "allow", rule_id: rule_id, reason: "the exact protected one-use authorization was consumed") if HarnessControls::Authorizations.consume(context)
      id = HarnessControls::Authorizations.request(context)
      Verdict.new(level: "deny", rule_id: rule_id, reason: "the exact composed ask set awaits operator authorization", next_step: "The operator may redeem #{id} through the protected authorizations command.", allow_once_id: id)
    rescue HarnessControls::Authorizations::Failure => error
      authorization_denial("POLISPEC-AUTHORIZATION-UNAVAILABLE", "protected authorization is unavailable (#{error.code})")
    end

    def environment_warning_rows(outcomes)
      Array(outcomes).flat_map do |outcome|
        authority = @outcome_authority[outcome.object_id] || {}
        Array(outcome.rows).select { |row| row.verdict.warn? }.map do |row|
          [authority["project"].to_s, row.env.to_s, row.verdict.rule_id.to_s, authority["policy_digest"].to_s]
        end
      end.uniq.sort
    end

    def authorization_target(pairs, documents)
      if pairs.empty?
        scopes = Array(documents).map { |entry| [entry["scope"], entry["boundary"], entry["control_digest"]] }.sort_by { |row| row.map(&:to_s) }
        bytes = JSON.generate(scopes)
        raise Polispec::Error, "control scope identity exceeds its bounded representation" if bytes.bytesize > AUTH_MATERIAL_LIMIT
        return ["scope_#{Digest::SHA256.hexdigest(bytes)}", "controls"]
      end
      pairs.each do |project, env|
        raise Polispec::Error, "governed authorization target is invalid" if project.empty? || env.empty? || project.bytesize > 256 || env.bytesize > 256
      end
      return pairs.first if pairs.length == 1
      bytes = JSON.generate(pairs)
      raise Polispec::Error, "governed authorization targets exceed their bounded representation" if bytes.bytesize > AUTH_MATERIAL_LIMIT
      digest = Digest::SHA256.hexdigest(bytes)
      ["multi_#{digest}", "multi_#{digest}"]
    end

    def material_action(action)
      row = action.to_h
      hint = row["env_hint"]
      row.merge("env_hint" => hint.is_a?(Hash) ? hint.reject { |key, _| %w[text text_truncated].include?(key.to_s) } : hint)
    end

    def native_ask?(adapter)
      adapter.ask? && !AskQueue.queue?
    end

    def note_queued(verdict, control, adapter, input, outcomes, ledger, cwd)
      id = verdict.respond_to?(:allow_once_id) ? verdict.allow_once_id.to_s : ""
      return if id.empty? || @explain || !AskQueue.queue?

      located = ledger && ledger.locate(cwd)
      entry = AskQueue.row(
        id: id, session_id: input.session_id, harness: adapter.name, agent_type: input.agent_type, cwd: cwd, project: located && located.project.id,
        tool: input.tool_name, rule_ids: queued_rule_ids(verdict, control, outcomes), reason: queued_reason(verdict, control, outcomes), command: queued_command(input)
      )
      AskQueue.record(entry)
    rescue Polispec::Error, SystemCallError, TypeError => error
      { "recorded" => false, "reason" => error.class.name }
    end

    def queued_rule_ids(verdict, control, outcomes)
      [verdict.rule_id, *Array(control["ask_ids"]), *environment_warning_rows(outcomes).map { |row| row[2] }].map(&:to_s).reject(&:empty?).uniq
    end

    def queued_reason(verdict, control, outcomes)
      reasons = Array(outcomes).flat_map { |outcome| Array(outcome.rows).select { |row| row.verdict.warn? }.map { |row| row.verdict.reason } }
      reasons << control["verdict"].reason if control["verdict"] && control["verdict"].warn?
      reasons = [verdict.reason] if reasons.compact.empty?
      reasons.compact.map(&:to_s).uniq.join("; ")
    end

    def queued_command(input)
      data = input.tool_input
      return data.to_s unless data.is_a?(Hash)

      text = data["command"] || data["file_path"] || data["path"]
      text.nil? ? JSON.generate(data) : text.to_s
    end

    def authorization_denial(rule_id, reason)
      Verdict.new(level: "deny", rule_id: rule_id, reason: reason, next_step: "Restore the protected authorization service and retry.")
    end

    def emit_control_events(control, adapter, input, cwd)
      return if @explain
      Array(control["observations"]).each do |entry|
        metadata = entry.dig("effect_params", "metadata")
        Events.emit("polispec.control.observed", { "control_id" => entry["id"], "harness" => adapter.name, "event" => "control.observed", "metadata" => metadata })
      end
    rescue StandardError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      nil
    end

    def policy_declares?(ledger, cwd, action_class)
      located = ledger.locate(cwd)
      return false unless located && located.project.status == "live"
      policy = PolicySource.resolve(located.project, ledger: ledger).policy
      Array(policy["rules"]).any? { |rule| Array((rule["match"] || {})["class"]).include?(action_class) }
    rescue StandardError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      false
    end

    def diagnostic_read?(tool_name)
      Harness::Base::READ_TOOLS.map(&:downcase).include?(tool_name.to_s.downcase)
    end

    def diagnostic_input?(adapter, input)
      calls = adapter.calls(input)
      names = Harness::Base::READ_TOOLS.map(&:downcase)
      !calls.empty? && calls.all? do |tool, data|
        next false unless names.include?(tool.to_s.downcase) && data.is_a?(Hash)
        path = Harness::Base::PATH_KEYS.map { |key| data[key] }.find { |value| value.is_a?(String) && !value.empty? }
        !path.nil?
      end
    rescue StandardError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      false
    end

    def exceptions_active?
      Exceptions.active?(HarnessControls::Plane.requested_edition, @plane["status"])
    rescue StandardError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      false
    end

    def exception_entries
      @exception_entries ||= Exceptions.load.entries
    end

    def shell_tool?(name)
      Harness::Base::SHELL_TOOLS.include?(name.to_s)
    end

    def exception_triggers(input, cwd, calls, opaque)
      return [] unless shell_tool?(input.tool_name)

      list = calls.flat_map do |tool, data|
        if opaque
          Classify.opaque_shell?(tool, data, cwd) ? Classify.opaque_commands(tool, data, cwd) : []
        else
          [Classify::Support.command_text(tool, data)]
        end
      end
      list.compact.map { |text| Exceptions.normalize(text) }.reject(&:empty?).uniq
    end

    def control_lifter(input, cwd)
      return nil unless @exceptions_active

      lambda do |action|
        found = []
        asks = []
        if action.raw.is_a?(Hash) && action.raw["unknown_tool"] == true
          name = action.raw["tool"].to_s
          tool = Exceptions.canonical_tool(name)
          if shell_tool?(name)
            Array(action.raw["triggers"]).each do |trigger|
              id = Exceptions.covers(exception_entries, kind: "control", tool: tool, command: trigger, cwd: cwd)
              id ? found << id : asks << { "tool" => tool, "command" => trigger }
            end
            asks << nil if Array(action.raw["triggers"]).empty?
          else
            id = Exceptions.covers(exception_entries, kind: "control", tool: tool, cwd: cwd)
            id ? found << id : asks << { "tool" => tool, "command" => nil }
          end
        else
          id = Exceptions.covers(exception_entries, kind: "control", tool: input.tool_name.to_s, cwd: cwd)
          id ? found << id : asks << { "tool" => input.tool_name.to_s, "command" => nil }
        end
        @exceptions_used.concat(found)
        @exception_asks.concat(asks.compact)
        asks.empty? ? found.first : nil
      end
    end

    def rule_lifter(input, cwd)
      return nil unless @exceptions_active

      lambda do |row|
        raw = row.action.raw
        next nil unless row.verdict.warn? && raw.is_a?(String) && Exceptions.canonical_tool(input.tool_name) == "Bash"

        id = Exceptions.covers(exception_entries, kind: "rule", tool: "Bash", command: raw, rule: row.verdict.rule_id, cwd: cwd)
        @rule_lifts << [row.action, id] if id && @rule_lifts
        id
      end
    end

    def stamp_exceptions(control)
      used = (Array(control["exceptions"]) + Array(@exceptions_used)).flatten.compact.uniq
      @judged["exceptions"] = used unless used.empty?
      Array(control["exceptions"]).flatten.compact.uniq.each { |id| (@judged["exception_rows"] ||= []) << { "row" => -1, "entry" => id } }
    end

    def propose_exceptions(worst, outcomes, input, cwd)
      return unless @exceptions_active && !@explain && @plane["status"] != "active" && worst.warn?

      proposed = {}
      @exception_asks.uniq.each do |ask|
        id = Exceptions.propose(kind: "control", tool: ask["tool"], command: ask["command"], cwd: cwd)
        proposed[id] ||= ask["command"] || ask["tool"] if id
      end
      if Exceptions.canonical_tool(input.tool_name) == "Bash"
        Array(outcomes).flat_map { |outcome| Array(outcome.rows) }.select { |row| row.verdict.warn? && row.action.raw.is_a?(String) }.uniq { |row| [row.action.raw, row.verdict.rule_id] }.each do |row|
          id = Exceptions.propose(kind: "rule", tool: "Bash", command: row.action.raw, rule: row.verdict.rule_id, cwd: cwd)
          proposed[id] ||= "#{row.verdict.rule_id}: #{Exceptions.normalize(row.action.raw)}" if id
        end
      end
      return if proposed.empty?

      shown = proposed.first(5)
      more = proposed.length - shown.length
      labels = shown.map { |_, label| label.to_s.length > 80 ? "#{label.to_s[0, 77]}..." : label.to_s }.join("; ")
      hint = "To stop asking for [#{labels}]#{more.positive? ? " and #{more} more" : ''}, the operator can run in a separate terminal: polispec exceptions promote #{shown.map(&:first).join(' ')}"
      worst.next_step = [worst.next_step, hint].compact.join(" ")
    rescue StandardError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      nil
    end

    def unparsed_actions(calls, cwd)
      calls.filter_map do |tool, data|
        reasons = Classify.unparsed_reasons(tool, data, cwd)
        Action.new(class: "shell.exec", env_hint: { "path" => cwd }, raw: { "unparsed" => reasons }) unless reasons.empty?
      end
    end

    def unresolved_push_actions(actions, ledger, cwd)
      live = actions.any? do |action|
        next false unless action.action_class == "git.push" && action.env_hint["unresolved_target"] == true

        owner = Engine::Envs.owner(action, ledger, cwd)
        owner && owner.status == "live"
      end
      live ? [Action.new(class: "shell.exec", env_hint: { "path" => cwd }, raw: { "unparsed" => ["push target from a variable"] })] : []
    end

    def unknown_action(input, cwd, calls = [], opaque = false, shaped = opaque)
      name = input.tool_name.to_s
      klass = shaped ? "shell.exec" : diagnostic_read?(name) ? "tool.read" : "tool.internal"
      raw = { "unknown_tool" => true, "tool" => name }
      raw["opaque"] = true if shaped
      raw["triggers"] = exception_triggers(input, cwd, calls, opaque) if @exceptions_active
      hint = { "path" => cwd, "tool" => name }
      hint.merge!("shape" => ["opaque_shell"], "cwds" => calls.flat_map { |tool, data| Classify.command_cwds(tool, data, cwd) }.uniq) if shaped
      Action.new(class: klass, env_hint: hint, raw: raw)
    end

    def canonical_value(value)
      case value
      when Hash
        value.keys.map(&:to_s).sort.each_with_object({}) do |key, result|
          source = value.key?(key) ? key : value.keys.find { |candidate| candidate.to_s == key }
          result[key] = canonical_value(value[source])
        end
      when Array then value.map { |item| canonical_value(item) }
      else value
      end
    end

    def canonical_path(path)
      expanded = File.expand_path(path.to_s)
      existing = expanded
      existing = File.dirname(existing) until File.exist?(existing) || existing == "/"
      joined = File.join(File.realpath(existing), expanded[existing.length..-1].to_s).sub(%r{/+\z}, "")
      joined.empty? ? "/" : joined
    rescue SystemCallError
      expanded
    end

    def relevant?(ledger, cwd, actions)
      live = ledger.projects.select { |project| project.status == "live" }
      return false if live.empty?

      located = ledger.locate(cwd)
      return true if located && located.project.status == "live"

      actions.any? do |action|
        owner = Engine::Envs.owner(action, ledger, cwd)
        owner && owner.status == "live"
      end
    end

    def group(actions, ledger, cwd, baseline = false)
      groups = {}
      actions.each do |action|
        next if Shield.grouped(groups, action)

        owner = Engine::Envs.owner(action, ledger, cwd)
        if owner && owner.status == "live"
          (groups[[:live, owner.id]] ||= [:live, owner, []])[2] << action
        elsif baseline && !(owner && owner.status == "retired")
          id = owner ? owner.id : (Engine::Envs.path_entry(action, ledger, cwd) || GLOBAL_ENTRY).id
          (groups[[:baseline, id]] ||= [:baseline, id, []])[2] << action
        end
      end
      groups.values
    end

    GLOBAL_ID = "global"
    GLOBAL_ENTRY = Struct.new(:id).new(GLOBAL_ID)

    def with_closed(groups, closed, ledger, cwd)
      closed.each do |action|
        owner = Engine::Envs.owner(action, ledger, cwd)
        live = owner && owner.status == "live"
        id = if owner && owner.status != "retired"
               owner.id
             else
               (Engine::Envs.path_entry(action, ledger, cwd) || GLOBAL_ENTRY).id
             end
        kind = live ? :live : :baseline
        found = groups.find { |group_kind, project, _| group_kind == kind && (live ? project.id : project) == id }
        found ? found[2] << action : groups << [kind, live ? owner : id, [action]]
      end
      groups
    end

    def evaluate_baseline(adapter, input, ledger, cwd, id, actions, mode)
      path = id != GLOBAL_ID && !ledger.path_entry(id).nil? && (ledger.project(id).nil? || actions.all? { |action| Shield.entry_action?(action) })
      env = id == GLOBAL_ID || path ? "dev" : Engine::Envs.cwd_env({}, ledger, id, cwd)
      digest = Layers.fingerprint
      @policy_digests << digest unless digest.to_s.empty?
      target = Target.new(project: id, env: env, policy: { "rules" => [] }, roster: nil, policy_source: path ? "path" : "global", digest: digest)
      context = { ledger: ledger, cwd: cwd, session_id: input.session_id, role: (input.agent_type.to_s.empty? ? nil : input.agent_type), tool: input.tool_name.to_s, issue_allow_once: mode == "enforce" && !native_ask?(adapter) }
      context.merge!(excepted: rule_lifter(input, cwd), exceptions_used: @exceptions_used) if @exceptions_active
      outcome = Engine.explain(actions, target, context)
      @outcome_authority[outcome.object_id] = { "project" => target.project, "policy_digest" => target.digest }
      note_target(target, outcome, context)
      outcome
    end

    def evaluate(adapter, input, ledger, cwd, project, actions, mode)
      loaded = PolicySource.resolve(project, ledger: ledger)
      @policy_digests << loaded.digest unless loaded.digest.to_s.empty?
      target = Target.new(
        project: project.id, env: Engine::Envs.cwd_env(loaded.policy, ledger, project.id, cwd), policy: loaded.policy,
        roster: nil, policy_source: loaded.source, digest: loaded.digest
      )
      context = { ledger: ledger, cwd: cwd, session_id: input.session_id, role: (input.agent_type.to_s.empty? ? nil : input.agent_type), tool: input.tool_name.to_s, issue_allow_once: mode == "enforce" && !native_ask?(adapter) }
      context.merge!(excepted: rule_lifter(input, cwd), exceptions_used: @exceptions_used) if @exceptions_active
      outcome = Engine.explain(actions, target, context)
      @outcome_authority[outcome.object_id] = { "project" => target.project, "policy_digest" => target.digest }
      note_target(target, outcome, context)
      outcome
    end

    def note_target(target, outcome, context)
      offset = @judged["targets"].sum { |entry| Array(entry["rows"]).length }
      @judged["targets"] << Judgments.target(target, outcome, context)
      note_exception_rows(outcome, offset)
      @judged["raw"] ||= Array(outcome.rows).map { |row| row.action.raw.to_s }.find { |text| !text.empty? }
    rescue StandardError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      nil
    end

    def note_exception_rows(outcome, offset)
      return if @rule_lifts.nil? || @rule_lifts.empty?

      Array(outcome.rows).each_with_index do |row, index|
        found = @rule_lifts.index { |action, _| action.equal?(row.action) }
        next unless found

        (@judged["exception_rows"] ||= []) << { "row" => offset + index, "entry" => @rule_lifts.delete_at(found).last }
      end
    rescue StandardError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      nil
    end

    def refresh_fastpath(ledger)
      edition = HarnessControls::Plane.requested_edition
      Fastpath.refresh(ledger, { "plane" => @plane, "control_digest" => nil, "edition" => edition,
                                 "fail_mode" => "closed_mutations",
                                 "root_guard" => !Editions.allowed?("root_guard.optional", edition) || Engine::Settings.root_guard,
                                 "mcp_default" => Editions.included?("mcp_default.ask", edition) ? "ask" : "deny" })
    rescue Polispec::Error, SystemCallError
      nil
    end

    def fastpath_key(ledger, context)
      Fastpath.key(ledger, context)
    rescue StandardError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      nil
    end

    def rewrite_output(adapter, input, options, mode, control, worst, outcomes, ledger, cwd)
      return nil unless mode == "enforce" && !@explain && adapter.rewrites? && input.tool_name == "Bash" && worst.deny? && Rewrite.enabled?
      return nil if @exfil && @exfil.verdict
      return nil if control["verdict"] && !control["verdict"].allow?
      return nil unless Array(control["ask_ids"]).empty? && !input.session_id.to_s.empty?

      denied = Array(outcomes).flat_map { |outcome| Array(outcome.rows).map { |row| [outcome, row.verdict] } }.reject { |_, verdict| verdict.allow? }
      return nil if denied.empty? || !denied.all? { |outcome, verdict| verdict.deny? && rewrite_rule?(outcome, verdict.rule_id, ledger, cwd) }

      ids = denied.map { |_, verdict| verdict.rule_id }.uniq
      return nil unless Array(outcomes).all? { |outcome| outcome.verdict.allow? || ids.include?(outcome.verdict.rule_id) }

      count = Rewrite.blocks
      candidate = Rewrite.candidate(input.tool_input, count)
      return nil unless candidate && rewrite_allowed?(adapter, input, options, candidate, cwd)
      return nil unless Rewrite.claim(input.session_id, Judgments.call_digest(input.tool_name, input.tool_input, cwd))

      text = "polispec prepended `#{Rewrite.prefix(count).strip}` to this shell line because #{ids.join(', ')} refuses a write with no file-size limit in force. The line otherwise ran as written."
      @judged["verdict"] = Verdict.new(level: "allow", rule_id: Rewrite::RULE_ID, reason: "a file-size limit of #{count} blocks satisfied #{ids.join(', ')}")
      adapter.render_rewrite(candidate, text)
    end

    def rewrite_rule?(outcome, rule_id, ledger, cwd)
      authority = @outcome_authority[outcome.object_id]
      return false unless authority

      id = authority["project"]
      project = ledger.project(id)
      target = if project
                 loaded = PolicySource.resolve(project, ledger: ledger)
                 Target.new(project: project.id, env: nil, policy: loaded.policy, roster: nil, policy_source: loaded.source, digest: loaded.digest)
               else
                 path = id != GLOBAL_ID && !ledger.path_entry(id).nil?
                 Target.new(project: id, env: nil, policy: { "rules" => [] }, roster: nil, policy_source: path ? "path" : "global", digest: Layers.fingerprint)
               end
      rule, = Layers.pick(target, { ledger: ledger, cwd: cwd }) { |candidate| candidate["id"] == rule_id }
      match = rule && rule["match"]
      match.is_a?(Hash) && match["fsize_unset"] == true
    end

    def rewrite_allowed?(adapter, input, options, candidate, cwd)
      raw = JSON.generate({ "hook_event_name" => "PreToolUse", "tool_name" => input.tool_name, "tool_input" => candidate, "cwd" => cwd, "session_id" => input.session_id, "agent_type" => input.agent_type }.compact)
      queue = DeferredEvents.queue.dup
      active = DeferredEvents.active
      begin
        self.class.new.explain(adapter.name, raw, options)["verdict"] == "allow"
      ensure
        DeferredEvents.queue.replace(queue)
        DeferredEvents.active = active
      end
    rescue Polispec::Error, SystemCallError, Timeout::Error
      false
    end

    def record_judgment(adapter, input, started, output)
      judged = @judged || {}
      keep_record do
        cwd = input.cwd.to_s.empty? ? Dir.pwd : input.cwd.to_s
        {
          "action" => Judgments.action(tool: input.tool_name, harness: adapter.name, event: input.event, session_id: input.session_id, agent_type: input.agent_type, cwd: cwd, arguments: input.tool_input, raw: judged["raw"]),
          "targets" => Array(judged["targets"]), "control" => judged["control"],
          "engine" => Judgments.engine(judged["mode"], plane: @plane, fastpath_key: judged["fastpath_key"]),
          "outcome" => Judgments.outcome(judged["verdict"], enforced: judged["mode"] == "enforce", rendered: Judgments.rendered(output), governed: judged["governed"], error: judged["error"], duration_ms: ((clock - started) * 1000).round(2))
        }.tap { |record| record["exceptions"] = judged["exceptions"] if judged["exceptions"].is_a?(Array) && !judged["exceptions"].empty? }.tap { |record| record["relaxed"] = judged["relaxed"] if judged["relaxed"].is_a?(Array) && !judged["relaxed"].empty? }.tap { |record| record["epoch"] = @epoch if @epoch }.tap { |record| record["exception_rows"] = judged["exception_rows"] if judged["exception_rows"].is_a?(Array) && !judged["exception_rows"].empty? }
      end
    end

    def record_failure(harness, error, bytes)
      input = @input || Harness::Input.new(tool_name: nil, tool_input: nil, cwd: nil, session_id: nil, agent_type: nil, event: nil)
      judged = @judged || {}
      keep_record do
        cwd = input.cwd.to_s.empty? ? Dir.pwd : input.cwd.to_s
        verdict = Verdict.new(level: "deny", rule_id: Judgments::INTERNAL_RULE, reason: "#{error.class}: #{error.message.to_s[0, 200]}")
        {
          "action" => Judgments.action(tool: input.tool_name, harness: harness, event: input.event, session_id: input.session_id, agent_type: input.agent_type, cwd: cwd, arguments: input.tool_input, raw: judged["raw"]),
          "targets" => Array(judged["targets"]), "control" => judged["control"],
          "engine" => Judgments.engine(judged["mode"], plane: @plane, fastpath_key: judged["fastpath_key"]),
          "outcome" => Judgments.outcome(verdict, enforced: true, rendered: Judgments.rendered(bytes), governed: true, error: error.class.name, duration_ms: @started ? ((clock - @started) * 1000).round(2) : nil)
        }.tap { |record| (epoch = Effect.epoch(@ledger)) && record["epoch"] = epoch }
      end
    end

    def internal(adapter, input, error)
      Events.emit("polispec.finding", project: nil, kind: "internal", detail: "#{error.class}: #{error.message.to_s[0, 200]}", policy_source: nil)
      return nil unless input && enforcing? && deny_on_error?(adapter, input)

      adapter.render_deny("[POLISPEC internal] the guard failed while judging this call (#{error.class}) and fails closed for it. Ask #{Engine::Settings.operator}, or run polispec doctor")
    rescue StandardError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      nil
    end

    def enforcing?
      enforce_mode == "enforce"
    rescue StandardError
      true
    end

    def deny_on_error?(adapter, input)
      state = ledger_state(input)
      return false if state == :elsewhere
      return true if state == :ledgered && adapter.writer?(input)

      adapter.shell?(input) && Harness::Base::INLINE_PROD.match?(adapter.command_text(input))
    end

    def ledger_state(input)
      cwd = input.cwd.to_s.empty? ? Dir.pwd : input.cwd.to_s
      located = Ledger.load.locate(cwd)
      located && located.project.status == "live" ? :ledgered : :elsewhere
    rescue StandardError
      :unknown
    end

    def enforce_mode
      Engine::Settings.enforce_mode
    end

    def session(adapter)
      text, status = session_result(adapter, bounded_input)
      $stdout.write(text) if text
      status
    rescue Errno::EPIPE, IOError, Polispec::Error
      1
    end

    def session_result(adapter, raw)
      input = session_input(adapter, raw)
      cwd = input.cwd.to_s.empty? ? Dir.pwd : input.cwd.to_s
      ledger = Ledger.load
      unwritten = mark_shield(ledger)
      repair_fastpath(ledger)
      located = ledger.locate(cwd)
      live = located && located.project.status == "live"
      text = live ? SessionText.new(ledger, located.project, input, cwd, enforce_mode).to_s : ""
      scope = DirectoryPauses.scope(cwd, ledger)
      text = ["POLISPEC: Development rules paused at #{scope} until manual resume. Nested repositories remain independent.", text].join(" ").strip[0, 1200] if scope
      closed = NoEntry.session_line(cwd)
      text = [closed, text].reject(&:empty?).join("\n")[0, SESSION_LIMIT] if closed
      warning = shield_warning(ledger, unwritten)
      text = [warning, text].join(" ").strip[0, 2000] if warning
      note_session(adapter, input, ledger, located, cwd, text)
      return [nil, 0] unless live || scope || warning || closed

      [text.empty? ? nil : adapter.render_session(text, input.event), 0]
    end

    def repair_fastpath(ledger)
      return unless Fastpath.repair!(ledger)

      Events.emit("polispec.finding", project: nil, kind: "fastpath_mismatch", detail: "rewrote fast path files whose content did not match the policy", policy_source: nil)
    rescue StandardError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      nil
    end

    def note_session(adapter, input, ledger, located, cwd, text)
      return unless %w[SessionStart SubagentStart].include?(input.event.to_s)

      Sessions.record(session_id: input.session_id, harness: adapter.name, event: input.event, agent_type: input.agent_type, cwd: cwd,
                      project: located ? located.project.id : nil, epoch: Effect.epoch(ledger), text: text)
    rescue StandardError, ScriptError => error
      warn "polispec: #{__method__} failed (#{error.class})"
      nil
    end

    def session_input(_adapter, raw)
      data = JSON.parse(raw)
      raise Polispec::Error, "session hook input must be an object" unless data.is_a?(Hash)
      workspaces = data["workspacePaths"]
      cwd = data["cwd"] || data["workdir"] || data["working_directory"]
      cwd ||= workspaces.first if workspaces.is_a?(Array) && workspaces.first.is_a?(String)
      session_id = data["session_id"] || data["sessionId"] || data["session"] || data["conversationId"]
      event = data["hook_event_name"] || data["event"] || "SessionStart"
      Harness::Input.new(tool_name: nil, tool_input: {}, cwd: cwd, session_id: session_id, agent_type: data["agent_type"] || data["profile"] || data["modelName"], event: event)
    rescue JSON::ParserError => error
      raise Polispec::Error, "invalid session hook JSON: #{error.message}"
    end

    class SessionText
      def initialize(ledger, project, input, cwd, mode)
        @ledger = ledger
        @project = project
        @input = input
        @cwd = cwd
        @mode = mode
        @loaded = PolicySource.resolve(project, ledger: ledger)
        @policy = @loaded.policy
        @roster = PolicySource.load_roster(project)
      end

      def to_s
        required = [headline, GuardHealth.line, branches, state_line, policy_line].compact
        optional = [role_line, roles_line] + instructions
        fit(required, optional.compact)
      end

      private

      def env
        @env ||= Engine::Envs.cwd_env(@policy, @ledger, @project.id, @cwd)
      end

      def envs
        Engine::Envs.environments(@policy)
      end

      def headline
        "POLISPEC: #{@project.id} is a live project. You are in its #{env} environment (branch #{branch_of(env)}). Verdicts: allow, warn (ask the user first), deny (stop; relay the next step)."
      end

      def branch_of(name)
        (envs[name] || {})["branch"] || name
      end

      def branches
        "Branches: dev=#{branch_of('dev')}, test=#{branch_of('test')} (agents move it only with `polispec promote #{@project.id} --to test`), prod=#{branch_of('prod')} (operator only; never touch it, its checkout, services or secrets)."
      end

      def state_line
        parts = []
        pause = Engine::Pauses.active(@ledger, @project.id)
        parts << "PAUSED until #{pause['expires_at']}" if pause
        windows = %w[promote.to_stable desk.dispatch].flat_map { |scope| Freeze.active(@policy, scope, project: @project) }
        parts << "FROZEN: #{windows.map(&:label).uniq.join('; ')}" unless windows.empty?
        parts.empty? ? nil : "Active: #{parts.join(' | ')}."
      end

      def policy_line
        digest = @loaded.digest.to_s.sub("sha256:", "")[0, 12]
        source = @loaded.source == "defaults" ? "LEDGER DEFAULTS (#{@loaded.finding && @loaded.finding['kind']})" : @loaded.source[0, 20]
        "Policy #{digest} from #{source}; guard mode #{@mode}."
      end

      def role_line
        return nil unless @roster && @input.agent_type

        role = (@roster["roles"] || {}).find { |name, spec| name == @input.agent_type || (spec["default"] || {})["agent"] == @input.agent_type }
        role ? "Your role: #{describe(role[0], role[1])}." : nil
      end

      def roles_line
        return nil unless @roster && @roster["roles"].is_a?(Hash) && !@roster["roles"].empty?

        "Role defaults: #{@roster['roles'].map { |name, spec| describe(name, spec) }.join('; ')}."
      end

      def describe(name, spec)
        default = spec["default"] || {}
        shape = [default["harness"], default["model"], default["effort"]].compact.join("/")
        "#{name}=#{shape}"
      end

      def instructions
        Array((@policy["agents"] || {})["instructions"]).map { |line| "- #{line}" }
      end

      def fit(required, optional)
        text = required.join("\n")
        optional.each do |line|
          candidate = "#{text}\n#{line}"
          text = candidate if candidate.length <= SESSION_LIMIT
        end
        text.length > SESSION_LIMIT ? "#{text[0, SESSION_LIMIT - 3]}..." : text
      end
    end
  end
end

Polispec::CLI.register("hook", Polispec::HookCommand, summary: "harness hook entry point: pretool and session")
