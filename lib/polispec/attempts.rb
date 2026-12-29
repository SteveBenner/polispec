#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require "json"
require "yaml"
require "fileutils"

module Polispec
  module Attempts
    DIR = "attempts"
    LIMIT = 3600
    MAX_ENTRIES = 256
    SWEEP_AGE = 7 * 86_400
    SWEEP_BATCH = 32
    HINTS_PATH = File.expand_path("../../config/unparsed_hints.yml", __dir__)
    GENERIC_HINT = "Rewrite the line in plain form, with literal paths and commands.".freeze

    class Unavailable < StandardError; end

    module_function

    def dir
      File.join(State.home, DIR)
    end

    def file_for(session_id)
      name = session_id.to_s.gsub(/[^A-Za-z0-9._-]/, "_")[0, 128]
      return nil if name.empty? || name.start_with?(".")

      File.join(dir, name)
    end

    def sighting(session_id, digest, now: Time.now)
      file = file_for(session_id)
      raise Unavailable, "no session id" unless file
      raise Unavailable, "no call digest" if digest.to_s.empty?

      FileUtils.mkdir_p(dir, mode: 0o700)
      stamp = now.to_i
      outcome = nil
      File.open("#{file}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        entries = read(file).select { |_, seen| seen.is_a?(Integer) && stamp - seen < LIMIT }
        if entries.key?(digest)
          outcome = :repeat
        else
          entries[digest] = stamp
          entries = entries.sort_by { |_, seen| seen }.last(MAX_ENTRIES).to_h
          write(file, entries)
          outcome = :first
        end
      end
      sweep(file, now)
      outcome
    rescue SystemCallError, JSON::ParserError, IOError => error
      raise Unavailable, "attempt store: #{error.class}"
    end

    def read(file)
      return {} unless File.file?(file)

      data = JSON.parse(File.read(file))
      raise JSON::ParserError, "not an object" unless data.is_a?(Hash)

      data
    end

    def write(file, entries)
      temp = "#{file}.#{Process.pid}.tmp"
      File.write(temp, "#{JSON.generate(entries)}\n", perm: 0o600)
      File.rename(temp, file)
    end

    def sweep(keep, now)
      cutoff = now - SWEEP_AGE
      stale = Dir.children(dir).first(SWEEP_BATCH * 4).map { |name| File.join(dir, name) }.select do |path|
        path != keep && path != "#{keep}.lock" && File.file?(path) && File.mtime(path) < cutoff
      end
      stale.first(SWEEP_BATCH).each { |path| remove(path) }
    rescue SystemCallError
      nil
    end

    def remove(path)
      File.delete(path)
    rescue SystemCallError
      false
    end

    def hint(reason)
      table = hints
      exact = table["reasons"].is_a?(Hash) ? table["reasons"][reason.to_s] : nil
      return exact if exact

      Array(table["patterns"]).each do |row|
        next unless row.is_a?(Hash) && row["match"].is_a?(String)

        return row["hint"] if Regexp.new(row["match"]).match?(reason.to_s) && row["hint"].is_a?(String)
      end
      table["generic"].is_a?(String) ? table["generic"] : GENERIC_HINT
    end

    def hints
      @hints ||= begin
        data = YAML.safe_load(File.read(HINTS_PATH), aliases: false)
        data.is_a?(Hash) ? data : {}
      rescue SystemCallError, Psych::Exception
        {}
      end
    end
  end
end
