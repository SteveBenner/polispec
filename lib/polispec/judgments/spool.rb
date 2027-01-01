#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "digest"
require "fileutils"
require "json"
require_relative "../state"

module Polispec
  module Judgments
    module Spool
      SCHEMA = "polispec.spool/v1"
      OVERRIDE_ENV = "POLISPEC_JUDGE_SPOOL"
      REJECTED = "rejected"
      DRAIN_BATCH = 256
      SPOOL_FILES = 20_000
      LISTING_CAP = SPOOL_FILES * 2
      SPOOL_RECORD_BYTES = 1_048_576
      COUNT_EVERY = 64
      REJECTED_FILES = 100
      STALE_TEMP_SECONDS = 60
      TEMP_SWEEP = 256
      HASH_CHARS = 16
      SEQUENCE_MODULO = 1_000_000
      NAME = /\A\d{20}-\d+-\d{6}\.json\z/.freeze
      TEMP = /\A\.\d{20}-\d+-\d{6}\.json\.tmp\z/.freeze
      BROKEN_FILE = [Errno::EACCES, Errno::EPERM, Errno::EISDIR, Errno::ELOOP, Errno::ENXIO].freeze

      module_function

      def location
        forced = ENV[OVERRIDE_ENV].to_s
        return forced if forced.start_with?("/") && !sealed?

        base = runtime_base
        base && File.join(base, "polispec", Digest::SHA256.hexdigest(State.home)[0, HASH_CHARS], "spool")
      end

      def sealed?
        require_relative "../harness_controls/plane"
        HarnessControls::Plane.resolve["status"] != "unsealed"
      end

      def runtime_base
        user = "/run/user/#{Process.uid}"
        return user if owned_directory?(user)

        named = ENV["XDG_RUNTIME_DIR"].to_s
        named.start_with?("/") && owned_directory?(named) ? named : nil
      end

      def owned_directory?(path)
        stat = File.stat(path)
        stat.directory? && stat.uid == Process.uid
      rescue SystemCallError
        false
      end

      def usable?(path)
        stat = File.lstat(path)
        stat.directory? && stat.uid == Process.uid && (stat.mode & 0o077).zero? && (stat.mode & 0o700) == 0o700
      rescue SystemCallError
        false
      end

      def existing
        path = location
        path && usable?(path) ? path : nil
      end

      def dir
        path = location
        return nil unless path

        FileUtils.mkdir_p(path, mode: 0o700) unless File.symlink?(path) || File.directory?(path)
        usable?(path) ? path : nil
      rescue SystemCallError
        nil
      end

      def put(record)
        temp = nil
        target = dir
        return false unless target && !full?(target)

        text = JSON.generate(record)
        return false if text.bytesize > SPOOL_RECORD_BYTES

        @sequence = (@sequence.to_i + 1) % SEQUENCE_MODULO
        name = format("%020d-%d-%06d.json", Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond), Process.pid, @sequence)
        temp = File.join(target, ".#{name}.tmp")
        File.open(temp, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(text) }
        File.rename(temp, File.join(target, name))
        @counted += 1
        true
      rescue SystemCallError, IOError, JSON::JSONError, EncodingError => error
        Trace.info("judgment record not spooled", error: "#{error.class}: #{error.message}") if Trace.on?
        discard(temp)
        false
      end

      def discard(temp)
        File.delete(temp) if temp && File.file?(temp)
      rescue SystemCallError => error
        Trace.info("spool temp file not removed", error: error.class.name) if Trace.on?
      end

      def full?(target)
        if @puts.to_i % COUNT_EVERY == 0 || @counted_dir != target
          @counted = record_names(target).length
          @counted_dir = target
        end
        @puts = @puts.to_i + 1
        @counted >= SPOOL_FILES
      end

      def record_names(target)
        Dir.each_child(target).lazy.grep(NAME).first(LISTING_CAP)
      end

      def pending?
        target = existing
        !target.nil? && Dir.each_child(target).any? { |name| NAME.match?(name) }
      rescue Errno::ENOENT
        false
      end

      def count
        target = existing
        target ? record_names(target).length : 0
      rescue Errno::ENOENT
        0
      end

      def take(limit, bytes: nil)
        target = existing
        return [] unless target

        sweep_temps(target)
        taken = []
        used = 0
        record_names(target).sort.first(limit).each do |name|
          loaded = load_record(File.join(target, name))
          next if loaded == :gone

          if loaded.is_a?(String)
            yield name, loaded if reject(name) && block_given?
            next
          end
          record, size = loaded
          used += size
          break if bytes && used > bytes && !taken.empty?

          taken << [name, record]
        end
        taken
      end

      def load_record(path)
        stat = File.lstat(path)
        return "not a regular file" unless stat.file?
        return "over #{SPOOL_RECORD_BYTES} bytes" if stat.size > SPOOL_RECORD_BYTES

        text = File.binread(path, SPOOL_RECORD_BYTES + 1).to_s.force_encoding(Encoding::UTF_8)
        return "not UTF-8" unless text.valid_encoding?

        record = JSON.parse(text)
        shaped?(record) ? [record, text.bytesize] : "not a #{SCHEMA} record"
      rescue Errno::ENOENT
        :gone
      rescue JSON::ParserError
        "not JSON"
      rescue *BROKEN_FILE => error
        "unreadable (#{error.class})"
      end

      def shaped?(record)
        return false unless record.is_a?(Hash) && record["schema"] == SCHEMA

        body = record["body"]
        return false unless body.nil? || (body.is_a?(Hash) && body["schema"] == Judgments::SCHEMA)
        return false unless record["ask"].nil? || record["ask"].is_a?(Hash)

        events = record["events"]
        events.is_a?(Array) && events.all? { |item| item.is_a?(Array) && item.length == 2 && item[0].is_a?(String) && item[1].is_a?(Hash) }
      end

      def drop(names)
        target = existing
        return unless target

        names.each do |name|
          File.delete(File.join(target, name))
        rescue Errno::ENOENT
          next
        end
      end

      def reject(name)
        target = existing
        return false unless target

        source = File.join(target, name)
        keep_rejected(target, source, name) || remove(source)
      end

      def keep_rejected(target, source, name)
        pen = File.join(File.dirname(target), REJECTED)
        FileUtils.mkdir_p(pen, mode: 0o700)
        held = Dir.children(pen).sort
        held.first([held.length - REJECTED_FILES + 1, 0].max).each { |old| remove(File.join(pen, old)) }
        File.rename(source, File.join(pen, name))
        true
      rescue SystemCallError => error
        Judgments.note_stall(error)
        false
      end

      def remove(path)
        File.delete(path)
        true
      rescue Errno::ENOENT
        false
      rescue SystemCallError => error
        Judgments.note_stall(error)
        false
      end

      def sweep_temps(target)
        cutoff = Time.now - STALE_TEMP_SECONDS
        Dir.each_child(target).lazy.grep(TEMP).first(TEMP_SWEEP).each do |name|
          path = File.join(target, name)
          File.delete(path) if File.mtime(path) < cutoff
        rescue Errno::ENOENT
          next
        end
      end
    end
  end
end
