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
    class NoEntryCommand
      USAGE = "usage: polispec no-entry index [ID] | status [ID] [--json] | open PATH | clear SESSION | selftest [--folder PATH]"

      def run(args)
        verb, *rest = args
        case verb
        when "index" then index(rest)
        when "status" then status(rest)
        when "clear" then clear(rest)
        when "open" then open_folder(rest)
        when "selftest" then selftest(rest)
        else usage
        end
      end

      private

      def selftest(args)
        require_relative "../wall/selftest"
        Polispec::Wall::Selftest.run(args)
      end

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
        warn "polispec: #{id ? "no closed folder #{id}" : 'no folder is closed by a path entry, a list, or a marker met so far'}"
        1
      end

      def index(args)
        return usage if args.length > 1

        folders = chosen(args.first)
        return missing(args.first) if folders.empty?

        failed = false
        folders.each do |folder|
          warn "polispec: the closed folder #{folder.path} of entry #{folder.id} does not exist" if Polispec::Shield.absent?(folder)
          built = Polispec::Shield::Index.new(folder)
          built.refresh(nil)
          report = built.status
          failed ||= !report["complete"] || !built.fault.nil?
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
        state = "unreadable" if state == "complete" && report["fault"]
        lines = ["#{report['id']}: index #{state}, #{report['files']} files, #{report['fingerprints']} fingerprints, age #{report['age_seconds'] || '-'}s, #{report['left_out_count']} left out"]
        report["left_out"].each { |item| lines << "  left out: #{item['file']} (#{item['why']})" }
        lines.join("\n")
      end

      def open_folder(args)
        return usage unless args.length == 1

        path = File.expand_path(args.first)
        real = File.exist?(path) ? File.realpath(path) : path
        found = NoEntry.remembered.keys & [path, real]
        if found.empty?
          warn "polispec: #{path} is not remembered from a marker; a listed path or a path entry is opened by editing the list or the ledger"
          return 1
        end
        marker = NoEntry.settings["markers"].find { |name| File.exist?(File.join(real, name)) || File.symlink?(File.join(real, name)) }
        if marker
          warn "polispec: #{real} still holds #{marker}; remove the marker first, then run polispec no-entry open #{real}"
          return 1
        end
        Operator::Tty.confirm!("open #{real}", prompt: "This lets agents read, list, and change #{real} again.")
        found.each { |dir| NoEntry.forget(dir) }
        ledger = Ledger.load
        Polispec::Shield.mark(*Polispec::Shield.load(ledger))
        puts "opened #{real}"
        require_relative "../wall/codex_profile"
        Polispec::Wall::CodexProfile.offer if File.directory?(File.dirname(Polispec::Wall::CodexProfile.config_path))
        0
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

Polispec::CLI.register("no-entry", Polispec::Commands::NoEntryCommand, summary: "closed folders: index, status, opening a marked folder, and clearing a session")
