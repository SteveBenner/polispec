# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "fileutils"
require "time"
require_relative "state"
require_relative "events"
require_relative "operator/tty"

module Polispec
  module GlobalPause
    SEAL = "/etc/polispec/active.json"
    SEALED_MARKER = "/etc/polispec/paused"
    PHRASE = "pause polispec everywhere"
    SUDO = "/usr/bin/sudo"
    TOUCH = "/usr/bin/touch"
    REMOVE = "/bin/rm"

    module_function

    def sealed?
      File.exist?(SEAL)
    end

    def marker
      sealed? ? SEALED_MARKER : File.join(State.home, "paused")
    end

    def since
      stat = File.lstat(marker)
      stat.file? ? stat.mtime.utc.iso8601 : nil
    rescue Errno::ENOENT
      nil
    end

    def notice
      at = since
      at && "polispec is PAUSED everywhere since #{at}: nothing is checked, blocked, or asked. Run polispec resume --all to switch it back on."
    end

    def change(operation, out:)
      paused = !since.nil?
      if paused == (operation == "pause")
        out.puts(paused ? notice : "polispec is not paused everywhere")
        return 0
      end
      operation == "pause" ? start : stop
      raise Error, "the #{operation} did not take effect: #{marker}" if since.nil? == (operation == "pause")

      Events.emit("polispec.pause", project: nil, minutes: nil, reason: "#{operation} --all", expires_at: nil, actor: "operator")
      out.puts(operation == "pause" ? notice : "polispec is on again everywhere")
      0
    end

    def start
      Operator::Tty.confirm!(PHRASE, prompt: "Every polispec check stops in every harness and project, closed folders and the data-loss guard included, until polispec resume --all.")
      return elevated(TOUCH, marker) if sealed?

      FileUtils.mkdir_p(State.home, mode: 0o700)
      File.open(marker, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600, &:fsync)
    end

    def stop
      sealed? ? elevated(REMOVE, "-f", marker) : File.unlink(marker)
    end

    def elevated(*argv)
      argv.unshift(SUDO) unless Process.euid.zero?
      raise Error, "could not change #{marker}: #{argv.join(' ')} failed" unless system(*argv)
    end
  end
end
