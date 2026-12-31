# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require_relative "withhold"
require_relative "media"
require_relative "../wall"

module Polispec
  module Shield
    class Prompt
      MENTION = /(?<![\w.@])@(?:"([^"\n]{1,4096})"|((?:\\ |[^\s"'`<>|;()\[\]{}]){1,4096}))/.freeze
      TRAILING = /[.,:;!?\\]+\z/.freeze
      LINES = /#L\d+(?:-L?\d+)?\z/.freeze
      MENTION_LIMIT = 64
      FILE_LIMIT = 4_194_304
      NAME_LIMIT = 2000
      TOOL = "Read"

      def initialize(raw, enforce:)
        @raw = raw
        @enforce = enforce
      end

      def output
        data = JSON.parse(@raw)
        raise Polispec::Error, "the prompt input is not an object" unless data.is_a?(Hash)

        words = mentions(data["prompt"].to_s)
        return nil if words.empty?

        loaded = ledger
        closed = Wall.closed(Shield.load(loaded).first)
        guarded, unknown = Shield.result_folders(loaded)
        return nil if closed.empty? && guarded.empty? && !unknown

        judge(data, words, closed, guarded, unknown)
      end

      def self.refusal(reason)
        JSON.generate("decision" => "block", "reason" => reason)
      end

      private

      def ledger
        Ledger.load
      rescue Polispec::Error => error
        warn "polispec: the ledger cannot be read (#{error.class}); the saved records are used"
        nil
      end

      def mentions(text)
        found = text.scan(MENTION).map { |quoted, bare| quoted || bare.gsub("\\ ", " ") }.uniq
        raise Polispec::Error, "the prompt names more than #{MENTION_LIMIT} files" if found.length > MENTION_LIMIT

        found
      end

      def readings(word)
        trimmed = word.sub(TRAILING, "")
        [word, word.sub(LINES, ""), trimmed, trimmed.sub(LINES, "")].uniq.reject(&:empty?)
      end

      def judge(data, words, closed, guarded, unknown)
        cwd = data["cwd"].to_s
        attached = []
        words.each do |word|
          paths = readings(word).map { |reading| Shield.absolute(reading, cwd) }
          folder = closed.find { |candidate| paths.any? { |path| candidate.inside?(path) } }
          return verdict(closed_reason(word, folder)) if folder

          path = paths.find { |candidate| File.file?(candidate) || File.directory?(candidate) }
          attached << path if path
        end
        return nil if attached.empty?
        return verdict("[POLISPEC] An attached file cannot be checked, because the closed folder records cannot be read. #{OWNER_STEP}") if unknown

        protected_text(data["session_id"], guarded, attached)
      end

      def closed_reason(word, folder)
        "[POLISPEC] This prompt was not sent: @#{word[0, 200]} leads into the closed folder of entry #{folder.id}. #{OWNER_STEP}"
      end

      def verdict(reason)
        @enforce ? self.class.refusal(reason) : nil
      end

      def protected_text(session, folders, attached)
        return nil if folders.empty?

        met = []
        attached.each do |path|
          report = Withhold.check(folders, response(path), TOOL, session)
          next unless report
          return verdict("[POLISPEC] This prompt was not sent: #{Withhold.unusable(report.folders, session)} #{OWNER_STEP}") if report.unindexed

          report.folders.reject { |folder| Shield.absent?(folder) }.each { |folder| Seen.record(session, folder.id, "prompt", report.count) }
          Events.emit("polispec.finding", project: nil, kind: "shield_withheld",
                                          detail: "path #{report.folders.map(&:id).join(', ')}: an attached file #{report.unfinished ? 'could not be checked' : 'held protected text'}", policy_source: nil)
          met |= report.folders.map(&:id)
        end
        return nil if met.empty? || !@enforce

        note = "[POLISPEC] A file attached to this prompt holds text from the protected folder of entry #{met.join(', ')}, or could not be checked. This session is now recorded as having met that text, so sends are refused. Do not repeat or store that text. #{OWNER_STEP}"
        JSON.generate("hookSpecificOutput" => { "hookEventName" => "UserPromptSubmit", "additionalContext" => note })
      end

      def response(path)
        return { "type" => "text", "file" => { "content" => Dir.children(path).first(NAME_LIMIT).join("\n") } } if File.directory?(path)
        raise Polispec::Error, "an attached file is larger than #{FILE_LIMIT} bytes" if File.size(path) > FILE_LIMIT

        bytes = File.binread(path)
        head = bytes.byteslice(0, Media::HEAD_BYTES).to_s
        return { "type" => "text", "file" => { "content" => bytes.dup.force_encoding(Encoding::UTF_8).scrub("?") } } unless Media.signature?(head)

        kind = head.start_with?("%PDF") ? "pdf" : "image"
        { "type" => kind, "file" => { "base64" => [bytes].pack("m0"), "type" => kind == "pdf" ? "application/pdf" : "image/png" } }
      end
    end
  end
end
