#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../shield"
require_relative "../classify/shell"
require_relative "../classify/commands/support"
require_relative "decode"

module Polispec
  module Shield
    module Reached
      SLOT = :polispec_shield_reached

      def self.collect
        previous = Thread.current[SLOT]
        list = []
        Thread.current[SLOT] = list
        script = yield
        [script, list]
      ensure
        Thread.current[SLOT] = previous
      end

      def change_directory(words, env = {})
        list = Thread.current[SLOT]
        words.drop(1).each { |word| list << [:word, word, @cwd] } if list
        super
      end

      def note_clause(words)
        list = Thread.current[SLOT]
        words.drop(1).each { |word| list << [:word, word, @cwd] } if list
        super
      end

      def enter(dir)
        list = Thread.current[SLOT]
        list << [:cwd, dir, dir] if list && dir
        super
      end

      private :change_directory, :note_clause, :enter
    end

    Classify::Shell::Parser.prepend(Reached)

    module Command
      Reading = Struct.new(:commands, :text, :words, :cwds, :messages, :sourced, :followed, keyword_init: true)
      ASSIGNED = /(?:\A|[\s;&|(])[A-Za-z_][A-Za-z0-9_]*=(?:"([^"\n]{1,4096})"|'([^'\n]{1,4096})'|([^\s;&|()"']{1,4096}))/.freeze
      ASSIGNED_LIMIT = 256
      GLUED = %r{\A-[A-Za-z]+((?:/|~|\$|\.\.?/).*)\z}m.freeze
      INTERPRETER = /\A(?:(?:python|pypy)(?:\d+(?:\.\d+)?)?|ruby|jruby|perl|node|nodejs|deno|bun|php|lua|irb|tclsh|awk|gawk|osascript|Rscript)\z/.freeze
      BUILDERS = %w[make gmake just rake].freeze
      PACKAGE_RUNNERS = %w[npm pnpm yarn].freeze

      TYPED = { "write_stdin" => %w[chars], "exec" => %w[input code source] }.freeze

      module_function

      def typed(tool, data)
        keys = TYPED[tool.to_s.downcase]
        return nil unless keys
        return data if data.is_a?(String)

        data.is_a?(Hash) ? keys.filter_map { |key| data[key] }.grep(String).first : nil
      end

      def shell?(tool)
        Classify::Support::BASH_TOOLS.include?(tool.to_s.downcase) || tool.to_s == "Monitor"
      end

      def judged?(tool)
        shell?(tool) || TYPED.key?(tool.to_s.downcase)
      end

      def workdir(data, cwd)
        named = data.is_a?(Hash) ? (data["workdir"] || data["cwd"] || data["dir_path"]) : nil
        named.is_a?(String) && !named.empty? ? File.expand_path(Shield.absolute(named, cwd)) : cwd.to_s
      rescue ArgumentError
        cwd.to_s
      end

      def text_of(tool, data)
        text = Classify::Support.command_text(tool, data) || typed(tool, data)
        text ||= data["command"] if data.is_a?(Hash) && data["command"].is_a?(String)
        text && Decode.clean(text)
      end

      def read(tool, data, workdir)
        text = text_of(tool, data)
        return nil if text.nil? || text.strip.empty?

        script, reached = Reached.collect { Classify::Shell.parse(text, workdir) }
        words = []
        cwds = [workdir]
        script.commands.each do |cmd|
          cwds << cmd.cwd.to_s
          cmd.argv.each { |word| words << [word, cmd.cwd.to_s] }
          cmd.redirects.each { |redirect| words << [redirect.target, cmd.cwd.to_s] if redirect.target && !redirect.here? }
          cmd.env.to_h.each_value { |value| words << [value.to_s, cmd.cwd.to_s] }
        end
        reached.each do |kind, value, base|
          kind == :cwd ? cwds << value.to_s : words << [value, base.to_s]
        end
        text.scan(ASSIGNED).first(ASSIGNED_LIMIT).each { |groups| words << [groups.compact.first.to_s, workdir] }
        Reading.new(commands: script.commands, text: text, words: words.uniq { |word, base| [word.object_id, base] }, cwds: cwds.reject(&:empty?).uniq,
                    messages: messages(script.commands), sourced: Array(script.sourced), followed: Array(script.followed))
      end

      def messages(commands)
        commands.flat_map do |cmd|
          next [] unless cmd.name == "git" && cmd.args.any? { |arg| %w[commit tag notes stash merge].include?(arg.to_s) }

          found = []
          cmd.args.each_with_index do |arg, index|
            if arg == "--message" || arg.match?(/\A-[A-Za-z]*m\z/)
              found << cmd.args[index + 1] if cmd.args[index + 1]
            elsif arg.start_with?("--message=") || (arg.start_with?("-m") && arg.length > 2)
              found << arg
            end
          end
          found
        end
      end

      def candidates(word)
        text = word.to_s
        list = [text]
        list << text[(text.index("=") + 1)..] if text.include?("=")
        glued = GLUED.match(text)
        list << glued[1] if glued
        list += list.filter_map { |item| item[1..] if item.start_with?("@", "<") }
        list.reject(&:empty?).uniq
      end

      def plain(text, cwd)
        text.to_s.gsub(/\$\{HOME\}|\$HOME(?![A-Za-z0-9_])/) { Dir.home }.gsub(/\$\{PWD\}|\$PWD(?![A-Za-z0-9_])/) { cwd.to_s }
      end

      def expansions(text, cwd)
        value = plain(text, cwd)
        return [value] unless value.include?("{")

        Classify::Shell.braces(value) || [value]
      end

      def segments(path)
        path.split("/").reject(&:empty?)
      end

      def reaches?(pattern, folder)
        Shield.spellings(pattern).any? { |spelling| reached?(segments(spelling), folder) }
      end

      def reached?(wanted, folder)
        folder.roots.any? do |root|
          segments(root).each_with_index.all? do |part, index|
            next false if index >= wanted.length
            next true if wanted[0..index].include?("**")

            flags = File::FNM_DOTMATCH | File::FNM_EXTGLOB
            flags |= File::FNM_CASEFOLD if folder.nocase
            File.fnmatch?(wanted[index], part, flags)
          end
        end
      end

      def literal_dir(pattern)
        "/#{segments(pattern).take_while { |part| !part.match?(/[*?\[{]/) }.join('/')}"
      end

      def runs_code?(cmd)
        first = cmd.argv.first.to_s
        return false if first.empty?

        name = cmd.name
        return true if INTERPRETER.match?(name) || Classify::Shell::SHELLS.include?(name) || BUILDERS.include?(name)
        return cmd.args.any? { |arg| %w[run test start run-script exec].include?(arg.to_s) } if PACKAGE_RUNNERS.include?(name)
        return false unless first.include?("/")

        File.expand_path(first, cmd.cwd.to_s).start_with?("#{cmd.cwd.to_s.chomp('/')}/")
      rescue ArgumentError
        false
      end

      def directories(cmd)
        found = []
        cmd.args.each_with_index do |arg, index|
          value = if %w[-C --directory --prefix --cwd].include?(arg) then cmd.args[index + 1]
                  elsif arg.start_with?("--directory=", "--prefix=", "--cwd=") then arg.split("=", 2).last
                  end
          found << File.expand_path(value.to_s, cmd.cwd.to_s) if value && !value.to_s.empty?
        end
        found
      rescue ArgumentError
        []
      end
    end
  end
end
