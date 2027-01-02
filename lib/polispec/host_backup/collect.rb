#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "digest"
require_relative "error"

module Polispec
  module HostBackup
    module Logins
      NAMES = %w[.credentials.json credentials.json auth.json .netrc _netrc .git-credentials oauth_creds.json google_accounts.json token tokens secrets credentials .envrc .npmrc .pypirc].freeze
      PATTERNS = [
        /\A\.env(\..*)?\z/i,
        /\.env\z/i,
        /\.(key|pem|p12|pfx|keystore|jks|kdbx)\z/i,
        /\Aid_(rsa|dsa|ecdsa|ed25519)/,
        /\.(token|secret|secrets|credential|credentials)\z/i,
        /(\A|[._-])(token|tokens|credential|credentials|secret|secrets)\.(json|ya?ml|toml|txt|ini|conf|cfg)\z/i,
        /(\A|[._-])(oauth|apikey|api_key|api-key)[\w.-]*\.(json|ya?ml|toml|txt)\z/i
      ].freeze
      DIRS = %w[secrets .secrets credentials auth-profiles mcp-oauth].freeze
      DESIGN = /\A[\w.-]*tokens\.(json|ya?ml|toml)\z/i.freeze

      module_function

      def match?(relative)
        parts = relative.split("/")
        name = parts.pop.to_s
        return false if DESIGN.match?(name) && parts.include?("skills") && (parts & DIRS).empty?

        NAMES.include?(name) || PATTERNS.any? { |pattern| pattern.match?(name) } || parts.any? { |part| DIRS.include?(part) }
      end
    end

    Item = Struct.new(:original, :relative, :required, :report, :source, keyword_init: true)
    Taken = Struct.new(:entry, :bytes, keyword_init: true)

    class Collector
      MAX_ENTRIES = 60_000
      MAX_VISITED = 400_000
      MAX_DEPTH = 24
      MAX_FILE_BYTES = 32 * 1024 * 1024
      MAX_TOTAL_BYTES = 1024 * 1024 * 1024
      TOP_BYTES = 1024 * 1024
      SKIP_DIRS = %w[.git node_modules __pycache__ .venv venv .cache .mypy_cache .pytest_cache .ruff_cache .tmp].freeze
      SKIP_FILES = /\.(db|sqlite|sqlite3|sqlite-wal|sqlite-shm|db-wal|db-shm|db-journal|log|sock|pid|swp|swo|tmp|pyc|pyo)\z|\.polispec\.lock\z|\.polispec-(tmp|backup|restore)-|\A\.DS_Store\z/i.freeze
      TOP_EXTENSIONS = /\.(json|jsonc|json5|toml|ya?ml|md|mdc|sh|bash|zsh|fish|py|rb|js|mjs|cjs|ts|lua|ps1|conf|ini|cfg|rules|plist|xml|txt)\z/i.freeze
      TOP_LEFT_OUT = /(\A|[_.-])(cache|caches|history|telemetry|statsig|logs?)([_.-]|\z)/i.freeze
      NAMED_FILES = %w[settings.json settings.local.json config.toml config.yaml CLAUDE.md AGENTS.md .claude.json hooks.json].freeze

      attr_reader :items, :skipped_logins, :unreadable, :too_large, :vanished

      def initialize(logins:, avoid: [])
        @logins = logins
        @avoid = avoid.map { |path| path.to_s.b }
        @items = {}
        @skipped_logins = {}
        @unreadable = {}
        @too_large = {}
        @vanished = {}
        @visited = 0
        @total = 0
        @parents = {}
      end

      def gather(set)
        base = set.base.to_s.b
        stat = lstat(base, set, base)
        return unless stat

        note_link(base, set) if stat.symlink?
        return unless directory?(base)

        set.picks.each { |kind, relative, inner| pick(set, base, kind, relative.to_s.b, inner) }
      end

      def pick(set, base, kind, relative, inner = nil)
        path = relative == ".".b ? base : File.join(base, relative)
        case kind
        when :file then file_pick(set, base, path)
        when :tree then tree_pick(set, base, path)
        when :top then list_pick(set, base, path, strict: true)
        when :hooks then list_pick(set, base, path, strict: false)
        when :each then each_pick(set, base, path, inner)
        end
      end

      def file_pick(set, base, path)
        stat = lstat(path, set, base)
        return unless stat && (stat.file? || stat.symlink?)

        note_ancestors(set, base, path)
        add(set, base, path)
      end

      def tree_pick(set, base, path)
        stat = lstat(path, set, base)
        return unless stat

        note_ancestors(set, base, path)
        if directory?(path)
          note_link(path, set) if stat.symlink?
          walk(set, base, path, 0)
        elsif stat.file? || stat.symlink?
          add(set, base, path)
        end
      end

      def list_pick(set, base, path, strict:)
        return unless directory?(path)

        note_ancestors(set, base, path)
        note_link(path, set) if File.symlink?(path)

        children(set, path).each do |name|
          full = File.join(path, name)
          stat = lstat(full, set, base)
          next unless stat && (stat.file? || stat.symlink?)
          next if SKIP_FILES.match?(name) || (!strict && name.end_with?(".sample".b))
          next if stat.symlink? && directory?(full)
          next unless !strict || top_wanted?(set, base, full, name, stat)

          add(set, base, full)
        end
      end

      def top_wanted?(set, base, full, name, stat)
        login = Logins.match?(relative_to(base, full))
        return false unless login || TOP_EXTENSIONS.match?(name)
        return false if TOP_LEFT_OUT.match?(name) && !login
        return true if stat.symlink? || stat.size <= TOP_BYTES || NAMED_FILES.include?(name)

        @too_large[full] = set.report
        false
      end

      def each_pick(set, base, holder, inner)
        return unless directory?(holder) && !File.symlink?(holder)

        children(set, holder).each do |name|
          child = File.join(holder, name)
          next unless File.directory?(child) && !File.symlink?(child)

          prefix = relative_to(base, child)
          inner.each { |kind, relative| pick(set, base, kind, relative == "." ? prefix : File.join(prefix, relative.b)) }
        end
      end

      def walk(set, base, dir, depth)
        raise Failed, "#{text(dir)} is nested deeper than #{MAX_DEPTH} folders" if depth > MAX_DEPTH
        return if @avoid.include?(dir)

        children(set, dir).each do |name|
          full = File.join(dir, name)
          stat = lstat(full, set, base)
          next unless stat

          if stat.directory?
            walk(set, base, full, depth + 1) unless SKIP_DIRS.include?(name) || (name == "output".b && File.basename(dir) == "cron".b)
          elsif stat.file? || stat.symlink?
            add(set, base, full) unless SKIP_FILES.match?(name)
          end
        end
      end

      def children(set, dir)
        names = Dir.children(dir, encoding: Encoding::ASCII_8BIT).sort
        @visited += names.length
        raise Failed, "more than #{MAX_VISITED} folder entries to look at" if @visited > MAX_VISITED

        names
      rescue Errno::ENOENT, Errno::ENOTDIR
        @vanished[dir] = true
        []
      rescue Errno::EACCES, Errno::EPERM, Errno::EIO, Errno::ELOOP => e
        cannot_read(set, dir, e)
        []
      end

      def lstat(path, set, base)
        File.lstat(path)
      rescue Errno::ENOENT, Errno::ENOTDIR
        nil
      rescue Errno::EACCES, Errno::EPERM, Errno::EIO, Errno::ELOOP => e
        cannot_read(set, path == base ? base : path, e)
        nil
      end

      def directory?(path)
        File.directory?(path)
      end

      def cannot_read(set, path, error)
        if set.required && own?(path)
          raise Failed, "cannot read #{text(path)} (#{error.class.name.split('::').last})"
        end

        @unreadable[path] = set.report
      end

      def own?(path)
        current = path
        current = File.dirname(current) until File.exist?(current) || File.symlink?(current) || File.dirname(current) == current
        File.lstat(current).uid == Process.euid
      rescue Errno::EACCES, Errno::EPERM
        own?(File.dirname(current))
      end

      def relative_to(base, path)
        path.start_with?("#{base}/".b) ? path.byteslice(base.bytesize + 1, path.bytesize) : File.basename(path)
      end

      def note_ancestors(set, base, path)
        relative = relative_to(base, path)
        current = base
        relative.split("/".b)[0...-1].each do |part|
          current = File.join(current, part)
          note_link(current, set) if File.symlink?(current)
        end
      end

      def note_link(path, set)
        return if @items.key?(path)

        @items[path] = Item.new(original: path, relative: File.basename(path), required: set.required, report: set.report, source: set.label)
        limit!
      end

      def add(set, base, path)
        return if @items.key?(path) || @avoid.any? { |dir| path.start_with?("#{dir}/".b) }

        relative = relative_to(base, path)
        login = Logins.match?(relative) || (File.symlink?(path) && Logins.match?(target_name(path)))
        if login && !@logins
          @skipped_logins[path] = true
          return
        end
        @items[path] = Item.new(original: path, relative: relative, required: set.required, report: set.report, source: set.label)
        limit!
      end

      def target_name(path)
        File.basename(File.readlink(path).b)
      rescue SystemCallError => e
        raise Failed, "cannot read the link #{text(path)} (#{e.class.name.split('::').last})"
      end

      def limit!
        raise Failed, "more than #{MAX_ENTRIES} configuration files" if @items.length > MAX_ENTRIES
      end

      def each_taken
        @items.each_value do |item|
          taken = take(item)
          yield taken if taken
        end
      end

      def take(item)
        stat = File.lstat(item.original)
        stat.symlink? ? take_link(item, stat) : take_file(item)
      rescue Errno::ENOENT, Errno::ENOTDIR
        @vanished[item.original] = true
        nil
      rescue Errno::EACCES, Errno::EPERM, Errno::EIO, Errno::ELOOP => e
        cannot_read(item, item.original, e)
        nil
      end

      def parent_of(path)
        dir = File.dirname(path)
        @parents[dir] ||= File.realpath(dir).b
      end

      def take_file(item)
        bytes, stat = read(item.original, File::NOFOLLOW)
        return nil unless bytes
        return oversized(item) if bytes.bytesize > MAX_FILE_BYTES

        entry = base_entry(item, "file").merge("mode" => stat.mode & 0o7777, "size" => bytes.bytesize, "sha256" => Digest::SHA256.hexdigest(bytes))
        Taken.new(entry: entry, bytes: count(bytes))
      end

      def take_link(item, stat)
        target = File.readlink(item.original).b
        entry = base_entry(item, "link").merge("mode" => stat.mode & 0o7777, "size" => 0, "link_target" => text(target))
        raw(entry, "link_target", target)
        resolved = resolve(item.original)
        return Taken.new(entry: entry, bytes: nil) unless resolved && File.file?(resolved) && !@avoid.any? { |dir| resolved.start_with?("#{dir}/".b) }

        bytes, target_stat = read(resolved, File::NOFOLLOW)
        return Taken.new(entry: entry, bytes: nil) unless bytes

        if bytes.bytesize > MAX_FILE_BYTES
          @too_large[item.original] = item.report
          return Taken.new(entry: entry, bytes: nil)
        end
        entry = entry.merge("resolved" => text(resolved), "target_mode" => target_stat.mode & 0o7777, "size" => bytes.bytesize, "sha256" => Digest::SHA256.hexdigest(bytes))
        raw(entry, "resolved", resolved)
        Taken.new(entry: entry, bytes: count(bytes))
      end

      def resolve(path)
        File.realpath(path).b
      rescue Errno::ENOENT, Errno::ELOOP, Errno::ENOTDIR
        nil
      end

      def read(path, flags)
        File.open(path, File::RDONLY | File::NONBLOCK | flags) do |handle|
          handle.binmode
          stat = handle.stat
          next nil unless stat.file?

          [handle.read(MAX_FILE_BYTES + 1) || "".b, stat]
        end
      end

      def oversized(item)
        @too_large[item.original] = item.report
        nil
      end

      def count(bytes)
        @total += bytes.bytesize
        raise Failed, "more than #{MAX_TOTAL_BYTES} bytes of configuration" if @total > MAX_TOTAL_BYTES

        bytes
      end

      def base_entry(item, kind)
        entry = { "original" => text(item.original), "kind" => kind, "parent" => text(parent_of(item.original)), "source" => item.source }
        raw(entry, "original", item.original)
        raw(entry, "parent", parent_of(item.original))
        entry
      end

      def raw(entry, key, bytes)
        entry["#{key}_b64"] = [bytes].pack("m0") unless bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?
      end

      def text(path)
        path.dup.force_encoding(Encoding::UTF_8).scrub
      end

      def listing(paths)
        paths.keys.map { |path| text(path) }.sort
      end

      def reportable(paths)
        paths.select { |_, report| report }.keys.map { |path| text(path) }.sort
      end
    end
  end
end
