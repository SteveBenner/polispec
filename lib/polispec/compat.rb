#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require "set"

unless Enumerable.method_defined?(:filter_map)
  module Enumerable
    def filter_map
      return enum_for(:filter_map) unless block_given?

      kept = []
      each_entry do |item|
        value = yield(item)
        kept << value if value
      end
      kept
    end
  end
end

unless Enumerable.method_defined?(:tally)
  module Enumerable
    def tally
      each_entry.with_object({}) { |item, counts| counts[item] = counts.fetch(item, 0) + 1 }
    end
  end
end

unless Hash.method_defined?(:except)
  class Hash
    def except(*keys)
      reject { |key, _| keys.include?(key) }
    end
  end
end
