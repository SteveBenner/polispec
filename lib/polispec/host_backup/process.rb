#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "tempfile"
require_relative "error"

module Polispec
  module HostBackup
    module Run
      POLL_S = 0.01
      GRACE_S = 5
      ERROR_BYTES = 4096

      Outcome = Struct.new(:ok, :out, :err, keyword_init: true)

      module_function

      def capture(argv, env: {}, timeout:, input: nil, dir: nil)
        spool = dir && File.directory?(dir) && File.writable?(dir) ? dir : nil
        Tempfile.create("polispec-backup-out", spool) do |out|
          Tempfile.create("polispec-backup-err", spool) do |err|
            Tempfile.create("polispec-backup-in", spool) do |source|
              source.binmode
              source.write(input) if input
              source.flush
              source.rewind
              pid = Process.spawn(env, *argv, in: source, out: out, err: err, umask: 0o077)
              status = wait(pid, timeout, argv)
              out.rewind
              err.rewind
              out.binmode
              Outcome.new(ok: status.success?, out: out.read, err: err.read(ERROR_BYTES).to_s.scrub)
            end
          end
        end
      end

      def wait(pid, timeout, argv)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        loop do
          _, status = Process.wait2(pid, Process::WNOHANG)
          return status if status

          if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            stop(pid)
            raise Failed, "#{argv.first(3).join(' ')} did not finish within #{timeout} seconds"
          end
          sleep POLL_S
        end
      end

      def stop(pid)
        Process.kill("TERM", pid)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + GRACE_S
        until Process.wait2(pid, Process::WNOHANG)
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            Process.kill("KILL", pid)
            Process.wait2(pid)
            break
          end
          sleep POLL_S
        end
      rescue Errno::ESRCH, Errno::ECHILD => e
        Trace.info("the program had already ended", error: e.class.name)
      end
    end
  end
end
