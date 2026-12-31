# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "../predicates"
require_relative "../classify/commands/support"

module Polispec
  module Shield
    module History
      Reads = Struct.new(:files, :trees)
      VALUES = %w[-C -c --git-dir --work-tree --namespace].freeze
      WHOLE = %w[format-patch fast-export bundle pack-objects range-diff difftool].freeze
      NAMES_ONLY = /\A(?:--name-only|--name-status|--stat(?:=.*)?|--shortstat|--numstat|--summary|--no-patch|-s)\z/.freeze
      PATCH = /\A(?:-p|-u|--patch(?:-with-stat|-with-raw)?|-U\d*|--unified.*|--cc|-c|-[GSL].*|--word-diff.*|--color-words.*|--full-diff)\z/.freeze
      CLONE_VALUES = %w[-b --branch --depth -o --origin --reference --separate-git-dir -j --jobs --template -u --upload-pack -c --config --filter].freeze
      WORD_LIMIT = 64

      module_function

      def reads(cmd)
        found = Reads.new([], [])
        return found unless cmd.name == "git"

        base, rest = globals(cmd.args.map(&:to_s), cmd.cwd.to_s)
        verb = rest.shift.to_s
        return clone(found, rest, base) if verb == "clone"

        top = toplevel(base)
        return found unless top

        head, tail = split(rest)
        flags = head.select { |word| word.start_with?("-") }
        words = head.reject { |word| word.start_with?("-") }.first(WORD_LIMIT)
        revisions = []
        words.each do |word|
          file = blob(word, base, top)
          file ? found.files << file : (revisions << word if revision?(base, word))
        end
        specs = (words - revisions).reject { |word| blob(word, base, top) } + tail
        tree(found, top, base, verb, flags, revisions, specs, words)
      end

      def tree(found, top, base, verb, flags, revisions, specs, words)
        roots = case verb
                when "show" then whole?(flags, found, revisions, words) ? specs : nil
                when "log", "whatchanged" then flags.any? { |flag| flag.match?(PATCH) } ? specs : nil
                when "diff" then flags.any? { |flag| flag.match?(NAMES_ONLY) } || !found.files.empty? ? nil : specs
                when "cat-file" then found.files.empty? && flags.none? { |flag| %w[-t -s -e].include?(flag) } ? [] : nil
                when "grep" then flags.include?("--cached") || !revisions.empty? ? specs.drop(flags.include?("-e") ? 0 : 1) : nil
                when "archive" then flags.any? { |flag| flag.start_with?("--remote") } ? nil : specs
                when "stash" then words.first == "show" && flags.any? { |flag| flag.match?(PATCH) } ? [] : nil
                when "worktree" then words.first == "add" ? [] : nil
                when *WHOLE then []
                end
        return found unless roots

        paths = roots.reject { |spec| spec.start_with?(":") }.map { |spec| File.expand_path(spec, base) }
        found.trees << [top, paths.empty? ? [top] : paths]
        found
      end

      def whole?(flags, found, revisions, words)
        return false if flags.any? { |flag| flag.match?(NAMES_ONLY) }

        found.files.empty? || !revisions.empty? || words.empty?
      end

      def clone(found, rest, base)
        head, tail = split(rest)
        words = []
        skip = false
        (head + tail).each do |word|
          next skip = false if skip
          next skip = true if CLONE_VALUES.include?(word)

          words << word unless word.start_with?("-")
        end
        source = words.first.to_s.sub(%r{\Afile://}, "")
        return found if source.empty? || source.include?("://")

        path = File.expand_path(source, base)
        top = File.directory?(path) ? toplevel(path) : nil
        found.trees << [top, [top]] if top
        found
      end

      def globals(rest, base)
        dir = base
        until rest.empty?
          text = rest.first
          if VALUES.include?(text)
            rest.shift
            value = rest.shift.to_s
            dir = File.expand_path(value, dir) if %w[-C --work-tree].include?(text)
          elsif text.start_with?("--work-tree=")
            dir = File.expand_path(rest.shift.split("=", 2).last, dir)
          elsif text.start_with?("-")
            rest.shift
          else
            break
          end
        end
        [dir, rest]
      end

      def split(rest)
        at = rest.index("--")
        at ? [rest.take(at), rest.drop(at + 1)] : [rest, []]
      end

      def toplevel(base)
        top = Predicates.toplevel(base)
        top && File.exist?(top) ? File.realpath(top) : nil
      end

      def blob(word, base, top)
        return nil unless word.include?(":") && !word.start_with?(":(", ":!", ":^")

        revision, path = word.split(":", 2)
        path = path.sub(/\A[0-3]:/, "") if revision.empty?
        return nil if path.empty? || !(revision.empty? || revision?(base, revision))

        File.expand_path(path, path.start_with?("./", "../") ? base : top)
      end

      def revision?(base, word)
        !Predicates.git_ok(base, "rev-parse", "--verify", "--quiet", "--end-of-options", "#{word}^{object}").nil? ||
          (word.include?("..") && word.split(/\.\.\.?/).all? { |side| side.empty? || !Predicates.git_ok(base, "rev-parse", "--verify", "--quiet", "--end-of-options", side).nil? })
      end

      def tracked?(top, folder)
        inside = folder.real || folder.path
        return false unless inside.start_with?("#{top}/") || inside == top

        relative = inside == top ? "." : inside[(top.length + 1)..]
        history = Predicates.git_ok(top, "log", "-1", "--all", "--format=%H", "--", relative)
        staged = Predicates.git_ok(top, "ls-files", "--", relative)
        history.nil? || staged.nil? || !history.empty? || !staged.empty?
      end
    end
  end
end
