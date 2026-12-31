#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "shellwords"
require "timeout"
require_relative "../shield"

module Polispec
  module Shield
    module Fallback
      WORD_LIMIT = 20_000
      WORD_BYTES = 4096
      MATCH_LIMIT = 2000
      SECONDS = 1.5
      DEPTH_LIMIT = 16
      SPLIT = /[\s'"`;|&<>()=]+/.freeze
      SPLIT_FINE = /[\s'"`;|&<>()=,:@]+/.freeze
      GLOB = /[*?\[{]/.freeze
      NETWORK_TOOL = /\A(web_?fetch|web_?search|mcp__)/i.freeze

      module_function

      def refusal(input, cwd, folders, error)
        known = Shield.known_paths
        roots = folders + stand_ins(known)
        if Shield.mentioned?(input.tool_input, cwd, known | folders.flat_map(&:roots)) || lands?(input.tool_input, cwd, roots)
          return reason(error, "names a protected folder")
        end
        return nil unless sends?(input.tool_name, input.tool_input) && met?(input.session_id)

        reason(error, "sends something out in a session that met protected text")
      end

      def reason(error, what)
        "[POLISPEC internal] the folder protection failed (#{error.class}) on a call that #{what}, so it is refused. #{OWNER_STEP}"
      end

      def stand_ins(paths)
        paths.select { |path| path.start_with?("/") }.map do |path|
          found = Shield.stat(path)
          real = File.exist?(path) ? File.realpath(path) : nil
          Folder.new(nil, path, real, found&.dev, found&.ino, [], false, [])
        end
      end

      def strings(value, into, depth = 0)
        return into if depth > DEPTH_LIMIT

        case value
        when String then into << value.dup.force_encoding(Encoding::UTF_8).scrub
        when Hash then value.each { |key, item| strings(item, strings(key.to_s, into, depth + 1), depth + 1) }
        when Array then value.each { |item| strings(item, into, depth + 1) }
        end
        into
      end

      def shell_words(text)
        Shellwords.split(text)
      rescue ArgumentError
        []
      end

      def words(input)
        strings(input, []).flat_map { |text| [text] + text.split(SPLIT) + text.split(SPLIT_FINE) + shell_words(text) }
                          .reject { |word| word.empty? || word.bytesize > WORD_BYTES }.uniq
      end

      def lands?(input, cwd, folders)
        return false if folders.empty?

        Timeout.timeout(SECONDS) do
          list = words(input)
          list.length > WORD_LIMIT || ([cwd.to_s] + list).any? { |word| landed?(word, cwd, folders) }
        end
      rescue Timeout::Error
        true
      end

      def landed?(word, cwd, folders)
        return false if word.empty?

        path = Shield.absolute(word, cwd)
        return inside?(path, folders) unless word.match?(GLOB)

        spread?(path, folders) || inside?(path, folders)
      rescue SystemCallError, ArgumentError
        false
      end

      def spread?(pattern, folders)
        parts = pattern.split("/", -1)
        first = parts.index { |part| part.match?(GLOB) }
        start = parts.take(first).join("/")
        start = "/" if start.empty?
        return true if folders.any? { |folder| folder.inside?(start) }

        level = [start]
        seen = 0
        parts.drop(first).each do |part|
          return folders.any? { |folder| folder.above?(start) } if part.include?("**") || part.count("{") != part.count("}")

          level = level.flat_map do |dir|
            names = part.match?(GLOB) ? children(dir).select { |name| File.fnmatch?(part, name, File::FNM_DOTMATCH | File::FNM_EXTGLOB) } : [part]
            names.map do |name|
              found = File.join(dir, name)
              seen += 1
              return true if seen > MATCH_LIMIT || folders.any? { |folder| folder.inside?(found) }

              found
            end
          end
        end
        false
      end

      def children(dir)
        File.directory?(dir) ? Dir.children(dir) : []
      rescue SystemCallError
        []
      end

      def inside?(path, folders)
        return false unless File.exist?(path) || File.directory?(File.dirname(path))

        folders.any? { |folder| folder.inside?(path) }
      end

      def sends?(tool, input)
        return true if tool.to_s.match?(NETWORK_TOOL)

        list = words(input)
        return true if list.any? { |word| SENDERS.include?(File.basename(word)) || word.include?("://") }

        list.include?("git") && list.include?("push")
      end

      def met?(session)
        require_relative "seen"
        !Seen.rows(session).empty?
      rescue SystemCallError => error
        warn "polispec: the session records cannot be read (#{error.class}), so the session counts as having met protected text"
        true
      end
    end
  end
end
