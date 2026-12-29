#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require "fileutils"
require "json"
require_relative "state"

module Polispec
  module Rewrite
    SETTING_KEY = "polispec.rewrite.ulimit"
    BLOCKS_KEY = "polispec.rewrite.ulimit_blocks"
    DEFAULT_BLOCKS = 131_072
    RULE_ID = "POLISPEC-REWRITE-ULIMIT"
    DIR = "rewrites"
    WINDOW = 3600
    CAPACITY = 256
    FAILURES = [Polispec::Error, SystemCallError, IOError, ArgumentError].freeze

    module_function

    def enabled?
      Engine::Settings.text(SETTING_KEY, "off").downcase == "on"
    rescue *FAILURES
      false
    end

    def blocks
      value = Engine::Settings.text(BLOCKS_KEY, nil) || Engine::Settings.snapshot.dig("machine", BLOCKS_KEY)
      count = value.is_a?(Integer) ? value : (value.to_s.match?(/\A[0-9]+\z/) ? value.to_s.to_i : 0)
      count.positive? ? count : DEFAULT_BLOCKS
    rescue *FAILURES
      DEFAULT_BLOCKS
    end

    def prefix(count)
      "ulimit -f #{count}; "
    end

    def candidate(tool_input, count)
      return nil unless tool_input.is_a?(Hash) && tool_input["command"].is_a?(String) && !tool_input["command"].strip.empty?

      tool_input.merge("command" => "#{prefix(count)}#{tool_input['command']}")
    end

    def dir
      File.join(State.home, DIR)
    end

    def file_for(session_id)
      name = session_id.to_s.gsub(/[^A-Za-z0-9._-]/, "_")[0, 128]
      return nil if name.empty? || name.start_with?(".")

      File.join(dir, name)
    end

    def claim(session_id, digest, now: Time.now)
      file = file_for(session_id)
      return false unless file && !digest.to_s.empty?

      FileUtils.mkdir_p(File.dirname(file), mode: 0o700)
      File.open("#{file}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
        return false unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        stamp = now.to_i
        seen = load_entries(file).select { |_, at| stamp - at < WINDOW }
        return false if seen.key?(digest)

        seen[digest] = stamp
        store(file, seen.sort_by { |_, at| at }.last(CAPACITY).to_h)
        true
      end
    rescue *FAILURES
      false
    end

    def load_entries(file)
      return {} unless File.file?(file)

      data = JSON.parse(File.read(file))
      data.is_a?(Hash) ? data.select { |key, value| key.is_a?(String) && value.is_a?(Integer) } : {}
    rescue JSON::ParserError
      {}
    end

    def store(file, entries)
      temp = "#{file}.#{Process.pid}.tmp"
      File.write(temp, JSON.generate(entries), perm: 0o600)
      File.rename(temp, file)
    end
  end
end
