#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "digest"
require "json"
require_relative "catalog"
require_relative "layers"
require_relative "state"

module Polispec
  module NoEntry
    SPEC = "no-entry"
    SUBSPEC = "marked"
    CONTENTS = "contents"
    ACTION_CLASS = "fs.access"
    LEAK_CLASS = "data.leak"
    SCAN_DIRS = 4_000
    SCAN_SECONDS = 0.15
    SCAN_CLOCK_EVERY = 256
    SCAN_SKIP = %w[.git node_modules].freeze
    LINK_LIMIT = 200
    MEMORY_LIMIT = 1_048_576
    MEMORY_ENTRIES = 1_000
    SESSION_LINE = "POLISPEC: this session started in a folder that is closed to agents, so every tool call from here is denied. Ask the operator."

    module_function

    def active?(subspec = SUBSPEC)
      Catalog.active?(SPEC, subspec)
    rescue Polispec::Error, SystemCallError => error
      warn "polispec: no-entry activation could not be read, so the spec counts as active (#{error.class}: #{error.message.to_s[0, 200]})"
      finding("no_entry_error", "the no-entry activation could not be read (#{error.class}: #{error.message.to_s[0, 200]}); the spec counts as active")
      true
    end

    def kinds
      active?(CONTENTS) ? [ACTION_CLASS, LEAK_CLASS] : [ACTION_CLASS]
    end

    def memory_path
      File.join(State.home, "shield", "closed.json")
    end

    def remembered
      return {} unless File.exist?(memory_path)

      bytes = File.open(memory_path, "rb") { |file| file.read(MEMORY_LIMIT + 1) } || +""
      data = bytes.bytesize > MEMORY_LIMIT ? nil : JSON.parse(bytes)
      raise Polispec::Error, "#{memory_path} is damaged or over its size limit" unless data.is_a?(Hash)

      data
    rescue JSON::ParserError, SystemCallError => error
      raise Polispec::Error, "#{memory_path} cannot be read (#{error.class})"
    end

    def remember(dirs)
      kept = remembered
      fresh = dirs.reject { |dir| kept.key?(dir) }
      return if fresh.empty?

      stamp = Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")
      fresh.each { |dir| kept[dir] = { "found" => stamp } if kept.length < MEMORY_ENTRIES }
      write_memory(kept)
    end

    def record(dir, marker)
      kept = remembered
      raise Polispec::Error, "#{memory_path} holds #{MEMORY_ENTRIES} folders and takes no more" if !kept.key?(dir) && kept.length >= MEMORY_ENTRIES

      row = kept[dir] || { "found" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ") }
      kept[dir] = marker ? row.merge("marker" => marker) : row
      write_memory(kept)
    end

    def placed_marker(dirs)
      remembered.values_at(*dirs).grep(Hash).map { |row| row["marker"] }.grep(String).first
    end

    def forget(dir)
      kept = remembered
      return false unless kept.delete(dir)

      write_memory(kept)
      true
    end

    def write_memory(data)
      require_relative "shield"
      Shield.ensure_dir(File.dirname(memory_path))
      Shield.replace(memory_path, "#{JSON.generate(data)}\n")
    end

    def settings
      listed = Layers.no_entry_union(shelf_docs)
      shipped = Layers.shipped_no_entry
      { "markers" => (shipped["markers"] + listed["markers"]).uniq, "paths" => (shipped["paths"] + listed["paths"]).uniq }
    end

    def session_line(cwd)
      return nil unless active?

      held = settings
      dir = File.expand_path(cwd.to_s)
      real = File.exist?(dir) ? File.realpath(dir) : dir
      roots = (held["paths"].map { |path| File.expand_path(path) } + remembered.keys).uniq
      listed = [dir, real].any? { |path| roots.any? { |root| path == root || path.start_with?("#{root.chomp('/')}/") } }
      listed || Finder.new(held["markers"]).holder(real) ? SESSION_LINE : nil
    rescue StandardError => error
      warn "polispec: no-entry session line failed for #{cwd} (#{error.class})"
      finding("no_entry_error", "the no-entry check failed at session start (#{error.class}: #{error.message.to_s[0, 200]})")
    end

    def shelf_docs
      shelf = Layers.store
      return [] unless shelf

      doc = shelf.global_doc || salvage(shelf, "global.yml") || {}
      includes = Array(doc["includes"]) + shelf.profiles_map.values.flat_map { |list| Array(list) }
      [doc] + Layers::Shelf.new(nil, shelf).expand(includes, []).map(&:doc) + broken_modules(shelf, includes)
    end

    def broken_modules(shelf, includes)
      queue = includes.dup
      seen = {}
      docs = []
      until queue.empty?
        name = include_name(queue.shift)
        next if name.nil? || seen[name]

        seen[name] = true
        found = shelf.find_module(name)
        next if found.nil?
        doc = found.is_a?(String) ? salvage(shelf, "modules/#{name}.yml") : found.doc
        next unless doc

        docs << doc if found.is_a?(String)
        queue.concat(Array(doc["includes"]))
      end
      docs
    end

    def include_name(entry)
      name = entry.is_a?(Hash) ? entry["module"] : entry
      name if name.is_a?(String) && Layers::MODULE_NAME.match?(name)
    end

    def salvage(shelf, relative)
      text = shelf.read(relative)
      return nil unless text && text.match?(/no_entry|includes/)

      doc = Schema::Document.parse(text, relative)
      listed = doc.is_a?(Hash) ? doc["no_entry"] : nil
      return doc.is_a?(Hash) ? doc : nil if listed.nil?
      raise Polispec::Error, "#{relative} is not valid and its no_entry list cannot be read" unless listed.is_a?(Hash) && (listed["paths"].nil? || listed["paths"].is_a?(Array))

      paths = Array(listed["paths"]).select { |path| path.is_a?(String) && path.start_with?("/", "~") }
      finding("no_entry_list_invalid", "#{relative} is not valid, so its rules do not apply; its no_entry list still closes #{paths.size} of #{Array(listed['paths']).size} listed paths")
      doc.merge("no_entry" => listed.merge("paths" => paths))
    end

    def finding(kind, detail)
      Events.emit("polispec.finding", project: nil, kind: kind, detail: detail[0, 400], policy_source: nil)
      nil
    rescue StandardError => error
      warn "polispec: #{kind} finding could not be recorded (#{error.class})"
      nil
    end

    class Finder
      attr_reader :truncated

      def initialize(markers)
        @markers = markers
        @holders = {}
        @scans = {}
        @links = {}
        @truncated = []
      end

      def holder(path)
        chain = []
        current = path
        until @holders.key?(current)
          chain << current
          parent = File.dirname(current)
          break if parent == current

          current = parent
        end
        found = @holders[current]
        chain.reverse_each do |dir|
          found ||= dir if marker_in?(dir)
          @holders[dir] = found
        end
        @holders[path]
      end

      def below(root)
        return @scans[root] if @scans.key?(root)

        @scans[root] = File.directory?(root) ? walk(root) { |dir, _name, _child| return @scans[root] = dir if marker_in?(dir) } : nil
      end

      def links(root)
        return @links[root] if @links.key?(root)

        found = []
        walk(root) do |_dir, _name, child|
          found << child if child && found.length < LINK_LIMIT && File.symlink?(child)
        end if File.directory?(root)
        @links[root] = found
      end

      private

      def marker_in?(dir)
        @markers.any? do |marker|
          file = File.join(dir, marker)
          File.exist?(file) || File.symlink?(file)
        end
      end

      def walk(root)
        deadline = clock + SCAN_SECONDS
        queue = [root]
        head = 0
        entries = 0
        cut = false
        while head < queue.length
          if head >= SCAN_DIRS || clock > deadline
            cut = true
            break
          end
          dir = queue[head]
          head += 1
          yield dir, nil, nil
          next if head == 1 ? Shield.sealed?(dir) : Shield.under_sealed?(dir)

          begin
            Dir.each_child(dir) do |name|
              entries += 1
              if (entries % SCAN_CLOCK_EVERY).zero? && clock > deadline
                cut = true
                break
              end
              next if SCAN_SKIP.include?(name)

              child = File.join(dir, name)
              yield dir, name, child
              next unless File.lstat(child).directory?

              queue.length < SCAN_DIRS ? queue << child : (cut = true)
            end
          rescue Errno::EACCES, Errno::EPERM, Errno::ENOENT, Errno::ENOTDIR, ArgumentError, EncodingError
            next
          end
        end
        note(root) if cut
        nil
      end

      def note(root)
        return if @truncated.include?(root)

        @truncated << root
        NoEntry.finding("no_entry_scan_truncated", "the search for a marker below #{root} stopped at its limit, so the call was not barred for it; list a path that must hold against a search from far above it")
      end

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
