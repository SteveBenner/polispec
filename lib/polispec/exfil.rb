#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "time"
require_relative "state"
require_relative "events"
require_relative "editions"
require_relative "types"
require_relative "exfil/finding"

module Polispec
  module Exfil
    MATCH_RULE = "POLISPEC-EXFIL-MATCH"
    UNCLEAR_RULE = "POLISPEC-EXFIL-UNCLEAR"
    UNAVAILABLE_RULE = "POLISPEC-EXFIL-UNAVAILABLE"
    CLASSIFIER_KEY = "polispec.exfil.classifier"
    COMMAND_KEY = "polispec.exfil.command"
    POSTTOOL_HARNESSES = %w[claude codex].freeze
    SILENT_TOOLS = %w[todowrite todoread taskcreate taskupdate tasklist taskget taskstop exitplanmode enterplanmode askuserquestion toolsearch enterworktree exitworktree killshell killbash update_plan].freeze
    LOCAL_READ_TOOLS = %w[read notebookread read_file view view_image grep search_file_content read_many_files glob list_directory search_files].freeze
    FETCH_TOOLS = %w[webfetch web_fetch].freeze
    SEARCH_WEB_TOOLS = %w[websearch web_search google_web_search].freeze
    PUBLISH_TOOLS = %w[artifact artifactdata remotetrigger pushnotification senduserfile projectsend project_send].freeze
    SEND_TOOLS = (FETCH_TOOLS + SEARCH_WEB_TOOLS + PUBLISH_TOOLS).freeze
    SENSITIVE_NEEDLES = [
      ".env", "/.ssh", ".ssh/", "\"id_", "/id_", ".aws", "gcloud", ".azure", ".kube", ".docker", "netrc", "pgpass", ".npmrc", ".pypirc",
      "credentials", "gh/hosts", ".pem", ".key", ".agekey", ".p12", ".pfx", ".jks", ".keystore", ".kdbx", "tfstate", ".tfvars",
      "secrets.y", "service-account", "service_account", "shadow", "/environ", "login data", "cookies", "key4.db", "_history",
      ".histfile", "fish_history", ".gnupg", "keyring", ".ovpn", "/wg", "\"wg"
    ].freeze
    HEALTH_SECONDS = 7 * 86_400
    HEALTH_DETAIL = 300
    SEND_HINT = %r{\b(?:curl|wget|ncat|netcat|nc|scp|sftp|rsync|ssh|ftp|telnet|socat|rclone|sendmail|gsutil)\b|/dev/(?:tcp|udp)/|\b(?:https?|ftp)://}.freeze

    Outcome = Struct.new(:verdict, :commit, keyword_init: true)

    module_function

    def send_capable?(calls)
      require_relative "classify/tool"
      acting = Classify::Support::BASH_TOOLS + ["monitor"] + Classify::Tool::WRITE_TOOLS + Classify::Tool::PATCH_TOOLS + SEND_TOOLS
      Array(calls).any? do |tool, data|
        name = tool.to_s.downcase
        acting.include?(name) || name.start_with?("mcp__") || remote_agent?(name, data)
      end
    rescue StandardError, ScriptError => error
      warn "polispec: exfil could not tell whether a call sends (#{error.class})"
      true
    end

    def remote_agent?(name, data)
      return false unless data.is_a?(Hash)

      (%w[agent task].include?(name) && data["isolation"].to_s == "remote") || (name == "sendmessage" && data["to"].to_s.start_with?("bridge:"))
    end

    def scrubbed(value)
      text = value.to_s
      return text if text.encoding == Encoding::UTF_8 && text.valid_encoding?

      text.dup.force_encoding(Encoding::UTF_8).scrub("?")
    end

    def carries_data?(text)
      require_relative "exfil/detect"
      findings, = Detect.scan(scrubbed(text), key: SecureRandom.random_bytes(32))
      !findings.empty?
    rescue StandardError, ScriptError => error
      warn "polispec: exfil could not check a text before showing it (#{error.class})"
      true
    end

    def unavailable(cause)
      Verdict.new(level: ask_level, rule_id: UNAVAILABLE_RULE, reason: "the exfiltration check did not finish for this send: #{cause}", next_step: "Approve only if this call should send data. The same call is likely to run out again; send less at once, and if small sends fail too, run polispec doctor.")
    end

    def dir
      File.join(State.home, "exfil")
    end

    def key_path
      File.join(State.home, "exfil.key")
    end

    def health_path
      File.join(dir, "health.json")
    end

    def edition
      Editions.current
    end

    def switch_locked?
      !Editions.allowed?("exfil.switch", edition)
    end

    def enabled?
      return true if switch_locked?

      Engine::Settings.exfil?
    rescue StandardError => error
      warn "polispec: exfil switch could not be read (#{error.class})"
      true
    end

    def ask_level
      Editions.included?("exfil.ask", edition) ? "warn" : "deny"
    end

    def trusted
      Engine::Settings.exfil_trusted
    end

    def silent_tool?(name)
      SILENT_TOOLS.include?(name.to_s.downcase)
    end

    def note(kind, detail)
      text = scrubbed(detail)[0, HEALTH_DETAIL]
      text = "detail withheld because it carried data" if carries_data?(text)
      Events.emit("polispec.finding", project: nil, kind: kind, detail: text, policy_source: nil) if first_of_window?(kind, text)
      nil
    rescue StandardError => error
      warn "polispec: #{kind} finding could not be recorded (#{error.class})"
      nil
    end

    def first_of_window?(kind, detail)
      record_health(kind, detail)
    rescue SystemCallError, JSON::GeneratorError => error
      warn "polispec: #{kind} finding could not be counted (#{error.class})"
      true
    end

    def record_health(kind, detail)
      FileUtils.mkdir_p(dir, mode: 0o700)
      File.open(File.join(dir, "health.lock"), File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        data = health
        row = data[kind]
        now = Time.now.to_f
        opened = !row || now - row["since"].to_f >= HEALTH_SECONDS
        changed = opened || row["detail"] != detail
        data[kind] = { "at" => now, "since" => opened ? now : row["since"], "count" => opened ? 1 : row["count"].to_i + 1, "detail" => detail }
        temp = "#{health_path}.#{Process.pid}"
        File.open(temp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |file| file.write(JSON.generate(data)) }
        File.rename(temp, health_path)
        changed
      end
    end

    def health
      data = JSON.parse(File.read(health_path))
      return {} unless data.is_a?(Hash)

      data.select { |_, row| row.is_a?(Hash) && Time.now.to_f - row["at"].to_f < HEALTH_SECONDS }
    rescue SystemCallError, JSON::ParserError
      {}
    end
  end
end
