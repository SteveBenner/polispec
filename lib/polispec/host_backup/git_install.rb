#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "time"
require "shellwords"
require_relative "error"
require_relative "process"
require_relative "store"
require_relative "git_store"
require_relative "../operator/tty"

module Polispec
  module HostBackup
    module GitInstall
      TIMEOUT_S = 900
      ANSWERS = %w[y yes].freeze
      MANAGERS = [
        ["apt-get", %w[apt-get install -y git], true],
        ["dnf", %w[dnf install -y git], true],
        ["yum", %w[yum install -y git], true],
        ["pacman", %w[pacman -S --noconfirm --needed git], true],
        ["zypper", %w[zypper --non-interactive install git], true],
        ["apk", %w[apk add git], true],
        ["brew", %w[brew install git], false],
        ["port", %w[port install git], true],
        ["xcode-select", %w[xcode-select --install], false]
      ].freeze

      module_function

      def found(program)
        ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, program) }.find { |path| File.file?(path) && File.executable?(path) }
      end

      def command
        _, argv, root = MANAGERS.find { |name, _, _| found(name) }
        return nil unless argv

        root && Process.euid != 0 && found("sudo") ? ["sudo", *argv] : argv
      end

      def declined?
        Store.exists? && Store.safe_file!(Store.declined_path)
      end

      def available?
        !GitStore.version.nil?
      end

      def ensure_git
        return true if available?
        return false if declined? || !Operator::Tty.terminal? || Operator::Tty.delegated?

        offer
      end

      def offer
        console = Operator::Tty.console
        return false unless console

        argv = command
        if argv.nil?
          console.puts "polispec: git is not installed and no known package manager was found; harness backups are written as zip files"
          return false
        end
        console.puts "polispec keeps its backups of your harness configuration in a local git repository, and git is not installed."
        console.puts "It can be installed with: #{Shellwords.join(argv)}"
        console.write "Run that command now? [y/N] "
        console.flush
        answer = console.gets.to_s.strip.downcase
        return decline unless ANSWERS.include?(answer)

        install(argv, console)
      end

      def install(argv, console)
        pid = Process.spawn(*argv, in: console, out: console, err: console)
        status = Run.wait(pid, TIMEOUT_S, argv)
        return forget if status.success? && available?

        console.puts "polispec: git was not installed; harness backups are written as zip files"
        false
      rescue Errno::ENOENT, Errno::EACCES, Failed => e
        console.puts "polispec: git was not installed (#{e.message}); harness backups are written as zip files"
        false
      end

      def decline
        Store.ensure!
        Store.safe_file!(Store.declined_path)
        File.open(Store.declined_path, File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0o600) { |handle| handle.write("#{JSON.generate('declined_at' => Time.now.utc.iso8601)}\n") }
        false
      end

      def forget
        File.delete(Store.declined_path) if declined?
        true
      end
    end
  end
end
