# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "tempfile"
require "shellwords"
require_relative "harness_controls/operator_records"
require_relative "operator/tty"

module Polispec
  module DirectoryPauses
    STREAM = "directory_pauses"
    SCHEMA = "polispec.directory-pause/v1"
    MAX_BYTES = 1_048_576
    LOCAL = %w[fs.write fs.delete fs.walk git.commit git.branch git.merge git.rewrite git.tag tool.read].freeze
    PROTECTED = %w[G-DELETE-PROTECTED G-DELETE-PROTECTED-FILE G-DELETE-XARGS G-WEB-AGENT].freeze

    module_function

    def operand?(name)
      name && !name.start_with?("-") && (name == "." || name == ".." || name.include?("/"))
    end

    def directory(name)
      path = File.realpath(name)
      raise Error, "expected a directory" unless File.directory?(path)
      raise Error, "unsafe directory name" if path.match?(/[[:cntrl:]]/)

      path
    rescue SystemCallError => e
      raise Error, "cannot resolve directory: #{e.message}"
    end

    def identity(path)
      stat = File.stat(path)
      { "directory" => path, "device" => stat.dev, "inode" => stat.ino }
    end

    def plane
      result = HarnessControls::Plane.resolve
      raise Error, "sealed authority is broken" if result["status"] == "broken"

      result if result["status"] == "active"
    end

    def active
      HookMemo.fetch(:directory_pauses) do
        authority = plane
        authority ? protected_state(authority) : local_state
      end
    end

    def valid?(row)
      row.is_a?(Hash) && row["schema"] == SCHEMA && %w[pause resume].include?(row["operation"]) &&
        row["directory"].is_a?(String) && row["directory"].start_with?("/") && row["directory"] != "/" &&
        row["device"].is_a?(Integer) && row["inode"].is_a?(Integer) && row["at"].is_a?(String)
    end

    def protected_state(authority, rows = HarnessControls::OperatorRecords.read(STREAM))
      state = {}
      rows.each do |row|
        auth = row["authorization"]
        valid = valid?(row) && auth.is_a?(Hash) && auth["generation"] == row["generation"] &&
          auth["caller_operation"] == "directory.#{row['operation']}" && auth["euid"] == 0 &&
          auth["append_operation"] == "operator_records.append.#{STREAM}" && auth.dig("launch_evidence", "verified") == true &&
          auth["provenance_digest"].to_s.match?(/\A[a-f0-9]{64}\z/)
        raise Error, "invalid protected directory pause" unless valid
        next unless row["generation"] == authority["generation"]

        path = row["directory"]
        row["operation"] == "pause" ? state[path] = row : state.delete(path)
      end
      state
    end

    def state_path
      File.join(State.home, "directory-pauses.json")
    end

    def local_state
      path = state_path
      return {} unless File.exist?(path) || File.symlink?(path)

      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        stat = file.stat
        raise Error, "unsafe directory pause state" unless stat.file? && stat.owned? && stat.nlink == 1 && (stat.mode & 0o077).zero?
        raise Error, "oversized directory pause state" if stat.size > MAX_BYTES

        state = JSON.parse(file.read(MAX_BYTES + 1).to_s)
        raise Error, "invalid directory pause state" unless state.is_a?(Hash) && state.all? { |key, row| valid?(row) && row["directory"] == key && row["operation"] == "pause" }

        state
      end
    rescue SystemCallError, JSON::ParserError => e
      raise Error, "cannot read directory pauses: #{e.message}"
    end

    def write_local(row)
      FileUtils.mkdir_p(State.home, mode: 0o700)
      File.open(State.home, File::RDONLY) do |dir|
        dir.flock(File::LOCK_EX)
        state = local_state
        path = row["directory"]
        row["operation"] == "pause" ? state[path] = row : state.delete(path)
        bytes = JSON.generate(state)
        raise Error, "directory pause state is full" if bytes.bytesize > MAX_BYTES

        Tempfile.create(".directory-pauses", State.home) do |file|
          file.write(bytes)
          file.flush
          file.fsync
          File.rename(file.path, state_path)
          dir.fsync
        end
      end
    end

    def write_protected(row, authority)
      records = HarnessControls::OperatorRecords
      actor = HarnessControls::Plane.operator!("directory.#{row['operation']}")
      raise Error, "active generation changed" unless authority["generation"] == actor["generation"]

      row["generation"] = actor["generation"]
      records.synchronize(STREAM, identity: actor) do
        rows = records.read(STREAM)
        state = protected_state(authority, rows)
        if row["operation"] == "pause"
          reserved = state.size + 2
          size = rows.sum { |item| JSON.generate(item).bytesize + 1 }
          if rows.size + reserved > records::MAX_ROWS || size + reserved * records::MAX_LINE > records::MAX_STREAM
            raise Error, "pause history needs maintenance before another pause can be recorded"
          end
        end
        records.append(STREAM, row, identity: actor)
        raise Error, "directory change could not be verified" unless protected_state(authority).key?(row["directory"]) == (row["operation"] == "pause")
      end
    end

    def change(operation, name)
      path = directory(name)
      ledger = Ledger.load
      if operation == "pause"
        raise Error, "choose a project below the filesystem or home root" if path == "/" || File.dirname(path) == "/" || path == Dir.home || Dir.home.start_with?("#{path}/")
        raise Error, "choose a development directory" if ledger.locate(path)&.kind == :env_checkout
      end
      authority = plane
      if authority && !Process.euid.zero?
        command = Shellwords.join(["sudo", *authority.fetch("runtime_argv"), operation, path])
        raise Error, "sealed host: use the active operator launcher with directory-pause support in your terminal: #{command}"
      end
      current = scope(path, ledger)
      if operation == "resume" && current && current != path
        raise Error, "pause belongs to #{current}. Resume that directory explicitly"
      end
      if operation == "pause" ? current == path : current.nil?
        puts "polispec: #{path} #{current ? 'already paused until manual resume' : 'has no directory pause'}"
        return 0
      end

      row = identity(path).merge("schema" => SCHEMA, "operation" => operation, "at" => Time.now.utc.iso8601)
      action = operation == "pause" ? "Pause local development rules until manual resume" : "Remove the directory pause"
      Operator::Tty.confirm!("#{operation} #{path}", prompt: "#{action} for #{path}. Nested repositories are independent.")
      raise Error, "directory changed during confirmation" unless identity(path) == row.slice("directory", "device", "inode")
      raise Error, "authority changed during confirmation" unless plane&.fetch("generation") == authority&.fetch("generation")

      authority ? write_protected(row, authority) : write_local(row)
      Events.emit("polispec.directory_#{operation}", directory: path, actor: "operator")
      puts "polispec: #{path} #{operation == 'pause' ? 'paused until manual resume' : 'directory pause removed'}"
      remaining = scope(path, ledger) if operation == "resume"
      puts "Still paused by #{remaining}" if remaining
      0
    rescue SystemCallError => e
      raise Error, "directory pause failed: #{e.message}"
    end

    def scope(path, ledger, state = active)
      return if state.empty?

      current = File.realpath(path)
      current = File.dirname(current) unless File.directory?(current)
      loop do
        record = state[current]
        return current if record && identity(current) == record.slice("directory", "device", "inode")
        return if current == "/" || File.exist?(File.join(current, ".git")) || File.symlink?(File.join(current, ".git"))
        parent = File.dirname(current)
        return if owner_id(ledger, current) != owner_id(ledger, parent)

        current = parent
      end
    rescue SystemCallError
      nil
    end

    def owner_id(ledger, path)
      location = ledger.locate(path, paths: true)
      location&.project&.id || location&.entry&.id || "global"
    end

    def existing(path)
      return if path.empty? || path.match?(/[*?\[\]$\x00]/) || path.split("/").include?("..")

      until File.exist?(path)
        return if File.symlink?(path) || path == "/"

        path = File.dirname(path)
      end
      path
    end

    def match(action, target, context)
      return unless context[:ledger] && context[:cwd] && LOCAL.include?(action.action_class)
      state = active
      return if state.empty?

      hint = Engine::Envs.hint_of(action)
      return if hint["unknown"] || hint["recursive"] || hint["remote_change"] || hint["settings_change"] || hint["policy_sensitive"]
      paths = Engine::Envs.paths_of(hint)
      return if paths.empty?

      ledger = context[:ledger]
      roots = paths.map do |path|
        return unless path.is_a?(String) && path.start_with?("/")
        found = existing(path)
        return unless found
        root = scope(found, ledger, state)
        return unless root
        owner = ledger.locate(root, paths: true)
        return if owner&.kind == :env_checkout || owner_id(ledger, root) != target.project

        root
      end
      roots.first if roots.uniq.length == 1
    end
  end
end
