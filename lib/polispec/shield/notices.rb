#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../shield"

module Polispec
  module Shield
    module Notices
      STATES = {
        true => "calls that name its folder are refused",
        false => "none of its rules apply, so a folder it was meant to protect is NOT protected"
      }.freeze

      module_function

      def field(standing)
        standing.to_a.empty? ? {} : { "shield_findings" => standing }
      end

      def path
        File.join(Shield.state_dir, "reported")
      end

      def due?(standing, refused)
        if standing.empty?
          File.delete(path) if File.file?(path)
          return false
        end
        listed = standing.sort.join("\n").b
        changed = !File.file?(path) || File.binread(path, listed.bytesize + 1) != listed
        if changed
          Shield.ensure_dir(Shield.state_dir)
          Shield.replace(path, listed)
        end
        changed || refused
      rescue SystemCallError => error
        warn "polispec: the reported findings cannot be recorded (#{error.class})"
        true
      end
    end
  end
end
