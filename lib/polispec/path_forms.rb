#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

module Polispec
  module PathForms
    GLOB = /[*?\[{]/.freeze
    META = /[*?\[\]{}\\]/.freeze

    module_function

    def physical(path)
      existing = path
      existing = File.dirname(existing) until File.exist?(existing) || existing == "/"
      joined = File.join(File.realpath(existing), path[existing.length..-1].to_s).sub(%r{/+\z}, "")
      joined.empty? ? "/" : joined
    rescue SystemCallError
      path
    end

    def of(path)
      expanded = File.expand_path(path.to_s)
      [expanded, physical(expanded)].uniq
    end

    def globs(pattern)
      expanded = File.expand_path(pattern.to_s)
      parts = expanded.split(%r{(?=/)})
      literal = parts.take_while { |part| !part.match?(GLOB) }.join
      return [expanded] if literal.empty?

      real = physical(literal)
      return [expanded] if real == literal

      [expanded, "#{real.gsub(META) { |meta| "\\#{meta}" }}#{expanded[literal.length..-1]}"]
    end

    def linked_child(base, path, names)
      held = names.filter_map do |name|
        full = File.join(base, name.to_s)
        next unless File.symlink?(full) && File.directory?(full)

        target = physical(full)
        [name, target.length] if target != "/" && (path == target || path.start_with?("#{target}/"))
      end
      held.max_by(&:last)&.first
    end
  end
end
