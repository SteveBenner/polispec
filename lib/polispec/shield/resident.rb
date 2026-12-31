#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "digest"

module Polispec
  module Shield
    module Resident
      HELD_LIMIT = 16

      Held = Struct.new(:stamp, :meta, :sets, keyword_init: true)

      @held = {}
      @active = false

      module_function

      def keep!
        @active = true
      end

      def active?
        @active
      end

      def fetch(key)
        @held[key]
      end

      def store(key, held)
        @held.delete(key)
        @held.shift while @held.length >= HELD_LIMIT
        @held[key] = held
      end

      def stamp(paths)
        paths.map { |path| identity(path) }
      end

      def identity(path)
        File.open(path, "rb") do |file|
          stat = file.stat
          [stat.dev, stat.ino, stat.size, stat.ctime.to_r, Digest::SHA256.hexdigest(file.read(stat.size).to_s)]
        end
      rescue Errno::ENOENT
        nil
      end
    end
  end
end
