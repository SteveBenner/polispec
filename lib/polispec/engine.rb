#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "open3"
require "securerandom"
require "timeout"
require_relative "classify/shell"
require_relative "layers"
require_relative "predicates"
require_relative "scratch_cap"
require_relative "path_forms"
require_relative "text_match"
require_relative "native_settings"
require_relative "hook_memo"
require_relative "directory_pauses"

module Polispec
  module Engine
    Row = Struct.new(:action, :env, :verdict)
    Outcome = Struct.new(:verdict, :env, :action_class, :rows, :findings, keyword_init: true)
    ENV_NAMES = %w[prod test dev].freeze
    STORE_REF = /\A[a-z][a-z0-9+.-]*:/

    def self.store_ref?(value)
      text = value.to_s
      !text.start_with?("~", "/") && STORE_REF.match?(text)
    end

    module Settings
      KEY = "polispec.enforce"
      MODES = %w[advise enforce].freeze
      OPERATOR_KEY = "polispec.operator"
      OPERATOR_DEFAULT = "the operator".freeze
      LEDGER_KEY = "polispec.ledger"
      SMOKE_KEY = "polispec.smoke.path"
      SUPERVISOR_KEY = "polispec.supervisor.status_command"
      CLAIMS_KEY = "polispec.claims.status_command"
      EXPOSURE_AUDIT_KEY = "polispec.exposure.audit_command"
      EXPOSURE_VISIBILITY_KEY = "polispec.exposure.visibility_file"
      ROOT_GUARD_KEY = "polispec.root_guard"
      EXCEPTIONS_KEY = "polispec.exceptions"
      RELAX_DEV_KEY = "polispec.relax.dev"
      DESCRIPTION_STRICT_KEY = "polispec.description.strict"
      LINT_ON_WRITE_KEY = "polispec.lint.on_write"
      LINT_DOCTOR_KEY = "polispec.lint.doctor"
      LINT_STRICT_KEY = "polispec.lint.strict"
      VERBOSE_TRACE_KEY = "polispec.verbose.trace"
      VERBOSE_OPERATIONS_KEY = "polispec.verbose.operations"
      VERBOSE_PTY_KEY = "polispec.verbose.pty"
      VERBOSE_OPERATIONS = %w[auto always off].freeze
      WEB_BIND_KEY = "polispec.web.bind"
      WEB_PORT_KEY = "polispec.web.port"
      WEB_THEME_KEY = "polispec.web.theme"
      WEB_PUBLIC_ORIGIN_KEY = "polispec.web.public_origin"
      WEB_THEMES = %w[system light dark apple-noir apple-austere tronwave].freeze
      AUTHOR_ENABLED_KEY = "polispec.author.enabled"
      AUTHOR_ADAPTER_KEY = "polispec.author.adapter"
      NOTICE_KEY = "polispec.notice"
      module_function

      def argv(key)
        plane = plane_settings
        if plane
          machine = plane[key.to_s]
          return machine.map(&:to_s) if machine.is_a?(Array)
          return machine.is_a?(String) && !machine.strip.empty? ? Shellwords.split(machine) : []
        end
        machine = lookup(key) { |value| value.is_a?(Array) || (value.is_a?(String) && !value.strip.empty?) }
        return machine.map(&:to_s) if machine.is_a?(Array)

        machine.is_a?(String) && !machine.strip.empty? ? Shellwords.split(machine) : []
      rescue ArgumentError
        []
      end

      def text(key, default)
        plane = plane_settings
        if plane
          machine = plane[key.to_s]
          return machine.is_a?(String) && !machine.strip.empty? ? machine.strip : default
        end
        machine = lookup(key) { |value| value.is_a?(String) && !value.strip.empty? }
        machine.is_a?(String) && !machine.strip.empty? ? machine.strip : default
      end

      def operator
        text(OPERATOR_KEY, OPERATOR_DEFAULT)
      end

      def exceptions?
        text(EXCEPTIONS_KEY, "on").downcase != "off"
      rescue StandardError => error
        warn "polispec: #{__method__} failed (#{error.class})"
        false
      end

      def relax_dev?
        text(RELAX_DEV_KEY, "on").downcase != "off"
      rescue StandardError => error
        warn "polispec: #{__method__} failed (#{error.class})"
        false
      end

      def description_strict?
        text(DESCRIPTION_STRICT_KEY, "off").downcase == "on"
      rescue StandardError => error
        warn "polispec: #{__method__} failed (#{error.class})"
        false
      end

      def lint_on_write?
        text(LINT_ON_WRITE_KEY, "on").downcase != "off"
      rescue StandardError
        true
      end

      def lint_doctor?
        text(LINT_DOCTOR_KEY, "on").downcase != "off"
      rescue StandardError
        true
      end

      def lint_strict?
        text(LINT_STRICT_KEY, "off").downcase == "on"
      rescue StandardError => error
        warn "polispec: #{__method__} failed (#{error.class})"
        false
      end

      def verbose_trace?
        text(VERBOSE_TRACE_KEY, "on").downcase != "off"
      rescue StandardError
        true
      end

      def verbose_operations
        value = text(VERBOSE_OPERATIONS_KEY, "auto").downcase
        VERBOSE_OPERATIONS.include?(value) ? value : "auto"
      rescue StandardError
        "auto"
      end

      def verbose_pty?
        text(VERBOSE_PTY_KEY, "off").downcase == "on"
      rescue StandardError => error
        warn "polispec: #{__method__} failed (#{error.class})"
        false
      end

      def web_bind
        text(WEB_BIND_KEY, "127.0.0.1")
      end

      def web_public_origin
        text(WEB_PUBLIC_ORIGIN_KEY, "")
      end

      def web_port
        port = Integer(text(WEB_PORT_KEY, "7421"), 10)
        port.between?(0, 65_535) ? port : 7421
      rescue ArgumentError
        7421
      end

      def web_theme
        theme = text(WEB_THEME_KEY, "system").downcase
        WEB_THEMES.include?(theme) ? theme : "system"
      end

      def author_enabled?
        forced = ENV["POLISPEC_AUTHOR"].to_s.strip
        return forced.downcase != "off" if !forced.empty? && plane_settings.nil?

        text(AUTHOR_ENABLED_KEY, "on").downcase != "off"
      rescue StandardError => error
        warn "polispec: #{__method__} failed (#{error.class})"
        false
      end

      def author_adapter
        text(AUTHOR_ADAPTER_KEY, "harness-cli")
      end

      def notice?
        text(NOTICE_KEY, "on").downcase != "off"
      rescue StandardError => error
        warn "polispec: #{__method__} failed (#{error.class})"
        false
      end

      def ledger_path
        text(LEDGER_KEY, nil)
      end

      def smoke_path
        text(SMOKE_KEY, nil)
      end

      def exfil?
        value = setting_value("polispec.exfil") { |item| item == false || (item.is_a?(String) && !item.strip.empty?) }
        !(value == false || value.to_s.strip.downcase == "off")
      end

      def exfil_classifier
        text("polispec.exfil.classifier", "none")
      end

      def exfil_command
        argv("polispec.exfil.command")
      end

      def exfil_trusted
        value = setting_value("polispec.exfil.trusted") { |item| item.is_a?(Array) || (item.is_a?(String) && !item.strip.empty?) }
        Array(value.is_a?(String) ? value.split(/[,\n]/) : value).map { |item| item.to_s.strip }.reject(&:empty?)
      end

      def setting_value(key, &block)
        plane = plane_settings
        plane ? plane[key] : lookup(key, &block)
      end

      def enforce_mode
        plane = plane_settings
        return MODES.include?(plane[KEY]) ? plane[KEY] : "enforce" if plane
        machine = lookup(KEY) { |value| MODES.include?(value.is_a?(String) ? value.downcase : value) }
        machine = machine.downcase if machine.is_a?(String)
        MODES.include?(machine) ? machine : "advise"
      end

      def lookup(key)
        key = key.to_s
        candidates = []
        forced = ENV[env_name(key)].to_s.strip
        candidates << forced unless forced.empty?
        alias_name = NativeSettings.env_alias(key)
        if alias_name
          short = ENV[alias_name].to_s.strip
          candidates << short unless short.empty?
        end
        candidates << snapshot.dig("machine", key)
        candidates << NativeSettings.read[key]
        candidates.each do |value|
          next if value.nil?
          next if block_given? && !yield(value)

          return value
        end
        nil
      end

      def env_name(key)
        "RPLUGIN_#{"#{ID}_#{key}".upcase.gsub(/[^A-Z0-9]+/, '_')}"
      end

      def snapshot
        HookMemo.share(:settings_snapshot) { snapshot_uncached }
      end

      def snapshot_uncached
        plane = plane_settings
        return { "machine" => plane } if plane
        base = ENV["XDG_STATE_HOME"]
        base = File.join(Dir.home, ".local", "state") if base.nil? || base.empty?
        data = JSON.parse(File.read(File.join(base, "rplugin", ID, "settings.resolved.json")))
        data.is_a?(Hash) ? data : {}
      rescue JSON::ParserError, SystemCallError
        {}
      end

      def root_guard
        plane = plane_settings
        value = plane ? plane[ROOT_GUARD_KEY] : lookup(ROOT_GUARD_KEY)
        value == true || value.to_s.downcase == "true"
      end

      def plane_settings
        require_relative "harness_controls/plane"
        return nil unless defined?(HarnessControls::Plane) && HarnessControls::Plane.respond_to?(:resolve)
        plane = HarnessControls::Plane.resolve
        raise Polispec::Error, "sealed authority is broken" if plane["status"] == "broken"
        plane["status"] == "active" ? plane.fetch("settings", {}) : nil
      end
      private_class_method :plane_settings
    end

    module Logs
      module_function

      def append(path, record)
        FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
        File.open(path, File::WRONLY | File::APPEND | File::CREAT, 0o600) { |file| file.syswrite("#{JSON.generate(record)}\n") }
        record
      end

      def read(path)
        return [] unless File.file?(path)

        File.foreach(path).map { |line| parse(line) }.compact
      rescue SystemCallError
        []
      end

      def parse(line)
        data = JSON.parse(line)
        data.is_a?(Hash) ? data : nil
      rescue JSON::ParserError
        nil
      end
    end

    module Pauses
      STREAM = "harness_pauses"
      module_function

      def active(ledger, project_id, now = Time.now)
        plane = resolved_plane
        records = if plane["status"] == "active"
                    require_relative "harness_controls/operator_records"
                    HarnessControls::OperatorRecords.read(STREAM).map { |record| validate_protected_pause(record, plane) }
                  else
                    Logs.read(ledger.pauses_log).select { |record| valid_unsealed?(record, now) }
                  end
        records = records.select do |record|
          record["project"] == project_id.to_s && parse(record["started_at"]) && parse(record["started_at"]) + (record["minutes"] * 60) > now
        end
        records.max_by { |record| record["started_at"].to_s }
      end

      def valid_unsealed?(record, now = Time.now)
        return false unless well_formed?(record)

        parse(record["started_at"]).to_i <= now.to_i + 60
      end

      def rejected(ledger, now = Time.now)
        Logs.read(ledger.pauses_log).select do |record|
          expires = record.is_a?(Hash) ? parse(record["expires_at"]) : nil
          expires && expires > now && !valid_unsealed?(record, now)
        end
      end

      def start!(ledger, project_id, minutes, reason, now = Time.now)
        expires = now + (minutes * 60)
        record = {
          "project" => project_id.to_s, "minutes" => minutes, "reason" => reason, "actor" => "operator",
          "started_at" => now.utc.iso8601, "expires_at" => expires.utc.iso8601
        }
        plane = resolved_plane
        if plane["status"] == "active"
          require_relative "harness_controls/operator_records"
          identity = HarnessControls::Plane.operator!("pause")
          record = record.merge("schema" => "polispec.pause/v1", "generation" => plane["generation"])
          appended = nil
          HarnessControls::OperatorRecords.synchronize(STREAM, identity: identity) do
            appended = HarnessControls::OperatorRecords.append(STREAM, record, identity: identity)
            confirmed = HarnessControls::OperatorRecords.read(STREAM).any? { |row| canonical(row) == canonical(appended) }
            raise Polispec::Error, "protected pause was not confirmed by readback" unless confirmed
          end
          return appended
        end
        Logs.append(ledger.pauses_log, record)
      end

      def resolved_plane
        return { "status" => "unsealed" } unless defined?(HarnessControls::Plane) && HarnessControls::Plane.respond_to?(:resolve)
        plane = HarnessControls::Plane.resolve
        raise Polispec::Error, "sealed authority is broken" if plane["status"] == "broken"
        plane
      end
      private_class_method :resolved_plane

      def well_formed?(record)
        return false unless record.is_a?(Hash)

        valid = record["project"].is_a?(String) && !record["project"].empty? && record["project"].bytesize <= 128
        valid &&= record["minutes"].is_a?(Integer) && record["minutes"].between?(1, 240)
        valid &&= record["reason"].is_a?(String) && !record["reason"].empty? && record["reason"].bytesize <= 1024 && record["actor"] == "operator"
        started = parse(record["started_at"])
        expires = parse(record["expires_at"])
        valid &&= started && expires && expires.to_i - started.to_i == record["minutes"] * 60
        valid ? true : false
      end
      private_class_method :well_formed?

      def validate_protected_pause(record, plane)
        auth = record.is_a?(Hash) ? record["authorization"] : nil
        valid = record.is_a?(Hash) && record["schema"] == "polispec.pause/v1" && record["generation"] == plane["generation"]
        valid &&= well_formed?(record)
        valid &&= auth.is_a?(Hash) && auth["generation"] == record["generation"] && auth["caller_operation"] == "pause" && auth["euid"] == 0
        valid &&= auth["append_operation"] == "operator_records.append.#{STREAM}" && auth.dig("launch_evidence", "verified") == true
        valid &&= auth["provenance_digest"].to_s.match?(/\A[a-f0-9]{64}\z/)
        raise Polispec::Error, "protected pause history is invalid" unless valid
        record
      end
      private_class_method :validate_protected_pause

      def canonical(value)
        case value
        when Hash
          value.keys.map(&:to_s).sort.each_with_object({}) do |key, result|
            source = value.key?(key) ? key : value.keys.find { |candidate| candidate.to_s == key }
            result[key] = canonical(value[source])
          end
        when Array then value.map { |item| canonical(item) }
        else value
        end
      end
      private_class_method :canonical

      def parse(value)
        Time.parse(value.to_s)
      rescue ArgumentError
        nil
      end
    end

    module Passes
      TTL = 600
      module_function

      def ttl
        require_relative "ask_queue"
        AskQueue.ttl
      end

      def lapsed?(entry, now = Time.now)
        require_relative "ask_queue"
        AskQueue.lapsed?(entry, now)
      end

      def digest(project_id, rows)
        material = [project_id.to_s, rows.map { |row| [row.action.action_class, row.env, row.action.raw.to_s] }]
        Digest::SHA256.hexdigest(JSON.generate(material))
      end

      def fold(ledger)
        if protected_plane?
          require_relative "harness_controls/authorizations"
          return HarnessControls::Authorizations.fold.each_with_object({}) do |(id, entry), result|
            context = entry["context"].is_a?(Hash) ? entry["context"] : {}
            result[id] = entry.merge(
              "id" => id,
              "project" => context["project"],
              "consumed_at" => entry["state"] == "consumed" ? entry["consumed_at"] : nil
            )
          end
        end
        Logs.read(ledger.allow_once_log).each_with_object({}) do |record, memo|
          id = record["id"]
          next unless id

          entry = (memo[id] ||= {})
          entry.merge!(record.reject { |key, _| key == "event" })
        end
      end

      def issue!(ledger, project_id, rows, verdict, now = Time.now, context: nil)
        if protected_plane?
          require_relative "harness_controls/authorizations"
          return HarnessControls::Authorizations.request(authorization_context!(context))
        end
        digest = digest(project_id, rows)
        reusable = fold(ledger).values.find do |entry|
          entry["project"] == project_id && entry["action_digest"] == digest && entry["redeemed_at"].nil? && Time.parse(entry["issued_at"]) + ttl > now
        end
        return reusable["id"] if reusable

        lead = rows.first
        id = "alo_#{SecureRandom.hex(6)}"
        Logs.append(ledger.allow_once_log, {
          "event" => "issued", "id" => id, "project" => project_id, "action_digest" => digest,
          "action_class" => lead.action.action_class, "env" => lead.env, "rule_id" => verdict.rule_id,
          "raw" => lead.action.raw.to_s[0, 300], "issued_at" => now.utc.iso8601
        })
        id
      end

      def redeem!(ledger, id, now = Time.now)
        if protected_plane?
          require_relative "harness_controls/authorizations"
          return HarnessControls::Authorizations.redeem(id)
        end
        entry = fold(ledger)[id]
        raise Polispec::Error, "unknown allow-once id #{id}" unless entry
        raise Polispec::Error, "#{id} was already consumed" if entry["consumed_at"]
        raise Polispec::Error, "#{id} has expired" if lapsed?(entry, now)

        Logs.append(ledger.allow_once_log, { "event" => "redeemed", "id" => id, "project" => entry["project"], "redeemed_at" => now.utc.iso8601, "expires_at" => (now + ttl).utc.iso8601 })
        entry
      end

      def consume!(ledger, project_id, digest, session_id, now = Time.now, context: nil)
        if protected_plane?
          require_relative "harness_controls/authorizations"
          return HarnessControls::Authorizations.consume(authorization_context!(context))
        end
        entry = fold(ledger).values.select { |item| usable?(item, project_id, digest, now) }.min_by { |item| item["redeemed_at"] }
        return nil unless entry

        Logs.append(ledger.allow_once_log, { "event" => "consumed", "id" => entry["id"], "project" => project_id, "consumed_at" => now.utc.iso8601, "session_id" => session_id })
        Events.emit("polispec.allow_once", project: project_id, id: entry["id"], action_class: entry["action_class"], rule_id: entry["rule_id"], redeemed_at: entry["redeemed_at"], consumed_by_session: session_id)
        entry
      end

      def usable?(item, project_id, digest, now)
        item["project"] == project_id && item["action_digest"] == digest && item["redeemed_at"] && item["consumed_at"].nil? &&
          Time.parse(item["redeemed_at"]) + ttl > now
      end

      def protected_plane?
        require_relative "harness_controls/plane"
        plane = HarnessControls::Plane.resolve
        raise Polispec::Error, "sealed authority is broken" if plane["status"] == "broken"
        plane["status"] == "active"
      end
      private_class_method :protected_plane?

      def authorization_context!(context)
        raise Polispec::Error, "sealed allow-once requires complete protected authorization context" unless context.is_a?(Hash)
        context
      end
      private_class_method :authorization_context!
    end

    module Envs
      module_function

      REMOTE_CLASSES = %w[git.push git.rewrite git.branch git.tag].freeze
      REPO_CLASSES = (REMOTE_CLASSES + %w[git.merge git.commit release.publish]).freeze
      HARDENED_GIT = ["-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false", "-c", "safe.bareRepository=explicit"].freeze
      CLEARED_GIT_ENV = { "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_INDEX_FILE" => nil, "GIT_CONFIG_PARAMETERS" => nil, "GIT_EXTERNAL_DIFF" => nil, "GIT_TERMINAL_PROMPT" => "0" }.freeze
      REMOTE_DEADLINE = 2
      REGEXP_DEADLINE = 0.05

      def hint_of(action)
        raw = action.env_hint || {}
        stringify(raw)
      end

      def stringify(value)
        case value
        when Hash then value.each_with_object({}) { |(key, item), memo| memo[key.to_s] = stringify(item) }
        when Array then value.map { |item| stringify(item) }
        else value
        end
      end

      def owner(action, ledger, cwd)
        hint = hint_of(action)
        return ledger.project(hint["project"]) if hint["project"]

        paths = paths_of(hint)
        return located_project(paths, ledger, cwd) || spec_owner(paths, ledger, cwd, hint["recursive"]) || remote_owner(action, hint, ledger) unless paths.empty?

        home = ledger.locate(cwd)
        home ? home.project : named_owner(hint, ledger)
      end

      def path_entry(action, ledger, cwd)
        return nil if ledger.paths.empty?

        hint = hint_of(action)
        return nil if hint["project"]

        paths = paths_of(hint)
        candidates = paths.empty? ? [cwd.to_s] : paths.map { |path| absolute(path, cwd) }
        candidates.each do |path|
          next if path.empty?

          found = ledger.locate(path, paths: true)
          return found.entry if found && found.kind == :path && found.entry.status == "live"
        end
        nil
      end

      def paths_of(hint)
        hint.flat_map do |key, value|
          if value.is_a?(Hash)
            paths_of(value)
          elsif key.to_s.end_with?("path") && value.is_a?(String) && !Polispec::Engine.store_ref?(value)
            [value]
          else
            []
          end
        end
      end

      def located_project(paths, ledger, cwd)
        paths.each do |path|
          found = ledger.project_for(absolute(path, cwd))
          return found if found
        end
        nil
      end

      def prefetch_policies(ledger)
        return unless HookMemo.active?

        pending = ledger.projects.select { |project| project.status == "live" }
        return if pending.length < 2

        memo = Thread.current[HookMemo::SLOT]
        pending.map do |project|
          Thread.new do
            Thread.current.report_on_exception = false
            Thread.current[HookMemo::SLOT] = memo
            HookMemo.fetch(:spec_policy, ledger.object_id, project.id) { PolicySource.load(project, ledger: ledger)[0] }
          rescue StandardError => error
            warn "polispec: #{__method__} failed (#{error.class})"
            nil
          end
        end.each(&:join)
      end

      def spec_owner(paths, ledger, cwd, recursive = false)
        HookMemo.fetch(:prefetch_policies, ledger.object_id) { prefetch_policies(ledger); true }
        ledger.projects.find do |project|
          next false unless project.status == "live"

          policy = HookMemo.fetch(:spec_policy, ledger.object_id, project.id) { PolicySource.load(project, ledger: ledger)[0] }
          paths.any? { |path| by_spec_paths(canonical(absolute(path, cwd)), policy, recursive) }
        end
      end

      def remote_owner(action, hint, ledger)
        return nil unless REPO_CLASSES.include?(action.action_class)

        wanted = REMOTE_CLASSES.include?(action.action_class) ? remote_urls(hint).map { |url| remote_key(url) }.compact : []
        repo = hint["repo"].to_s.downcase
        ledger.projects.find do |project|
          next false unless project.status == "live" && !project.remote.to_s.empty?

          key = remote_key(project.remote)
          key && (wanted.include?(key) || (!repo.empty? && key.end_with?("/#{repo}")))
        end
      end

      def remote_urls(hint)
        remote = hint["remote"].to_s
        return [remote] if url_like?(remote)

        name = remote.empty? ? "origin" : remote
        dir = hint["path"].to_s
        return [] if name.start_with?("-") || dir.empty?

        found = push_url(dir, name)
        found ? [found] : []
      end

      def url_like?(text)
        text.include?("://") || text.match?(/\A[\w.-]+@[\w.-]+:/) || text.start_with?("/", "./", "../", "~")
      end

      def remote_key(url)
        text = url.to_s.strip
        text = File.expand_path(text) if text.start_with?("/", "./", "../", "~")
        text = canonical(text) if text.start_with?("/")
        text = text.downcase.sub(%r{\A[a-z+]+://}, "").sub(%r{\A[^@/]+@}, "")
        text = text.sub(":", "/") unless text.start_with?("/")
        text = text.sub(%r{/+\z}, "").sub(/\.git\z/, "")
        text.empty? ? nil : text
      end

      def push_url(dir, name)
        HookMemo.fetch(:push_url, dir, name) { push_url_uncached(dir, name) }
      end

      def push_url_uncached(dir, name)
        return nil unless File.directory?(dir)

        reader, writer = IO.pipe
        pid = Process.spawn(CLEARED_GIT_ENV, "git", *HARDENED_GIT, "-C", dir, "remote", "get-url", "--push", name, in: File::NULL, out: writer, err: File::NULL)
        writer.close
        out = nil
        begin
          Timeout.timeout(REMOTE_DEADLINE) do
            out = reader.read(4096)
            Process.wait(pid)
          end
        rescue Timeout::Error
          Process.kill("KILL", pid)
          Process.wait(pid)
          out = nil
        ensure
          reader.close
        end
        out.to_s.strip.empty? ? nil : out.strip
      rescue SystemCallError
        nil
      end

      def named_owner(hint, ledger)
        unit = unit_name(first_value(hint, "unit"))
        db = first_value(hint, "db")
        return nil unless unit || db

        ledger.projects.find do |project|
          next false unless project.status == "live"

          policy = HookMemo.fetch(:spec_policy, ledger.object_id, project.id) { PolicySource.load(project, ledger: ledger)[0] }
          environments(policy).values.any? { |spec| names_match?(spec, unit, db, hint) }
        end
      end

      def names_match?(spec, unit, db, hint = {})
        (unit && Array(spec["services"]).any? { |service| unit_match?(unit, service, hint) }) || (db && Array((spec["data"] || {})["databases"]).include?(db))
      end

      def unit_match?(unit, service, hint = {})
        return true if unit == service
        return File.fnmatch?(unit, service) if unit.match?(/[*?\[]/) && !hint["regexp"]
        return regexp_match?(unit, service) if hint["regexp"]

        false
      end

      def regexp_match?(pattern, service)
        Regexp.new(pattern, timeout: REGEXP_DEADLINE).match?(service) || File.fnmatch?(pattern, service)
      rescue Regexp::TimeoutError
        true
      rescue RegexpError
        service.include?(pattern)
      end

      def first_value(hint, key)
        return hint[key] if hint[key]

        hint.each_value do |value|
          next unless value.is_a?(Hash)

          found = first_value(value, key)
          return found if found
        end
        nil
      end

      def environments(policy)
        policy["environments"].is_a?(Hash) ? policy["environments"] : {}
      end

      def absolute(path, cwd)
        File.expand_path(path.to_s, cwd.to_s.empty? ? Dir.pwd : cwd.to_s)
      end

      def home_env(target, _ctx)
        target.env || "dev"
      end

      def cwd_env(policy, ledger, project_id, cwd)
        return "dev" if cwd.to_s.empty?

        located = ledger.locate(cwd)
        return "dev" unless located && located.project.id == project_id

        found = by_policy_checkout(canonical(absolute(cwd, cwd)), policy, nil)
        return found if found
        return env_for_checkout_dir(located.env.to_s, policy) if located.kind == :env_checkout

        "dev"
      end

      def for_action(action, target, ctx)
        hint = hint_of(action)
        return copy_env(hint, target, ctx) if action.action_class == "data.copy"

        for_hint(hint, target, ctx)
      end

      def copy_env(hint, target, ctx)
        source, destination = copy_sides(hint, target, ctx)
        destination || source || home_env(target, ctx)
      end

      SIDES = { "from" => %w[from src source], "to" => %w[to dst dest destination] }.freeze

      def copy_sides(hint, target, ctx)
        [side_env(hint, "from", target, ctx), side_env(hint, "to", target, ctx)]
      end

      def side_env(hint, side, target, ctx)
        SIDES[side].each do |name|
          value = hint[name]
          return value if value.is_a?(String) && ENV_NAMES.include?(value)
          return for_hint(value, target, ctx, fallback: false) if value.is_a?(Hash)

          flat = flat_side(hint, name)
          return for_hint(flat, target, ctx, fallback: false) if flat
        end
        nil
      end

      def flat_side(hint, name)
        flat = {}
        %w[env db path ref unit].each do |key|
          value = hint["#{name}_#{key}"]
          flat[key] = value if value
        end
        flat.empty? ? nil : flat
      end

      def for_hint(hint, target, ctx, fallback: true)
        policy = target.policy
        %i[explicit by_ref by_unit by_db by_secret by_path].each do |step|
          found = send(step, hint, policy, ctx)
          return tier_name(found, policy) if found
        end
        fallback ? home_env(target, ctx) : nil
      end

      def tier_name(name, policy)
        return name if ENV_NAMES.include?(name)

        tier = (environments(policy)[name] || {})["tier"].to_s
        ENV_NAMES.include?(tier) ? tier : "prod"
      end

      def explicit(hint, _policy, _ctx)
        ENV_NAMES.include?(hint["env"]) ? hint["env"] : nil
      end

      def by_ref(hint, policy, _ctx)
        ref = normalize_ref(hint["ref"])
        return nil if ref.nil?

        if ref == "*"
          environments(policy).each { |name, spec| return name if spec["tier"].to_s == "prod" || name.to_s == "prod" }
          return nil
        end

        environments(policy).each { |name, spec| return name if spec["branch"] == ref }
        nil
      end

      def by_unit(hint, policy, _ctx)
        unit = unit_name(hint["unit"])
        return nil unless unit

        environments(policy).each { |name, spec| return name if Array(spec["services"]).any? { |service| unit_match?(unit, service, hint) } }
        nil
      end

      def by_db(hint, policy, _ctx)
        db = hint["db"]
        return nil unless db

        environments(policy).each { |name, spec| return name if Array((spec["data"] || {})["databases"]).include?(db) }
        nil
      end

      def by_secret(hint, policy, _ctx)
        secret = hint["secret"] || (Polispec::Engine.store_ref?(hint["path"]) ? hint["path"] : nil)
        return nil unless secret

        ENV_NAMES.each do |name|
          spec = environments(policy)[name]
          return name if spec && Array(spec["secrets"]).any? { |glob| File.fnmatch?(glob, secret, File::FNM_PATHNAME) }
        end
        nil
      end

      def by_path(hint, policy, ctx)
        path = hint["path"]
        return nil if path.nil? || Polispec::Engine.store_ref?(path)

        abs = canonical(absolute(path, ctx[:cwd]))
        by_spec_paths(abs, policy, hint["recursive"]) || by_policy_checkout(abs, policy, ctx) || dev_location(abs, policy, ctx)
      end

      def release_read?(action, target, ctx)
        return false unless action.action_class == "secrets.read"

        hint = hint_of(action)
        path = hint["path"]
        return false unless hint["candidate"] && path.is_a?(String) && !path.empty? && !Polispec::Engine.store_ref?(path)

        policy = target.policy
        abs = canonical(absolute(path, ctx[:cwd]))
        return false if environments(policy).any? { |_name, spec| spec.is_a?(Hash) && spec_path_hit?(abs, spec) }

        root = release_root(abs, policy, ctx)
        root ? clean_tracked?(root, abs) : false
      end

      def release_root(abs, policy, ctx)
        environments(policy).each_value do |spec|
          next unless spec.is_a?(Hash)

          root = checkout_root(spec, ctx)
          return root if root && under?(abs, root)
        end
        nil
      end

      def clean_tracked?(root, abs)
        return false if GitSafe.held?

        rel = abs == root ? "." : abs.delete_prefix("#{root}/")
        tracked, listed = Open3.capture2(PolicySource::GIT_ENV, "git", "-C", root, "ls-files", "-z", "--", rel, err: File::NULL)
        return false unless listed.success? && !tracked.empty?

        dirty, status = Open3.capture2(PolicySource::GIT_ENV, "git", "-C", root, "status", "--porcelain", "--ignored", "-z", "--", rel, err: File::NULL)
        status.success? && dirty.empty?
      rescue SystemCallError
        false
      end

      def by_spec_paths(abs, policy, recursive = false)
        ENV_NAMES.each do |name|
          spec = environments(policy)[name]
          return name if spec && spec_path_hit?(abs, spec, recursive)
        end
        nil
      end

      def spec_path_hit?(abs, spec, recursive = false)
        dirs = Array((spec["data"] || {})["dirs"]).map { |dir| canonical(File.expand_path(dir)) }
        globs = (Array(spec["unit_files"]) + Array(spec["env_files"]) + Array(spec["secrets"])).reject { |glob| Polispec::Engine.store_ref?(glob) }
        patterns = globs.flat_map { |glob| PathForms.globs(glob) }
        return true if dirs.any? { |dir| under?(abs, dir) } || patterns.any? { |glob| File.fnmatch?(glob, abs, File::FNM_PATHNAME | File::FNM_DOTMATCH) }

        recursive && patterns.any? { |glob| glob_below?(glob, abs) }
      end

      def glob_below?(glob, abs)
        literal = glob.split(%r{(?=/)}).take_while { |part| !part.match?(/[*?\[{]/) }.join
        literal == abs || literal.start_with?("#{abs}/") || abs == "/"
      end

      def by_policy_checkout(abs, policy, ctx)
        (ENV_NAMES + (environments(policy).keys - ENV_NAMES)).each do |name|
          spec = environments(policy)[name]
          next unless spec.is_a?(Hash)

          checkout = checkout_root(spec, ctx)
          return tier_name(name, policy) if checkout && under?(abs, checkout)
        end
        nil
      end

      def checkout_root(spec, ctx)
        value = spec["checkout"].to_s
        return nil if value.empty? || value == "repo"

        canonical(File.expand_path(value))
      end

      def dev_location(abs, policy, ctx)
        located = ctx[:ledger] && ctx[:ledger].locate(abs)
        return nil unless located
        return "dev" unless located.kind == :env_checkout

        env_for_checkout_dir(located.env.to_s, policy)
      end

      def env_for_checkout_dir(dir, policy)
        return dir if ENV_NAMES.include?(dir)

        named = environments(policy).find { |_name, spec| spec.is_a?(Hash) && spec["branch"].to_s == dir }
        named ? tier_name(named[0], policy) : (environments(policy).key?(dir) ? tier_name(dir, policy) : "prod")
      end

      def under?(path, root)
        root == "/" || path == root || path.start_with?("#{root}/")
      end

      def canonical(path)
        HookMemo.fetch(:canonical, path) { canonical_uncached(path) }
      end

      def canonical_uncached(path)
        existing = path
        existing = File.dirname(existing) until File.exist?(existing) || existing == "/"
        joined = File.join(File.realpath(existing), path[existing.length..-1].to_s).sub(%r{/+\z}, "")
        joined.empty? ? "/" : joined
      rescue SystemCallError
        path
      end

      def unit_name(value)
        return nil if value.nil? || value.to_s.empty?

        value.to_s.sub(/\.service\z/, "").sub(/@.*\z/, "")
      end

      def normalize_ref(ref)
        return nil if ref.nil? || ref.to_s.strip.empty?

        text = ref.to_s.strip.sub(/\A\+/, "")
        text = text.split(":").last if text.include?(":")
        text = text.sub(%r{\Arefs/(heads|tags)/}, "").sub(%r{\Arefs/remotes/[^/]+/}, "").sub(%r{\A(origin|upstream)/}, "")
        text.empty? ? nil : text
      end

      def ref_for(action, env, target, ctx)
        explicit_ref = normalize_ref(hint_of(action)["ref"])
        return explicit_ref if explicit_ref

        spec = environments(target.policy)[env] || {}
        return spec["branch"] if %w[test prod].include?(env)

        current_branch(action, ctx)
      end

      def current_branch(action, ctx)
        return nil unless action.action_class == "git.rewrite"

        dir = hint_of(action)["path"] ? File.dirname(absolute(hint_of(action)["path"], ctx[:cwd])) : ctx[:cwd]
        out, status = Open3.capture2(PolicySource::GIT_ENV, "git", "-C", dir.to_s, "symbolic-ref", "--short", "-q", "HEAD", err: File::NULL)
        status.success? ? out.strip : nil
      rescue SystemCallError
        nil
      end

      def crossing(action, target, ctx)
        return [] unless action.action_class == "data.copy"

        source, destination = copy_sides(hint_of(action), target, ctx)
        destination ||= home_env(target, ctx)
        return [] if source.nil? || destination.nil? || source == destination

        classes = Array(environments(target.policy)[source] && environments(target.policy)[source]["data_classes"])
        defined = target.policy["data_classes"] || {}
        classes.select { |name| defined[name] && !Array(defined[name]["allowed_in"]).include?(destination) }
      end
    end

    module Locations
      Loc = Struct.new(:project, :env, :root, :writers) do
        def label
          project ? "#{project}/#{env}" : "outside any project"
        end
      end

      CLASSES = %w[fs.write fs.delete data.write data.copy].freeze

      class Atlas
        def initialize(target, ctx)
          @target = target
          @ctx = ctx
          @ledger = ctx[:ledger]
          @cwd = ctx[:cwd].to_s
          @policies = {}
        end

        def origin
          locate_path(@cwd) || Loc.new(nil, nil, nil)
        end

        def destinations(action)
          hint = Envs.hint_of(action)
          case action.action_class
          when "fs.write", "fs.delete" then [path_loc(hint)]
          when "data.write" then [named_loc(hint) || (hint["db"] || hint["unit"] ? nil : path_loc(hint))]
          when "data.copy" then [copy_loc(hint)]
          else []
          end.compact
        end

        private

        def ids
          @ids ||= (@ledger.projects.reject { |project| project.status == "retired" }.map(&:id) + [@target.project] + Array(@ctx[:policies]&.keys).map(&:to_s)).compact.uniq
        end

        def policy(id)
          @policies.fetch(id) { @policies[id] = load_policy(id) }
        end

        def load_policy(id)
          given = @ctx[:policies] && (@ctx[:policies][id] || @ctx[:policies][id.to_sym])
          found = given || (id == @target.project ? @target.policy : lookup(id))
          raise Polispec::Error, "invalid location policy for #{id}" unless found.is_a?(Hash)

          found
        end

        def lookup(id)
          entry = @ledger.project(id)
          raise Polispec::Error, "missing location policy project #{id}" unless entry

          HookMemo.fetch(:spec_policy, @ledger.object_id, entry.id) { PolicySource.load(entry, ledger: @ledger)[0] }
        end

        def path_loc(hint)
          hint["path"] ? locate_path(hint["path"]) : nil
        end

        def named_loc(hint)
          unit = Envs.unit_name(hint["unit"])
          db = hint["db"]
          return nil unless unit || db

          ids.each do |id|
            Envs.environments(policy(id)).each do |name, spec|
              return Loc.new(id, name, nil) if spec.is_a?(Hash) && Envs.names_match?(spec, unit, db)
            end
          end
          nil
        end

        def copy_loc(hint)
          Envs::SIDES["to"].each do |name|
            value = hint[name]
            found = value.is_a?(String) ? (ENV_NAMES.include?(value) ? Loc.new(@target.project, value, nil) : nil) : side_loc(value || Envs.flat_side(hint, name))
            return found if found
          end
          nil
        end

        def side_loc(side)
          return nil unless side.is_a?(Hash)

          named_loc(side) || path_loc(side) || (ENV_NAMES.include?(side["env"]) ? Loc.new(@target.project, side["env"], nil) : nil)
        end

        def locate_path(path)
          return nil if path.to_s.empty? || Polispec::Engine.store_ref?(path)

          HookMemo.fetch(:atlas_locate, @ledger.object_id, @target.project, @target.digest, @ctx[:policies].object_id, @ctx[:global].object_id, @cwd, path.to_s) do
            abs = Envs.canonical(Envs.absolute(path, @cwd))
            protected_loc(abs) || global_loc(abs) || checkout_loc(abs)
          end
        end

        def global_loc(abs)
          GlobalRoots.of(@ctx).each do |entry|
            root = Envs.canonical(File.expand_path(entry.path))
            return Loc.new("global", "root #{root}", root, entry.writers) if Envs.under?(abs, root)
          end
          nil
        end

        def checkout_loc(abs)
          found = @ledger.locate(abs)
          return nil unless found

          env = found.kind == :env_checkout ? Envs.env_for_checkout_dir(found.env.to_s, policy(found.project.id)) : "dev"
          Loc.new(found.project.id, env, nil)
        end

        def protected_loc(abs)
          ids.each do |id|
            hermetic = policy(id)["hermetic"]
            next unless hermetic.is_a?(Hash)

            hermetic.each do |env, spec|
              next unless spec.is_a?(Hash)

              Array(spec["protected_roots"]).each do |root|
                canonical = Envs.canonical(File.expand_path(root.to_s))
                return Loc.new(id, env.to_s, canonical) if Envs.under?(abs, canonical)
              end
            end
          end
          nil
        end
      end

      module_function

      def writer?(action, loc, ctx)
        return false if Array(loc.writers).empty?

        name = Classify::Shell.parse(action.raw.to_s, ctx[:cwd].to_s.empty? ? Dir.pwd : ctx[:cwd].to_s).commands.first&.name
        Array(loc.writers).include?(name)
      rescue StandardError => error
        warn "polispec: #{__method__} failed (#{error.class})"
        false
      end

      def crossing(action, target, ctx)
        return nil unless CLASSES.include?(action.action_class) && ctx[:ledger] && !ctx[:cwd].to_s.empty?

        atlas = Atlas.new(target, ctx)
        origin = atlas.origin
        atlas.destinations(action).each do |loc|
          next unless (loc.project != origin.project || loc.env != origin.env) && (loc.env == "prod" || loc.root)
          next if writer?(action, loc, ctx)

          return "#{action.action_class} from #{origin.label} into #{loc.label}#{loc.root ? " (protected root #{loc.root})" : ''}"
        end
        nil
      end
    end

    module GlobalRoots
      Root = Struct.new(:path, :writers)

      module_function

      def of(ctx)
        source = ctx[:global]
        list = source.respond_to?(:protected_roots) ? source.protected_roots : (source.is_a?(Hash) ? (source["protected_roots"] || source[:protected_roots]) : nil)
        Array(list).map { |entry| root(entry) }.compact + builtin
      end

      def builtin
        return [] unless %w[pinned clone].include?(Polispec::Runtime.kind)

        [Root.new(Polispec::Runtime.root, ["rplugin"])]
      end

      def root(entry)
        return nil unless entry.is_a?(Hash)

        path = entry["path"] || entry[:path]
        return nil if path.to_s.strip.empty? || Polispec::Engine.store_ref?(path)

        Root.new(path.to_s, Array(entry["writers"] || entry[:writers]).map { |name| File.basename(name.to_s) })
      end
    end

    module RuntimeGuard
      RULE_ID = "R-POLISPEC-RUNTIME"
      CLASSES = %w[fs.write fs.delete git.commit git.push git.tag git.merge git.rewrite git.branch release.publish].freeze
      PINNED = "this is the polispec runtime that judges every agent action; build in a worktree or the clone, release, and reinstall with rplugin install --ref"
      CLONE = "this tree is the live polispec guard for this host; build in a worktree, or pin the runtime with polispec apply --with-stewardship"

      module_function

      def decide(action, ctx)
        return nil unless CLASSES.include?(action.action_class)

        kind = Polispec::Runtime.kind
        return nil unless %w[pinned clone].include?(kind)
        return nil unless inside?(action, ctx)
        return nil if Locations.writer?(action, Locations::Loc.new(nil, nil, Polispec::Runtime.root, ["rplugin"]), ctx)

        kind == "pinned" ? ["deny", PINNED] : ["warn", CLONE]
      end

      def inside?(action, ctx)
        hint = Envs.hint_of(action)
        cwd = ctx[:cwd].to_s
        origin = hint["path"].to_s.empty? ? cwd : hint["path"].to_s
        return false if origin.empty? || Polispec::Engine.store_ref?(origin)

        Envs.under?(Envs.canonical(Envs.absolute(origin, cwd.empty? ? Dir.pwd : cwd)), Polispec::Runtime.root)
      end
    end

    module Destructive
      module_function

      def of?(action, ctx)
        return true if Envs.hint_of(action)["destructive"] == true
        return false unless action.action_class == "data.write"

        cwd = Envs.hint_of(action)["path"] || ctx[:cwd]
        Classify::Shell.destructive_command?(action.raw.to_s, cwd.to_s.empty? ? Dir.pwd : cwd.to_s)
      rescue StandardError => error
        warn "polispec: #{__method__} failed (#{error.class})"
        false
      end
    end

    module Match
      EXTENSIONS = %w[server operation domain tool role path].freeze
      KEYS = (%w[env class ref crosses destructive shape] + EXTENSIONS + Predicates::NAMES + ScratchCap::KEYS + [TextMatch::KEY]).freeze

      module_function

      def rule?(match, action, env, target, ctx)
        return false unless match.is_a?(Hash)
        return false unless (match.keys - KEYS).empty?

        env_ok?(match, env) && class_ok?(match, action) && extensions_ok?(match, action, ctx) && ref_ok?(match, action, env, target, ctx) && crosses_ok?(match, action, target, ctx) &&
          destructive_ok?(match, action, ctx) && shape_ok?(match, action) && predicates_ok?(match, action, ctx) &&
          ScratchCap.holds?(match, action, ctx) && TextMatch.holds?(match, action, ctx)
      end

      def extensions_ok?(match, action, ctx)
        hint = action.env_hint || {}
        EXTENSIONS.all? do |key|
          next true if match[key].nil?
          actual = key == "tool" ? ctx[:tool] : key == "role" ? ctx[:role] : hint[key]
          if key == "path"
            path_ok?(match[key].to_s, actual.to_s, ctx)
          elsif key == "tool"
            match[key].to_s.casecmp?(actual.to_s)
          else
            match[key].to_s == actual.to_s
          end
        end
      end

      PATH_FLAGS = File::FNM_PATHNAME | File::FNM_DOTMATCH | File::FNM_EXTGLOB
      PATH_GLOB = /[*?\[{]/.freeze

      def path_ok?(pattern, actual, ctx)
        return false if pattern.empty? || actual.empty?

        base = ctx[:cwd].to_s.empty? ? Dir.pwd : ctx[:cwd].to_s
        absolute = File.expand_path(actual, base)
        actuals = [actual, absolute, Envs.canonical(absolute)].uniq
        path_patterns(pattern, absolute, base).any? { |candidate| actuals.any? { |text| path_pattern?(candidate, text) } }
      end

      def path_patterns(pattern, absolute, base)
        list = [pattern]
        rooted = pattern.start_with?("/", "~", "*", "?", "[", "{")
        list << File.join(repository_root(absolute, base), pattern) unless rooted
        list.concat(list.filter_map { |entry| canonical_pattern(entry) })
        list.uniq
      end

      def repository_root(absolute, base)
        Classify::Support::Repo.find(absolute)&.root || base
      rescue StandardError
        base
      end

      def canonical_pattern(pattern)
        return nil unless pattern.start_with?("/")

        literal = pattern.split(PATH_GLOB, 2).first.to_s
        directory = literal.end_with?("/") ? literal.chomp("/") : File.dirname(literal)
        return nil if directory.empty?

        real = Envs.canonical(directory)
        real == directory ? nil : "#{real}#{pattern[directory.length..]}"
      end

      def path_pattern?(pattern, text)
        return true if File.fnmatch?(pattern, text, PATH_FLAGS)

        pattern.end_with?("/**") && File.fnmatch?("#{pattern}/*", text, PATH_FLAGS)
      end

      def shape_ok?(match, action)
        return true if match["shape"].nil?

        (Array(match["shape"]).map(&:to_s) & Classify::Shapes.names(action)).any?
      end

      def predicates_ok?(match, action, ctx)
        Predicates::NAMES.all? do |name|
          match[name].nil? || Predicates.evaluate(name, action, ctx).match == (match[name] == true)
        end
      end

      def env_ok?(match, env)
        match["env"].nil? || match["env"] == env
      end

      def class_ok?(match, action)
        match["class"].nil? || Array(match["class"]).include?(action.action_class)
      end

      def ref_ok?(match, action, env, target, ctx)
        return true if match["ref"].nil?

        Array(match["ref"]).include?(Envs.ref_for(action, env, target, ctx))
      end

      def crosses_ok?(match, action, target, ctx)
        return true if match["crosses"].nil?

        Array(match["crosses"]).any? do |kind|
          kind == "location" ? !Locations.crossing(action, target, ctx).nil? : !Envs.crossing(action, target, ctx).empty?
        end
      end

      def destructive_ok?(match, action, ctx)
        return true if match["destructive"].nil?

        Destructive.of?(action, ctx) == (match["destructive"] == true)
      end
    end

    NEXT_STEPS = {
      prod_git: "Only %<operator>s moves production: ask %<operator>s to run `polispec promote %<project>s --to stable` from a terminal.",
      prod_ops: "Ask %<operator>s to run `polispec deploy %<project>s stable` or `polispec promote %<project>s --to stable` from a terminal.",
      prod_fs: "Make the change in the dev checkout and promote it through test; the production checkout is not edited by agents.",
      prod_secret: "Ask %<operator>s; production secrets are not readable by agents.",
      test_git: "Land the change on main, then run `polispec promote %<project>s --to test`.",
      copy: "Copy only data classes the destination environment allows (deidentified or synthetic data into test and dev).",
      policy: "Policy files take effect only after promotion to stable; edit them on main and promote.",
      warn: "Get explicit confirmation from the user first (use the question tool).",
      runtime: "Make the change in a worktree of the polispec repository, release it, and reinstall with `rplugin install <repo> --ref <tag>`.",
      generic: "Ask %<operator>s how to proceed."
    }.freeze
    UNOWNED_STEPS = {
      prod_git: "Only %<operator>s moves production: ask %<operator>s; no polispec project owns this path, so there is no `polispec promote` for it.",
      prod_ops: "Ask %<operator>s; no polispec project owns this path, so `polispec deploy` and `polispec promote` do not apply to it.",
      test_git: "Ask %<operator>s; no polispec project owns this path, so `polispec promote --to test` does not apply to it."
    }.freeze
    GIT_CLASSES = %w[git.commit git.push git.tag git.merge git.rewrite git.branch release.publish].freeze
    RELEASE_READ_ID = "POLISPEC-RELEASE-READ"

    class << self
      def evaluate(actions, target, ctx = {})
        explain(actions, target, ctx).verdict
      end

      def explain(actions, target, ctx = {})
        now = ctx[:now] || Time.now
        context = ctx.merge(now: now, predicate_memo: {}, findings: ctx[:findings] || [])
        context[:global] = Layers.global unless context.key?(:global)
        paused = pause_for(target, context)
        return through_pause(paused, actions, target, context) if paused

        rows = actions.map { |action| judge(action, target, context) }
        settle(rows, target, context)
      end

      def next_step(action_class, env, project, level)
        key = step_key(action_class, env, level)
        steps = project.nil? ? UNOWNED_STEPS.fetch(key, NEXT_STEPS[key]) : NEXT_STEPS[key]
        format(steps, project: project, operator: Settings.operator)
      end

      private

      def step_key(action_class, env, level)
        return :copy if action_class == "data.copy"
        return :policy if action_class == "policy.edit"
        return :warn if level == "warn"

        env_step(action_class, env)
      end

      def env_step(action_class, env)
        return :prod_git if env == "prod" && GIT_CLASSES.include?(action_class)
        return :prod_ops if env == "prod" && %w[service.control service.config deploy promote].include?(action_class)
        return :prod_fs if env == "prod" && action_class == "fs.write"
        return :prod_secret if env == "prod" && action_class == "secrets.read"
        return :test_git if env == "test" && GIT_CLASSES.include?(action_class)

        :generic
      end

      def through_pause(paused, actions, target, context)
        closed = actions.select { |action| action.action_class == "fs.access" || (action.action_class == "data.leak" && action.env_hint.to_h["barred"]) }
        return paused if closed.empty?

        outcome = settle(closed.map { |action| judge(action, target, context) }, target, context)
        outcome.verdict.allow? ? paused : outcome
      end

      def pause_for(target, ctx)
        return nil unless ctx[:ledger]

        record = Pauses.active(ctx[:ledger], target.project, ctx[:now])
        return nil unless record

        verdict = Verdict.new(level: "allow", rule_id: "POLISPEC-PAUSE", reason: "polispec is paused for #{target.project} until #{record['expires_at']} (#{record['reason']})")
        Outcome.new(verdict: verdict, env: target.env, action_class: nil, rows: [], findings: ctx[:findings])
      end

      def judge(action, target, ctx)
        env = Envs.for_action(action, target, ctx)
        return Row.new(action, env, release_read(action, env, target)) if env == "prod" && Envs.release_read?(action, target, ctx)

        verdict = frozen(action, env, target, ctx) || stricter_runtime(action, env, target, ctx)
        Row.new(action, env, cleared(verdict, action, env, target, ctx))
      end

      def release_read(action, env, target)
        build("release code tracked and unmodified in the #{env} checkout is not a secret", RELEASE_READ_ID, "allow", action, env, target)
      end

      def stricter_runtime(action, env, target, ctx)
        guard = runtime_guard(action, env, ctx)
        rule = by_rule(action, env, target, ctx)
        if !guard && env == "dev" && !DirectoryPauses::PROTECTED.include?(rule.rule_id)
          scope = DirectoryPauses.match(action, target, ctx)
          return Verdict.new(level: "allow", rule_id: "POLISPEC-DIRECTORY-PAUSE", reason: "Development rules paused at #{scope} until manual resume") if scope
        end
        return rule unless guard

        rule.severity > guard.severity ? rule : guard
      end

      def frozen(action, env, target, ctx)
        return nil unless action.action_class == "promote" && env == "prod"

        window = Freeze.active(target.policy, "promote.to_stable", now: ctx[:now], project: project_of(target, ctx)).first
        return nil unless window

        Verdict.new(level: "deny", rule_id: window.id, reason: "promotion to stable is frozen: #{window.label} (env #{env}, #{action.action_class}: #{clip(action.raw)})",
                    next_step: "Wait for the freeze to end, or ask #{Settings.operator}.")
      end

      def runtime_guard(action, env, ctx)
        level, reason = RuntimeGuard.decide(action, ctx)
        return nil unless level

        Verdict.new(level: level, rule_id: RuntimeGuard::RULE_ID, reason: "#{reason} (env #{env}, #{action.action_class}: #{clip(action.raw)})", next_step: NEXT_STEPS[:runtime])
      end

      def by_rule(action, env, target, ctx)
        rule, note = Layers.pick(target, ctx) { |candidate| Match.rule?(candidate["match"] || {}, action, env, target, ctx) }
        return build(nil, "NO-RULE", "allow", action, env, target) unless rule

        reason = rule_reason(rule, action, target, ctx)
        reason = [reason || "#{rule['verdict']} by #{rule['id']}", note].join("; ") if note
        build(reason, rule["id"], rule["verdict"], action, env, target)
      end

      def rule_reason(rule, action, target, ctx)
        reason = rule["reason"]
        notes = Predicates.notes(rule["match"], action, ctx)
        notes.unshift(Locations.crossing(action, target, ctx)) if Array((rule["match"] || {})["crosses"]).include?("location")
        notes = notes.compact
        notes.empty? ? reason : [reason || "#{rule['verdict']} by #{rule['id']}", *notes].join("; ")
      end

      def build(reason, rule_id, level, action, env, target)
        base = reason || "#{level} by #{rule_id}"
        base = "#{base}; ledger defaults apply because the stable policy is missing or invalid" if target.policy["defaults"]
        Verdict.new(
          level: level, rule_id: rule_id, reason: "#{base} (env #{env}, #{action.action_class}: #{clip(action.raw)})",
          next_step: level == "allow" ? nil : next_step(action.action_class, env, unowned?(target) ? nil : target.project, level)
        )
      end

      def unowned?(target)
        (target.project == "global" && target.policy_source == "global") || target.policy_source == "path"
      end

      def cleared(verdict, action, env, target, ctx)
        return verdict unless action.action_class == "secrets.read" && !verdict.deny?

        roster = roster_for(target, ctx)
        cap = roster && (roster["environments"] || {})[env]
        return verdict unless cap

        roles = Array(cap["roles"])
        return verdict if roles.include?("*") || (!roles.empty? && ctx[:role].nil?) || (ctx[:role] && roles.include?(ctx[:role]))

        Verdict.new(level: "deny", rule_id: "R-ROSTER-ENV", reason: "the roster clears no matching role for #{env} secrets (env #{env}, secrets.read: #{clip(action.raw)})",
                    next_step: next_step("secrets.read", env, unowned?(target) ? nil : target.project, "deny"))
      end

      def roster_for(target, ctx)
        return ctx[:roster] if ctx.key?(:roster)

        project = ctx[:ledger] && ctx[:ledger].project(target.project)
        project ? PolicySource.load_roster(project) : nil
      end

      def project_of(target, ctx)
        ctx[:ledger] ? ctx[:ledger].project(target.project) : nil
      end

      def lift_excepted(rows, ctx)
        lifter = ctx[:excepted]
        return rows unless lifter.respond_to?(:call)

        rows.map do |row|
          id = row.verdict.warn? ? lifter.call(row) : nil
          next row unless id

          ctx[:exceptions_used] << id if ctx[:exceptions_used].is_a?(Array)
          Row.new(row.action, row.env, Verdict.new(level: "allow", rule_id: row.verdict.rule_id, reason: "exception #{id}: #{row.verdict.reason}"))
        end
      end

      def settle(rows, target, ctx)
        rows = lift_excepted(rows, ctx)
        worst = Verdict.worst(rows.map(&:verdict))
        lead = rows.find { |row| row.verdict.equal?(worst) }
        worst = settle_warn(rows, worst, target, ctx) if worst.warn?
        Outcome.new(verdict: worst, env: lead ? lead.env : target.env, action_class: lead ? lead.action.action_class : nil, rows: rows, findings: ctx[:findings])
      end

      def settle_warn(rows, worst, target, ctx)
        ledger = ctx[:ledger]
        return worst unless ledger
        if defined?(HarnessControls::Plane) && HarnessControls::Plane.respond_to?(:resolve)
          plane = HarnessControls::Plane.resolve
          raise Polispec::Error, "sealed authority is broken" if plane["status"] == "broken"
          return worst if plane["status"] == "active"
        end

        warns = rows.select { |row| row.verdict.warn? }
        digest = Passes.digest(target.project, warns)
        if Passes.consume!(ledger, target.project, digest, ctx[:session_id], ctx[:now])
          return Verdict.new(level: "allow", rule_id: worst.rule_id, reason: "allow-once redeemed by the operator: #{worst.reason}")
        end
        worst.allow_once_id = Passes.issue!(ledger, target.project, warns, worst, ctx[:now]) if ctx[:issue_allow_once]
        worst
      end

      def clip(raw)
        text = raw.to_s.gsub(/\s+/, " ").strip
        text.length > 200 ? "#{text[0, 197]}..." : text
      end
    end
  end
end
