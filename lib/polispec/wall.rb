#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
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
    MOVES = /(?:\A|[;&|({\n]|\b(?:then|do|else|builtin|command)\s)\s*(?:cd|pushd|popd|source|\.)(?=\s|;|\z)/.freeze
    QUOTED = "'((?:[^']|'\\\\'')*)'"
    WRAPPED = Regexp.new("\\A#{QUOTED} --folders #{QUOTED} --digest \\h{64} --shell #{QUOTED}(?: --record #{QUOTED})? -- #{QUOTED}(?:\\n__polispec_s=\\$\\?\\n.*)?\\z", Regexp::MULTILINE)

    Refused = Class.new(Polispec::Error)

    module_function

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

    def listing(folders, guarded = nil)
      require_relative "shield/index"
      lines = ["polispec-wall/1"]
      folders.each do |folder|
        lines << line("folder", folder.path)
        lines << line("real", folder.real || folder.path)
        probe = Shield::Index.new(folder).probe
        lines << line("file", probe) if probe
      end
      guarded&.each_pair { |kind, paths| paths.each { |path| lines << line(kind.to_s, path) } }
      "#{lines.join("\n")}\n"
    end

    def line(kind, path)
      raise Refused, "a closed folder has a control character in its name" if path.to_s.match?(/[[:cntrl:]]/)

      "#{kind} #{path}"
    end

    def write_list(folders, guarded = nil)
      text = listing(folders, guarded)
      digest = Digest::SHA256.hexdigest(text)
      file = File.join(state_dir, "list-#{digest[0, 24]}")
      return [file, digest] if File.file?(file) && Digest::SHA256.file(file).hexdigest == digest

      FileUtils.mkdir_p(state_dir, mode: 0o700)
      temp = [file, Process.pid, SecureRandom.hex(4), "tmp"].join(".")
      File.write(temp, text, perm: 0o600)
      File.rename(temp, file)
      [file, digest]
    end

    def shell(named = ENV["SHELL"].to_s)
      return named if named.start_with?("/") && SHELLS.include?(File.basename(named)) && File.executable?(named)

      File.executable?("/bin/zsh") ? "/bin/zsh" : "/bin/bash"
    end

    def command(script, folders, carry:, cwd: Dir.pwd)
      raise Refused, "the wall's launcher is missing" unless File.executable?(LAUNCHER)
      raise Refused, "a closed folder holds polispec itself" if folders.any? { |folder| folder.under?(LAUNCHER) }

      require_relative "wall/guarded"
      paths = Guarded.paths(cwd)
      unheld = Guarded.mac? ? [] : Guarded.unheld(paths)
      raise Refused, Guarded.link_refusal(unheld) unless unheld.empty?

      paths.keep = paths.keep.select { |path| File.exist?(path) && Shield.physical(path) == path } unless Guarded.mac?

      list, digest = write_list(folders, paths)
      head = "#{quote(LAUNCHER)} --folders #{quote(list)} --digest #{digest} --shell #{quote(shell)}"
      return "#{head} -- #{quote(script)}" unless carry && script.match?(MOVES)

      record = File.join(state_dir, "cwd", SecureRandom.hex(12))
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
