#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

module Polispec
  module Exfil
    SEVERITIES = %w[high medium].freeze
    SOURCES = %w[heuristic classifier].freeze

    Finding = Struct.new(:kind, :category, :severity, :confidence, :source, :digests, :count, keyword_init: true)
  end
end
