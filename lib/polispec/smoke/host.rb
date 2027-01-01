#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

module Polispec
  module Smoke
    module Host
      BASH = "/bin/bash"

      CONDITIONS = {
        "bash5" => ["#{BASH} 5 or later", -> { system(BASH, "-c", "[ \"${BASH_VERSINFO[0]}\" -ge 5 ]", %i[out err] => File::NULL) == true }],
        "rplugin_state" => ["the rplugin SDK under $HOME/.rplugin", -> { File.file?(File.join(Dir.home, ".rplugin", "lib", "rplugin.rb")) }]
      }.freeze

      module_function

      def condition?(name)
        CONDITIONS.key?(name)
      end

      def unmet(names)
        names.select { |name| condition?(name) && !CONDITIONS.fetch(name).last.call }
      end

      def describe(names)
        names.map { |name| "#{name} (#{CONDITIONS.fetch(name).first})" }.join(", ")
      end
    end
  end
end
