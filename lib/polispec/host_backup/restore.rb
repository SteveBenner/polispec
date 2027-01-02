#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "digest"
require "fileutils"
require "securerandom"
require_relative "../host_backup"
require_relative "../operator/tty"

module Polispec
  module HostBackup
    class Restore
      PHRASE = "restore harness config"
      LINK_HOPS = 40

      Step = Struct.new(:entry, :path, :actions, :refused, :target, keyword_init: true)

      def initialize(id, paths:, dry_run:)
        @id = id
        @paths = paths
        @dry_run = dry_run
        @links = {}
      end

      def run
        record = HostBackup.record!(@id)
        unless @dry_run || Operator::Tty.terminal?
          raise Operator::Tty::NotTty, "restore writes harness configuration and needs the operator's interactive terminal; an agent shell cannot run it"
        end

        problems = HostBackup.verify(record)
        raise Problem.new("backup_damaged", "#{@id} fails verify, so nothing is restored from it: #{problems.first}", "problems" => problems.length) unless problems.empty?

        data = HostBackup.manifest_of(record)
        steps = plan(selected(data["entries"]))
        yield report(steps, newer(data)) if block_given?
        return { "ok" => steps.none?(&:refused), "dry_run" => true, "id" => @id } if @dry_run

        changing = steps.reject { |step| step.refused || step.actions.empty? }
        refused = steps.select(&:refused)
        return outcome(0, [], refused) if changing.empty?

        Operator::Tty.confirm!(PHRASE, prompt: "Restore #{changing.length} path#{'s' unless changing.length == 1} from #{@id}. Nothing is deleted.")
        failed = []
        HostBackup.around("backup restore", @id) do
          failed = apply(record, changing)
          failed.empty? && refused.empty? ? 0 : 1
        end
        outcome(changing.length - failed.length, failed, refused)
      end

      private

      def outcome(restored, failed, refused)
        { "ok" => failed.empty? && refused.empty?, "id" => @id, "restored" => restored, "failed" => failed, "refused" => refused.map { |step| { "path" => step.path, "why" => step.refused } } }
      end

      def selected(entries)
        return entries if @paths.empty?

        @paths.flat_map do |given|
          wanted = File.expand_path(given)
          found = entries.select { |entry| entry["original"] == wanted || entry["original"].start_with?("#{wanted}/") }
          raise Problem.new("path_not_recorded", "#{given} is not a path recorded in #{@id}; polispec backup show #{@id} lists them") if found.empty?

          found
        end.uniq
      end

      def bytes_of(entry, key)
        HostBackup.original_bytes(entry, key)
      end

      def plan(entries)
        links, files = entries.partition { |entry| entry["kind"] == "link" }
        first = links.sort_by { |entry| entry["original"].length }.map { |entry| link_step(entry) }
        first + files.sort_by { |entry| entry["original"] }.map { |entry| file_step(entry) }
      end

      def resolved_dir(path)
        pending = path.split("/".b).reject(&:empty?)
        current = "/".b
        hops = 0
        until pending.empty?
          following = File.join(current, pending.shift)
          target = @links[following] || (File.symlink?(following) ? File.readlink(following).b : nil)
          unless target
            current = following
            next
          end
          hops += 1
          raise Problem.new("link_loop", "#{following.dup.force_encoding(Encoding::UTF_8).scrub} leads through more than #{LINK_HOPS} links") if hops > LINK_HOPS

          pending = File.expand_path(target, current).b.split("/".b).reject(&:empty?) + pending
          current = "/".b
        end
        current
      end

      def through_unrecorded?(path, parent)
        resolved_dir(File.dirname(path)) != parent
      end

      def refusal(entry, why)
        Step.new(entry: entry, path: entry["original"], actions: [], refused: why)
      end

      def link_step(entry)
        path = bytes_of(entry, "original")
        recorded = bytes_of(entry, "link_target")
        return refusal(entry, "its folder now leads through a link that this backup did not record") if through_unrecorded?(path, bytes_of(entry, "parent"))

        stat = Store.lstat(path)
        return refusal(entry, "a folder is where the link was") if stat && stat.directory?

        actions = []
        actions << "link" unless stat && stat.symlink? && File.readlink(path).b == recorded
        @links[path] = recorded
        return Step.new(entry: entry, path: entry["original"], actions: actions) unless entry["stored"]

        target = bytes_of(entry, "resolved")
        return refusal(entry, "the file it points to is now reached through a link that this backup did not record") if resolved_dir(File.dirname(target)) != File.dirname(target) || File.symlink?(target)

        actions.concat(differences(target, entry["sha256"], entry["target_mode"]))
        Step.new(entry: entry, path: entry["original"], actions: actions, target: target)
      end

      def file_step(entry)
        path = bytes_of(entry, "original")
        return refusal(entry, "its folder now leads through a link that this backup did not record") if through_unrecorded?(path, bytes_of(entry, "parent"))

        stat = Store.lstat(path)
        return refusal(entry, "it is now a link that this backup did not record") if stat && stat.symlink?
        return refusal(entry, "a folder or a special file is where the file was") if stat && !stat.file?

        Step.new(entry: entry, path: entry["original"], actions: differences(path, entry["sha256"], entry["mode"]), target: path)
      end

      def differences(path, sha, mode)
        stat = Store.lstat(path)
        return ["create"] unless stat
        return ["replace"] unless stat.file?

        found = []
        found << "content" unless Digest::SHA256.file(path).hexdigest == sha
        found << "mode" unless (stat.mode & 0o7777) == mode
        found
      rescue Errno::EACCES, Errno::EPERM
        ["content"]
      end

      def newer(data)
        known = data["entries"].map { |entry| bytes_of(entry, "original") }.to_h { |path| [path, true] }
        (data["skipped_logins"].to_a + data["too_large"].to_a + data["unreadable"].to_a).each { |path| known[path.b] = true }
        collector = Collector.new(logins: data["logins"] == "on", avoid: [Store.root])
        Sources.all.each { |set| collector.gather(set) }
        found = collector.items.keys.reject { |path| known[path] }
        found = found.select { |path| @paths.any? { |given| path == File.expand_path(given).b || path.start_with?("#{File.expand_path(given)}/".b) } } unless @paths.empty?
        found.map { |path| collector.text(path) }.sort
      end

      def report(steps, newer)
        {
          "id" => @id,
          "changes" => steps.reject { |step| step.refused || step.actions.empty? }.map { |step| { "path" => step.path, "actions" => step.actions } },
          "unchanged" => steps.count { |step| !step.refused && step.actions.empty? },
          "refused" => steps.select(&:refused).map { |step| { "path" => step.path, "why" => step.refused } },
          "newer_files_left_in_place" => newer
        }
      end

      def apply(record, steps)
        wanted = steps.map { |step| step.entry["stored"] && step.entry["stored"].b }.compact
        contents = {}
        HostBackup.each_content(record, wanted) { |path, bytes| contents[path] = bytes }
        @links = {}
        steps.map { |step| apply_step(step, contents) }.compact
      end

      def apply_step(step, contents)
        entry = step.entry
        path = bytes_of(entry, "original")
        if through_unrecorded?(path, bytes_of(entry, "parent"))
          return { "path" => step.path, "why" => "its folder leads through a link that this backup did not record" }
        end

        place_link(path, bytes_of(entry, "link_target")) if step.actions.include?("link")
        return nil if (step.actions - ["link"]).empty?

        mode = entry["kind"] == "link" ? entry["target_mode"] : entry["mode"]
        place_file(step.target, contents.fetch(entry["stored"].b), mode)
        raise Failed, "the file does not read back as it was written" unless Digest::SHA256.file(step.target).hexdigest == entry["sha256"]

        nil
      rescue SystemCallError, KeyError, Failed => e
        { "path" => step.path, "why" => "#{e.class.name.split('::').last}: #{e.message}" }
      end

      def temporary_for(path)
        "#{path}.polispec-restore-#{SecureRandom.hex(4)}".b
      end

      def place_link(path, target)
        FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
        temporary = temporary_for(path)
        File.symlink(target, temporary)
        begin
          File.rename(temporary, path)
        ensure
          File.delete(temporary) if File.symlink?(temporary)
        end
      end

      def place_file(path, bytes, mode)
        FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
        temporary = temporary_for(path)
        begin
          File.open(temporary, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |handle|
            handle.binmode
            handle.write(bytes)
            handle.chmod(mode)
            handle.fsync
          end
          File.rename(temporary, path)
        ensure
          File.delete(temporary) if File.exist?(temporary)
        end
      end
    end
  end
end
