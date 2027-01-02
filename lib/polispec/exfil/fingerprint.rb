#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "openssl"

module Polispec
  module Exfil
    module Fingerprint
      LENGTH = 16
      WINDOW = 12
      WINDOWS = 128
      GROUP = 8
      SHINGLE = 8
      WINNOW = 4
      SHINGLES = 2000
      STRIDE = 2
      PROBE_WINDOWS = 250_000
      PROBE_CANDIDATES = 100_000
      PROBE_WORDS = 100_000
      PROBE_VALUES = 4 * 1024 * 1024
      PROBE_SECONDS = 0.9

      module_function

      def hasher(key)
        mac = OpenSSL::HMAC.new(key, "SHA256")
        lambda do |text|
          mac.reset
          mac.update(text.b)
          mac.hexdigest[0, LENGTH]
        end
      end

      def digest(text, key:)
        hasher(key).call(text)
      end

      def secret_category?(category)
        category == "credential" || category == "private_key"
      end

      def normalize(category, value)
        text = value.to_s.b
        return text.delete(" \t\r\n\"'") if secret_category?(category)
        return text.delete("^0-9") if text.match?(/\A[\d \t\-.()+\/]+\z/)
        return text.downcase if text.include?("@")
        return text.delete(" -").upcase if text.match?(/\A[A-Za-z]{0,5}[ \-]?\d[A-Za-z0-9 \-]{3,40}\z/)

        text.downcase.split.join(" ")
      end

      def digests(value, category:, key:, secret: nil)
        mac = hasher(key)
        list = [mac.call(value.to_s)]
        normal = normalize(category, value)
        list << mac.call(normal) unless normal.empty?
        return list.uniq unless secret_category?(category)

        source = normalize(category, secret || value)
        group = list.first[0, GROUP]
        offsets(source.bytesize).each do |at|
          list << "w:#{group}:#{mac.call(source.byteslice(at, WINDOW))}"
        end
        list.uniq
      end

      def offsets(length)
        last = length - WINDOW
        return [] if last < 1
        return (0..last).to_a if last < WINDOWS

        half = WINDOWS / 2
        (0...half).to_a + ((last - half + 1)..last).to_a
      end

      def words(text)
        text.b.downcase.scan(/[a-z0-9]+|[\x80-\xFF]+/n)
      end

      def shingles(text, key:)
        list = words(text)
        return [] if list.size < SHINGLE

        mac = hasher(key)
        chosen = {}
        window = []
        list.each_cons(SHINGLE) do |group|
          window << mac.call("s:#{group.join(' ')}")
          next if window.size < WINNOW

          chosen[window.min] = true
          window.shift
          break if chosen.size >= SHINGLES
        end
        chosen[window.min] = true if chosen.empty?
        chosen.keys
      end

      def overlap(payload_text, stored, key:, seconds: PROBE_SECONDS, expanded: nil)
        require_relative "decode"
        exact, windows = index(stored["values"] || [])
        wanted = (stored["shingles"] || []).map { |item| [item, true] }.to_h
        return { value: false, shingles: 0, truncated: false } if exact.empty? && windows.empty? && wanted.empty?

        search = { exact: exact, windows: windows, groups: {}, seen: {}, mac: hasher(key), deadline: clock + seconds,
                   windows_left: PROBE_WINDOWS, candidates_left: PROBE_CANDIDATES, words_left: PROBE_WORDS,
                   values_left: PROBE_VALUES, shared: {}, value: false, cut: false }
        expansions, truncated = expanded || Decode.expand(payload_text)
        expansions.each do |_label, text|
          break if expired?(search)

          data = text.b
          unless search[:value] || (exact.empty? && windows.empty?)
            search[:value] = candidate_hit?(data, search) || window_hit?(data, search)
          end
          shared(data, wanted, search) unless wanted.empty?
        end
        { value: search[:value], shingles: search[:shared].size, truncated: truncated || search[:cut] }
      end

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def expired?(search)
        return false unless clock > search[:deadline]

        search[:cut] = true
      end

      def index(values)
        exact = {}
        windows = {}
        values.each do |item|
          if item.start_with?("w:")
            _, group, hashed = item.split(":", 3)
            (windows[hashed] ||= []) << group
          else
            exact[item] = true
          end
        end
        [exact, windows]
      end

      def candidate_hit?(data, search)
        return false if search[:exact].empty?

        each_candidate(data, search) do |candidate|
          next if search[:seen][candidate]

          if search[:candidates_left] <= 0 || expired?(search)
            search[:cut] = true
            break
          end
          search[:seen][candidate] = true
          search[:candidates_left] -= 1
          return true if search[:exact][search[:mac].call(candidate)]
        end
        false
      end

      def each_candidate(data, search)
        if search[:values_left] >= data.bytesize
          search[:values_left] -= data.bytesize
          require_relative "detect"
          hits, cut = Detect.values(data)
          search[:cut] = true if cut
          hits.each do |hit|
            yield hit.value.b
            yield normalize(hit.entry.category, hit.value)
          end
        else
          search[:cut] = true
        end
        data.scan(/[A-Za-z0-9._%+\-]{1,64}@[A-Za-z0-9.\-]{1,250}\.[A-Za-z]{2,24}/) { |found| yield found.downcase }
        data.scan(/\d[\d \-.()\/]{4,60}\d/) { |found| yield found.delete("^0-9") }
        data.scan(/\S{4,512}/) do |chunk|
          yield chunk
          trimmed = chunk.sub(/\A[\s"'`(\[{<]+/, "").sub(/["'`)\]}>,;:.]+\z/, "")
          yield trimmed
          trimmed.split(/[=:,;"'`&?<>()\[\]{}|\\]+/).each { |piece| yield piece if piece.bytesize >= 4 }
          trimmed.split(/[\/@#]+/).each { |piece| yield piece if piece.bytesize >= 8 }
        end
      end

      def window_hit?(data, search)
        return false if search[:windows].empty?

        likely, plain = data.scan(/\S{12,}/).uniq.partition { |chunk| chunk.match?(/\d|[a-z][A-Z]/) }
        (likely + plain).each do |chunk|
          last = chunk.bytesize - WINDOW
          0.step(last, STRIDE) do |at|
            if search[:windows_left] <= 0 || expired?(search)
              search[:cut] = true
              return false
            end

            state = window_at(chunk, at, search)
            return true if state == :paired
            next unless state == :single
            return true if at.positive? && window_at(chunk, at - 1, search) == :paired
            return true if at < last && window_at(chunk, at + 1, search) == :paired
          end
        end
        false
      end

      def window_at(chunk, at, search)
        search[:windows_left] -= 1
        hashed = search[:mac].call(chunk.byteslice(at, WINDOW))
        groups = search[:windows][hashed]
        return nil unless groups

        groups.reduce(:single) do |state, group|
          found = (search[:groups][group] ||= {})
          found[hashed] = true
          found.size >= 2 ? :paired : state
        end
      end

      def shared(data, wanted, search)
        list = words(data)
        return if list.size < SHINGLE

        list.each_cons(SHINGLE) do |group|
          if search[:words_left] <= 0 || expired?(search)
            search[:cut] = true
            break
          end

          search[:words_left] -= 1
          hashed = search[:mac].call("s:#{group.join(' ')}")
          search[:shared][hashed] = true if wanted[hashed]
        end
      end
    end
  end
end
