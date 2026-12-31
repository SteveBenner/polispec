#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "command"
require_relative "../classify/commands/support"

module Polispec
  module Shield
    module Walks
      BODY_LIMIT = 8
      BODY_BYTES = 256 * 1024
      ARGUMENT_BYTES = 600
      MATCH_LIMIT = 64
      DEPTH = 4
      TOKEN = /("""[\s\S]*?"""|'''[\s\S]*?'''|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`(?:\\.|[^`\\])*`)|(\#[^\n]*|(?<![:\\])\/\/[^\n]*|\/\*[\s\S]*?\*\/)/.freeze
      HELD = /\u0001(\d+)\u0001/.freeze
      ONLY_HELD = /\A[rbfu]{0,2}\u0001(\d+)\u0001\z/i.freeze
      INLINE = %w[-c -e -E --eval -p --print -r eval].freeze
      EVALUATES = /\b(?:exec|eval|compile|instance_eval|Function)\s*\(/.freeze
      CALL = /\b(os\.walk|os\.fwalk|Find\.find|Dir\.glob|glob\.i?glob|globSync|shutil\.(?:copytree|rmtree|make_archive)|FileUtils\.(?:cp_r|rm_r|rm_rf|remove_dir|remove_entry\w*)|(?:fs\.(?:promises\.)?)?(?:readdir|cp|rm)(?:Sync)?|WalkDir::new|walkdir\.\w+)(?![\w.])[ \t]*(\()?|\b(Dir)\[/.freeze
      DEEP_ONLY = /\A(?:fs\.(?:promises\.)?)?(?:readdir|cp|rm)(?:Sync)?\z/.freeze
      STARRED = /\A(?:Dir\.glob|glob\.i?glob|globSync|Dir)\z/.freeze
      RECEIVED = /((?:[A-Za-z_][\w.]*)(?:\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\))?|\u0001\d+\u0001)\s*\.\s*(rglob|walk|glob)\s*\(/.freeze
      CHDIR = /\b(?:os\.chdir|Dir\.chdir|process\.chdir)\s*\(?/.freeze
      HOMES = /\A(?:Dir\.home(?:\(\))?|(?:pathlib\.)?Path\.home\(\)|os\.homedir\(\)|process\.env\.HOME|(?:os\.environ|ENV)(?:\[|\.get\(|\.fetch\()\s*\u0001\d+\u0001[\])])\z/.freeze
      HERES = /\A(?:os\.getcwd\(\)|Dir\.pwd|process\.cwd\(\)|__dir__|(?:pathlib\.)?Path\.cwd\(\))\z/.freeze
      WRAPPERS = /\A(?:(?:pathlib\.|os\.path\.|File\.|path\.)?(?:Path|PurePath|expanduser|expandvars|expand_path|abspath|realpath|resolve|str|fspath))\((.*)\)\z/m.freeze
      JOINS = /\A(?:os\.path\.join|File\.join|path\.join|path\.resolve|Path)\((.*)\)\z/m.freeze
      STRING_METHODS = /(?:\.(?:r?split|join|replace|[lr]?strip|count|r?index|r?find|startswith|endswith|start_with\?|end_with\?|r?partition|g?sub!?|tr|delete|include\?|indexOf|endsWith|startsWith)\s*\(\s*(?:\u0001\d+\u0001\s*,\s*)?|[+=!]=\s*|\bin\s+|\+\s*)\z/.freeze
      MEMBERSHIP = /(?:\bnot\s+in|\bif\s+[\w.\[\]]+\s+in)\s*[(\[{][^)\]}]*\z/.freeze
      MEMBER_OF = /\A\s*(?:,\s*\u0001\d+\u0001\s*)*[\])]\s*\.\s*(?:includes|include\?)/.freeze
      NAME = /\A(?:self\.|this\.|@|\$)?[A-Za-z_]\w*\z/.freeze
      HOME_NAMES = %w[HOME USERPROFILE].freeze

      Script = Struct.new(:code, :strings, :arguments, keyword_init: true)

      module_function

      def roots(command, text)
        scripts(command, text).flat_map { |script| from(script) }.uniq
      end

      def scripts(command, text)
        runners = command.commands.select { |cmd| Command.runs_code?(cmd) }
        return [] if runners.empty?

        arguments = runners.flat_map { |cmd| passed(cmd) }
        bodies = command.commands.flat_map { |cmd| cmd.redirects.select(&:here?).map { |redirect| redirect.body.to_s } }
        command.commands.each do |cmd|
          args = cmd.args.map(&:to_s)
          args.each_with_index { |arg, index| bodies << args[index + 1].to_s if INLINE.include?(arg) && index + 1 < args.length }
        end
        bodies = [text] if bodies.all?(&:empty?)
        list = bodies.reject(&:empty?).uniq.first(BODY_LIMIT).map { |body| read(body.byteslice(0, BODY_BYTES).scrub("?"), arguments) }
        list + list.select { |script| script.code.match?(EVALUATES) }.flat_map { |script| script.strings.first(16).map { |inner| read(inner, arguments) } }
      end

      def passed(cmd)
        args = cmd.args.map(&:to_s)
        at = args.index { |arg| arg == "-" || INLINE.include?(arg) }
        rest = at ? args.drop(at + (args[at] == "-" ? 1 : 2)) : args.drop(1)
        rest.reject { |arg| arg.start_with?("-") }
      end

      def read(body, arguments)
        strings = []
        code = body.gsub(TOKEN) do
          quoted = Regexp.last_match(1)
          next " " unless quoted

          width = quoted.start_with?('"""', "'''") ? 3 : 1
          strings << quoted[width...-width].to_s
          "\u0001#{strings.length - 1}\u0001"
        end
        Script.new(code: code, strings: strings, arguments: arguments)
      end

      def from(script)
        found = []
        unknown = false
        walks(script) do |expression|
          resolved = resolve(script, expression, 0)
          resolved ? found.concat(resolved) : unknown = true
        end
        found.concat(loose(script)) if unknown
        found.concat(changes(script)) unless found.empty?
        found
      end

      def walks(script)
        code = script.code
        count = 0
        code.to_enum(:scan, CALL).map { Regexp.last_match }.first(MATCH_LIMIT).each do |match|
          name = match[1] || match[3]
          arguments = split(inside(code, match.end(0), match[1] && !match[2]))
          next if name.match?(DEEP_ONLY) && arguments.drop(1).none? { |argument| argument.include?("recursive") }
          next if name.match?(STARRED) && !starred?(script, arguments)

          start = name == "shutil.make_archive" ? (arguments[2] || arguments.find { |argument| argument.start_with?("root_dir") }) : arguments.first
          yield start.to_s.empty? ? "Dir.pwd" : start
          count += 1
        end
        code.to_enum(:scan, RECEIVED).map { Regexp.last_match }.first(MATCH_LIMIT).each do |match|
          receiver = match[1]
          verb = match[2]
          next if receiver.match?(/\A(?:os|glob|fs|walkdir)\z/)
          next if verb == "glob" && !starred?(script, split(inside(code, match.end(0), false)))
          next if verb == "walk" && !receiver.match?(/Path/) && !assigned(script, receiver).any? { |value| value.include?("Path") }

          yield receiver
        end
      end

      def starred?(script, arguments)
        return true if arguments.any? { |argument| argument.include?("recursive") }

        held = arguments.join(" ").scan(HELD).map { |(at)| script.strings[at.to_i].to_s }
        held.empty? ? !arguments.empty? : held.any? { |value| value.include?("**") }
      end

      def inside(code, from, bare)
        depth = 0
        stop = from
        limit = [code.length, from + ARGUMENT_BYTES].min
        while stop < limit
          char = code[stop]
          if "([{".include?(char)
            depth += 1
          elsif ")]}".include?(char)
            break if depth.zero?

            depth -= 1
          elsif depth.zero? && (char == ";" || (bare && (char == "\n" || char == "{")))
            break
          end
          stop += 1
        end
        code[from...stop].to_s
      end

      def split(text)
        parts = []
        held = +""
        depth = 0
        text.each_char do |char|
          depth += 1 if "([{".include?(char)
          depth -= 1 if ")]}".include?(char)
          if char == "," && depth.zero?
            parts << held.strip
            held = +""
          else
            held << char
          end
        end
        parts << held.strip
        parts.reject(&:empty?)
      end

      def resolve(script, expression, depth)
        text = expression.to_s.strip.sub(/\A(?:root_dir|top|path|dir|base)\s*=\s*/, "")
        return nil if depth > DEPTH || text.empty?

        if (match = ONLY_HELD.match(text))
          return literal(script, script.strings[match[1].to_i].to_s, text, depth)
        end
        return ["~"] if text.match?(HOMES) && home?(script, text)
        return ["."] if text.match?(HERES)
        return listed(script, text[1...-1], depth) if (text.start_with?("[") && text.end_with?("]")) || (text.start_with?("(") && text.end_with?(")"))
        if (match = JOINS.match(text)) && split(match[1]).length > 1
          return joined(script, split(match[1]), depth)
        end
        return resolve(script, split(match[1]).first || "Dir.pwd", depth + 1) if (match = WRAPPERS.match(text))
        return given(script, Regexp.last_match(1)) if text.match(/\A(?:sys\.argv|ARGV|process\.argv)\[(\d+)\]\z/)

        parts = text.split(/\s*[+\/]\s*/)
        return joined(script, parts, depth) if parts.length > 1
        return nil unless text.match?(NAME)

        values = assigned(script, text)
        return nil if values.empty?

        resolved = values.first(8).map { |value| resolve(script, value, depth + 1) }
        resolved.all? ? resolved.flatten.uniq : nil
      end

      def home?(script, text)
        key = text[HELD, 1]
        key.nil? || HOME_NAMES.include?(script.strings[key.to_i])
      end

      def literal(script, value, text, depth)
        cut = value.index(/\#\{|\$\{/) || (text.match?(/\A[rb]?f/i) ? value.index("{") : nil)
        return [value] unless cut
        return [value[0...cut]] if cut.positive?

        name = value[/\A(?:\#\{|\$\{|\{)([A-Za-z_]\w*)\}/, 1]
        name && depth < DEPTH ? resolve(script, name, depth + 1) : nil
      end

      def listed(script, inner, depth)
        resolved = split(inner).map { |part| resolve(script, part, depth + 1) }
        resolved.empty? || !resolved.all? ? nil : resolved.flatten.uniq
      end

      def joined(script, parts, depth)
        starts = resolve(script, parts.first, depth + 1)
        return nil unless starts

        tail = parts.drop(1).map do |part|
          match = ONLY_HELD.match(part.strip)
          match && script.strings[match[1].to_i]
        end
        kept = tail.take_while { |part| part && !part.match?(/\#\{|\$\{/) }
        starts.map { |start| kept.reduce(start) { |path, part| part.start_with?("/") && !path.end_with?("/") ? "#{path}#{part}" : File.join(path, part) } }
      end

      def given(script, index)
        value = script.arguments[[index.to_i - 1, 0].max] || script.arguments[index.to_i]
        value ? [value] : nil
      end

      def assigned(script, name)
        bare = Regexp.escape(name)
        code = script.code
        values = code.scan(/(?<![\w.])#{bare}\s*(?::\s*[A-Za-z_]\w*\s*)?(?::=|=(?![=~>]))\s*([^\n;]+)/).flatten
        values.concat(code.scan(/\bfor\s+#{bare}\s+(?:in|of)\s+([^\n:{]+)/).flatten)
        values.concat(code.scan(/(\[[^\]\n]*\])\s*\.\s*(?:each|each_with_index|forEach|map)\b[^\n]{0,20}\|?\(?\s*#{bare}\b/).flatten)
        values.map { |value| value.strip.sub(/\s*(?:\b(?:if|unless)\b.*|[,)]\s*)\z/, "") }.reject { |value| value == name }
      end

      def loose(script)
        code = script.code
        code.to_enum(:scan, HELD).map { Regexp.last_match }.filter_map do |match|
          value = script.strings[match[1].to_i].to_s
          next if value.empty? || value.bytesize > 4096 || value.include?("\n") || value.include?("\0")

          before = code[[match.begin(0) - 60, 0].max...match.begin(0)].to_s
          after = code[match.end(0), 12].to_s
          next if before.match?(STRING_METHODS) || after.match?(/\A\s*(?:\.\s*join\b|\+|(?:not\s+)?in\b)/)
          next if (value == "." || value == "..") && (before.match?(MEMBERSHIP) || after.match?(MEMBER_OF))
          next if value.match?(%r{\A/+\z}) && !before.match?(/(?:[^=!<>]=|\[|:)\s*\z/)
          next if value.include?("{") && !value.match?(/[*?]|\{[^}]*,[^}]*\}/)

          value
        end + script.arguments
      end

      def changes(script)
        script.code.to_enum(:scan, CHDIR).map { Regexp.last_match }.first(8).flat_map do |match|
          Array(resolve(script, split(inside(script.code, match.end(0), false)).first, 0))
        end
      end
    end
  end
end
