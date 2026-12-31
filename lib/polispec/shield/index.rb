#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "json"
require "digest"
require "securerandom"
require "rbconfig"
require_relative "../shield"
require_relative "../hook_memo"
require_relative "formats"
require_relative "resident"

module Polispec
  module Shield
    module Prints
      RUN = 5
      TOKEN_LENGTH = 8
      TOKEN_DIGITS = 4
      CHUNK = /[^\s,;:|="'<>()\[\]{}`]{#{TOKEN_LENGTH},}/.freeze
      CHUNK_PATHS = %r{[^\s,;:|="'<>()\[\]\{\}`/?&#\\]{#{TOKEN_LENGTH},}}.freeze
      PATH_MARKS = %r{[/?&#\\]}.freeze
      RUN_KIND = 1
      TOKEN_KIND = 2
      WHOLE_KIND = 3
      WORD_KIND = 4
      KEY_BYTES = 32
      WHOLE_FLOOR = 16

      module_function

      def key_path
        File.join(Shield.state_dir, "key")
      end

      def key
        bytes = read_key
        return bytes if bytes

        Shield.ensure_dir(Shield.state_dir)
        begin
          File.open(key_path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(SecureRandom.random_bytes(KEY_BYTES)) }
        rescue Errno::EEXIST
          nil
        end
        read_key || raise(Polispec::Error, "the shield key at #{key_path} is unreadable or damaged")
      end

      def read_key
        bytes = File.binread(key_path)
        bytes.bytesize == KEY_BYTES ? bytes : nil
      rescue Errno::ENOENT
        nil
      end

      def number(prefix, value)
        Digest::SHA256.digest(prefix + value.b).unpack1("Q>") >> 2
      end

      def words(text)
        text.downcase.scan(/[[:alnum:]]+/)
      end

      def each_run(text)
        words(text).each_cons(RUN) { |group| yield group.join(" ") }
      end

      def each_token(text)
        lower = text.downcase
        seen = {}
        (lower.match?(PATH_MARKS) ? [CHUNK, CHUNK_PATHS] : [CHUNK]).each do |long|
          lower.scan(long) do |chunk|
            next if chunk.count("0-9") < TOKEN_DIGITS

            token = chunk.gsub(/[^[:alnum:]]/, "")
            next if token.length < TOKEN_LENGTH || seen[token] || token.count("0-9") < TOKEN_DIGITS

            seen[token] = true
            yield token
          end
        end
      end
    end

    class Index
      VERSION = 2
      FILE_LIMIT = 20_000
      FILE_BYTES = 8 * 1024 * 1024
      TOTAL_BYTES = 256 * 1024 * 1024
      WALK_LIMIT = 200_000
      HOOK_SECONDS = 1.0
      MERGE_IN_HOOK = 400_000
      SET_LIMIT = 200_000
      NAMED_LIMIT = 100
      WORKER = File.expand_path("index_worker.rb", __dir__)
      WORKER_GRACE = 2.0
      WORKER_POLL = 0.005
      UNREADABLE = "unreadable"
      META_LIMIT = 64 * 1024 * 1024
      TOO_LARGE = "larger than 8 MB"
      TOO_MUCH = "beyond 256 MB together"
      LIMITED = [TOO_LARGE, TOO_MUCH].freeze
      KINDS = { Prints::RUN_KIND => "runs", Prints::TOKEN_KIND => "tokens", Prints::WHOLE_KIND => "wholes", Prints::WORD_KIND => "words" }.freeze

      attr_reader :folder

      def self.for(folder)
        HookMemo.fetch(:shield_index, folder.id, folder.path, Shield.state_dir) do
          budget = HookMemo.fetch(:shield_index_budget, Shield.state_dir) { [HOOK_SECONDS] }
          index = new(folder)
          started = clock
          index.fresh([budget[0], 0.0].max)
          budget[0] -= clock - started
          index
        end
      end

      def self.fault(folder)
        self.for(folder).fault
      rescue StandardError, ScriptError => error
        warn "polispec: the index of #{folder.id} failed (#{error.class})"
        "failed"
      end

      def self.clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def initialize(folder)
        @folder = folder
        @dir = File.join(Shield.state_dir, "index", folder.id)
        @meta = nil
        @sets = nil
        @inodes = nil
      end

      def meta
        @meta ||= read_meta
      end

      def built?
        File.file?(meta_path)
      end

      def complete?
        meta["complete"] == true
      end

      def fault
        return "missing" unless built?
        return "incomplete" unless complete?
        return "unreadable" unless sound?(meta)

        sets
        nil
      rescue StandardError, ScriptError => error
        warn "polispec: the index of #{folder.id} cannot be read (#{error.class})"
        "unreadable"
      end

      def inode?(dev, ino)
        @inodes ||= meta["files"].values.to_h { |entry| ["#{entry[3]}:#{entry[2]}", true] }
        @inodes.key?("#{dev}:#{ino}")
      end

      def prefix(kind)
        @prefixes ||= {}
        @prefixes[kind] ||= Prints.key + KINDS.fetch(kind)
      end

      def hit?(kind, value)
        sets.fetch(kind).any? { |set| set.key?(value) }
      end

      def empty?(kind)
        sets.fetch(kind).all?(&:empty?)
      end

      def fresh(seconds)
        return unless File.directory?(folder.path) || File.file?(folder.path)

        ask_worker(seconds)
        @meta = nil
        @sets = nil
        @inodes = nil
        retain if Resident.active? && !recall
      end

      def refresh(deadline)
        return unless File.directory?(folder.path) || File.file?(folder.path)

        Shield.ensure_dir(File.join(@dir, "parts"))
        File.open(File.join(@dir, "lock"), File::RDWR | File::CREAT, 0o600) do |lock|
          if deadline
            next unless lock.flock(File::LOCK_EX | File::LOCK_NB)
          else
            lock.flock(File::LOCK_EX)
          end
          update(deadline)
        end
        @sets = nil
        @inodes = nil
      end

      def probe
        name = meta["files"].keys.find { |key| !key.match?(/[[:cntrl:]]/) }
        return nil unless name

        name.empty? ? folder.path : File.join(folder.path, name)
      end

      def status
        files = meta["files"]
        left = files.reject { |_, entry| entry[5].nil? }.map { |name, entry| { "file" => name, "why" => entry[5] } }
        left = meta["unlisted"].to_a.map { |name| { "file" => name, "why" => "unreadable" } } + left
        prints = KINDS.except(Prints::WORD_KIND).values.sum { |name| size_of(merged_path(name)) / 8 }
        prints += files.values.reject { |entry| entry[6] }.sum { |entry| entry[4] ? size_of(part_path(entry[4])) / 9 : 0 }
        {
          "id" => folder.id, "fault" => fault, "built" => built?, "complete" => complete?, "files" => files.length, "fingerprints" => prints,
          "age_seconds" => meta["built_at"] ? (Time.now.to_i - meta["built_at"].to_i) : nil,
          "left_out" => left.first(NAMED_LIMIT), "left_out_count" => left.length + meta["beyond"].to_i
        }
      end

      private

      def ask_worker(seconds)
        pid = Process.spawn(RbConfig.ruby, "--disable-gems", WORKER, folder.id.to_s, folder.path, format("%.3f", seconds), in: File::NULL, out: File::NULL, pgroup: true)
        limit = self.class.clock + seconds + WORKER_GRACE
        loop do
          done, status = Process.wait2(pid, Process::WNOHANG)
          if done
            raise Polispec::Error, "the index builder failed" unless status.success?

            return
          end
          break if self.class.clock > limit

          sleep WORKER_POLL
        end
        Process.detach(pid)
        raise Polispec::Error, "the index builder did not finish in time and goes on in the background"
      end

      def held_key
        [folder.id, folder.path, @dir]
      end

      def stamp
        Resident.stamp([Prints.key_path, *KINDS.values.map { |name| merged_path(name) }])
      end

      def recall
        held = Resident.fetch(held_key)
        return false unless held && held.stamp == stamp && held.meta.reject { |key, _| key == "built_at" } == read_meta.reject { |key, _| key == "built_at" }

        @meta = held.meta
        @sets = held.sets
        @inodes = nil
        true
      end

      def retain
        before = stamp
        data = read_meta
        return unless data["complete"] && !data["dirty"] && data["files"].each_value.all? { |entry| entry[6] || entry[4].nil? }

        @meta = data
        loaded = sets
        Resident.store(held_key, Resident::Held.new(stamp: before, meta: data, sets: loaded)) if stamp == before
      end

      def meta_path
        File.join(@dir, "meta.json")
      end

      def merged_path(name)
        File.join(@dir, "merged.#{name}")
      end

      def part_path(part)
        File.join(@dir, "parts", "#{part}.bin")
      end

      def size_of(path)
        File.file?(path) ? File.size(path) : 0
      end

      def read_meta
        data = JSON.parse(File.open(meta_path, "rb") { |file| file.read(META_LIMIT).to_s })
        return data if data.is_a?(Hash) && data["version"] == VERSION && data["root"] == folder.path && data["files"].is_a?(Hash)

        fresh_meta
      rescue Errno::ENOENT, JSON::ParserError
        fresh_meta
      end

      def fresh_meta
        { "version" => VERSION, "root" => folder.path, "files" => {}, "complete" => false, "dirty" => true, "built_at" => nil, "beyond" => 0 }
      end

      def sound?(data)
        entries = data["files"].values
        stamped = key_stamp
        return false unless entries.empty? || data["key"] == stamped

        return false unless entries.all? { |entry| !entry[4] || records_file?(part_path(entry[4]), 9) }

        entries.none? { |entry| entry[4] && entry[6] } || KINDS.values.all? { |name| records_file?(merged_path(name), 8) }
      end

      def key_stamp
        Digest::SHA256.hexdigest(Prints.key)[0, 16]
      end

      def records_file?(path, width)
        File.file?(path) && File.readable?(path) && (File.size(path) % width).zero?
      end

      def full_path(path)
        path.empty? ? folder.path : File.join(folder.path, path)
      end

      def late?(deadline)
        deadline && self.class.clock > deadline
      end

      def walk(deadline)
        found = {}
        unlisted = []
        return [{ Decode.clean(File.basename(folder.path)) => [File.stat(folder.path), ""] }, true, 0, unlisted] if File.file?(folder.path)

        queue = [""]
        visited = 0
        beyond = 0
        finished = true
        until queue.empty?
          relative = queue.pop
          begin
            names = Dir.children(full_path(relative)).sort
          rescue Errno::ENOENT
            next
          rescue SystemCallError
            unlisted << (relative.empty? ? "." : Decode.clean(relative))
            next
          end
          names.each do |name|
            visited += 1
            if visited > WALK_LIMIT || (visited % 256).zero? && late?(deadline)
              finished = false
              queue.clear
              break
            end
            path = relative.empty? ? name : "#{relative}/#{name}"
            begin
              stat = File.lstat(full_path(path))
            rescue Errno::ENOENT
              next
            rescue SystemCallError
              unlisted << Decode.clean(path)
              next
            end
            if stat.directory?
              queue << path
            elsif stat.file?
              found.length >= FILE_LIMIT ? beyond += 1 : found[Decode.clean(path)] = [stat, path]
            end
          end
        end
        [found, finished, beyond, unlisted.first(NAMED_LIMIT)]
      end

      def signature(stat)
        [stat.size, (stat.ctime.to_r * 1_000_000_000).to_i, stat.ino, stat.dev]
      end

      def update(deadline)
        data = read_meta
        data = fresh_meta unless sound?(data)
        files = data["files"]
        listing, walked, beyond, unlisted = walk(deadline)
        if walked && unlisted.empty?
          (files.keys - listing.keys).each do |name|
            drop(files.delete(name))
            data["dirty"] = true
          end
        end
        total = 0
        stale = []
        listing.each do |name, (stat, path)|
          total += [stat.size, FILE_BYTES].min
          why = if stat.size > FILE_BYTES then TOO_LARGE
                elsif total > TOTAL_BYTES then TOO_MUCH
                end
          entry = files[name]
          wanted = signature(stat)
          next if entry && entry[0, 4] == wanted && entry[5] != UNREADABLE && (why ? entry[5] == why : !LIMITED.include?(entry[5]))

          stale << [name, path, wanted, why]
        end
        pending = false
        stale.each do |name, path, wanted, why|
          if late?(deadline)
            pending = true
            break
          end
          old = files[name]
          files[name] = why ? [*wanted, nil, why, true] : fingerprint(path, wanted)
          drop(old) unless old && old[4] == files[name][4]
          data["dirty"] = true
        end
        data["beyond"] = beyond
        data["unlisted"] = unlisted
        data["key"] = key_stamp
        data["complete"] = walked && !pending && unlisted.empty? && files.values.none? { |entry| entry[5] == UNREADABLE }
        data["built_at"] = Time.now.to_i
        merge(data) if data["dirty"] && !late?(deadline) && (deadline.nil? || records(files) <= MERGE_IN_HOOK)
        Shield.replace(meta_path, "#{JSON.generate(data)}\n")
        @meta = data
      end

      def drop(entry)
        return unless entry && entry[4]

        File.delete(part_path(entry[4])) if File.file?(part_path(entry[4]))
      end

      def records(files)
        files.values.sum { |entry| entry[4] ? size_of(part_path(entry[4])) / 9 : 0 }
      end

      def fingerprint(path, wanted)
        full = full_path(path)
        bytes = File.open(full, File::RDONLY | File::NONBLOCK) { |file| file.stat.file? ? file.read(FILE_BYTES).to_s.b : "".b }
        prints = {}
        add(prints, Prints::WHOLE_KIND, Digest::SHA256.hexdigest(bytes), 0) if bytes.bytesize >= Prints::WHOLE_FLOOR
        text = Formats.text(path, bytes)
        if text
          Prints.each_run(text) { |run| add(prints, Prints::RUN_KIND, run, run.count("0-9")) }
          Prints.words(text).uniq.each { |word| add(prints, Prints::WORD_KIND, word, 0) }
          Prints.each_token(text) { |token| add(prints, Prints::TOKEN_KIND, token, token.count("0-9")) }
        end
        part = Prints.number(prefix(Prints::WHOLE_KIND), path).to_s(16)
        Shield.replace(part_path(part), prints.map { |(kind, value), digits| [(kind << 4) | digits, value].pack("CQ>") }.join.b)
        unread = text.nil? && Formats::ZIPPED.key?(File.extname(path).downcase) || text.nil? && File.extname(path).downcase == ".pdf"
        [*wanted, part, unread ? "no text could be read from it" : nil, false]
      rescue SystemCallError
        [*wanted, nil, UNREADABLE, true]
      end

      def add(prints, kind, value, digits)
        prints[[kind, Prints.number(prefix(kind), value)]] = [digits, 7].min
      end

      def merge(data)
        tables = KINDS.keys.to_h { |kind| [kind, {}] }
        data["files"].each_value do |entry|
          next unless entry[4]

          each_record(part_path(entry[4])) do |kind, digits, value|
            table = tables[kind]
            table[value] = table.fetch(value, digits) + 8 if table
          end
        end
        KINDS.each do |kind, name|
          kept = tables[kind].reject { |_, packed| (kind == Prints::RUN_KIND || kind == Prints::TOKEN_KIND) && packed / 8 > 3 && packed % 8 < 6 }.keys.sort
          Shield.replace(merged_path(name), kept.pack("Q>*"))
        end
        data["files"].each_value { |entry| entry[6] = true }
        data["dirty"] = false
      end

      def each_record(path)
        bytes = File.binread(path)
        (bytes.bytesize / 9).times do |index|
          flags, value = bytes.byteslice(index * 9, 9).unpack("CQ>")
          yield flags >> 4, flags & 7, value
        end
      end

      def sets
        @sets ||= load_sets
      end

      def load_sets
        loaded = KINDS.keys.to_h { |kind| [kind, []] }
        KINDS.each do |kind, name|
          path = merged_path(name)
          next unless File.file?(path)

          loaded[kind] << Sorted.build(File.binread(path), SET_LIMIT)
        end
        delta = KINDS.keys.to_h { |kind| [kind, {}] }
        meta["files"].each_value do |entry|
          next if entry[6] || entry[4].nil?

          each_record(part_path(entry[4])) { |kind, _, value| delta[kind][value] = true if delta[kind] }
        end
        delta.each { |kind, set| loaded[kind] << set unless set.empty? }
        loaded
      end

      class Sorted
        def self.build(bytes, limit)
          return bytes.unpack("Q>*").to_h { |value| [value, true] } if bytes.bytesize / 8 <= limit

          new(bytes)
        end

        def initialize(bytes)
          @bytes = bytes
          @count = bytes.bytesize / 8
        end

        def empty?
          @count.zero?
        end

        def key?(value)
          found = (0...@count).bsearch { |index| number(index) >= value }
          !found.nil? && number(found) == value
        end

        private

        def number(index)
          @bytes.byteslice(index * 8, 8).unpack1("Q>")
        end
      end
    end
  end
end
