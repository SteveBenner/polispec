#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "fileutils"
require_relative "error"
require_relative "../native_pin"

module Polispec
  module HostBackup
    module Store
      FOLDER = "harness-backup"
      LOCK_WAIT_S = 120
      LOCK_POLL_S = 0.1
      INDEX_BYTES = 64 * 1024 * 1024
      SIZE_WALK_LIMIT = 500_000

      module_function

      def root
        File.join(NativePin.data_home, FOLDER)
      end

      def repo_dir
        File.join(root, "repo")
      end

      def zips_dir
        File.join(root, "zips")
      end

      def index_path
        File.join(root, "index.jsonl")
      end

      def lock_path
        File.join(root, "lock")
      end

      def declined_path
        File.join(root, "git-declined")
      end

      def exists?
        File.directory?(root) || File.symlink?(root)
      end

      def ensure!
        FileUtils.mkdir_p(File.dirname(root), mode: 0o700)
        safe_dir!(root, create: true)
        safe_dir!(zips_dir, create: true)
        root
      end

      def safe_dir!(path, create: false)
        stat = lstat(path)
        if stat.nil?
          return false unless create

          make_dir(path)
          stat = File.lstat(path)
        end
        refuse(path, "is a symbolic link") if stat.symlink?
        refuse(path, "is not a folder") unless stat.directory?
        refuse(path, "belongs to another user") unless stat.uid == Process.euid
        refuse(path, "is writable by its group or by others") unless (stat.mode & 0o022).zero?
        File.chmod(0o700, path) unless (stat.mode & 0o777) == 0o700
        true
      end

      def safe_file!(path)
        stat = lstat(path)
        return false if stat.nil?

        refuse(path, "is a symbolic link") if stat.symlink?
        refuse(path, "is not a regular file") unless stat.file?
        refuse(path, "belongs to another user") unless stat.uid == Process.euid
        refuse(path, "is writable by its group or by others") unless (stat.mode & 0o022).zero?
        true
      end

      def lstat(path)
        File.lstat(path)
      rescue Errno::ENOENT
        nil
      end

      def make_dir(path)
        Dir.mkdir(path, 0o700)
      rescue Errno::EEXIST
        Trace.info("backup folder appeared meanwhile", path: Trace.path(path))
      end

      def refuse(path, why)
        raise Failed, "#{path} #{why}"
      end

      def locked
        ensure!
        safe_file!(lock_path)
        File.open(lock_path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |handle|
          deadline = clock + LOCK_WAIT_S
          until handle.flock(File::LOCK_EX | File::LOCK_NB)
            raise Failed, "another polispec backup held #{lock_path} for #{LOCK_WAIT_S} seconds" if clock > deadline

            sleep LOCK_POLL_S
          end
          yield
        end
      end

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def append(record)
        safe_file!(index_path)
        File.open(index_path, File::WRONLY | File::APPEND | File::CREAT | File::NOFOLLOW, 0o600) do |handle|
          handle.write("#{JSON.generate(record)}\n")
          handle.flush
          handle.fsync
        end
      end

      def records
        return [] unless safe_file!(index_path)

        raise Failed, "#{index_path} is over #{INDEX_BYTES} bytes" if File.size(index_path) > INDEX_BYTES

        found = {}
        File.foreach(index_path, encoding: "UTF-8") do |line|
          row = parse_line(line)
          next unless row

          row["removed"] ? found.delete(row["id"]) : found[row["id"]] = row
        end
        found.values
      end

      def parse_line(line)
        row = JSON.parse(line.scrub)
        row.is_a?(Hash) && row["id"].is_a?(String) ? row : nil
      rescue JSON::ParserError => e
        warn "polispec: harness backup: a damaged line in #{index_path} was skipped (#{e.class})"
        nil
      end

      def find(id)
        records.find { |row| row["id"] == id }
      end

      def size
        return 0 unless File.directory?(root)

        total = 0
        seen = 0
        queue = [root]
        until queue.empty?
          dir = queue.pop
          Dir.each_child(dir) do |name|
            seen += 1
            break if seen > SIZE_WALK_LIMIT

            path = File.join(dir, name)
            stat = lstat(path)
            next unless stat

            stat.directory? ? queue << path : total += stat.size
          end
        end
        total
      end
    end
  end
end
