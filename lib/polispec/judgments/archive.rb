#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "digest"
require "json"
require "time"
require "zlib"

module Polispec
  module Judgments
    ARCHIVE_LOCK = "judgments.archive.lock"
    ARCHIVE_SECONDS = 30 * 86_400
    ARCHIVE_PER_ROTATION = 2
    PACKED = ".gz"
    ROTATED_NAME = /\Ajudgments\.(\d{8}T\d{6}\d{3}Z)\.jsonl\z/

    class PackedHandle
      TRAILER_BYTES = 4

      attr_reader :size

      def initialize(file)
        @file = file
        file.seek(-TRAILER_BYTES, IO::SEEK_END)
        @size = file.read(TRAILER_BYTES).unpack1("V")
        restart
      end

      def stat
        @file.stat
      end

      def pread(length, offset)
        restart if offset < @position
        while @position < offset
          skipped = @reader.read([offset - @position, CHUNK_BYTES].min)
          raise EOFError, "compressed journal file ended early" if skipped.nil?

          @position += skipped.bytesize
        end
        chunk = @reader.read(length)
        raise EOFError, "compressed journal file ended early" if chunk.nil?

        @position += chunk.bytesize
        chunk
      end

      def close
        @file.close
      end

      private

      def restart
        @file.rewind
        @reader = Zlib::GzipReader.new(@file)
        @position = 0
      end
    end

    module_function

    def packed?(file)
      file.end_with?(PACKED)
    end

    def rotated_files
      raw = Dir.glob(File.join(State.home, "judgments.*.jsonl"))
      packed = Dir.glob(File.join(State.home, "judgments.*.jsonl#{PACKED}")).reject { |file| raw.include?(file.delete_suffix(PACKED)) }
      (raw + packed).sort_by { |file| file.delete_suffix(PACKED) }
    end

    def open_handle(file)
      handle = open_current(file)
      packed?(handle.path) ? PackedHandle.new(handle) : handle
    end

    def open_current(file)
      File.open(file, "rb")
    rescue Errno::ENOENT
      raise if packed?(file)

      File.open("#{file}#{PACKED}", "rb")
    end

    def each_line_of(file, &block)
      handle = open_current(file)
      return handle.set_encoding(Encoding::UTF_8).each_line(&block) unless packed?(handle.path)

      Zlib::GzipReader.new(handle, external_encoding: Encoding::UTF_8).each_line(&block)
    ensure
      handle&.close
    end

    def tail_chunk(file, bytes)
      handle = open_handle(file)
      size = handle.size
      return [+"", size] if size.zero?

      start = [size - bytes, 0].max
      [handle.pread(size - start, start), size]
    ensure
      handle&.close
    end

    def archivable(older_than, now: Time.now)
      raw = rotated_files.reject { |file| packed?(file) || file == files.last }
      raw.select do |file|
        stamp = File.basename(file)[ROTATED_NAME, 1]
        stamp && Time.strptime("#{stamp.delete_suffix('Z')} UTC", "%Y%m%dT%H%M%S%L %Z") < now - older_than
      end
    end

    def archive!(older_than: ARCHIVE_SECONDS, limit: nil)
      done = []
      File.open(File.join(State.home, ARCHIVE_LOCK), File::RDWR | File::CREAT, 0o600) do |lock|
        raise Polispec::Error, "another process is already compressing the judgment journal" unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        list = archivable(older_than)
        list = list.first(limit) if limit
        list.each { |file| done << pack(file) }
      end
      done
    end

    def archive_after_rotation
      archive!(limit: ARCHIVE_PER_ROTATION)
    rescue Polispec::Error, SystemCallError, IOError, Zlib::Error => error
      Trace.info("judgment journal not compressed", error: "#{error.class}: #{error.message}") if Trace.on?
    end

    def pack(file)
      temp = "#{file}#{PACKED}.tmp"
      before = File.stat(file)
      source = Digest::SHA256.new
      File.open(temp, File::RDWR | File::CREAT | File::TRUNC | File::BINARY, 0o600) do |out|
        writer = Zlib::GzipWriter.new(out)
        File.open(file, "rb") do |handle|
          while (chunk = handle.read(CHUNK_BYTES))
            source << chunk
            writer.write(chunk)
          end
        end
        writer.finish
        out.fsync
      end
      unless source.hexdigest == packed_digest(temp)
        File.delete(temp)
        raise Polispec::Error, "the compressed copy of #{File.basename(file)} does not match the original; the original was kept"
      end

      File.utime(before.atime, before.mtime, temp)
      swap(file, temp)
      { "name" => File.basename(file), "bytes" => before.size, "packed_bytes" => File.size("#{file}#{PACKED}") }
    end

    def packed_digest(file)
      digest = Digest::SHA256.new
      Zlib::GzipReader.open(file) do |reader|
        while (chunk = reader.read(CHUNK_BYTES))
          digest << chunk
        end
      end
      digest.hexdigest
    end

    def swap(file, temp)
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        known = meta_of(file)
        File.rename(temp, "#{file}#{PACKED}")
        File.delete(file)
        carry_checkpoint(known, meta_of("#{file}#{PACKED}"))
      end
    end

    def meta_of(file)
      handle = open_handle(file)
      stat = handle.stat
      { "name" => File.basename(file), "ino" => stat.ino, "size" => handle.size, "ctime" => "#{stat.ctime.tv_sec}.#{stat.ctime.tv_nsec}" }
    ensure
      handle&.close
    end

    def carry_checkpoint(from, to)
      return unless File.file?(verified_path)

      data = JSON.parse(File.read(verified_path))
      index = data.is_a?(Hash) ? Array(data["complete"]).index(from) : nil
      return unless index

      data["complete"][index] = to
      write_checkpoint(data)
    rescue JSON::ParserError, SystemCallError => error
      Trace.info("judgment checkpoint not carried", error: "#{error.class}: #{error.message}") if Trace.on?
    end
  end
end
