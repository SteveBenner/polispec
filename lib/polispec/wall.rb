#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "rbconfig"
require "securerandom"
require "shellwords"
require_relative "state"
require_relative "shield"
require_relative "shield/command"

module Polispec
  module Wall
    TOOLS = ["/usr/bin/sandbox-exec", "/usr/bin/bwrap", "/bin/bwrap"].freeze
    DAEMON_LIMIT = "the Linux wall hides closed folders from the command itself but does not stop a running daemon or terminal server, such as a container engine, the systemd user manager, or tmux, from reading them when the command asks it to"
    INSTALL_HINT = "a folder is closed and this computer has no wall, so shell commands are refused; on Linux the owner installs bubblewrap, for example with: sudo apt install bubblewrap"
    LAUNCHER = File.join(Polispec::ROOT, "bin", "polispec-wall")
    RULE_ID = "POLISPEC-WALL"
    HARNESSES = %w[claude codex].freeze
    UNWRAPPABLE = %w[monitor powershell].freeze
    TYPED = "write_stdin"
    CONTROL_KEYS = ["\u0003", "\u0004"].freeze
    SHELLS = %w[bash zsh].freeze
    PROBE_ENTRIES = 200
    MOVES = /(?:\A|[;&|({\n]|\b(?:then|do|else|builtin|command)\s)\s*(?:cd|pushd|popd|source|\.)(?=\s|;|\z)/.freeze
    QUOTED = "'((?:[^']|'\\\\'')*)'"
    WRAPPED = Regexp.new("\\A#{QUOTED} --folders #{QUOTED} --digest \\h{64} --shell #{QUOTED}(?: --record #{QUOTED})? -- #{QUOTED}(?:\\n__polispec_s=\\$\\?\\n.*)?\\z", Regexp::MULTILINE)

    Refused = Class.new(Polispec::Error)

    module_function

    def native_codex?(harness)
      harness == "codex" && RbConfig::CONFIG["host_os"].include?("darwin")
    end

    def available?
      TOOLS.any? { |tool| File.executable?(tool) }
    end

    def closed(folders)
      folders.to_a.select { |folder| folder.kinds.include?(Shield::TOUCH) }
    end

    def quote(text)
      "'#{text.to_s.gsub("'") { "'\\''" }}'"
    end

    def unquote(text)
      text.gsub("'\\''") { "'" }
    end

    def original(command)
      match = WRAPPED.match(command.to_s)
      return nil unless match && unquote(match[1]) == LAUNCHER && File.dirname(unquote(match[2])) == state_dir

      unquote(match[5])
    end

    def state_dir
      File.join(State.home, "wall")
    end

    def listing(folders)
      lines = ["polispec-wall/1"]
      folders.each do |folder|
        lines << line("folder", folder.path)
        lines << line("alias", folder.real) if folder.real && folder.real != folder.path
        probe = first_file(folder.path)
        lines << line("file", probe) if probe
      end
      "#{lines.join("\n")}\n"
    end

    def line(kind, path)
      raise Refused, "a closed folder has a control character in its name" if path.to_s.match?(/[[:cntrl:]]/)

      "#{kind} #{path}"
    end

    def first_file(dir)
      queue = [dir]
      seen = 0
      until queue.empty? || seen >= PROBE_ENTRIES
        current = queue.shift
        Dir.children(current).sort.each do |name|
          seen += 1
          path = File.join(current, name)
          next if name.match?(/[[:cntrl:]]/) || File.symlink?(path)
          return path if File.file?(path)

          queue << path if File.directory?(path)
          break if seen >= PROBE_ENTRIES
        end
      end
      nil
    rescue SystemCallError => error
      warn "polispec: a closed folder cannot be listed for the wall (#{error.class})"
      nil
    end

    def write_list(folders)
      text = listing(folders)
      digest = Digest::SHA256.hexdigest(text)
      file = File.join(state_dir, "list-#{digest[0, 24]}")
      return [file, digest] if File.file?(file) && Digest::SHA256.file(file).hexdigest == digest

      FileUtils.mkdir_p(state_dir, mode: 0o700)
      temp = "#{file}.#{Process.pid}.#{SecureRandom.hex(4)}.tmp"
      File.write(temp, text, perm: 0o600)
      File.rename(temp, file)
      [file, digest]
    end

    def shell(named = ENV["SHELL"].to_s)
      return named if named.start_with?("/") && SHELLS.include?(File.basename(named)) && File.executable?(named)

      File.executable?("/bin/zsh") ? "/bin/zsh" : "/bin/bash"
    end

    def command(script, folders, carry:)
      raise Refused, "the wall's launcher is missing" unless File.executable?(LAUNCHER)
      raise Refused, "a closed folder holds polispec itself" if folders.any? { |folder| folder.under?(LAUNCHER) }

      list, digest = write_list(folders)
      head = "#{quote(LAUNCHER)} --folders #{quote(list)} --digest #{digest} --shell #{quote(shell)}"
      return "#{head} -- #{quote(script)}" unless carry && script.match?(MOVES)

      record = File.join(state_dir, "cwd-#{SecureRandom.hex(12)}")
      "#{head} --record #{quote(record)} -- #{quote(script)}\n#{carried(head, record)}"
    end

    def carried(head, record)
      <<~SHELL.chomp
        __polispec_s=$?
        __polispec_d="$(#{head} --enterable #{quote(record)})"
        if [ -n "$__polispec_d" ]; then
          __polispec_p="$(pwd -P)"
          if [ -n "${ZSH_VERSION:-}" ]; then builtin cd -q -P -- "$__polispec_d"; else builtin cd -P -- "$__polispec_d"; fi
          [ "$(pwd -P)" = "$__polispec_d" ] || builtin cd -- "$__polispec_p"
        fi
        (exit $__polispec_s)
      SHELL
    end
  end
end
