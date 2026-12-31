#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "json"
require_relative "../shield"

module Polispec
  module Shield
    module Seen
      KEEP = 7 * 86_400
      NAME_LIMIT = 128
      READ_LIMIT = 262_144
      SWEEP_LIMIT = 2000

      module_function

      def dir
        File.join(Shield.state_dir, "seen")
      end

      def name(session)
        text = session.to_s.b.gsub(/[^A-Za-z0-9._-]/n, "_").byteslice(0, NAME_LIMIT).to_s
        text = "unknown" if text.empty?
        text.start_with?(".") ? "_#{text}" : text
      end

      def path(session)
        File.join(dir, name(session))
      end

      def record(session, entry, tool, count)
        Shield.ensure_dir(dir)
        line = "#{JSON.generate('entry' => entry, 'at' => Time.now.to_i, 'tool' => tool.to_s[0, 128], 'count' => count)}\n"
        File.open(path(session), File::RDWR | File::CREAT, 0o600) do |file|
          file.flock(File::LOCK_EX)
          rows = parse(file.read(READ_LIMIT).to_s)
          kept = rows.select { |row| fresh?(row) }
          if kept.length < rows.length || file.size > READ_LIMIT
            file.truncate(0)
            file.rewind
            kept.last(500).each { |row| file.write("#{JSON.generate(row)}\n") }
          end
          file.seek(0, IO::SEEK_END)
          file.write(line)
        end
        sweep
      end

      def parse(text)
        text.each_line.filter_map do |line|
          row = JSON.parse(line)
          row if row.is_a?(Hash)
        rescue JSON::ParserError
          { "entry" => "*", "at" => Time.now.to_i }
        end
      end

      def fresh?(row)
        Time.now.to_i - row["at"].to_i < KEEP
      end

      def rows(session)
        parse(File.open(path(session), "rb") { |file| file.read(READ_LIMIT).to_s }).select { |row| fresh?(row) }
      rescue Errno::ENOENT
        []
      end

      def met?(session, entry)
        rows(session).any? { |row| row["entry"] == entry || row["entry"] == "*" }
      end

      def sessions
        return [] unless File.directory?(dir)

        Dir.children(dir).sort.first(SWEEP_LIMIT).filter_map do |session|
          found = rows(session)
          { "session" => session, "rows" => found } unless found.empty?
        end
      end

      def clear(session)
        File.delete(path(session))
        true
      rescue Errno::ENOENT
        false
      end

      def sweep
        cutoff = Time.now - KEEP
        Dir.children(dir).first(SWEEP_LIMIT).each do |child|
          file = File.join(dir, child)
          File.delete(file) if File.mtime(file) < cutoff
        end
      rescue Errno::ENOENT
        nil
      end
    end
  end
end
