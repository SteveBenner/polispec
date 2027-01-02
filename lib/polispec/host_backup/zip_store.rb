#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "digest"
require "zlib"
require_relative "error"
require_relative "store"

module Polispec
  module HostBackup
    class ZipStore
      LOCAL = 0x04034b50
      CENTRAL = 0x02014b50
      EOCD = 0x06054b50
      VERSION_NEEDED = 20
      VERSION_MADE = (3 << 8) | 20
      UTF8_FLAG = 0x0800
      DEFLATE = 8
      FILE_MODE = 0o100600
      MAX_ENTRIES = 0xFFFF - 1
      MAX_SIZE = 0xFFFFFFFF - 1
      MAX_ENTRY_BYTES = 64 * 1024 * 1024
      EOCD_BYTES = 22
      LOCAL_BYTES = 30
      CENTRAL_BYTES = 46
      MANIFEST = "manifest.json"
      NAME = /\A\d{8}T\d{6}Z-[a-z0-9-]{1,40}-hbk_[0-9a-f]{12}\.zip\z/.freeze

      Central = Struct.new(:name, :crc, :packed, :size, :offset, keyword_init: true)

      def initialize(name)
        raise Failed, "#{name} is not a backup zip name" unless NAME.match?(name)

        @name = name
        @path = File.join(Store.zips_dir, name)
        @temporary = "#{@path}.tmp"
        @entries = []
        @digests = {}
        @handle = nil
      end

      attr_reader :name

      def open!
        Store.safe_dir!(Store.zips_dir, create: true)
        raise Failed, "#{@path} is there already" if Store.lstat(@path)

        @handle = File.open(@temporary, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600)
        @handle.binmode
        stamp = Time.now
        @time = (stamp.hour << 11) | (stamp.min << 5) | (stamp.sec / 2)
        @date = ([stamp.year - 1980, 0].max << 9) | (stamp.month << 5) | stamp.day
        self
      end

      def add(stored, bytes)
        name = stored.b
        raise Failed, "a zip cannot hold more than #{MAX_ENTRIES} entries" if @entries.length >= MAX_ENTRIES
        raise Failed, "a zip entry is over #{MAX_SIZE} bytes or its name is too long" if bytes.bytesize > MAX_SIZE || name.bytesize > 0xFFFF

        packed = deflate(bytes)
        offset = @handle.pos
        raise Failed, "the zip would pass #{MAX_SIZE} bytes" if offset + LOCAL_BYTES + name.bytesize + packed.bytesize > MAX_SIZE

        crc = Zlib.crc32(bytes)
        @handle.write([LOCAL, VERSION_NEEDED, UTF8_FLAG, DEFLATE, @time, @date, crc, packed.bytesize, bytes.bytesize, name.bytesize, 0].pack("VvvvvvVVVvv"))
        @handle.write(name)
        @handle.write(packed)
        @entries << Central.new(name: name, crc: crc, packed: packed.bytesize, size: bytes.bytesize, offset: offset)
        @digests[name] = Digest::SHA256.hexdigest(bytes)
      end

      def deflate(bytes)
        stream = Zlib::Deflate.new(Zlib::DEFAULT_COMPRESSION, -Zlib::MAX_WBITS)
        packed = stream.deflate(bytes, Zlib::FINISH)
        stream.close
        packed
      end

      def finish(manifest, _subject)
        add(MANIFEST, manifest.b)
        start = @handle.pos
        @entries.each do |entry|
          @handle.write([CENTRAL, VERSION_MADE, VERSION_NEEDED, UTF8_FLAG, DEFLATE, @time, @date, entry.crc, entry.packed, entry.size, entry.name.bytesize, 0, 0, 0, 0, FILE_MODE << 16, entry.offset].pack("VvvvvvvVVVvvvvvVV"))
          @handle.write(entry.name)
        end
        length = @handle.pos - start
        raise Failed, "the zip would pass #{MAX_SIZE} bytes" if @handle.pos > MAX_SIZE

        @handle.write([EOCD, 0, 0, @entries.length, @entries.length, length, start, 0].pack("VvvvvVVv"))
        @handle.flush
        @handle.fsync
        @handle.close
        File.rename(@temporary, @path)
        File.open(Store.zips_dir, File::RDONLY, &:fsync)
        verify
        @name
      end

      def verify
        seen = {}
        self.class.each_entry(@path) { |name, bytes| seen[name] = Digest::SHA256.hexdigest(bytes) }
        raise Failed, "#{@path} does not read back as it was written" unless seen == @digests
      end

      def abort
        @handle.close if @handle && !@handle.closed?
        File.delete(@temporary) if Store.lstat(@temporary)
      end

      def self.each_entry(path)
        Store.safe_file!(path) or raise Failed, "#{path} is missing"
        File.open(path, File::RDONLY | File::NOFOLLOW) do |handle|
          handle.binmode
          directory(handle, path).each do |entry|
            handle.seek(entry.offset)
            header = handle.read(LOCAL_BYTES).to_s.unpack("VvvvvvVVVvv")
            raise Failed, "#{path} has a damaged entry header" unless header.first == LOCAL

            handle.seek(entry.offset + LOCAL_BYTES + header[9] + header[10])
            bytes = inflate(handle.read(entry.packed).to_s, entry.size, path)
            raise Failed, "#{path} has an entry that fails its checksum" unless bytes.bytesize == entry.size && Zlib.crc32(bytes) == entry.crc

            yield entry.name, bytes
          end
        end
      end

      def self.inflate(packed, size, path)
        raise Failed, "#{path} has an entry over #{MAX_ENTRY_BYTES} bytes" if size > MAX_ENTRY_BYTES

        stream = Zlib::Inflate.new(-Zlib::MAX_WBITS)
        bytes = String.new(encoding: Encoding::BINARY)
        0.step(packed.bytesize - 1, 16_384) do |offset|
          bytes << stream.inflate(packed.byteslice(offset, 16_384))
          raise Failed, "#{path} has an entry longer than it states" if bytes.bytesize > size
        end
        bytes << stream.finish
        stream.close
        bytes
      rescue Zlib::Error => e
        raise Failed, "#{path} cannot be unpacked (#{e.class})"
      end

      def self.directory(handle, path)
        total = handle.size
        raise Failed, "#{path} is not a zip" if total < EOCD_BYTES

        handle.seek(total - EOCD_BYTES)
        tail = handle.read(EOCD_BYTES).unpack("VvvvvVVv")
        raise Failed, "#{path} has no end record" unless tail.first == EOCD && tail[4] <= MAX_ENTRIES && tail[6] + tail[5] <= total

        handle.seek(tail[6])
        Array.new(tail[4]) do
          row = handle.read(CENTRAL_BYTES).to_s.unpack("VvvvvvvVVVvvvvvVV")
          raise Failed, "#{path} has a damaged directory" unless row.first == CENTRAL

          name = handle.read(row[10])
          handle.seek(row[11] + row[12], IO::SEEK_CUR)
          Central.new(name: name.b, crc: row[7], packed: row[8], size: row[9], offset: row[16])
        end
      end
    end
  end
end
