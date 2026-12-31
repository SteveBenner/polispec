# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "shellwords"

module Polispec
  module Wall
    module Later
      FILE_BYTES = 4 * 1024 * 1024
      ENTRY_LIMIT = 500
      NAMED_LIMIT = 200
      CLAUDE_OPEN = %w[projects todos plans].freeze
      CODEX_OPEN = %w[memories log].freeze
      PROJECT_FOLDERS = %w[hooks skills commands agents].freeze
      LINKING_FOLDERS = %w[hooks skills commands agents rules plugins prompts].freeze
      HOME_FOLDERS = %w[.config/systemd/user .local/share/systemd/user .config/autostart .config/environment.d .local/share/dbus-1/services].freeze
      MAC_FOLDERS = ["Library/LaunchAgents", "Library/Application Support/com.apple.backgroundtaskmanagementagent"].freeze
      COMMAND_KEYS = %w[command args apiKeyHelper awsAuthRefresh awsCredentialExport otelHeadersHelper headersHelper].freeze

      module_function

      def home_folders
        HOME_FOLDERS.map { |name| File.join(Dir.home, name) }
      end

      def mac_folders
        MAC_FOLDERS.map { |name| File.join(Dir.home, name) }
      end

      def claude_records(claude)
        [File.join(Dir.home, ".claude.json"), File.join(claude, ".claude.json")]
      end

      def open_places(claude, codex)
        job = ENV["CLAUDE_JOB_DIR"].to_s
        own = job.start_with?("#{claude}/") ? [File.join(job, "tmp")] : []
        CLAUDE_OPEN.map { |name| File.join(claude, name) } + CODEX_OPEN.map { |name| File.join(codex, name) } + own
      end

      def project_places(project)
        PROJECT_FOLDERS.map { |name| File.join(project, ".claude", name) } << File.join(project, ".mcp.json")
      end

      def linked_targets(homes)
        homes.flat_map { |home| [home, *LINKING_FOLDERS.map { |name| File.join(home, name) }] }.flat_map { |folder| targets(folder) }.first(ENTRY_LIMIT)
      end

      def targets(folder)
        return [] unless File.directory?(folder)

        Dir.children(folder).first(ENTRY_LIMIT).filter_map do |name|
          entry = File.join(folder, name)
          File.realpath(entry) if File.symlink?(entry) && File.exist?(entry)
        end
      end

      def named(project, claude, codex)
        records = claude_records(claude) + [File.join(project, ".mcp.json"), File.join(codex, "hooks.json")]
        settings = [claude, File.join(project, ".claude")].flat_map { |dir| %w[settings.json settings.local.json].map { |name| File.join(dir, name) } }
        texts = (settings + records).flat_map { |file| json_commands(file) } + toml_commands(File.join(codex, "config.toml"))
        texts.flat_map { |text| files_of(text, project, claude) }.uniq.first(NAMED_LIMIT)
      end

      def read(file)
        return nil unless File.file?(file) && File.size(file) <= FILE_BYTES

        File.read(file, encoding: "UTF-8").scrub
      end

      def json_commands(file)
        text = read(file)
        text ? collect(JSON.parse(text), []) : []
      rescue JSON::ParserError
        []
      end

      def collect(value, found, key = nil)
        case value
        when Hash then value.each { |name, item| collect(item, found, name) }
        when Array then value.each { |item| collect(item, found, key) }
        when String then found << value if COMMAND_KEYS.include?(key)
        end
        found
      end

      def toml_commands(file)
        read(file).to_s.lines.grep(/\A\s*(?:notify|command|args)\s*=/).flat_map { |line| line.scan(/"((?:[^"\\]|\\.)*)"|'([^']*)'/).map(&:compact).flatten }
      end

      def words(text)
        text.shellsplit
      rescue ArgumentError
        text.split
      end

      def files_of(text, project, claude)
        values = { "HOME" => Dir.home, "CLAUDE_PROJECT_DIR" => project, "CLAUDE_CONFIG_DIR" => claude }
        words(text).each_with_index.filter_map do |word, index|
          path = word.sub(/\A[<>]+/, "").sub(/[;&|]+\z/, "").gsub(/\$\{?(HOME|CLAUDE_PROJECT_DIR|CLAUDE_CONFIG_DIR)\}?/) { values[Regexp.last_match(1)] }
          path = File.join(Dir.home, path[2..-1]) if path.start_with?("~/")
          next on_path(path) if index.zero? && !path.include?("/")
          next unless path.include?("/") && !path.include?("\0")

          full = File.expand_path(path, project)
          full if File.file?(full) && !full.start_with?("/usr/", "/bin/", "/dev/", "/proc/")
        end
      end

      def on_path(name)
        dirs = (ENV["POLISPEC_USER_PATH"] || ENV["PATH"]).to_s.split(File::PATH_SEPARATOR).select { |dir| dir.start_with?("#{Dir.home}/") }
        dirs.map { |dir| File.join(dir, name) }.find { |file| File.file?(file) && File.executable?(file) }
      end
    end
  end
end
