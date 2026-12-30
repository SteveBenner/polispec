#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "fileutils"
require "json"
require "zlib"
require_relative "state"

module Polispec
  module EventLog
    STREAM = "events"
    LOCK = "events.lock"
    KEY = "polispec.events.max_mb"
    MEGABYTE = 1024 * 1024
    ROTATE_BYTES = 16 * MEGABYTE
    DEFAULT_MB = 1024
    MIN_MB = 32
    MAX_MB = 1_048_576
    CHUNK = MEGABYTE
    FAILURES = [SystemCallError, IOError, Zlib::Error].freeze

    module_function

    def path
      State.log_path(STREAM)
    end

    def max_bytes
      value = Integer(Engine::Settings.text(KEY, DEFAULT_MB.to_s), 10)
      (value.between?(MIN_MB, MAX_MB) ? value : DEFAULT_MB) * MEGABYTE
    rescue Polispec::Error, SystemCallError, ArgumentError, TypeError
      DEFAULT_MB * MEGABYTE
    end

    def raw_files
      Dir.glob(File.join(State.home, "events.*.jsonl")).sort
    end

    def rotated_files
      (raw_files + Dir.glob(File.join(State.home, "events.*.jsonl.gz"))).sort
    end

    def append(record)
      rotate if due?
      State.append_jsonl(STREAM, record)
    end

    def due?
      File.size?(path).to_i > ROTATE_BYTES
    end

    def rotate
      File.open(File.join(State.home, LOCK), File::RDWR | File::CREAT, 0o600) do |lock|
        next unless lock.flock(File::LOCK_EX | File::LOCK_NB) && due?

        File.rename(path, File.join(State.home, "events.#{Time.now.utc.strftime('%Y%m%dT%H%M%S%LZ')}.jsonl"))
        raw_files.each { |file| compress(file) }
        trim(max_bytes - ROTATE_BYTES)
      end
    rescue *FAILURES => failure
      Trace.info("event log not rotated", error: "#{failure.class}: #{failure.message}") if Trace.on?
    end

    def compress(file)
      temp = "#{file}.gz.tmp"
      copied = 0
      File.open(temp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |out|
        writer = Zlib::GzipWriter.new(out, Zlib::BEST_SPEED)
        File.open(file, "rb") do |source|
          while (chunk = source.read(CHUNK))
            writer.write(chunk)
            copied += chunk.bytesize
          end
        end
        writer.finish
      end
      File.rename(temp, "#{file}.gz")
      File.delete(file) if File.size(file) == copied
    end

    def trim(budget)
      kept = 0
      rotated_files.reverse_each do |file|
        kept += File.size(file)
        File.delete(file) if kept > budget
      end
    end
  end
end
