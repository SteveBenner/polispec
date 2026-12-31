#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

if defined?(Gem) && (ENV["GEM_HOME"] || ENV["GEM_PATH"])
  Gem.paths = { "GEM_HOME" => Gem.default_dir, "GEM_PATH" => Gem.default_dir }
end

unless ENV["RUBYLIB"].to_s.empty?
  foreign = ENV["RUBYLIB"].split(File::PATH_SEPARATOR).map { |dir| File.expand_path(dir) }
  $LOAD_PATH.reject! { |dir| foreign.include?(File.expand_path(dir.to_s)) }
end

unless Encoding.default_external == Encoding::UTF_8
  Encoding.default_external = Encoding::UTF_8
  ARGV.map! { |argument| argument.encoding == Encoding::US_ASCII ? argument.dup.force_encoding(Encoding::UTF_8) : argument }
end
