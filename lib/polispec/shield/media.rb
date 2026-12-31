#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "formats"

module Polispec
  module Shield
    module Media
      LIMIT = 64 * 1024 * 1024
      HEAD_BYTES = 16
      SAMPLE = 2048
      PRINTABLE = "\t\n\r\x20-\x7E".b.freeze
      PNG = "\x89PNG\r\n\x1A\n".b.freeze
      JPEG = "\xFF\xD8\xFF".b.freeze
      GIF = ["GIF87a".b, "GIF89a".b].freeze
      PDF = "%PDF-".b.freeze
      NEXT_MARKER = /\xFF[^\x00\xD0-\xD7\xFF]/n.freeze
      STREAM = /stream\r?\n(.*?)endstream/mn.freeze
      DATA_URL = %r{\Adata:image/[a-z+.-]+;base64,}i.freeze
      BASE64 = %r{\A[A-Za-z0-9+/]*={0,2}\z}.freeze

      Item = Struct.new(:bytes, :extent, :texts, :document, :unread, keyword_init: true)
      Block = Struct.new(:path, :document, keyword_init: true)

      module_function

      def block(tool, value)
        kind = value["type"]
        case
        when tool == "Read" && %w[image pdf].include?(kind) && value.dig("file").is_a?(Hash) && value["file"]["base64"].is_a?(String)
          Block.new(path: %w[file base64], document: kind == "pdf")
        when tool == "Read" && value["image_data"].is_a?(String) then Block.new(path: %w[image_data], document: false)
        when tool == "view_image" && value["image_url"].is_a?(String) then Block.new(path: %w[image_url], document: false)
        when tool.start_with?("mcp__") then server_block(kind, value)
        end
      end

      def server_block(kind, value)
        source = value["source"]
        if %w[image document].include?(kind) && source.is_a?(Hash) && source["type"] == "base64" && source["data"].is_a?(String)
          Block.new(path: %w[source data], document: kind == "document")
        elsif kind == "image" && value["data"].is_a?(String)
          Block.new(path: %w[data], document: false)
        elsif kind == "resource" && value["resource"].is_a?(Hash) && value["resource"]["blob"].is_a?(String)
          Block.new(path: %w[resource blob], document: value["resource"]["mimeType"] == "application/pdf")
        end
      end

      def decode(text, document)
        body = text.sub(DATA_URL, "").delete("\r\n")
        return nil if body.bytesize > LIMIT || body.bytesize % 4 != 0 || !body.match?(BASE64)

        item = read(body.unpack1("m0"))
        item && item.document == document ? item : nil
      rescue ArgumentError
        nil
      end

      def signature?(head)
        head.start_with?(PNG, JPEG, PDF, *GIF) || head.start_with?("BM".b) || (head.start_with?("RIFF".b) && head.byteslice(8, 4) == "WEBP".b)
      end

      def read(bytes)
        data = bytes.b
        return nil unless signature?(data.byteslice(0, HEAD_BYTES).to_s)
        return pdf(data) if data.start_with?(PDF)

        extent, texts = if data.start_with?(PNG) then png(data)
                        elsif data.start_with?(JPEG) then jpeg(data)
                        elsif data.start_with?(*GIF) then gif(data)
                        elsif data.start_with?("RIFF".b) then webp(data)
                        else bmp(data)
                        end
        return nil unless extent

        tail = data.byteslice(extent, data.bytesize - extent).to_s
        texts << tail unless tail.empty?
        Item.new(bytes: data, extent: extent, texts: texts, document: false, unread: false)
      end

      def printable?(region)
        size = region.bytesize
        return false if size.zero?

        sample = [0, size / 2, size - SAMPLE].map { |offset| region.byteslice([offset, 0].max, SAMPLE).to_s }.join.b
        sample.count(PRINTABLE) * 20 >= sample.bytesize * 19
      end

      def keep(texts, region, pixels: false)
        texts << region if region && !region.empty? && (!pixels || printable?(region))
      end

      def png(data)
        texts = []
        offset = PNG.bytesize
        first = true
        while offset + 12 <= data.bytesize
          length = data.byteslice(offset, 4).unpack1("N")
          type = data.byteslice(offset + 4, 4)
          return nil unless type.match?(/\A[A-Za-z]{4}\z/n) && offset + 12 + length <= data.bytesize && (!first || type == "IHDR".b)

          first = false
          body = data.byteslice(offset + 8, length)
          offset += 12 + length
          return [offset, texts] if type == "IEND".b

          keep(texts, body, pixels: type == "IDAT".b || type == "fdAT".b)
          keep(texts, unpacked(type, body))
        end
        nil
      end

      def unpacked(type, body)
        rest = case type
               when "zTXt".b then body[(body.index("\0".b).to_i + 2)..]
               when "iTXt".b then body.split("\0".b, 5)[4] if body.byteslice(body.index("\0".b).to_i + 1, 1) == "\x01".b
               end
        rest && Formats.inflate(rest, Zlib::MAX_WBITS, Formats::MEMBER_LIMIT)
      end

      def jpeg(data)
        texts = []
        offset = 2
        while offset + 2 <= data.bytesize
          return nil unless data.getbyte(offset) == 0xFF

          marker = data.getbyte(offset + 1)
          return [offset + 2, texts] if marker == 0xD9

          if marker == 0xFF
            offset += 1
          elsif marker == 0x01 || marker.between?(0xD0, 0xD7)
            offset += 2
          else
            length = data.byteslice(offset + 2, 2).to_s.unpack1("n").to_i
            return nil if length < 2 || offset + 2 + length > data.bytesize

            keep(texts, data.byteslice(offset + 4, length - 2))
            offset += 2 + length
            next unless marker == 0xDA

            found = data.index(NEXT_MARKER, offset)
            return nil unless found

            keep(texts, data.byteslice(offset, found - offset), pixels: true)
            offset = found
          end
        end
        nil
      end

      def gif(data)
        texts = []
        flags = data.getbyte(10)
        return nil unless flags

        offset = 13 + (flags >= 0x80 ? 3 << ((flags & 7) + 1) : 0)
        while offset < data.bytesize
          case data.getbyte(offset)
          when 0x3B then return [offset + 1, texts]
          when 0x21
            body, offset = blocks(data, offset + 2)
            keep(texts, body)
          when 0x2C
            local = data.getbyte(offset + 9)
            return nil unless local

            body, offset = blocks(data, offset + 11 + (local >= 0x80 ? 3 << ((local & 7) + 1) : 0))
            keep(texts, body, pixels: true)
          else
            return nil
          end
          return nil unless offset
        end
        nil
      end

      def blocks(data, offset)
        body = "".b
        while offset < data.bytesize
          length = data.getbyte(offset)
          return [body, offset + 1] if length.zero?

          body << data.byteslice(offset + 1, length)
          offset += 1 + length
        end
        [body, nil]
      end

      def webp(data)
        total = data.byteslice(4, 4).unpack1("V") + 8
        return nil if total > data.bytesize || total < 20

        texts = []
        offset = 12
        while offset + 8 <= total
          type = data.byteslice(offset, 4)
          length = data.byteslice(offset + 4, 4).unpack1("V")
          return nil if offset + 8 + length > total

          keep(texts, data.byteslice(offset + 8, length), pixels: ["VP8 ".b, "VP8L".b, "ALPH".b, "ANMF".b].include?(type))
          offset += 8 + length + (length & 1)
        end
        [total, texts]
      end

      def bmp(data)
        return nil if data.bytesize < 26

        total = data.byteslice(2, 4).unpack1("V")
        start = data.byteslice(10, 4).unpack1("V")
        return nil unless start >= 26 && start <= total && total <= data.bytesize

        texts = [data.byteslice(2, start - 2)]
        keep(texts, data.byteslice(start, total - start), pixels: true)
        [total, texts]
      end

      def pdf(data)
        cut = false
        extracted = Formats.text(".pdf", data) { cut = true }
        outside = data.gsub(STREAM, " ")
        streams = data.scan(STREAM).filter_map do |(raw)|
          body = Formats.inflate(raw, Zlib::MAX_WBITS, Formats::MEMBER_LIMIT) || raw
          body if printable?(body)
        end
        texts = [outside, *streams, extracted.to_s.b].reject(&:empty?)
        Item.new(bytes: data, extent: data.bytesize, texts: texts, document: true, unread: cut)
      end
    end
  end
end
