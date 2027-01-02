#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "digest"
require "securerandom"
require "time"
require_relative "host_backup/error"
require_relative "host_backup/store"
require_relative "host_backup/collect"
require_relative "host_backup/sources"
require_relative "host_backup/git_store"
require_relative "host_backup/zip_store"
require_relative "host_backup/git_install"

module Polispec
  module HostBackup
    LOGINS_KEY = "polispec.backup.logins"
    SCHEMA = "polispec.harness-backup/v1"
    ID = /\Ahbk_[0-9a-f]{12}\z/.freeze
    COMMIT = /\A[0-9a-f]{40}\z/.freeze
    SUBJECT_CHARS = 200
    SHOWN = 20
    SIZE_WARNING = 2 * 1024 * 1024 * 1024
    HELD = :polispec_host_backup

    Result = Struct.new(:record, :unreadable, :too_large, :skipped_logins, keyword_init: true)

    module_function

    def held?
      Thread.current.thread_variable_get(HELD) == true
    end

    def around(op, subject = nil, repos: [])
      return yield if held?

      result = create(op, subject, repos: repos)
      announce(result, $stderr)
      Thread.current.thread_variable_set(HELD, true)
      failed = true
      begin
        value = yield
        failed = value.is_a?(Integer) && value != 0
        value
      ensure
        Thread.current.thread_variable_set(HELD, false)
        withdraw(result.record) if failed
        warn "polispec: harness backups are kept in #{Store.root}; uninstall never removes them" if op == "uninstall"
      end
    end

    def create(op, subject, repos: [])
      Trace.step("harness backup", op: op) { take(op.to_s, clean(subject), repos) }
    rescue Failed
      raise
    rescue StandardError => e
      raise Failed, "#{e.class}: #{e.message}"
    end

    def clean(subject)
      subject.to_s.dup.force_encoding(Encoding::UTF_8).scrub.gsub(/[[:cntrl:]]+/, " ").strip[0, SUBJECT_CHARS]
    end

    def include_logins?
      Engine::Settings.text(LOGINS_KEY, "off") == "on"
    end

    def take(op, subject, repos)
      git = GitInstall.ensure_git
      Store.locked do
        id = "hbk_#{SecureRandom.hex(6)}"
        now = Time.now.utc
        logins = include_logins?
        collector = Collector.new(logins: logins, avoid: [Store.root])
        Sources.all(repos: repos).each { |set| collector.gather(set) }
        store = git ? GitStore.new : ZipStore.new(zip_name(now, op, id))
        entries, location = write(store, collector, "before #{op}: #{subject}") do |rows|
          manifest(id, now, op, subject, logins, rows, collector)
        end
        record = index_record(id, now, op, subject, git, location, entries, collector)
        Store.append(record)
        Result.new(record: record, unreadable: collector.reportable(collector.unreadable), too_large: collector.reportable(collector.too_large), skipped_logins: collector.listing(collector.skipped_logins))
      end
    end

    def write(store, collector, message)
      store.open!
      finished = false
      entries = []
      begin
        collector.each_taken do |taken|
          entry = taken.entry
          if taken.bytes
            stored = stored_path(original_bytes(entry))
            entry["stored"] = stored.dup.force_encoding(Encoding::UTF_8)
            store.add(stored, taken.bytes)
          end
          entries << entry
        end
        location = store.finish(JSON.pretty_generate(yield(entries)), message)
        finished = true
        [entries, location]
      ensure
        store.abort unless finished
      end
    end

    def original_bytes(entry, key = "original")
      entry["#{key}_b64"] ? entry["#{key}_b64"].unpack("m0").first : entry[key].to_s.b
    end

    def stored_path(original)
      parts = original.b.split("/".b).reject(&:empty?)
      ["files".b, *parts.map { |part| encode(part) }].join("/".b)
    end

    def encode(part)
      escaped = part.gsub("%".b, "%25".b)
      escaped = escaped.bytes.map { |byte| byte < 128 ? byte.chr : format("%%%02X", byte) }.join.b unless escaped.dup.force_encoding(Encoding::UTF_8).valid_encoding?
      /\A\.git\z/i.match?(escaped) ? "%2E".b + escaped.byteslice(1, escaped.bytesize) : escaped
    end

    def manifest(id, time, op, subject, logins, entries, collector)
      {
        "schema" => SCHEMA, "id" => id, "time" => time.iso8601, "op" => op, "subject" => subject, "version" => Polispec.version,
        "logins" => logins ? "on" : "off", "entries" => entries,
        "skipped_logins" => collector.listing(collector.skipped_logins), "unreadable" => collector.listing(collector.unreadable),
        "too_large" => collector.listing(collector.too_large), "vanished" => collector.listing(collector.vanished)
      }
    end

    def content_digest(entries, collector)
      rows = entries.map { |entry| entry.values_at("original", "kind", "mode", "sha256", "link_target", "resolved", "target_mode").map(&:to_s) }.sort
      Digest::SHA256.hexdigest(JSON.generate([rows, collector.listing(collector.skipped_logins), collector.listing(collector.unreadable), collector.listing(collector.too_large)]))
    end

    def zip_name(time, op, id)
      "#{time.strftime('%Y%m%dT%H%M%SZ')}-#{op.downcase.gsub(/[^a-z0-9]+/, '-')[0, 40]}-#{id}.zip"
    end

    def index_record(id, time, op, subject, git, location, entries, collector)
      record = {
        "id" => id, "time" => time.iso8601, "op" => op, "subject" => subject, "version" => Polispec.version,
        "form" => git ? "git" : "zip", "entries" => entries.length, "bytes" => entries.sum { |entry| entry["size"].to_i },
        "digest" => content_digest(entries, collector), "unreadable" => collector.unreadable.length,
        "too_large" => collector.too_large.length, "skipped_logins" => collector.skipped_logins.length
      }
      record[git ? "commit" : "zip"] = location
      record
    end

    def announce(result, out)
      record = result.record
      where = record["form"] == "git" ? "a commit in #{Store.repo_dir}" : File.join(Store.zips_dir, record["zip"])
      out.puts "polispec: harness backup #{record['id']} taken before #{record['op']}: #{record['entries']} entries, #{where}"
      out.puts "polispec: git is not available, so this backup is a zip file; polispec backup git offers to install git" if record["form"] == "zip"
      listed(out, result.unreadable, "could not be read and is not in this backup")
      listed(out, result.too_large, "is over the size limit and is not in this backup")
    end

    def listed(out, paths, why)
      paths.first(SHOWN).each { |path| out.puts "polispec: harness backup: #{path} #{why}" }
      out.puts "polispec: harness backup: #{paths.length - SHOWN} more files #{why}; polispec backup show lists them" if paths.length > SHOWN
    end

    def withdraw(record)
      return unless record["form"] == "zip"

      Store.locked do
        earlier = Store.records.reverse.find { |row| row["form"] == "zip" && row["id"] != record["id"] }
        next unless earlier && earlier["digest"] == record["digest"] && File.file?(zip_path(earlier)) && verify(earlier).empty?

        File.delete(zip_path(record))
        Store.append("id" => record["id"], "removed" => true, "same_as" => earlier["id"])
        warn "polispec: harness backup #{record['id']} was removed again: nothing changed and it held the same as #{earlier['id']}"
      end
    rescue StandardError => e
      warn "polispec: harness backup: #{record['id']} could not be tidied (#{e.class}); it is kept"
    end

    def zip_path(record)
      name = record["zip"].to_s
      raise Failed, "#{name.inspect} is not a backup zip name" unless ZipStore::NAME.match?(name)

      File.join(Store.zips_dir, name)
    end

    def records
      return [] unless Store.exists?

      Store.safe_dir!(Store.root)
      Store.records
    end

    def record!(id)
      raise Problem.new("invalid_id", "#{id.inspect} is not a backup id (hbk_ and 12 hex characters)") unless ID.match?(id.to_s)

      records.find { |row| row["id"] == id } || raise(Problem.new("unknown_backup", "#{id} is not a recorded backup; polispec backup list names them"))
    end

    def commit_of(record)
      commit = record["commit"].to_s
      raise Failed, "#{record['id']} names no commit" unless COMMIT.match?(commit)
      raise Problem.new("git_missing", "#{record['id']} is a git commit and git is not installed; polispec backup git offers to install it") unless GitInstall.available?

      Store.safe_dir!(Store.repo_dir)
      commit
    end

    def manifest_of(record)
      text = nil
      if record["form"] == "git"
        text = GitStore.new.manifest_of(commit_of(record))
      else
        ZipStore.each_entry(zip_path(record)) { |name, bytes| text = bytes.force_encoding(Encoding::UTF_8) if name == ZipStore::MANIFEST }
      end
      raise Failed, "#{record['id']} holds no manifest" unless text

      checked(record, JSON.parse(text))
    rescue JSON::ParserError => e
      raise Failed, "the manifest of #{record['id']} is not JSON (#{e.class})"
    end

    def checked(record, data)
      good = data.is_a?(Hash) && data["schema"] == SCHEMA && data["id"] == record["id"] && data["entries"].is_a?(Array) && data["entries"].all? { |entry| sound?(entry) }
      raise Failed, "the manifest of #{record['id']} does not have the shape of #{SCHEMA}" unless good

      data
    end

    def sound?(entry)
      return false unless entry.is_a?(Hash) && %w[file link].include?(entry["kind"]) && absolute?(entry["original"]) && absolute?(entry["parent"])
      return false if entry["stored"] && !entry["sha256"].to_s.match?(/\A[0-9a-f]{64}\z/)
      return false unless entry["mode"].is_a?(Integer)

      entry["kind"] == "file" ? !entry["stored"].nil? : entry["link_target"].is_a?(String) && (entry["stored"].nil? || (absolute?(entry["resolved"]) && entry["target_mode"].is_a?(Integer)))
    end

    def absolute?(value)
      value.is_a?(String) && value.start_with?("/") && !value.include?("\0") && !value.split("/").include?("..")
    end

    def each_content(record, wanted)
      if record["form"] == "git"
        GitStore.new.each_content(commit_of(record), wanted) { |path, bytes| yield path, bytes }
      else
        index = wanted.to_h { |path| [path, true] }
        ZipStore.each_entry(zip_path(record)) { |name, bytes| yield name, bytes if index[name] }
      end
    end

    def verify(record)
      data = manifest_of(record)
      expected = data["entries"].select { |entry| entry["stored"] }.to_h { |entry| [entry["stored"].b, entry["sha256"]] }
      problems = []
      each_content(record, expected.keys) do |path, bytes|
        want = expected.delete(path)
        problems << "#{path.dup.force_encoding(Encoding::UTF_8)} does not match its digest" unless want.nil? || Digest::SHA256.hexdigest(bytes) == want
      end
      problems + expected.keys.map { |path| "#{path.dup.force_encoding(Encoding::UTF_8)} is missing" }
    rescue Failed => e
      [e.reason]
    rescue Problem => e
      [e.message]
    end

    def remote?
      config = File.join(Store.repo_dir, ".git", "config")
      File.file?(config) && File.binread(config, 1024 * 1024).to_s.match?(/^\s*\[remote[\s"\]]/i)
    end

    def status
      rows = records
      git = GitStore.version
      {
        "folder" => Store.root, "count" => rows.length, "bytes" => Store.size, "form" => git ? "git" : "zip", "git" => git,
        "git_declined" => GitInstall.declined?, "logins" => include_logins? ? "on" : "off", "remote" => remote?, "last" => rows.last
      }
    end

    def health
      return nil unless Store.exists?

      found = status
      warnings = []
      warnings << ["harness_backup_large", "#{found['folder']} holds #{human(found['bytes'])}; polispec removes no backup, so move old ones elsewhere yourself"] if found["bytes"] > SIZE_WARNING
      warnings << ["harness_backup_remote", "the backup repository #{Store.repo_dir} has a remote; polispec never adds one and refuses to back up into it"] if found["remote"]
      if found["last"]
        problems = verify(found["last"])
        warnings << ["harness_backup_unverified", "the last backup #{found['last']['id']} fails verify: #{problems.first}"] unless problems.empty?
      end
      found.merge("warnings" => warnings)
    end

    def human(bytes)
      units = %w[B KiB MiB GiB TiB]
      value = bytes.to_f
      index = 0
      while value >= 1024 && index < units.length - 1
        value /= 1024
        index += 1
      end
      index.zero? ? "#{bytes} B" : format("%.1f %s", value, units[index])
    end
  end
end
