#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "leak"

module Polispec
  module Shield
    module Withhold
      DEPTH_LIMIT = 16
      NUMBER_DIGITS = 8
      INERT = /\A[A-Za-z0-9 \n.,_-]{0,7}\z/.freeze

      Report = Struct.new(:folders, :response, :count, :unfinished, keyword_init: true)

      module_function

      def sentence(folders, unfinished)
        names = folders.map(&:id).join(", ")
        why = unfinished ? "it could not be checked for text of the protected folder of entry #{names}" : "it holds text from the protected folder of entry #{names}"
        "[POLISPEC] This output was withheld: #{why}. #{OWNER_STEP}"
      end

      def check(folders, response)
        leaves = []
        walk(response, []) { |signature, value| leaves << [signature, value] }
        return nil if leaves.map { |_, value| value.to_s }.join("\n").b.match?(INERT)

        scanner = Scanner.new(folders)
        scanner.restart
        total = {}
        rows = leaves.map do |signature, value|
          found = scanner.scan(value.to_s)
          Scanner.merge(total, found)
          [signature, found]
        end
        joined = leaves.map { |_, value| value.to_s }.join("\n")
        Scanner.merge(total, scanner.scan(joined)) if leaves.length > 1
        matched = folders.select { |folder| Scanner.matched?(total[folder]) }
        return nil if matched.empty?

        marked = {}
        rows.each { |signature, found| marked[signature] = true if matched.any? { |folder| Scanner.touched?(found[folder]) } }
        sole = rows.any? { |_, found| matched.any? { |folder| Scanner.matched?(found[folder]) } }
        text = sentence(matched, false)
        replaced = replace(response, [], text, sole ? marked : nil)
        Report.new(folders: matched, response: replaced, count: marked.length, unfinished: false)
      rescue Unfinished
        text = sentence(folders, true)
        Report.new(folders: folders, response: replace(response, [], text, nil), count: leaves.length, unfinished: true)
      end

      def walk(value, signature, depth = 0, &block)
        case value
        when String then yield signature, value
        when Numeric then yield signature, value.to_s if value.to_s.length >= NUMBER_DIGITS
        when Hash
          return yield(signature, JSON.generate(value)) if depth >= DEPTH_LIMIT

          value.each do |key, item|
            yield signature + [:key], key.to_s if key.to_s.length >= NUMBER_DIGITS
            walk(item, signature + [key.to_s], depth + 1, &block)
          end
        when Array
          return yield(signature, JSON.generate(value)) if depth >= DEPTH_LIMIT

          value.each { |item| walk(item, signature, depth + 1, &block) }
        end
      end

      def chosen?(signature, marked)
        return marked.key?(signature) if marked

        !Unchecked::KEPT.include?(signature.last)
      end

      def replace(value, signature, text, marked, depth = 0)
        case value
        when String then chosen?(signature, marked) ? text : value
        when Numeric then value.to_s.length >= NUMBER_DIGITS && chosen?(signature, marked) ? 0 : value
        when Hash
          return text if depth >= DEPTH_LIMIT

          keys = marked ? marked.key?(signature + [:key]) : false
          value.each_with_index.to_h do |(key, item), index|
            [keys ? "withheld#{index}" : key, replace(item, signature + [key.to_s], text, marked, depth + 1)]
          end
        when Array
          depth >= DEPTH_LIMIT ? [] : value.map { |item| replace(item, signature, text, marked, depth + 1) }
        else value
        end
      end
    end
  end
end
