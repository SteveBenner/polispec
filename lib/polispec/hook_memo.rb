#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

module Polispec
  module HookMemo
    SLOT = :polispec_policy_memo

    module_function

    def active?
      Thread.current[SLOT].is_a?(Hash)
    end

    def fetch(*key)
      memo = Thread.current[SLOT]
      return yield unless memo.is_a?(Hash)

      full = [:hook_memo, *key]
      return memo[full] if memo.key?(full)

      memo[full] = yield
    end

    def share(*key)
      return yield unless active?

      fetch(*key) { deep_freeze(yield) }
    end

    def deep_freeze(value)
      case value
      when Hash
        value.each do |key, item|
          deep_freeze(key)
          deep_freeze(item)
        end
        value.freeze
      when Array
        value.each { |item| deep_freeze(item) }
        value.freeze
      when String
        value.freeze
      else
        value
      end
    end
    private_class_method :deep_freeze
  end
end
