#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "json"
require_relative "withhold"
require_relative "../wall"

module Polispec
  module Shield
    class Post
      def initialize(harness, raw, oversize:, enforce:, wrapped: true)
        @wrapped = wrapped
        @harness = harness
        @raw = raw
        @oversize = oversize
        @enforce = enforce
      end

      def output
        loaded = ledger
        folders, unknown = Shield.result_folders(loaded)
        closed = @wrapped ? [] : Wall.closed(Shield.load(loaded).first)
        return unchecked(JSON.parse(@raw), closed) unless closed.empty?
        return nil if folders.empty? && !unknown

        data = JSON.parse(@raw)
        raise Polispec::Error, "posttool input is not an object" unless data.is_a?(Hash)
        return unchecked(data) if unknown || @oversize

        data["hook_event_name"] == Unchecked::FAILURE_EVENT ? failure(data, folders) : result(data, folders)
      end

      private

      def ledger
        Ledger.load
      rescue Polispec::Error => error
        warn "polispec: the ledger cannot be read (#{error.class}); the saved records are used"
        nil
      end

      def session(data)
        data["session_id"] || data["sessionId"]
      end

      def unchecked(data, folders = [])
        Seen.record(session(data), "*", "posttool", 0) if folders.empty? || !folders.all? { |folder| Shield.absent?(folder) }
        @enforce ? Unchecked.output(@harness, data) : nil
      end

      def check(data, folders, response)
        report = Withhold.check(folders, response, data["tool_name"], session(data))
        return nil unless report

        report.folders.reject { |folder| Shield.absent?(folder) }.each { |folder| Seen.record(session(data), folder.id, data["tool_name"], report.count) }
        Events.emit("polispec.finding", project: nil, kind: "shield_withheld",
                                        detail: "path #{report.folders.map(&:id).join(', ')}: a #{data['tool_name']} result #{report.unfinished ? 'could not be checked' : 'held protected text'}", policy_source: nil)
        report
      end

      def result(data, folders)
        return nil unless data.key?("tool_response")

        report = check(data, folders, data["tool_response"])
        return nil unless report && @enforce

        return block(Withhold.sentence(report.folders, report.unfinished, report.unindexed, session(data))) if @harness == "codex"

        Unchecked.specific("PostToolUse", "updatedToolOutput" => report.response)
      end

      def failure(data, folders)
        report = check(data, folders, [data["error"], data["tool_response"]].compact)
        return nil unless report && @enforce

        text = Withhold.sentence(report.folders, true, report.unindexed, session(data)) if report.unfinished
        text ||= "[POLISPEC] The failed call's output holds text from the protected folder of entry #{report.folders.map(&:id).join(', ')}. Do not use, repeat or store that text. #{OWNER_STEP}"
        @harness == "codex" ? block(text) : Unchecked.specific(Unchecked::FAILURE_EVENT, "additionalContext" => text)
      end

      def block(reason)
        JSON.generate("decision" => "block", "reason" => reason)
      end
    end
  end
end
