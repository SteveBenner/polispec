#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../harness_controls/plane"
require_relative "../directory_pauses"
require_relative "../global_pause"

module Polispec
  class PauseCommand
    MAX_MINUTES = 240
    USAGE = "usage: polispec pause <project> --minutes N --reason TEXT | polispec pause DIR | polispec pause --all"

    def self.run(args, **streams)
      new(args, **streams).run
    end

    def initialize(args, stdout: $stdout, stderr: $stderr)
      @args = args
      @out = stdout
      @err = stderr
    end

    def run
      args = @args
      if args == ["--help"] || args == ["-h"]
        @out.puts USAGE
        return 0
      end
      return GlobalPause.change("pause", out: @out) if args == ["--all"]
      return DirectoryPauses.change("pause", args.first, out: @out) if args.length == 1 && DirectoryPauses.operand?(args.first)

      project_id, minutes, reason = parse(args)
      return usage unless project_id && minutes && reason

      ledger = nil
      project = nil
      Trace.step("load project", project: project_id) do
        ledger = Ledger.load
        project = ledger.project(project_id)
        raise Polispec::Error, "#{project_id} is not in the ledger" unless project
      end

      capped = [minutes, MAX_MINUTES].min
      Trace.info("pause length", requested_minutes: minutes, minutes: capped)
      Operator::Tty.confirm!("pause #{project.id}", prompt: "Pause the guard for #{project.id} for #{capped} minutes (reason: #{reason}).")
      record = Trace.step("record pause", project: project.id) { Engine::Pauses.start!(ledger, project.id, capped, reason) }
      Trace.info("pause recorded", project: project.id, minutes: capped, expires_at: record["expires_at"])
      Events.emit("polispec.pause", project: project.id, minutes: capped, reason: reason, expires_at: record["expires_at"], actor: "operator")
      @out.puts "polispec: #{project.id} paused until #{record['expires_at']}#{" (capped from #{minutes})" if capped != minutes}"
      0
    rescue Operator::Tty::NotTty => e
      @err.puts "polispec: not_tty: #{e.message}"
      1
    rescue Operator::Tty::PhraseMismatch => e
      @err.puts "polispec: confirmation_failed: #{e.message}"
      1
    end

    private

    def parse(args)
      args = args.dup
      minutes = option(args, "--minutes")
      reason = option(args, "--reason")
      project_id = args.first
      return [nil, nil, nil] unless args.length == 1 && minutes.to_s.match?(/\A\d+\z/) && minutes.to_i.positive? && !reason.to_s.strip.empty?

      [project_id, minutes.to_i, reason.to_s.strip]
    end

    def option(args, flag)
      index = args.index(flag)
      return nil unless index

      value = args[index + 1]
      args.slice!(index, 2)
      value
    end

    def usage
      @err.puts USAGE
      2
    end
  end
end

Polispec::CLI.register("pause", Polispec::PauseCommand, summary: "pause everything or a directory until resume, or a project for up to 240 minutes (operator)")
