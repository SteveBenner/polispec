#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../hook_memo"
require_relative "plane_cache"

module Polispec
  module HarnessControls
    module PortCache
      TOGGLE_ENV = "POLISPEC_JUDGE_PORT_CACHE"
      TOGGLE_VALUES = %w[on off].freeze
      DEFAULT_TOGGLE = "on"
      SDK_ENV = %w[RPLUGIN_HOME RPLUGIN_CATALOGUE RPLUGIN_REGISTRY_FILE_ONLY RPLUGIN_WATCH_ADAPTER RPLUGIN_SCHEDULE_ADAPTER].freeze
      MANIFEST_PATTERNS = %w[*.rplugin.yml *.rstack_plugin.yml].freeze
      KEY_PATH_CAP = 512
      LOCK = Mutex.new

      Entry = Struct.new(:files, :extensions, :probes, :ports, keyword_init: true)

      class Unkeyable < StandardError; end

      module_function

      def enabled?
        value = ENV[TOGGLE_ENV].to_s.strip.downcase
        value = DEFAULT_TOGGLE unless TOGGLE_VALUES.include?(value)
        value == "on"
      end

      def sdk_entry
        home = ENV["RPLUGIN_HOME"]
        home = File.expand_path(home && !home.empty? ? home : "~/.rplugin")
        File.join(home, "lib", "rplugin.rb")
      end

      def fetch(root:, &build)
        HookMemo.fetch(:port_set, root) { LOCK.synchronize { current(root, &build) } }
      end

      def current(root)
        files = nil
        extensions = nil
        probes = nil
        taken = nil
        begin
          files = file_rows(root)
          held = @entry
          return held.ports if held && held.files == files && held.probes == probe_rows(held.extensions)

          @entry = nil
          taken = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
          extensions = Rplugin::Extensions.all + Rplugin::Extensions.local(root)
          probes = probe_rows(extensions)
        rescue StandardError => error
          @entry = nil
          Trace.info("port cache key unavailable", error: error.class.name) if Trace.on?
          return yield
        end
        ports = yield
        @entry = Entry.new(files: files, extensions: extensions, probes: probes, ports: ports) unless racy?(files.first + probes.flat_map(&:first), taken)
        ports
      end
      private_class_method :current

      def file_rows(root)
        catalog = Rplugin::Extensions.catalogue_path
        local = File.join(root, "extensions")
        paths = [sdk_entry, catalog, local]
        paths.concat(Dir.glob(File.join(catalog, "*", "extension.yml")).sort)
        paths.concat(Dir.glob(File.join(local, "*", "extension.yml")).sort)
        MANIFEST_PATTERNS.each { |pattern| paths.concat(Dir.glob(File.join(root, pattern)).sort) }
        raise Unkeyable, "port cache key exceeds #{KEY_PATH_CAP} paths" if paths.length > KEY_PATH_CAP

        [paths.map { |path| row(path) }, SDK_ENV.map { |name| ENV[name] }]
      end
      private_class_method :file_rows

      def probe_rows(extensions)
        extensions.map do |extension|
          adapters = extension.adapters.values.map { |relative| row(File.join(extension.dir, relative.to_s)) }
          [adapters, extension.detected?]
        end
      end
      private_class_method :probe_rows

      def row(path)
        stamp = PlaneCache.stamp(path)
        raise Unkeyable, "#{stamp} reading #{path}" if stamp.is_a?(String) || (stamp && stamp.any? { |item| item.is_a?(String) })

        [path, stamp]
      end
      private_class_method :row

      def racy?(rows, taken)
        newest = rows.flat_map { |_path, stamp| Array(stamp).compact.map { |item| item[PlaneCache::CTIME_INDEX] } }.max
        !newest.nil? && taken - newest < PlaneCache::RACY_WINDOW_NANOS
      end
      private_class_method :racy?
    end
  end
end
