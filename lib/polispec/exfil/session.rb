#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "digest"
require "json"
require "openssl"
require "securerandom"
require "fileutils"
require_relative "../exfil"

module Polispec
  module Exfil
    module Session
      SCHEMA = "polispec.exfil-session/v1"
      TTL = 7 * 86_400
      MAX_FINDINGS = 200
      MAX_DIGESTS = 5000
      MAX_SHINGLES = 2000
      MAX_FILES = 500
      MAX_PATHS = 500
      MAX_CLASSIFIED = 500
      MAX_RECORD = 4 * 1024 * 1024
      KEY_BYTES = 32
      PENDING_SECONDS = 16
      NAME = /\A[0-9a-f]{64}\.json\z/.freeze

      class KeyUnusable < Polispec::Error; end

      View = Struct.new(:data, :broken, keyword_init: true) do
        def findings
          data ? data["findings"] : []
        end

        def shingles
          data ? data["shingles"] : []
        end

        def files
          data ? data["files"] : []
        end

        def paths
          data ? data["paths"] : []
        end

        def marked?
          return true if broken

          !data.nil? && (!findings.empty? || !paths.empty? || !files.empty? || data["tampered"] == true || unverified?)
        end

        def unverified?
          !data.nil? && data["unverified"] == true
        end

        def values
          findings.flat_map { |row| Array(row["digests"]) }.uniq
        end

        def pending?(now = Time.now.to_f)
          !data.nil? && data["pending"].values.any? { |at| now - at.to_f < PENDING_SECONDS }
        end
      end

      module_function

      def digest_of(session_id)
        Digest::SHA256.hexdigest(session_id.to_s)
      end

      def path_of(session_id)
        File.join(Exfil.dir, "#{digest_of(session_id)}.json")
      end

      def record_files
        Dir.children(Exfil.dir).grep(NAME).map { |name| File.join(Exfil.dir, name) }
      rescue Errno::ENOENT
        []
      end

      def read_key
        return nil unless File.lstat(Exfil.key_path).file?

        bytes = File.binread(Exfil.key_path, 64).to_s
        bytes.bytesize >= KEY_BYTES ? bytes : nil
      rescue SystemCallError
        nil
      end

      def key
        found = read_key
        return found if found

        if File.exist?(Exfil.key_path) || File.symlink?(Exfil.key_path)
          read_key || raise(KeyUnusable, "the exfil key is unreadable or too short")
        elsif !record_files.empty?
          read_key || raise(KeyUnusable, "the exfil key is missing while session records exist")
        else
          create_key
        end
      end

      def key_problem
        return nil if read_key

        problem = if File.exist?(Exfil.key_path) || File.symlink?(Exfil.key_path)
                    "#{Exfil.key_path} is unreadable or too short"
                  elsif !record_files.empty?
                    "#{Exfil.key_path} is missing while session records exist"
                  end
        problem && !read_key ? problem : nil
      end

      def create_key
        FileUtils.mkdir_p(File.dirname(Exfil.key_path), mode: 0o700)
        temp = [Exfil.key_path, Process.pid, SecureRandom.hex(4)].join(".")
        File.open(temp, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
          file.write(SecureRandom.random_bytes(KEY_BYTES))
          file.fsync
        end
        begin
          File.link(temp, Exfil.key_path)
        rescue Errno::EEXIST
          nil
        ensure
          File.unlink(temp)
        end
        read_key || raise(KeyUnusable, "the exfil key could not be created")
      end

      def fresh(session_id)
        { "schema" => SCHEMA, "session" => digest_of(session_id), "updated" => Time.now.to_f, "findings" => [], "shingles" => [], "files" => [], "paths" => [],
          "pending" => {}, "classified" => [], "classifier" => { "texts" => 0, "partial" => 0, "chars" => 0, "sent" => 0 }, "tampered" => false }
      end

      def sign(body, secret)
        OpenSSL::HMAC.hexdigest("SHA256", secret, body)
      end

      def parse(file, secret)
        stat = File.lstat(file)
        return :corrupt unless stat.file? && stat.size <= MAX_RECORD

        outer = JSON.parse(File.binread(file))
        body = outer.is_a?(Hash) ? outer["body"] : nil
        return :corrupt unless body.is_a?(String) && secure_equal?(sign(body, secret), outer["hmac"].to_s)

        data = JSON.parse(body)
        shaped?(data) ? data : :corrupt
      rescue Errno::ENOENT
        nil
      rescue SystemCallError, JSON::ParserError, TypeError, EncodingError
        :corrupt
      end

      def shaped?(data)
        data.is_a?(Hash) && data["schema"] == SCHEMA && %w[findings shingles files paths classified].all? { |key| data[key].is_a?(Array) } &&
          data["pending"].is_a?(Hash) && data["classifier"].is_a?(Hash) && data["updated"].is_a?(Numeric)
      end

      def secure_equal?(left, right)
        return false unless left.bytesize == right.bytesize
        return OpenSSL.fixed_length_secure_compare(left, right) if OpenSSL.respond_to?(:fixed_length_secure_compare)

        left.bytes.zip(right.bytes).reduce(0) { |sum, (a, b)| sum | (a ^ b) }.zero?
      end

      def view(session_id, parent = nil)
        own = single(session_id)
        return own if parent.to_s.empty? || parent.to_s == session_id.to_s

        merge(own, single(parent))
      end

      def single(session_id)
        return View.new(data: nil, broken: !key_problem.nil?) if session_id.to_s.empty?

        file = path_of(session_id)
        return View.new(data: nil, broken: !key_problem.nil?) unless File.exist?(file) || File.symlink?(file)

        secret = read_key
        return View.new(data: nil, broken: true) unless secret

        data = parse(file, secret)
        return View.new(data: nil, broken: true) if data == :corrupt
        return View.new(data: nil, broken: false) if data.nil? || expired?(data)

        View.new(data: data, broken: false)
      end

      def merge(own, other)
        return View.new(data: own.data, broken: own.broken || other.broken) unless other.data
        return View.new(data: other.data, broken: own.broken || other.broken) unless own.data

        data = own.data.dup
        %w[findings shingles files paths].each { |key| data[key] = other.data[key] + own.data[key] }
        data["pending"] = other.data["pending"].merge(own.data["pending"])
        data["tampered"] = own.data["tampered"] == true || other.data["tampered"] == true
        data["unverified"] = own.data["unverified"] == true || other.data["unverified"] == true
        View.new(data: data, broken: own.broken || other.broken)
      end

      def expired?(data)
        Time.now.to_f - data["updated"].to_f > TTL
      end

      def update(session_id)
        return false if session_id.to_s.empty?

        secret = key
        FileUtils.mkdir_p(Exfil.dir, mode: 0o700)
        File.open(File.join(Exfil.dir, ".lock"), File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          file = path_of(session_id)
          found = parse(file, secret)
          data = if found == :corrupt
                   fresh(session_id).merge("tampered" => true)
                 elsif found.nil? || expired?(found)
                   prune
                   fresh(session_id)
                 else
                   found
                 end
          yield data
          write(file, data, secret)
        end
        true
      end

      def write(file, data, secret)
        cap(data)
        data["updated"] = Time.now.to_f
        body = JSON.generate(data)
        temp = "#{file}.#{Process.pid}.#{SecureRandom.hex(3)}"
        File.open(temp, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |handle|
          handle.write(JSON.generate("body" => body, "hmac" => sign(body, secret)))
          handle.fsync
        end
        File.rename(temp, file)
      end

      def cap(data)
        data["findings"] = data["findings"].last(MAX_FINDINGS)
        room = MAX_DIGESTS
        data["findings"].reverse_each do |row|
          digests = Array(row["digests"])
          row["digests"] = digests.first([room, 0].max)
          room -= row["digests"].length
        end
        data["shingles"] = data["shingles"].uniq.last(MAX_SHINGLES)
        data["files"] = data["files"].last(MAX_FILES)
        data["paths"] = data["paths"].last(MAX_PATHS)
        data["classified"] = data["classified"].last(MAX_CLASSIFIED)
        now = Time.now.to_f
        data["pending"] = data["pending"].select { |_, at| now - at.to_f < PENDING_SECONDS }
      end

      def mark_unverified(session_id)
        update(session_id) { |data| data["unverified"] = true }
      end

      def storable(row)
        row.each_with_object({}) { |(name, value), memo| memo[name] = value.is_a?(String) ? Exfil.scrubbed(value) : value }
      end

      def add_finding(data, row)
        row = storable(row)
        known = data["findings"].find { |item| item["kind"] == row["kind"] && item["from"] == row["from"] && item["source"] == row["source"] }
        if known
          data["findings"].delete(known)
          row = row.merge("digests" => (Array(row["digests"]) + Array(known["digests"])).uniq, "count" => [row["count"].to_i, known["count"].to_i].max)
        end
        data["findings"] << row
      end

      def add_path(data, row, list = "paths")
        row = storable(row)
        data[list].reject! { |item| item["path"] == row["path"] }
        data[list] << row
      end

      def prune
        cutoff = Time.now - TTL
        (record_files + Dir.glob(File.join(Exfil.dir, "remotes-*"))).first(1000).each do |file|
          File.unlink(file) if File.mtime(file) < cutoff
        rescue SystemCallError
          next
        end
      end

      def all
        secret = read_key
        record_files.sort.map do |file|
          data = secret ? parse(file, secret) : :corrupt
          [File.basename(file, ".json"), data]
        end.reject { |_, data| data.nil? || (data != :corrupt && expired?(data)) }
      end

      def remove(session_id)
        file = session_id.to_s.match?(/\A[0-9a-f]{64}\z/) ? File.join(Exfil.dir, "#{session_id}.json") : path_of(session_id)
        return false unless File.exist?(file) || File.symlink?(file)

        File.unlink(file)
        true
      end
    end
  end
end
