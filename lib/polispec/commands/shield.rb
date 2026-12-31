#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "json"
require_relative "../shield"
require_relative "../shield/index"
require_relative "../shield/seen"
require_relative "../operator/tty"

module Polispec
  module Commands
    class ShieldCommand
      USAGE = "usage: polispec shield index [ID] | status [ID] [--json] | clear SESSION"

      def run(args)
        verb, *rest = args
        case verb
        when "index" then index(rest)
        when "status" then status(rest)
        when "clear" then clear(rest)
        else usage
        end
      end

      private

      def usage
        warn USAGE
        2
      end

      def chosen(id)
        ledger = Ledger.load
        folders, broken, settled = Polispec::Shield.load(ledger)
        Polispec::Shield.mark(folders, broken, settled)
        broken.each { |entry| warn "polispec: path #{entry}: its shield module, its ledger entry or the shelf cannot be read" }
        id ? folders.select { |folder| folder.id == id } : folders
      end

      def missing(id)
        warn "polispec: #{id ? "no live path entry #{id} with a path.touch or data.leak rule" : 'no live path entry has a path.touch or data.leak rule'}"
        1
      end

      def index(args)
        return usage if args.length > 1

        folders = chosen(args.first)
        return missing(args.first) if folders.empty?

        failed = false
        folders.each do |folder|
          built = Polispec::Shield::Index.new(folder)
          built.refresh(nil)
          report = built.status
          failed ||= !report["complete"]
          puts summary(report)
        end
        failed ? 1 : 0
      end

      def status(args)
        json = args.delete("--json")
        return usage if args.length > 1

        folders = chosen(args.first)
        return missing(args.first) if folders.empty?

        reports = folders.map { |folder| Polispec::Shield::Index.new(folder).status }
        sessions = Polispec::Shield::Seen.sessions.map do |entry|
          rows = entry["rows"]
          { "session" => entry["session"], "entries" => rows.map { |row| row["entry"] }.uniq, "count" => rows.length, "last" => rows.map { |row| row["at"].to_i }.max }
        end
        sessions = sessions.select { |entry| entry["entries"].include?(args.first) || entry["entries"].include?("*") } if args.first
        if json
          puts JSON.generate("folders" => reports, "sessions" => sessions)
        else
          reports.each { |report| puts summary(report) }
          puts "sessions that met protected text: #{sessions.empty? ? 'none' : ''}".rstrip
          sessions.each { |entry| puts "  #{entry['session']}  entries=#{entry['entries'].join(',')}  records=#{entry['count']}  last=#{Time.at(entry['last']).utc.iso8601}" }
        end
        0
      end

      def summary(report)
        state = report["built"] ? (report["complete"] ? "complete" : "incomplete") : "missing"
        lines = ["#{report['id']}: index #{state}, #{report['files']} files, #{report['fingerprints']} fingerprints, age #{report['age_seconds'] || '-'}s, #{report['left_out_count']} left out"]
        report["left_out"].each { |item| lines << "  left out: #{item['file']} (#{item['why']})" }
        lines.join("\n")
      end

      def clear(args)
        return usage unless args.length == 1

        session = args.first
        Operator::Tty.confirm!("clear #{session}", prompt: "This lets session #{session} send data out again although it met protected text.")
        puts Polispec::Shield::Seen.clear(session) ? "cleared #{session}" : "no record for #{session}"
        0
      end
    end
  end
end

Polispec::CLI.register("shield", Polispec::Commands::ShieldCommand, summary: "protected folders: index, status, and clearing a session")
