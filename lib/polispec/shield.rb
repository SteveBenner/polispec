#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "json"
require "digest"
require "fileutils"
require_relative "layers"
require_relative "state"
require_relative "shield/unchecked"

module Polispec
  module Shield
    TOUCH = "path.touch"
    LEAK = "data.leak"
    CLASSES = [TOUCH, LEAK].freeze
    MIN_NAME = 8
    ENTRIES_LIMIT = 1_048_576
    UNREAD = "(unread)"
    PARENT_LIMIT = 64
    SENDERS = %w[curl wget http https xh nc ncat netcat socat telnet ftp lftp sftp ssh scp rclone aws gsutil az gh glab mail mailx sendmail].freeze
    EXCLUDE_HINT = "A recursive command from above the folder may leave it out with the program's own exclude option, for example grep --exclude-dir=NAME, rg -g '!NAME', fd -E NAME, tar --exclude=NAME, or find -path PATH -prune -o -print."
    NOTES = {
      recursive: "a recursive command from above reaches it",
      unfinished: "the check could not finish",
      too_large: "a file the call sends was too large to check for protected text",
      too_many: "the files of the call were too large to check: more files or data than the check covers",
      leak_text: "the call holds protected text",
      leak_file: "a local file of the call holds protected text",
      leak_session: "this session met protected text"
    }.freeze

    Folder = Struct.new(:id, :path, :real, :dev, :ino, :kinds, :nocase, :stray) do
      def roots
        [path, real].compact.uniq
      end

      def fold(text)
        nocase ? text.downcase : text
      end

      def under?(candidate)
        value = fold(candidate)
        roots.any? do |root|
          base = fold(root)
          value == base || value.start_with?(base == "/" ? "/" : "#{base}/")
        end
      end

      def inside?(absolute)
        lexical = File.expand_path(absolute)
        physical = Shield.physical(absolute)
        under?(lexical) || under?(physical) || identity?(physical)
      rescue ArgumentError
        false
      end

      def above?(absolute)
        [File.expand_path(absolute), Shield.physical(absolute)].uniq.any? do |candidate|
          base = fold(candidate.end_with?("/") ? candidate : "#{candidate}/")
          roots.any? { |root| fold(root) != fold(candidate) && fold(root).start_with?(base) }
        end
      rescue ArgumentError
        false
      end

      def identity?(absolute)
        return false unless ino

        current = absolute
        PARENT_LIMIT.times do
          stat = Shield.stat(current)
          return true if stat && stat.ino == ino && stat.dev == dev
          break if current == "/"

          current = File.dirname(current)
        end
        false
      end
    end

    Result = Struct.new(:actions, :folders, :failure, :findings, :standing)

    module_function

    def state_dir
      File.join(State.home, "shield")
    end

    def marker_path
      File.join(State.home, "shield.active")
    end

    def entries_path
      File.join(state_dir, "entries.json")
    end

    def marked?
      File.file?(marker_path)
    end

    def stat(path)
      File.stat(path)
    rescue SystemCallError, ArgumentError
      nil
    end

    def absolute(path, base)
      text = path.to_s.delete("\0")
      return File.join(Dir.home, text[1..].to_s) if text == "~" || text.start_with?("~/")
      return File.expand_path(text) if text.start_with?("~")
      return text if text.start_with?("/")

      File.join(base.to_s.empty? ? Dir.pwd : base.to_s, text)
    rescue ArgumentError
      File.join(base.to_s, "./#{text}")
    end

    def physical(path)
      head = path.to_s
      tail = []
      PARENT_LIMIT.times do
        begin
          real = File.realpath(head)
          return tail.empty? ? real : File.expand_path(File.join(real, *tail))
        rescue SystemCallError
          break if head == "/" || head == "."

          tail.unshift(File.basename(head))
          head = File.dirname(head)
        end
      end
      File.expand_path(path.to_s)
    end

    def case_blind?(path)
      name = File.basename(path)
      other = name.swapcase
      other != name && File.identical?(File.join(File.dirname(path), other), path)
    end

    def load(ledger)
      read = !ledger.nil? && !ledger.digest.nil?
      folders, failed, store = loaded(ledger, read)
      kept = records
      marker = File.exist?(marker_path)
      known = kept ? kept.keys : []
      unsure = marker && (kept.nil? || kept.empty?)
      broken = read ? failed & known : known
      broken |= failed if unsure
      broken = [UNREAD] if broken.empty? && folders.empty? && marker && (!read || (unsure && !store))
      settled = read && store && (failed & known).empty? && !(unsure && !failed.empty?)
      [folders, broken, settled]
    end

    def loaded(ledger, read)
      return [[], [], false] unless read

      store = Layers.store
      entries = Layers.live_path_entries(ledger)
      return [[], entries.map(&:id), false] unless store

      folders = []
      failed = []
      entries.each do |entry|
        layer = Layers.path_layer(store, entry, [])
        next failed << entry.id unless layer

        folder = folder_of(entry, layer)
        folders << folder if folder
      end
      [folders, failed, true]
    end

    def unloaded(ledger)
      entries = Layers.live_path_entries(ledger)
      return [] if entries.empty?

      store = Layers.store
      known = records.to_h.keys
      entries.filter_map do |entry|
        errors = []
        next if store && Layers.path_layer(store, entry, errors)

        why = store ? errors.first(2).join("; ") : "the global shelf cannot be read"
        [entry.id, known.include?(entry.id), why]
      end
    end

    def folders(ledger)
      load(ledger).first
    end

    def folder_of(entry, layer)
      rules = Array(layer.rules).select { |rule| !(Array(rule.dig("match", "class")) & CLASSES).empty? }
      return nil if rules.empty?

      path = File.expand_path(entry.path.sub(%r{(?<=.)/+\z}, ""))
      real = File.exist?(path) ? File.realpath(path) : nil
      stat = self.stat(path)
      scoped = [path, "#{path}/**/*"]
      stray = rules.reject { |rule| rule.dig("match", "path").nil? || scoped.include?(rule.dig("match", "path")) }.map { |rule| rule["id"] }
      Folder.new(entry.id, path, real, stat&.dev, stat&.ino, rules.flat_map { |rule| Array(rule.dig("match", "class")) }.uniq & CLASSES,
                 real ? case_blind?(real) : false, stray.uniq)
    end

    def records
      return {} unless File.exist?(entries_path)

      bytes = File.open(entries_path, "rb") { |file| file.read(ENTRIES_LIMIT + 1).to_s }
      return nil if bytes.bytesize > ENTRIES_LIMIT

      data = JSON.parse(bytes)
      data.is_a?(Hash) && data.values.all? { |row| row.is_a?(Hash) && row["lines"].is_a?(Array) } ? data : nil
    rescue SystemCallError, JSON::ParserError
      nil
    end

    def marker_lines
      File.open(marker_path, "rb") { |file| file.read(ENTRIES_LIMIT).to_s }.force_encoding(Encoding::UTF_8).scrub.split("\n").reject(&:empty?)
    rescue SystemCallError
      []
    end

    def known_paths
      marker_lines | records.to_h.values.flat_map { |row| row["lines"].grep(String) }
    end

    def lines_of(folder)
      name = File.basename(folder.path)
      folder.roots + (name.length >= MIN_NAME ? [name] : [])
    end

    def leak_path
      File.join(State.home, "shield.leak")
    end

    def advise_path
      File.join(State.home, "shield.advise")
    end

    def mark(folders, broken = [], settled = false)
      if folders.empty?
        return unless settled && broken.empty?

        [marker_path, entries_path, leak_path, advise_path].each { |path| File.delete(path) if File.file?(path) }
        return
      end

      kept = records.to_h
      fresh = folders.to_h do |folder|
        [folder.id, { "path" => folder.path, "lines" => lines_of(folder), "kinds" => folder.kinds, "nocase" => folder.nocase == true }]
      end
      broken.each { |id| fresh[id] ||= kept[id] if kept[id] }
      lines = fresh.values.flat_map { |row| row["lines"] }
      lines |= marker_lines unless settled
      ensure_dir(state_dir)
      if fresh.values.any? { |row| Array(row["kinds"]).include?(LEAK) }
        replace(leak_path, "1\n")
      elsif settled && File.file?(leak_path)
        File.delete(leak_path)
      end
      replace(marker_path, "#{lines.uniq.join("\n")}\n")
      replace(entries_path, "#{JSON.generate(fresh)}\n")
    end

    def mark_failure(folders, broken, settled)
      mark(folders, broken, settled)
      nil
    rescue StandardError => error
      "the shield records could not be written (#{error.class})"
    end

    def note_mode(enforce)
      return unless marked?
      return (File.delete(advise_path) if File.file?(advise_path)) if enforce

      replace(advise_path, "1\n")
    rescue SystemCallError => error
      warn "polispec: the shield mode cannot be recorded (#{error.class})"
    end

    def result_folders(ledger)
      folders, broken, = load(ledger)
      checked = folders.select { |folder| folder.kinds.include?(LEAK) }
      unknown = broken.include?(UNREAD)
      kept = records.to_h
      (broken - [UNREAD]).each do |id|
        row = kept[id]
        next if row && row["kinds"].is_a?(Array) && !row["kinds"].include?(LEAK)

        saved = row && saved_folder(id, row)
        saved ? checked << saved : unknown = true
      end
      [checked.uniq(&:id), unknown]
    end

    def saved_folder(id, row)
      require_relative "shield/index"
      path = row["path"].to_s
      return nil if path.empty?

      found = stat(path)
      real = File.exist?(path) ? File.realpath(path) : nil
      folder = Folder.new(id, path, real, found&.dev, found&.ino, [LEAK], row["nocase"] == true, [])
      index = Index.new(folder)
      index.built? && index.complete? ? folder : nil
    end

    def refusal_paths(ledger, broken, folders)
      kept = records.to_h
      paths = broken.flat_map do |id|
        entry = ledger&.path_entry(id)
        kept.dig(id, "lines").to_a.grep(String) + (entry ? [File.expand_path(entry.path)] : [])
      end
      paths |= marker_lines - folders.flat_map { |folder| lines_of(folder) } unless broken.all? { |id| kept[id] }
      paths
    end

    def unjudged(input, cwd, error)
      return nil unless marked?

      require_relative "shield/fallback"
      Fallback.refusal(input, cwd, [], error)
    end

    def ensure_dir(dir)
      FileUtils.mkdir_p(dir, mode: 0o700)
    end

    def replace(path, bytes)
      return if File.file?(path) && File.size(path) == bytes.bytesize && File.binread(path) == bytes.b

      temp = "#{path}.#{Process.pid}.#{Thread.current.object_id}.tmp"
      File.open(temp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |file|
        file.write(bytes)
        file.flush
        file.fsync
      end
      File.rename(temp, path)
    end

    def action(folder, klass, digest, note = nil, extra = {})
      text = "entry #{folder.id}, call #{digest.to_s.sub('sha256:', '')[0, 12]}"
      text = "#{text}; #{NOTES[note]}" if note && NOTES[note]
      Action.new(class: klass, env_hint: { "path" => folder.path, "shield" => folder.id }.merge(extra), raw: text)
    end

    def shield_action?(action)
      hint = action.env_hint
      hint.is_a?(Hash) && !hint["shield"].nil?
    end

    def mentioned?(input, cwd, patterns)
      haystack = "#{serialized(input)}\n#{cwd}".b.downcase
      patterns.any? { |pattern| !pattern.empty? && haystack.include?(pattern.b.downcase) }
    end

    def serialized(input)
      JSON.generate(input)
    rescue JSON::GeneratorError, JSON::NestingError, EncodingError
      input.inspect
    end

    def pretool(input, calls, cwd, ledger, explain: false)
      folders, broken, settled = load(ledger)
      unwritten = explain ? nil : mark_failure(folders, broken, settled)
      partial = broken_result(input, cwd, ledger, broken, folders)
      partial.standing |= [unwritten] if unwritten
      return partial if folders.empty?

      digest = Judgments.call_digest(input.tool_name, input.tool_input, cwd)
      actions = []
      crashes = []
      detect(crashes) do
        require_relative "shield/touch"
        Touch.new(folders, calls, cwd, input.tool_name).run.each do |folder, note|
          actions << action(folder, TOUCH, digest, note == :touch ? nil : note) if folder.kinds.include?(TOUCH)
        end
      end
      detect(crashes) do
        require_relative "shield/leak"
        Leak.new(folders, calls, cwd, input.session_id).run.each { |folder, note| actions << action(folder, LEAK, digest, note, mcp_hint(input.tool_name)) }
      end
      failure = partial.failure
      unless crashes.empty?
        require_relative "shield/fallback"
        failure ||= Fallback.refusal(input, cwd, folders, crashes.first)
      end
      Result.new(actions, folders, failure, crashes.map { |error| crash_note(error) }, partial.standing)
    rescue StandardError, ScriptError => error
      require_relative "shield/fallback"
      Result.new([], Array(folders), Fallback.refusal(input, cwd, Array(folders), error), [crash_note(error)], [])
    end

    def detect(crashes)
      yield
    rescue StandardError, ScriptError => error
      crashes << error
    end

    def crash_note(error)
      "shield failed: #{error.class}: #{error.message.to_s[0, 200]}"
    end

    def broken_result(input, cwd, ledger, broken, folders)
      return Result.new([], folders, nil, [], []) if broken.empty?

      what = broken == [UNREAD] ? "the protected folders cannot be read from the records" : "the protection of path entry #{broken.join(', ')} does not load"
      reason = "[POLISPEC internal] #{what}, so this call that names a protected folder is refused. #{OWNER_STEP}"
      paths = refusal_paths(ledger, broken, folders)
      require_relative "shield/fallback"
      named = mentioned?(input.tool_input, cwd, paths) || Fallback.lands?(input.tool_input, cwd, Fallback.stand_ins(paths))
      Result.new([], folders, named ? reason : nil, [], broken.map { |id| "path #{id}: its shield module, its ledger entry or the shelf cannot be read" })
    end

    def grouped(groups, action)
      return false unless shield_action?(action)

      id = action.env_hint["shield"]
      (groups[[:shield, id]] ||= [:baseline, id, []])[2] << action
      true
    end

    def mcp_hint(tool)
      parts = tool.to_s.split("__")
      parts.length >= 3 && parts.first == "mcp" ? { "server" => parts[1], "operation" => parts[2..].join("__") } : {}
    end

    def annotate(outcomes, shield)
      Array(outcomes).each do |outcome|
        Array(outcome.rows).each do |row|
          next unless shield_action?(row.action) && !row.verdict.allow?

          hint = row.action.raw.to_s.include?(NOTES[:recursive]) ? " #{EXCLUDE_HINT}" : ""
          row.verdict.next_step = "#{OWNER_STEP}#{hint}" if row.verdict.respond_to?(:next_step=)
        end
      end
      shield.actions.any? { |action| action.action_class == LEAK }
    end
  end
end
