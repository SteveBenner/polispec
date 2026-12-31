#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../shield"

module Polispec
  module Shield
    module Decode
      RUN_LIMIT = 2000
      TEXT_LIMIT = 8 * 1024 * 1024
      PATH_RUN = 4096
      BASE64_RUN = %r{[A-Za-z0-9+/_-]{12,}={0,2}}.freeze
      HEX_RUN = /(?:\h\h){6,}/.freeze
      JOINED = /["']\s*[+.]?\s*["']/.freeze
      PERCENT = /(?:%\h\h)+/.freeze
      ESCAPE = /\\(?:x(\h\h)|u(\h{4})|([0-3][0-7]{2}))/.freeze
      TAIL = "(?![A-Za-z0-9_\\-]|\\.[A-Za-z0-9])"
      HEAD = "(?<![A-Za-z0-9_\\-.])"

      module_function

      def clean(bytes)
        text = bytes.to_s.dup.force_encoding(Encoding::UTF_8)
        text.valid_encoding? ? text : text.scrub("?")
      end

      def patterns(folder)
        home = Dir.home
        forms = folder.roots.flat_map do |root|
          next [root] unless root.start_with?("#{home}/")

          rest = root[home.length..]
          [root, "~#{rest}", "$HOME#{rest}", "${HOME}#{rest}"]
        end
        flags = folder.nocase ? Regexp::IGNORECASE : 0
        list = forms.uniq.map { |form| Regexp.new("#{Regexp.escape(form)}#{TAIL}", flags) }
        name = File.basename(folder.path)
        list << Regexp.new("#{HEAD}#{Regexp.escape(name)}#{TAIL}", flags) if name.length >= MIN_NAME
        list
      end

      def mention?(text, patterns)
        value = clean(text)
        value = value.byteslice(0, TEXT_LIMIT).scrub("?") if value.bytesize > TEXT_LIMIT
        each_variant(value) { |variant| return true if patterns.any? { |pattern| pattern.match?(variant) } }
        false
      end

      def each_variant(text)
        yield text
        unquoted = text.delete("'\"\\\\")
        yield unquoted unless unquoted == text
        joined = text.gsub(JOINED, "")
        unless joined == text
          yield joined
          yield joined.delete("'\"\\\\")
        end
        squeezed = unquoted.gsub(%r{/(?:\./|/)+}, "/")
        yield squeezed unless squeezed == unquoted
        if text.match?(PERCENT)
          decoded = percent(text)
          yield decoded
          yield decoded.delete("'\"\\\\")
        end
        yield unescape(text) if text.match?(ESCAPE)
        runs(text, BASE64_RUN) { |run| base64(run).each { |decoded| yield decoded } }
        runs(text, HEX_RUN) { |run| yield clean([run].pack("H*")) }
      end

      def runs(text, expression)
        count = 0
        text.scan(expression) do
          yield Regexp.last_match(0)
          count += 1
          break if count >= RUN_LIMIT
        end
      end

      def base64(run)
        body = run.delete("=").tr("-_", "+/")
        offsets = run.length <= PATH_RUN && run.include?("/") ? [0] + slashes(body) : [0]
        offsets.filter_map do |at|
          part = body[at..]
          next if part.length < 12

          part = part[0, part.length - 1] if part.length % 4 == 1
          clean("#{part}#{'=' * ((4 - part.length % 4) % 4)}".unpack1("m"))
        end
      end

      def slashes(body)
        found = []
        body.each_char.with_index do |char, index|
          found << index + 1 if char == "/"
          break if found.length >= 8
        end
        found
      end

      def percent(text)
        clean(text.b.gsub(PERCENT) { |run| [run.delete("%")].pack("H*") })
      end

      def unescape(text)
        clean(text.b.gsub(ESCAPE) do
          hex = Regexp.last_match(1)
          wide = Regexp.last_match(2)
          octal = Regexp.last_match(3)
          if hex
            [hex.to_i(16)].pack("C")
          elsif wide
            [wide.to_i(16)].pack("U").b
          else
            [octal.to_i(8)].pack("C")
          end
        end)
      end
    end
  end
end
