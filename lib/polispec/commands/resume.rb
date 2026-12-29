# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../directory_pauses"

module Polispec
  class ResumeCommand
    def self.run(args)
      unless args.length == 1 && DirectoryPauses.operand?(args.first)
        warn "usage: polispec resume DIR"
        return 2
      end

      DirectoryPauses.change("resume", args.first)
    end
  end
end

Polispec::CLI.register("resume", Polispec::ResumeCommand, summary: "remove a manual directory pause (operator)")
