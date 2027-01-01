#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "leak"
require_relative "unchecked"

module Polispec
  module Shield
    module Withhold
      DEPTH_LIMIT = 16
      NUMBER_DIGITS = 8
      SEAM = 2048
      BYTES_PER_SECOND = 500_000.0
      RESULT_SECONDS = 6.5
      INERT = /\A[A-Za-z0-9 \n.,_-]{0,7}\z/.freeze

      Report = Struct.new(:folders, :response, :count, :unfinished, :unindexed, keyword_init: true)

      module_function

      def sentence(folders, unfinished, unindexed = false, session = nil)
        names = folders.map(&:id).join(", ")
        return "[POLISPEC] This output was withheld: #{unusable(folders, session)} #{OWNER_STEP}" if unindexed

        why = unfinished ? "it could not be checked for text of the protected folder of entry #{names}" : "it holds text from the protected folder of entry #{names}"
        "[POLISPEC] This output was withheld: #{why}. #{OWNER_STEP}"
      end

      def unusable(folders, session)
        gone, unready = folders.partition { |folder| Shield.absent?(folder) }
        said = gone.map { |folder| "the closed folder of entry #{folder.id} does not exist, so the output could not be checked. Its owner creates the folder or removes the entry. The folder is #{folder.path}." }
        unless unready.empty?
          said << "the index of the protected folder of entry #{unready.map(&:id).join(', ')} is missing or not usable, so the output could not be checked. Its owner runs `polispec no-entry index` to build it, and `polispec no-entry clear #{Shield.clearable(session)}` to let this session send again."
        end
        said.join(" ")
      end

      def check(folders, response, tool = "", session = nil)
        leaves = []
        blocks = {}.compare_by_identity
        walk(response, [], tool.to_s, blocks) { |signature, value| leaves << [signature, value] }
        faulty = folders.select { |folder| Index.fault(folder) }
        unless faulty.empty?
          return Report.new(folders: faulty, response: withheld(tool, response, sentence(faulty, true, true, session), nil, blocks), count: leaves.length, unfinished: true, unindexed: true)
        end

        strings = leaves.filter_map { |_, value| value if value.is_a?(String) }
        return nil if blocks.empty? && strings.join("\n").b.match?(INERT)

        scanner = Scanner.new(folders)
        scanner.restart([Scanner::SECONDS + (strings.sum(&:bytesize) / BYTES_PER_SECOND), RESULT_SECONDS].min)
        total = {}
        rows = leaves.map do |signature, value|
          found = value.is_a?(String) ? scanner.scan(value) : scanner.media(value.last)
          Scanner.merge(total, found)
          [signature, value, found]
        end
        Scanner.merge(total, scanner.scan(seams(strings))) if strings.length > 1
        raise Unfinished, "the text could not be checked in full" if scanner.partial?

        matched = folders.select { |folder| Scanner.matched?(total[folder]) }
        return nil if matched.empty?

        marked = {}
        rows.each do |signature, value, found|
          next unless matched.any? { |folder| Scanner.touched?(found[folder]) }

          value.is_a?(String) ? marked[signature] = true : blocks[value.first] = [blocks[value.first].first, true]
        end
        sole = rows.any? { |_, _, found| matched.any? { |folder| Scanner.matched?(found[folder]) } }
        text = sentence(matched, false)
        count = marked.length + blocks.values.count(&:last)
        Report.new(folders: matched, response: withheld(tool, response, text, sole ? marked : nil, blocks), count: count, unfinished: false)
      rescue StandardError, ScriptError => error
        warn "polispec: a result could not be checked (#{error.class})"
        text = sentence(folders, true)
        Report.new(folders: folders, response: withheld(tool, response, text, nil, blocks), count: leaves.length, unfinished: true)
      end

      def seams(strings)
        strings.map { |value| value.bytesize > SEAM * 2 ? "#{value.byteslice(0, SEAM).scrub("?")}\n#{value.byteslice(-SEAM, SEAM).scrub("?")}" : value }.join("\n")
      end

      def withheld(tool, response, text, marked, blocks)
        shaped = tool.to_s == "Read" && response.is_a?(Hash) && Unchecked::FILE_SHAPES.include?(response["type"])
        return replace(response, [], text, marked, blocks) unless shaped && (marked.nil? || blocks.values.any?(&:last))

        name = response["file"].is_a?(Hash) ? response["file"]["filePath"].to_s[0, Unchecked::KEPT_LENGTH] : ""
        { "type" => "text", "file" => { "filePath" => name, "content" => text, "numLines" => 1, "startLine" => 1, "totalLines" => 1 } }
      end

      def walk(value, signature, tool, blocks, depth = 0, &block)
        case value
        when String then yield signature, value
        when Numeric then yield signature, value.to_s if value.to_s.length >= NUMBER_DIGITS
        when Hash
          return yield(signature, JSON.generate(value)) if depth >= DEPTH_LIMIT

          found = Media.block(tool, value)
          item = found && Media.decode(value.dig(*found.path), found.document)
          if item
            blocks[value] = [found, false]
            yield signature, [value, item]
            value = without(value, found.path)
          end
          value.each do |key, inner|
            yield signature + [:key], key.to_s if key.to_s.length >= NUMBER_DIGITS
            walk(inner, signature + [key.to_s], tool, blocks, depth + 1, &block)
          end
        when Array
          return yield(signature, JSON.generate(value)) if depth >= DEPTH_LIMIT

          value.each { |inner| walk(inner, signature, tool, blocks, depth + 1, &block) }
        end
      end

      def without(value, path)
        head, *rest = path
        return value.except(head) if rest.empty?

        value.merge(head => without(value[head], rest))
      end

      def chosen?(signature, marked)
        return marked.key?(signature) if marked

        !Unchecked::KEPT.include?(signature.last)
      end

      def replace(value, signature, text, marked, blocks, depth = 0)
        case value
        when String then chosen?(signature, marked) ? text : value
        when Numeric then value.to_s.length >= NUMBER_DIGITS && chosen?(signature, marked) ? 0 : value
        when Hash
          return text if depth >= DEPTH_LIMIT

          found, hit = blocks[value]
          return { "type" => "text", "text" => text } if found && (hit || marked.nil?)

          value.to_h do |key, inner|
            next [key, inner] if found && key == found.path.first

            [key, replace(inner, signature + [key.to_s], text, marked, blocks, depth + 1)]
          end
        when Array then depth >= DEPTH_LIMIT ? [] : value.map { |inner| replace(inner, signature, text, marked, blocks, depth + 1) }
        else value
        end
      end
    end
  end
end
