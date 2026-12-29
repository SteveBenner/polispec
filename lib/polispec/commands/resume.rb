# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../directory_pauses"

module Polispec
  class ResumeCommand
    USAGE = "usage: polispec resume DIR"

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

Polispec::CLI.register("resume", Polispec::ResumeCommand, summary: "remove a manual directory pause (operator)")
