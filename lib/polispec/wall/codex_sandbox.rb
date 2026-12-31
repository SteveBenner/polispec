#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require_relative "../wall"

module Polispec
  module Wall
    module CodexSandbox
      MINIMUM = "0.173.0"
      HEAD_BYTES = 4 * 1024 * 1024
      CHUNK_BYTES = 1024 * 1024
      SEARCH_BYTES = 64 * 1024 * 1024
      CALL_BYTES = 4 * 1024 * 1024
      WAIT_SECONDS = 1.0
      PAUSE_SECONDS = 0.05
      OUTSIDE = %w[require_escalated with_additional_permissions].freeze
      OFFER = "`polispec install --harness codex` offers the entry"

      module_function

      def refusal(input, folders)
        path = input.transcript_path.to_s
        turn = input.turn_id.to_s
        return unknown("Codex gave no session record for this call") if turn.empty? || path.empty? || !File.file?(path)

        version = version_of(path)
        return unknown("this Codex session was started by #{version ? "version #{version}" : 'an unknown version'}; #{MINIMUM} or later is needed, in a new session") unless current?(version)

        context = turn_context(path, turn)
        return unknown("the session record holds no settings for this turn") unless context

        judged(context, folders) || escalated(path, input.tool_use_id.to_s)
      rescue StandardError => error
        unknown("the session record cannot be read (#{error.class})")
      end

      def unknown(why)
        "a folder is closed and it cannot be told whether Codex's own sandbox hides it from this command: #{why}"
      end

      def version_of(path)
        head = File.open(path, "rb") { |file| file.gets("\n", HEAD_BYTES).to_s }
        row = JSON.parse(head.force_encoding("UTF-8"))
        row["type"] == "session_meta" ? row.dig("payload", "cli_version").to_s[/\A\d+\.\d+\.\d+/] : nil
      rescue JSON::ParserError
        nil
      end

      def current?(version)
        !version.nil? && (version.split(".").map(&:to_i) <=> MINIMUM.split(".").map(&:to_i)) >= 0
      end

      def turn_context(path, turn)
        until_time = clock + WAIT_SECONDS
        loop do
          found = search(path, turn)
          return found if found || clock > until_time

          sleep PAUSE_SECONDS
        end
      end

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def search(path, turn)
        each_line_from_end(path, SEARCH_BYTES) do |line|
          next unless line.include?('"turn_context"')

          row = parsed(line)
          return row["payload"] if row && row["type"] == "turn_context" && row["payload"].is_a?(Hash) && row["payload"]["turn_id"] == turn
        end
        nil
      end

      def parsed(line)
        row = JSON.parse(line.dup.force_encoding("UTF-8"))
        row.is_a?(Hash) ? row : nil
      rescue JSON::ParserError, EncodingError
        nil
      end

      def each_line_from_end(path, limit)
        File.open(path, "rb") do |file|
          position = file.size
          floor = [position - limit, 0].max
          rest = "".b
          while position > floor
            step = [CHUNK_BYTES, position - floor].min
            position -= step
            file.seek(position)
            lines = (file.read(step).to_s + rest).split("\n".b, -1)
            rest = lines.shift.to_s
            lines.reverse_each { |line| yield line unless line.empty? }
          end
          yield rest if position.zero? && !rest.empty?
        end
      end

      def judged(context, folders)
        profile = context["permission_profile"]
        kind = profile.is_a?(Hash) ? profile["type"] : nil
        return "a folder is closed and this Codex session runs without its own sandbox (full access or bypass); select a permission profile that denies the folder" unless kind == "managed"

        files = profile["file_system"]
        return "a folder is closed and this Codex permission profile does not restrict the file system; select a permission profile that denies the folder" unless files.is_a?(Hash) && files["type"] == "restricted" && files["entries"].is_a?(Array)

        entries = files["entries"].grep(Hash).map { |entry| [entry_path(entry["path"]), entry["access"].to_s] }.select(&:first)
        folders.each do |folder|
          said = denied(folder, entries, context["cwd"].to_s)
          return said if said
        end
        opened(files["entries"].grep(Hash))
      end

      def opened(rows)
        require_relative "guarded"
        reach = rows.filter_map do |row|
          path = entry_path(row["path"]) || special_path(row["path"])
          path && [path, row["access"].to_s]
        end
        free = Guarded.open_places
        reach = reach.reject { |path, _| free.any? { |dir| path == dir || path.start_with?("#{dir}/") } }
        Guarded.host_wide.each do |kept|
          over = reach.select { |path, _| path == "/" || kept == path || kept.start_with?("#{path}/") }.max_by { |path, _| path.length }
          inner = reach.find { |path, access| access == "write" && path.start_with?("#{kept}/") }
          next unless inner || over&.last == "write"

          return "a folder is closed and Codex's active permission profile can write #{kept}, which keeps polispec working; its owner takes that write access out of the profile, or starts Codex in another folder"
        end
        nil
      end

      def special_path(value)
        return nil unless value.is_a?(Hash) && value["type"] == "special"

        case value.dig("value", "kind")
        when "root" then "/"
        when "slash_tmp" then "/tmp"
        when "tmpdir" then ENV["TMPDIR"].to_s.start_with?("/") ? File.expand_path(ENV["TMPDIR"]) : nil
        end
      end

      def entry_path(value)
        return nil unless value.is_a?(Hash) && value["type"] == "path"

        text = value["path"].to_s
        text = text.sub(%r{\Afile://(?:localhost)?}, "").gsub(/%\h\h/) { |code| code[1, 2].hex.chr }.force_encoding("UTF-8") if text.start_with?("file://")
        text.start_with?("/") ? File.expand_path(text) : nil
      end

      def within?(folder, path, root)
        inner = folder.nocase ? path.downcase : path
        outer = folder.nocase ? root.downcase : root
        inner == outer || inner.start_with?(outer == "/" ? "/" : "#{outer}/")
      end

      def denied(folder, entries, cwd)
        folder.roots.each do |root|
          unless entries.any? { |path, access| %w[deny none].include?(access) && within?(folder, root, path) }
            return "a folder is closed and Codex's active permission profile does not deny it. Its owner adds \"#{root}\" = \"deny\" under [permissions.NAME.filesystem] of the active profile and starts a new session; #{OFFER}. A sandbox_mode setting or --sandbox replaces the profile and must be removed"
          end
          if entries.any? { |path, access| !%w[deny none].include?(access) && within?(folder, path, root) }
            return "a folder is closed and Codex's active permission profile also opens a path inside #{root}; its owner removes that entry"
          end
          return "a folder is closed and this Codex session works inside #{root}; start it outside the folder" if !cwd.empty? && within?(folder, cwd, root)
        end
        nil
      end

      def escalated(path, call)
        return nil if call.empty?

        each_line_from_end(path, CALL_BYTES) do |line|
          next unless line.include?(call)

          payload = parsed(line).to_h["payload"]
          next unless payload.is_a?(Hash) && payload["call_id"] == call && payload["type"] == "function_call"

          given = parsed(payload["arguments"].to_s).to_h
          asked = OUTSIDE.include?(given["sandbox_permissions"]) || given["with_escalated_permissions"] == true
          return asked ? "a folder is closed and this call asks to run outside Codex's sandbox or to widen it; run it without that request" : nil
        end
        nil
      end
    end
  end
end
