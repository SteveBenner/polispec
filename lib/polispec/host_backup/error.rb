#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "../operator/git"

module Polispec
  module HostBackup
    class Failed < Operator::Failure
      attr_reader :reason

      def initialize(reason)
        @reason = reason.to_s
        super("backup_failed", "the harness backup could not be completed: #{reason}; nothing was changed")
      end
    end

    class Problem < Operator::Failure
      def initialize(code, message, payload = {})
        super(code, message, payload)
      end
    end
  end
end
