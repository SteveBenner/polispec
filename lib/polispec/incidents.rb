#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require "date"
require "json"
require "securerandom"
require "time"

module Polispec
  module Incidents
    SCHEMA = "polispec.incident/v1"
    STREAM = "incidents"
    SEVERITIES = %w[near_miss minor major].freeze
    CAUSES = %w[agent human infrastructure].freeze
    RULE_FORMAT = /\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z/
    SUMMARY_LIMIT = 1000
    FIELD_LIMIT = 512

    class Invalid < Polispec::Error; end

    module_function

    def path
      State.log_path(STREAM)
    end

    def add(date:, severity:, summary:, project: nil, cause: nil, caught_by: nil, escaped: false, source: nil, now: Time.now)
      day = parse_date(date)
      raise Invalid, "severity must be one of #{SEVERITIES.join(', ')}" unless SEVERITIES.include?(severity.to_s)
      raise Invalid, "cause must be one of #{CAUSES.join(', ')}" unless cause.nil? || CAUSES.include?(cause.to_s)
      raise Invalid, "caught-by must be a rule id" unless caught_by.nil? || RULE_FORMAT.match?(caught_by.to_s)

      text = summary.to_s.strip
      raise Invalid, "summary is required and at most #{SUMMARY_LIMIT} characters" if text.empty? || text.length > SUMMARY_LIMIT

      row = {
        "schema" => SCHEMA, "id" => "inc_#{SecureRandom.hex(6)}", "ts" => now.utc.iso8601(3), "date" => day.iso8601, "severity" => severity.to_s,
        "summary" => text, "project" => bounded(project, "project"), "cause" => cause && cause.to_s, "caught_by" => caught_by && caught_by.to_s,
        "escaped" => escaped ? true : false, "source" => bounded(source, "source")
      }
      State.ensure_dirs
      State.append_jsonl(STREAM, row)
    end

    def read(since: nil)
      State.read_jsonl(STREAM).select do |row|
        next false unless row["schema"] == SCHEMA

        day = Date.iso8601(row["date"].to_s)
        since.nil? || day >= since
      rescue ArgumentError
        false
      end.sort_by { |row| [row["date"], row["ts"].to_s] }
    end

    def summary(since: nil)
      rows = read(since: since)
      {
        "count" => rows.length,
        "by_severity" => SEVERITIES.to_h { |name| [name, rows.count { |row| row["severity"] == name }] },
        "by_cause" => CAUSES.to_h { |name| [name, rows.count { |row| row["cause"] == name }] },
        "escaped" => rows.count { |row| row["escaped"] == true },
        "caught_by" => rows.filter_map { |row| row["caught_by"] }.tally.sort_by { |rule, count| [-count, rule] }.to_h
      }
    end

    def parse_date(value)
      Date.iso8601(value.to_s)
    rescue ArgumentError
      raise Invalid, "date must be YYYY-MM-DD"
    end

    def bounded(value, name)
      return nil if value.nil?

      text = value.to_s.strip
      raise Invalid, "#{name} must be at most #{FIELD_LIMIT} characters" if text.length > FIELD_LIMIT
      text.empty? ? nil : text
    end
  end
end
