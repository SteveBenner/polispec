# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../directory_pauses"
require_relative "../global_pause"

module Polispec
  class ResumeCommand
    USAGE = "usage: polispec resume DIR | polispec resume --all"

    def self.run(args, **streams)
      new(args, **streams).run
    end

    def initialize(args, stdout: $stdout, stderr: $stderr)
      @args = args
      @out = stdout
      @err = stderr
    end

    def run
      if @args == ["--help"] || @args == ["-h"]
        @out.puts USAGE
        return 0
      end
      return GlobalPause.change("resume", out: @out) if @args == ["--all"]

      unless @args.length == 1 && DirectoryPauses.operand?(@args.first)
        @err.puts USAGE
        return 2
      end

      DirectoryPauses.change("resume", @args.first, out: @out)
    rescue Polispec::Error => e
      @err.puts "polispec: #{e.message}"
      1
    end
  end
end

Polispec::CLI.register("resume", Polispec::ResumeCommand, summary: "remove a global or manual directory pause (operator)")
