#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "fileutils"
require "json"
require_relative "../shield"
require_relative "../shield/index"
require_relative "../shield/seen"
require_relative "../operator/tty"

module Polispec
  module Commands
    class NoEntryCommand
      USAGE = "usage: polispec no-entry index [ID] | status [ID] [--json] | close PATH | open PATH | clear SESSION | selftest [--folder PATH]"

      def run(args)
        verb, *rest = args
        case verb
        when "index" then index(rest)
        when "status" then status(rest)
        when "clear" then clear(rest)
        when "close" then close_folder(rest)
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

      UNRECORDED = "A folder marked by hand that is not listed here is not hidden from shell commands until a call names it. Record it with polispec no-entry close PATH.".freeze

      def missing(id)
        warn "polispec: #{id ? "no closed folder #{id}" : 'no folder is closed by a path entry, a list, or a marker met so far'}"
        warn "polispec: #{UNRECORDED}" unless id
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
          reports.zip(folders).each { |report, folder| puts "#{summary(report)}\n  folder: #{folder.path}" }
          puts UNRECORDED unless args.first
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

      def resolved(path)
        Polispec::Shield.spellings(File.exist?(path) ? File.realpath(path) : path).last
      end

      def unclosable(path)
        return "#{path} is a symbolic link to #{File.readlink(path)}; close the folder that it points to" if File.symlink?(path)
        return "#{path} does not exist; create the folder first" unless File.exist?(path)
        return "#{path} is not a folder" unless File.directory?(path)
        return "the name of #{path.inspect} holds a control character, which the wall cannot take" if path.match?(/[[:cntrl:]]/)
        return "#{path} is the root or holds your home folder, so closing it would close everything an agent works in" if holds_home?(path)

        nil
      end

      def holds_home?(path)
        folder = File.stat(path)
        current = File.realpath(Dir.home)
        Polispec::Shield::PARENT_LIMIT.times do
          stat = File.stat(current)
          return true if stat.dev == folder.dev && stat.ino == folder.ino
          return File.stat("/").ino == folder.ino && File.stat("/").dev == folder.dev if current == "/"

          current = File.dirname(current)
        end
        true
      end

      def close_folder(args)
        return usage unless args.length == 1

        path = File.expand_path(args.first)
        reason = unclosable(path)
        unless reason.nil?
          warn "polispec: #{reason}"
          return 1
        end
        unless NoEntry.active?
          warn "polispec: the closed folder guard is off; turn it on first with polispec catalog activate no-entry"
          return 1
        end
        real = resolved(path)
        Operator::Tty.confirm!("close #{real}", prompt: "This stops agents from reading, listing, changing, and entering #{real}.")
        held = place_marker(real)
        NoEntry.record(real, held)
        folders, broken, settled = Polispec::Shield.load(Ledger.load)
        Polispec::Shield.mark(folders, broken, settled)
        folder = folders.find { |item| item.roots.include?(real) }
        raise Polispec::Error, "#{real} was recorded but does not load as a closed folder; run polispec doctor" unless folder

        puts "closed: #{real}"
        built = build(folder)
        describe_agents
        built ? 0 : 1
      end

      def place_marker(real)
        names = NoEntry.settings["markers"]
        return nil if names.any? { |name| File.exist?(File.join(real, name)) || File.symlink?(File.join(real, name)) }

        name = names.first
        File.open(File.join(real, name), File::WRONLY | File::CREAT | File::EXCL, 0o644) { nil }
        name
      end

      def build(folder)
        index = Polispec::Shield::Index.new(folder)
        index.refresh(nil)
        report = index.status
        puts summary(report)
        report["complete"] && index.fault.nil?
      end

      def describe_agents
        require_relative "../wall/codex_profile"
        puts "Claude Code: file tools and shell commands are judged, and shell commands run with the folder hidden."
        puts "Other agents: a call that runs a polispec hook is judged, and their shell commands are refused."
        puts "polispec doctor says whether the hooks of each agent are in place."
        puts "Shell commands are refused until the wall can be built: #{Polispec::Wall::INSTALL_HINT}" unless Polispec::Wall.available?
        puts "polispec.enforce is advise, so nothing is refused yet. Run polispec settings set polispec.enforce enforce." unless Engine::Settings.text(Engine::Settings::KEY, "advise") == "enforce"
        codex_lines
      end

      def codex_lines
        return puts("Codex: no settings folder here. After you set Codex up, run polispec install --harness codex.") unless File.directory?(File.dirname(Polispec::Wall::CodexProfile.config_path))

        Polispec::Wall::CodexProfile.offer(dry_run: true)
        puts "Codex: run polispec install --harness codex at this terminal to write these lines. Until then Codex shell commands are refused."
      rescue Polispec::Error => error
        puts "Codex: #{error.message}. Until its profile denies the folder, Codex shell commands are refused."
      end

      def open_folder(args)
        return usage unless args.length == 1

        path = File.expand_path(args.first)
        real = resolved(path)
        found = NoEntry.remembered.keys & [path, real]
        if found.empty?
          warn "polispec: #{path} is not remembered from a marker; a listed path or a path entry is opened by editing the list or the ledger"
          return 1
        end
        held = NoEntry.placed_marker(found)
        ours = held && File.join(real, held)
        removable = !ours.nil? && File.file?(ours) && !File.symlink?(ours) && File.size(ours).zero?
        marker = NoEntry.settings["markers"].find { |name| !(removable && name == held) && (File.exist?(File.join(real, name)) || File.symlink?(File.join(real, name))) }
        if marker
          warn "polispec: #{real} still holds #{marker}; remove the marker first, then run polispec no-entry open #{real}"
          return 1
        end
        Operator::Tty.confirm!("open #{real}", prompt: "This lets agents read, list, and change #{real} again.")
        File.delete(ours) if removable
        found.each do |dir|
          index = File.join(Polispec::Shield.state_dir, "index", Polispec::Shield.catalog_folder(dir, :marked, NoEntry.kinds).id)
          NoEntry.forget(dir)
          FileUtils.remove_entry(index) if File.directory?(index)
        end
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

Polispec::CLI.register("no-entry", Polispec::Commands::NoEntryCommand, summary: "closed folders: index, status, closing and opening a folder, and clearing a session")
