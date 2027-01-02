#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require "json"
require "shellwords"
require_relative "../host_backup"
require_relative "../host_backup/restore"

module Polispec
  class BackupCommand
    USAGE = [
      "usage: polispec backup create [--reason TEXT]",
      "       polispec backup list [--json]",
      "       polispec backup show ID [--json]",
      "       polispec backup verify [ID]",
      "       polispec backup status [--json]",
      "       polispec backup git",
      "       polispec backup restore ID [--path P]... [--dry-run] [--json]"
    ].join("\n")
    VERBS = %w[create list show verify status git restore].freeze
    SHOWN_NEWER = 40

    def self.run(args)
      new.run(args)
    end

    def run(args)
      args = args.dup
      verb = args.shift
      return usage unless VERBS.include?(verb)

      @json = !args.delete("--json").nil?
      send("run_#{verb}", args)
    rescue Operator::Failure => e
      e.report(json: @json)
      1
    rescue Polispec::Error => e
      warn "polispec: #{e.message}"
      1
    end

    private

    def usage
      warn USAGE
      2
    end

    def run_create(args)
      return usage if @json

      reason = "requested by hand"
      until args.empty?
        flag, inline = args.shift.split("=", 2)
        return usage unless flag == "--reason"

        reason = inline || args.shift
        return usage if reason.nil?
      end
      result = HostBackup.create("backup", reason)
      HostBackup.announce(result, $stderr)
      puts result.record["id"]
      0
    end

    def run_list(args)
      return usage unless args.empty?

      records = HostBackup.records
      if @json
        puts JSON.generate("ok" => true, "folder" => HostBackup::Store.root, "backups" => records)
        return 0
      end
      puts "no harness backups in #{HostBackup::Store.root}" if records.empty?
      records.each { |row| puts "#{row['id']}  #{row['time']}  #{row['form']}  #{row['entries']} entries  before #{row['op']}: #{row['subject']}" }
      0
    end

    def run_show(args)
      return usage unless args.length == 1

      data = HostBackup.manifest_of(HostBackup.record!(args.first))
      if @json
        puts JSON.generate(data)
        return 0
      end
      puts "#{data['id']}  #{data['time']}  before #{data['op']}: #{data['subject']}  (polispec #{data['version']}, login files #{data['logins']})"
      data["entries"].each { |entry| puts describe(entry) }
      { "skipped_logins" => "login file left out", "unreadable" => "could not be read", "too_large" => "over the size limit", "vanished" => "vanished while copying" }.each do |key, label|
        data[key].to_a.each { |path| puts "#{label}: #{path}" }
      end
      0
    end

    def describe(entry)
      mode = format("%04o", entry["mode"])
      return "file  #{mode}  #{entry['size']}  #{entry['original']}" unless entry["kind"] == "link"

      "link  #{mode}  #{entry['stored'] ? entry['size'] : '-'}  #{entry['original']} -> #{entry['link_target']}"
    end

    def run_verify(args)
      return usage unless args.length <= 1 && !@json

      records = args.empty? ? HostBackup.records : [HostBackup.record!(args.first)]
      if records.empty?
        puts "no harness backups in #{HostBackup::Store.root}"
        return 0
      end
      failed = 0
      records.each do |record|
        problems = HostBackup.verify(record)
        failed += 1 unless problems.empty?
        puts "#{record['id']}  #{problems.empty? ? 'verified' : 'FAILED'}"
        problems.first(HostBackup::SHOWN).each { |problem| puts "  #{problem}" }
      end
      puts "#{records.length - failed} of #{records.length} backups verified"
      failed.zero? ? 0 : 1
    end

    def run_status(args)
      return usage unless args.empty?

      found = HostBackup.status
      if @json
        puts JSON.generate({ "ok" => true }.merge(found))
        return 0
      end
      puts "folder: #{found['folder']}"
      puts "backups: #{found['count']} (#{HostBackup.human(found['bytes'])})"
      puts "form: #{found['form']}#{found['git'] ? " (#{found['git']})" : ''}#{found['git_declined'] ? ', git was declined; polispec backup git asks again' : ''}"
      puts "login files: #{found['logins']} (setting #{HostBackup::LOGINS_KEY})"
      puts "remote: #{found['remote'] ? 'yes, which polispec refuses' : 'none'}"
      puts(found["last"] ? "last: #{found['last']['id']} #{found['last']['time']} before #{found['last']['op']}" : "last: none")
      0
    end

    def run_git(args)
      return usage unless args.empty? && !@json

      version = HostBackup::GitStore.version
      if version
        HostBackup::GitInstall.forget
        puts "#{version} is installed; harness backups go into the git repository #{HostBackup::Store.repo_dir}"
        return 0
      end
      command = HostBackup::GitInstall.command
      unless Operator::Tty.terminal? && !Operator::Tty.delegated? && Operator::Tty.console
        warn "polispec: git is not installed; polispec only offers to install it at your own terminal#{command ? ". The command is: #{Shellwords.join(command)}" : ''}"
        return 1
      end
      return 0 if HostBackup::GitInstall.offer

      puts "git is not installed; harness backups are written as zip files in #{HostBackup::Store.zips_dir}"
      1
    end

    def run_restore(args)
      paths = []
      ids = []
      dry = false
      until args.empty?
        arg = args.shift
        flag, inline = arg.start_with?("--") ? arg.split("=", 2) : [arg, nil]
        case flag
        when "--path"
          value = inline || args.shift
          return usage if value.nil? || value.empty?

          paths << value
        when "--dry-run" then dry = true
        else
          return usage if arg.start_with?("-")

          ids << arg
        end
      end
      return usage unless ids.length == 1

      shown = nil
      outcome = HostBackup::Restore.new(ids.first, paths: paths, dry_run: dry).run do |report|
        shown = report
        show_plan(report, @json ? $stderr : $stdout) unless @json && dry
      end
      finish(outcome, shown, dry)
    end

    def show_plan(report, out)
      report["changes"].each { |change| out.puts "#{change['actions'].join(',')}  #{change['path']}" }
      out.puts "#{report['changes'].length} to change, #{report['unchanged']} already the same"
      report["refused"].each { |item| out.puts "refused: #{item['path']}: #{item['why']}" }
      newer = report["newer_files_left_in_place"]
      newer.first(SHOWN_NEWER).each { |path| out.puts "newer than the backup, left in place: #{path}" }
      out.puts "#{newer.length - SHOWN_NEWER} more newer files are left in place" if newer.length > SHOWN_NEWER
    end

    def finish(outcome, shown, dry)
      if @json
        puts JSON.generate(dry ? outcome.merge(shown) : outcome)
      elsif dry
        puts "dry run: nothing was written"
      else
        outcome["failed"].to_a.each { |item| warn "polispec: not restored: #{item['path']}: #{item['why']}" }
        puts "restored #{outcome['restored']} paths from #{outcome['id']}; nothing was deleted"
      end
      outcome["ok"] ? 0 : 1
    end
  end
end

Polispec::CLI.register("backup", Polispec::BackupCommand, summary: "back up, list, verify and restore the harness configuration on this host")
