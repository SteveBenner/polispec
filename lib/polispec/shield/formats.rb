#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "zlib"
require_relative "decode"

module Polispec
  module Shield
    module Formats
      ZIPPED = {
        ".docx" => %r{\Aword/(?:document|header\d*|footer\d*|footnotes|endnotes|comments)\.xml\z},
        ".xlsx" => %r{\Axl/(?:sharedStrings|comments\d*|worksheets/sheet\d+)\.xml\z},
        ".pptx" => %r{\Appt/(?:slides/slide|notesSlides/notesSlide)\d+\.xml\z},
        ".odt" => %r{\Acontent\.xml\z}
      }.freeze
      MEMBER_LIMIT = 8 * 1024 * 1024
      DOCUMENT_LIMIT = 16 * 1024 * 1024
      MEMBERS = 2000
      END_RECORD = "PK\x05\x06".b.freeze
      ENTRY = "PK\x01\x02".b.freeze
      LOCAL = "PK\x03\x04".b.freeze
      STREAM = /stream\r?\n(.*?)endstream/mn.freeze
      TEXT_OBJECT = /BT(?![A-Za-z])(.*?)ET(?![A-Za-z])/mn.freeze
      SHOWN = /\[((?:\((?:\\.|[^\\)])*\)|<[0-9A-Fa-f\s]*>|[^\]])*)\]\s*TJ|(\((?:\\.|[^\\)])*\)|<[0-9A-Fa-f\s]*>)\s*(?:Tj|'|")/mn.freeze
      PIECE = /\((?:\\.|[^\\)])*\)|<[0-9A-Fa-f\s]*>/mn.freeze
      ENTITIES = { "amp" => "&", "lt" => "<", "gt" => ">", "quot" => "\"", "apos" => "'" }.freeze

      module_function

      def text(path, bytes, &cut)
        kind = File.extname(path).downcase
        return zipped(bytes, kind, &cut) if ZIPPED.key?(kind)
        return pdf(bytes, &cut) if kind == ".pdf" || bytes.start_with?("%PDF-")

        plain(bytes)
      rescue Zlib::Error, ArgumentError, RangeError, RegexpError, EncodingError, TypeError, NoMethodError
        nil
      end

      def plain(bytes)
        head = bytes.byteslice(0, 8192).to_s.b
        return Decode.clean(bytes.byteslice(2..).to_s.force_encoding(Encoding::UTF_16LE).encode(Encoding::UTF_8, invalid: :replace, undef: :replace)) if head.start_with?("\xFF\xFE".b)
        return nil if head.include?("\0".b)

        Decode.clean(bytes)
      end

      def zipped(bytes, kind, &cut)
        out = +""
        members(bytes.b, ZIPPED.fetch(kind), cut) do |xml|
          out << xml_text(Decode.clean(xml), kind) << "\n"
          next unless out.bytesize > DOCUMENT_LIMIT

          cut&.call
          break
        end
        out.empty? ? nil : out
      end

      def members(data, wanted, cut)
        tail = data.bytesize > 66_000 ? data.bytesize - 66_000 : 0
        stop = data.rindex(END_RECORD)
        return if stop.nil? || stop < tail

        count = data.byteslice(stop + 10, 2).to_s.unpack1("v").to_i
        offset = data.byteslice(stop + 16, 4).to_s.unpack1("V").to_i
        total = 0
        cut&.call if count > MEMBERS
        [count, MEMBERS].min.times do
          break unless data.byteslice(offset, 4) == ENTRY

          method = data.byteslice(offset + 10, 2).unpack1("v")
          packed = data.byteslice(offset + 20, 4).unpack1("V")
          name_length, extra, comment = data.byteslice(offset + 28, 6).unpack("vvv")
          local = data.byteslice(offset + 42, 4).unpack1("V")
          name = data.byteslice(offset + 46, name_length).to_s
          offset += 46 + name_length + extra + comment
          next unless wanted.match?(name) && data.byteslice(local, 4) == LOCAL

          local_name, local_extra = data.byteslice(local + 26, 4).unpack("vv")
          body = data.byteslice(local + 30 + local_name + local_extra, packed).to_s
          xml = method.zero? ? body.byteslice(0, MEMBER_LIMIT) : inflate(body, -Zlib::MAX_WBITS, MEMBER_LIMIT)
          next unless xml

          total += xml.bytesize
          cut&.call if xml.bytesize >= MEMBER_LIMIT || total > DOCUMENT_LIMIT
          break if total > DOCUMENT_LIMIT

          yield xml
        end
      end

      def inflate(body, window, limit)
        stream = Zlib::Inflate.new(window)
        out = "".b
        offset = 0
        while offset < body.bytesize && !stream.finished?
          out << stream.inflate(body.byteslice(offset, 16_384))
          offset += 16_384
          return out.byteslice(0, limit) if out.bytesize > limit
        end
        out
      rescue Zlib::Error
        out.empty? ? nil : out
      ensure
        stream&.close
      end

      def xml_text(xml, kind)
        spaced = case kind
                 when ".xlsx" then xml.gsub(/<[^>]*>/, " ")
                 else xml.gsub(%r{</(?:w:p|a:p|text:p|text:h|w:tc|table:table-cell)>|<(?:w:br|w:tab|text:tab|text:s|text:line-break)\b[^>]*>}, " ").gsub(/<[^>]*>/, "")
                 end
        spaced.gsub(/&(#x\h+|#\d+|amp|lt|gt|quot|apos);/) { entity(Regexp.last_match(1)) }
      end

      def entity(name)
        return ENTITIES[name] if ENTITIES.key?(name)

        code = name.start_with?("#x") ? name[2..].to_i(16) : name[1..].to_i
        code.between?(1, 0x10FFFF) && !code.between?(0xD800, 0xDFFF) ? [code].pack("U") : " "
      end

      def pdf(bytes, &cut)
        out = +""
        bytes.b.scan(STREAM) do
          raw = Regexp.last_match(1)
          body = inflate(raw, Zlib::MAX_WBITS, MEMBER_LIMIT) || raw
          cut&.call if body.bytesize >= MEMBER_LIMIT
          body.scan(TEXT_OBJECT) do
            Regexp.last_match(1).scan(SHOWN) do
              array = Regexp.last_match(1)
              single = Regexp.last_match(2)
              out << (array ? array.scan(PIECE).map { |piece| pdf_string(piece) }.join : pdf_string(single)) << " "
            end
          end
          next unless out.bytesize > DOCUMENT_LIMIT

          cut&.call
          break
        end
        out.strip.empty? ? nil : Decode.clean(out)
      end

      def pdf_string(piece)
        inner = piece.byteslice(1, piece.bytesize - 2).to_s
        if piece.start_with?("<")
          return [inner.gsub(/\s/, "")].pack("H*").delete("\0")
        end

        inner.gsub(/\\([0-7]{1,3}|.)/mn) do
          code = Regexp.last_match(1)
          case code
          when /\A[0-7]+\z/n then (code.to_i(8) & 0xFF).chr
          when "n", "r", "t" then " "
          else code
          end
        end
      end
    end
  end
end
