#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "digest"
require "zlib"

module Polispec
  module Exfil
    module Decode
      DEPTH = 3
      EXPANSIONS = 64
      OUTPUT = 4 * 1024 * 1024
      INFLATE = 1024 * 1024
      SECONDS = 0.3
      ONCE = %w[normalized rot13 reverse].freeze
      DECODERS = %w[inflate base64 base64_wrapped base32 hex percent unicode entities quoted_printable].freeze
      TRANSFORMS = (DECODERS + ONCE).freeze
      BASE64_RUN = /[A-Za-z0-9+\/_\-]{16,}={0,2}/.freeze
      BASE64_WRAPPED = /[A-Za-z0-9+\/_\-=\r\n\\]{16,}/.freeze
      BASE32_RUN = /[A-Z2-7]{16,}={0,6}|[a-z2-7]{16,}={0,6}/.freeze
      HEX_RUN = /\h{16,}/.freeze
      HEX_SEPARATED = /\h\h(?:[ :\-]|, ?0x)\h\h(?:[ :\-]|, ?0x)[\h :\-,x]{10,}/.freeze
      HEX_ESCAPED = /(?:\\x\h\h){4,}/.freeze
      ZERO_WIDTH = /\xE2\x80[\x8B-\x8D]|\xE2\x81\xA0|\xEF\xBB\xBF|\xC2\xAD/n.freeze
      FULLWIDTH = /\xEF\xBC[\x81-\xBF]|\xEF\xBD[\x80-\x9E]|\xE3\x80\x80/n.freeze
      JOINT = /["'`][ \t\r\n]{0,16}(?:\+|\.\.|\.|<<|&|\|\||,)?[ \t\r\n]{0,16}["'`]/.freeze
      ENTITIES = { "amp" => "&", "lt" => "<", "gt" => ">", "quot" => "\"", "apos" => "'", "nbsp" => " " }.freeze

      module_function

      def expand(text)
        source = text.to_s
        list = [["original", source]]
        state = { seen: { Digest::SHA256.digest(source.b) => true }, spent: 0, deadline: clock + SECONDS, cut: false }
        queue = [["", source.b, 0]]
        until queue.empty?
          chain, data, depth = queue.shift
          steps = chain.split(">")
          names = depth >= DEPTH ? DECODERS : TRANSFORMS
          names.each do |name|
            next if ONCE.include?(name) && !(steps & ONCE).empty?
            return [list, true] if clock > state[:deadline]

            output = attempt(name, data, state)
            next unless output && !output.empty?

            digest = Digest::SHA256.digest(output)
            next if state[:seen][digest]

            if depth >= DEPTH
              state[:cut] = true
              break
            end
            return [list, true] if list.size >= EXPANSIONS

            state[:seen][digest] = true
            if state[:spent] + output.bytesize > OUTPUT
              state[:cut] = true
              next
            end
            state[:spent] += output.bytesize
            label = chain.empty? ? name : "#{chain}>#{name}"
            list << [label, readable(output)]
            queue << [label, output, depth + 1]
          end
        end
        [list, state[:cut]]
      end

      def attempt(name, data, state)
        send(name, data, state)
      rescue StandardError
        state[:cut] = true
        nil
      end

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def readable(data)
        utf = data.dup.force_encoding(Encoding::UTF_8)
        utf.valid_encoding? ? utf : utf.scrub("?")
      end

      def texty?(data)
        return false if data.bytesize < 4

        sample = data.byteslice(0, 4096)
        printable = sample.count("\x20-\x7E\t\r\n".b)
        return true if printable >= sample.bytesize * 0.9

        utf = sample.dup.force_encoding(Encoding::UTF_8).scrub("")
        utf.bytesize >= sample.bytesize - 4 && utf.count("\x00-\x08\x0E-\x1F") < sample.bytesize * 0.02 && printable >= sample.bytesize * 0.5
      end

      def gzip?(data)
        data.getbyte(0) == 0x1F && data.getbyte(1) == 0x8B
      end

      def zlib?(data)
        data.bytesize > 2 && data.getbyte(0) == 0x78 && ((data.getbyte(0) << 8) | data.getbyte(1)) % 31 == 0
      end

      def gather(data, regex, state)
        parts = []
        data.scan(regex) do
          decoded = yield(Regexp.last_match(0))
          parts.concat(decoded) if decoded
          next unless clock > state[:deadline]

          state[:cut] = true
          break
        end
        parts.empty? ? nil : parts.join("\n".b)
      end

      def accept(bytes, state)
        return nil if bytes.nil? || bytes.empty?
        return bytes if texty?(bytes)

        inflated(bytes, state)
      end

      def inflated(bytes, state)
        raw = !gzip?(bytes) && !zlib?(bytes)
        return nil if raw && bytes.bytesize < 8

        bits = if raw
                 -Zlib::MAX_WBITS
               else
                 gzip?(bytes) ? 16 + Zlib::MAX_WBITS : Zlib::MAX_WBITS
               end
        out = String.new(encoding: Encoding::BINARY)
        failed = false
        inflater = Zlib::Inflate.new(bits)
        begin
          0.step(bytes.bytesize - 1, 1024) do |at|
            inflater.inflate(bytes.byteslice(at, 1024)) { |chunk| out << chunk if out.bytesize <= INFLATE }
            break if out.bytesize > INFLATE || inflater.finished?
          end
        rescue Zlib::Error
          failed = true
        ensure
          inflater.close
        end
        return nil if failed && raw

        if out.bytesize > INFLATE
          state[:cut] = true
          out = out.byteslice(0, INFLATE)
        end
        texty?(out) ? out : nil
      end

      def inflate(data, state)
        gzip?(data) || zlib?(data) ? inflated(data, state) : nil
      end

      def base64_bytes(run)
        body = run.delete("=").tr("-_", "+/")
        body = body.byteslice(0, body.bytesize - 1) if body.bytesize % 4 == 1
        (body + "=" * ((4 - body.bytesize % 4) % 4)).unpack1("m")
      end

      def base64_parts(run, state)
        whole = accept(base64_bytes(run), state)
        return [whole] if whole
        return nil unless run.include?("/") || run.include?("-") || run.include?("_")

        parts = run.split(/[\/_\-]/).select { |piece| piece.bytesize >= 16 }.map { |piece| accept(base64_bytes(piece), state) }.compact
        parts.empty? ? nil : parts
      end

      def base64(data, state)
        gather(data, BASE64_RUN, state) { |run| base64_parts(run, state) }
      end

      def base64_wrapped(data, state)
        return nil unless data.include?("\n") || data.include?("\\n")

        gather(data, BASE64_WRAPPED, state) do |run|
          joined = run.gsub(/\\[rn]|[\r\n\\]/, "")
          next nil if joined == run || joined.bytesize < 16

          joined.split(/=+/).select { |piece| piece.bytesize >= 16 }.map { |piece| accept(base64_bytes(piece), state) }.compact
        end
      end

      def base32_bytes(run)
        bits = 0
        buffer = 0
        out = []
        run.upcase.each_byte do |byte|
          break if byte == 61

          buffer = ((buffer << 5) | (byte >= 65 ? byte - 65 : byte - 24)) & 0xFFFF
          bits += 5
          next if bits < 8

          bits -= 8
          out << ((buffer >> bits) & 0xFF)
        end
        out.pack("C*")
      end

      def base32(data, state)
        gather(data, BASE32_RUN, state) do |run|
          decoded = accept(base32_bytes(run), state)
          decoded && [decoded]
        end
      end

      def hex_bytes(digits, state)
        return nil if digits.bytesize < 8

        even = digits.byteslice(0, digits.bytesize - digits.bytesize % 2)
        decoded = accept([even].pack("H*"), state)
        decoded && [decoded]
      end

      def hex(data, state)
        parts = [
          gather(data, HEX_RUN, state) { |run| hex_bytes(run, state) },
          gather(data, HEX_SEPARATED, state) { |run| hex_bytes(run.gsub(/0x|[^0-9a-fA-F]/, ""), state) },
          gather(data, HEX_ESCAPED, state) { |run| hex_bytes(run.gsub("\\x", ""), state) }
        ].compact
        parts.empty? ? nil : parts.join("\n".b)
      end

      def percent(data, _state)
        return nil unless data.match?(/%\h\h/)

        data.gsub(/%\h\h/) { |code| code.byteslice(1, 2).hex.chr }
      end

      def codepoint(number)
        number <= 0x10FFFF && !(0xD800..0xDFFF).cover?(number) ? [number].pack("U").b : "?".b
      end

      def unicode(data, _state)
        return nil unless data.match?(/\\u\h{4}/)

        data.gsub(/\\u\h{4}/) { |code| codepoint(code.byteslice(2, 4).hex) }
      end

      def entities(data, _state)
        return nil unless data.match?(/&(?:#\d{1,7}|#[xX]\h{1,6}|[a-z]{2,4});/)

        data.gsub(/&(?:#\d{1,7}|#[xX]\h{1,6}|amp|lt|gt|quot|apos|nbsp);/) do |code|
          body = code.byteslice(1, code.bytesize - 2)
          if body.start_with?("#x", "#X")
            codepoint(body.byteslice(2, 6).hex)
          elsif body.start_with?("#")
            codepoint(body.byteslice(1, 7).to_i)
          else
            ENTITIES[body]
          end
        end
      end

      def quoted_printable(data, _state)
        return nil unless data.match?(/=[0-9A-F]{2}|=\r?\n/)

        data.unpack1("M").b
      end

      def room?(data, state)
        return true if data.bytesize <= OUTPUT - state[:spent]

        state[:cut] = true
        false
      end

      def rot13(data, state)
        room?(data, state) ? data.tr("A-Za-z", "N-ZA-Mn-za-m") : nil
      end

      def reverse(data, state)
        return nil unless room?(data, state)

        utf = data.dup.force_encoding(Encoding::UTF_8)
        utf.valid_encoding? ? utf.reverse.b : data.reverse
      end

      def fold(sequence)
        number = sequence.dup.force_encoding(Encoding::UTF_8).ord
        number == 0x3000 ? " ".b : (number - 0xFEE0).chr.b
      end

      def normalized(data, state)
        return nil unless room?(data, state)

        data.gsub(FULLWIDTH) { |sequence| fold(sequence) }
            .gsub(ZERO_WIDTH, "")
            .gsub(/\\[nrt]/, "")
            .gsub(JOINT, "")
            .delete(" \t\r\n\"'`+\\\\")
      end
    end
  end
end
