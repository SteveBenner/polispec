#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "command"

module Polispec
  module Shield
    module Recursion
      Plan = Struct.new(:roots, :patterns, :words, :spans, :find, keyword_init: true) do
        def arguments
          words + spans
        end

        def short?(folder, absolute)
          depth = find && find[:depth]
          return false unless depth

          start = File.expand_path(absolute)
          base = start.end_with?("/") ? start : "#{start}/"
          below = folder.roots.select { |path| path.start_with?(base) }
          !below.empty? && below.all? { |path| depth <= path[base.length..].split("/").length }
        end

        def excluded?(folder, root, absolute)
          return Recursion.pruned?(folder, root, absolute, find) if find
          return false if patterns.empty?

          patterns.any? { |pattern| Recursion.covers?(pattern, folder, absolute) }
        end
      end

      INDEXERS = %w[veins codegraph codebase-memory-mcp ctags].freeze
      GREPS = %w[grep egrep fgrep zgrep].freeze
      GREP_VALUES = %w[-e -f -m -A -B -C -d -D --regexp --file --max-count --after-context --before-context --context --include --exclude --exclude-dir --label].freeze
      RG_VALUES = %w[-e -f -g -t -T -m -A -B -C -M -E -j -r -d --glob --iglob --type --type-not --max-count --context --max-depth --regexp --file --replace --sort --color].freeze
      FD_VALUES = %w[-E -e -t -d -x -X -c -j --exclude --extension --type --max-depth --min-depth --exec --exec-batch --color --base-directory --search-path].freeze
      GIT_VALUES = %w[-C -c --git-dir --work-tree --namespace].freeze
      FIND_GLOBALS = %w[-maxdepth -mindepth -regextype].freeze
      FIND_TESTS = %w[-path -wholename -name -ipath -iname -iwholename].freeze
      FIND_ENTERING = %w[-exec -execdir -ok -okdir -delete -empty -files0-from].freeze
      FIND_ACTIONS = %w[-print -print0 -exec -execdir -ok -okdir -printf -ls -fprint -fprint0 -fprintf -delete].freeze

      module_function

      def plan(cmd)
        return nil if cmd.recursive

        name = cmd.name
        args = cmd.argv.drop(1)
        case name
        when "find" then find(args)
        when *GREPS then grep(args)
        when "rg" then ripgrep(args)
        when "ag", "ack", "pt" then simple(args, excludes: %w[--ignore --ignore-dir], values: %w[-G --ignore --ignore-dir --depth], skip: 1)
        when "fd", "fdfind" then simple(args, excludes: %w[-E --exclude], values: FD_VALUES, skip: 1)
        when "eza", "exa", "lsd" then recursive_flag?(args, %w[R T], true) || args.map(&:to_s).include?("--tree") ? built(positionals(args), []) : nil
        when "ncdu" then built(positionals(args), [])
        when "diff" then recursive_flag?(args, %w[r], true) ? bare(positionals(args)) : nil
        when "setfacl" then recursive_flag?(args, %w[R], true) ? bare(positionals(args, %w[-m -x -M -X])) : nil
        when "lsattr" then recursive_flag?(args, %w[R], false) ? built(positionals(args), []) : nil
        when "rclone" then rclone(positionals(args))
        when "tree" then simple(args, excludes: %w[-I], values: %w[-I -L -P -o], split: "|")
        when "ls" then listing(args)
        when "du" then simple(args, excludes: %w[--exclude], values: %w[--exclude -d --max-depth --threshold])
        when "tar", "bsdtar", "gtar" then tar(args)
        when "zip" then zip(args)
        when "7z", "7za", "7zz" then args.first.to_s == "a" ? bare(positionals(args).drop(2)) : nil
        when "cp", "scp" then copy(args, name == "scp" ? %w[r] : %w[r R a], [])
        when "rsync" then copy(args, %w[r a], %w[--exclude])
        when "mv" then bare(sources(positionals(args), args))
        when "rm", "chmod", "chown", "chgrp" then recursive_flag?(args, %w[r R], name == "rm") ? bare(positionals(args)) : nil
        when "gzip", "gunzip", "bzip2", "xz", "zstd" then recursive_flag?(args, %w[r], true) ? bare(positionals(args)) : nil
        when "git" then git(args, cmd.cwd)
        when *INDEXERS then indexer(name, args, cmd.cwd)
        when /\Apython[\d.]*\z/ then args.map(&:to_s).each_cons(2).any? { |flag, value| flag == "-m" && value == "http.server" } ? bare(["."]) : nil
        end
      end

      def bare(roots)
        Plan.new(roots: roots.map(&:to_s), patterns: [], words: [], spans: [])
      end

      def rclone(words)
        verb = words.first.to_s
        return bare(words[1...-1].to_a) if %w[copy sync move check].include?(verb)

        %w[ls lsl lsf lsd tree size md5sum delete purge].include?(verb) ? bare(words.drop(1)) : nil
      end

      def positionals(args, values = [])
        found = []
        rest = args.dup
        until rest.empty?
          arg = rest.shift
          if arg.to_s == "--"
            found.concat(rest)
            break
          elsif arg.start_with?("-") && arg.length > 1
            rest.shift if values.include?(arg.to_s)
          else
            found << arg
          end
        end
        found
      end

      def options(args, names)
        found = []
        args.each_with_index do |arg, index|
          text = arg.to_s
          names.each do |name|
            if text == name && args[index + 1]
              found << { value: args[index + 1].to_s, words: [args[index + 1]], span: span(name, args[index + 1]) }
            elsif name.start_with?("--") && text.start_with?("#{name}=")
              found << { value: text.delete_prefix("#{name}="), words: [arg], span: Regexp.new(Regexp.escape(name) + "=[\"']?" + Regexp.escape(text.delete_prefix("#{name}="))+ "[\"']?") }
            elsif !name.start_with?("--") && text.start_with?(name) && text.length > name.length && !text.start_with?("--")
              found << { value: text.delete_prefix(name), words: [arg], span: span(name, text.delete_prefix(name)) }
            end
          end
        end
        found
      end

      def span(flag, value)
        Regexp.new("(?<![\\w-])#{Regexp.escape(flag)}\\s*[\"']?#{Regexp.escape(value.to_s)}[\"']?(?![^\\s;|&)])")
      end

      def recursive_flag?(args, letters, long)
        args.map(&:to_s).any? { |arg| (long && arg == "--recursive") || (!arg.start_with?("--") && arg.start_with?("-") && letters.any? { |letter| arg.include?(letter) }) }
      end

      def built(roots, found, split: nil, find: nil)
        patterns = found.flat_map { |item| split ? item[:value].split(split) : [item[:value]] }
        Plan.new(roots: roots.empty? ? ["."] : roots.map(&:to_s), patterns: patterns, words: found.flat_map { |item| item[:words] }, spans: found.map { |item| item[:span] }, find: find)
      end

      def simple(args, excludes:, values:, skip: 0, split: nil)
        built(positionals(args, values).drop(skip), options(args, excludes), split: split)
      end

      def listing(args)
        return nil unless recursive_flag?(args, %w[R], false) || args.map(&:to_s).include?("--recursive")

        simple(args, excludes: %w[-I --ignore], values: %w[-I --ignore --width --block-size])
      end

      def grep(args)
        texts = args.map(&:to_s)
        recursive = recursive_flag?(args, %w[r R], true) || texts.include?("--dereference-recursive") || texts.include?("--directories=recurse") ||
                    texts.each_cons(2).any? { |flag, value| flag == "-d" && value == "recurse" }
        return nil unless recursive

        roots = positionals(args, GREP_VALUES)
        roots = roots.drop(1) if (texts & %w[-e -f --regexp --file]).empty?
        built(roots, options(args, %w[--exclude-dir]))
      end

      def ripgrep(args)
        texts = args.map(&:to_s)
        roots = positionals(args, RG_VALUES)
        roots = roots.drop(1) if (texts & %w[-e -f --regexp --file --files]).empty?
        globs = options(args, %w[-g --glob --iglob])
        last_positive = globs.rindex { |item| !item[:value].start_with?("!") }
        negated = globs.each_with_index.filter_map do |item, index|
          next unless item[:value].start_with?("!") && (last_positive.nil? || index > last_positive)

          item.merge(value: item[:value][1..])
        end
        built(roots, negated)
      end

      def tar(args)
        texts = args.map(&:to_s)
        first = texts.first.to_s
        letters = first.start_with?("--") ? "" : first.delete_prefix("-")
        creating = letters.match?(/[cru]/) && letters.match?(/\A[A-Za-z]+\z/) || !(texts & %w[--create --append --update]).empty?
        creating ||= texts.any? { |text| text.start_with?("-") && !text.start_with?("--") && text[1..].match?(/\A[A-Za-z]*[cru][A-Za-z]*\z/) }
        return nil unless creating

        rest = args.dup
        rest.shift if !first.start_with?("-")
        rest.shift if !first.start_with?("-") && first.include?("f")
        base = nil
        roots = []
        until rest.empty?
          arg = rest.shift
          text = arg.to_s
          if %w[-C --directory].include?(text)
            base = rest.shift.to_s
          elsif text.start_with?("--directory=")
            base = text.split("=", 2).last
          elsif %w[-f --file -X --exclude-from -T --files-from --exclude].include?(text) || text.match?(/\A-[A-Za-z]*f\z/)
            rest.shift
          elsif !text.start_with?("-")
            roots << (base && !text.start_with?("/") ? File.join(base, text) : text)
          end
        end
        built(roots, options(args, %w[--exclude]))
      end

      def zip(args)
        return nil unless recursive_flag?(args, %w[r], false) || args.map(&:to_s).include?("--recurse-paths")

        texts = args.map(&:to_s)
        marker = texts.index { |text| %w[-x --exclude].include?(text) }
        excluded = marker ? args.drop(marker + 1).take_while { |arg| !arg.start_with?("-") } : []
        kept = marker ? args.take(marker) : args
        found = excluded.map { |arg| { value: arg.to_s, words: [arg], span: span("-x", arg) } }
        found += excluded.drop(1).map { |arg| { value: arg.to_s, words: [arg], span: Regexp.new("[\"']?#{Regexp.escape(arg.to_s)}[\"']?") } }
        built(positionals(kept, %w[-i -b -n -t]).drop(1), found)
      end

      def sources(list, args)
        return list if args.map(&:to_s).any? { |arg| arg.start_with?("-t") || arg.start_with?("--target-directory") }

        list.length > 1 ? list[0...-1] : list
      end

      def copy(args, letters, excludes)
        texts = args.map(&:to_s)
        return nil unless recursive_flag?(args, letters, true) || texts.include?("--archive")

        values = excludes + %w[-e --rsh -i -P -o -F -l -S --include --filter]
        built(sources(positionals(args, values), args), options(args, excludes))
      end

      def git(args, cwd)
        rest = args.dup
        base = cwd.to_s
        until rest.empty?
          text = rest.first.to_s
          if GIT_VALUES.include?(text)
            rest.shift
            value = rest.shift.to_s
            base = File.expand_path(value, base) if %w[-C --work-tree].include?(text)
          elsif text.start_with?("--work-tree=")
            base = File.expand_path(rest.shift.to_s.split("=", 2).last, base)
          elsif text.start_with?("-")
            rest.shift
          else
            break
          end
        end
        verb = rest.shift.to_s
        flags = rest.map(&:to_s).select { |arg| arg.start_with?("-") }
        wanted = case verb
                 when "add", "clean", "grep", "archive" then true
                 when "stash" then flags.any? { |flag| flag.match?(/\A-[A-Za-z]*[ua]|\A--(?:include-untracked|all)/) }
                 else false
                 end
        return nil unless wanted

        specs = positionals(rest, %w[-e -m --message])
        specs = specs.drop(1) if verb == "grep"
        specs = specs.reject { |spec| %w[push save].include?(spec.to_s) } if verb == "stash"
        left, taken = specs.partition { |spec| spec.to_s.match?(/\A:(?:!|\^|\(exclude\))/) }
        roots = taken.map { |spec| File.expand_path(spec.to_s, base) }
        everything = !(flags & %w[-A --all -u --update]).empty? && taken.empty?
        roots = [Classify::Support::Repo.find(base)&.root || base] if everything || roots.empty?
        found = left.map do |spec|
          value = spec.to_s.sub(/\A:(?:!|\^|\(exclude\))/, "")
          { value: value, words: [spec], span: Regexp.new("[\"']?#{Regexp.escape(spec.to_s)}[\"']?") }
        end
        built(roots, found)
      end

      def indexer(name, args, cwd)
        return nil if name == "ctags" && !recursive_flag?(args, %w[R], false) && !args.map(&:to_s).include?("--recurse")

        root = Classify::Support::Repo.find(cwd.to_s)&.root || cwd.to_s
        named = positionals(args, %w[--in --exclude -f -o]).map(&:to_s).map { |arg| File.expand_path(arg, cwd.to_s) }.select { |arg| File.directory?(arg) }
        built(named.empty? || name != "ctags" ? [root, *named] : named, options(args, %w[--exclude]))
      end

      def find(args)
        rest = args.dup
        while (text = rest.first.to_s).match?(/\A-(?:[HLP]|O\d|D)\z/)
          rest.shift
          rest.shift if text == "-D"
        end
        roots = []
        roots << rest.shift.to_s while rest.first && !rest.first.to_s.start_with?("-") && !%w[( ! ,].include?(rest.first.to_s)
        roots = ["."] if roots.empty?
        prunes, used = prune_tests(rest)
        negations = negated_tests(rest)
        tests = (prunes + negations)
        Plan.new(roots: roots, patterns: [], words: used + negations.map { |item| item[:word] },
                 spans: tests.map { |item| span(item[:test], item[:word]) }, find: { prunes: prunes, negations: negations, depth: depth(rest) })
      end

      def depth(expression)
        words = expression.map(&:to_s)
        return nil unless (words & FIND_ENTERING).empty?

        at = words.rindex("-maxdepth")
        at && words[at + 1].to_s.match?(/\A\d{1,3}\z/) ? words[at + 1].to_i : nil
      end

      def prune_tests(expression)
        rest = expression.dup
        rest.shift(2) while FIND_GLOBALS.include?(rest.first.to_s)
        rest.shift while %w[-xdev -mount -depth].include?(rest.first.to_s)
        grouped = rest.first.to_s == "("
        rest.shift if grouped
        found = []
        loop do
          break unless FIND_TESTS.include?(rest.first.to_s) && rest[1]

          test = rest.shift.to_s
          word = rest.shift
          found << { test: test, value: word.to_s, word: word }
          break unless grouped && %w[-o -or].include?(rest.first.to_s)

          rest.shift
        end
        return [[], []] if grouped && rest.shift.to_s != ")"
        return [[], []] unless rest.shift.to_s == "-prune" && %w[-o -or].include?(rest.first.to_s)

        [found, found.map { |item| item[:word] }]
      end

      def negated_tests(expression)
        texts = expression.map(&:to_s)
        return [] unless (texts & %w[-o -or ,]).empty?

        found = []
        expression.each_with_index do |arg, index|
          next unless %w[! -not].include?(arg.to_s) && FIND_TESTS.include?(expression[index + 1].to_s) && expression[index + 2]
          next unless (texts.take(index) & FIND_ACTIONS).empty?

          found << { test: expression[index + 1].to_s, value: expression[index + 2].to_s, word: expression[index + 2] }
        end
        found
      end

      def relatives(folder, absolute)
        bases = [absolute, Shield.physical(absolute)].uniq
        bases.product(folder.roots).filter_map do |base, root|
          head = base.end_with?("/") ? base : "#{base}/"
          root[head.length..] if folder.fold(root).start_with?(folder.fold(head))
        end.uniq
      end

      def covers?(pattern, folder, absolute)
        text = pattern.to_s.sub(%r{\A\./}, "").sub(%r{\A\*\*/}, "").sub(%r{(?:/\*\*?)+\z}, "").sub(%r{/+\z}, "")
        return false if text.empty?

        anchored = text.start_with?("/")
        text = text.sub(%r{\A/+}, "")
        flags = folder.nocase ? File::FNM_CASEFOLD : 0
        rels = relatives(folder, absolute)
        !rels.empty? && rels.all? do |rel|
          parts = rel.split("/")
          parts.each_index.any? do |index|
            File.fnmatch?(text, parts[0..index].join("/"), flags | File::FNM_PATHNAME) || (!anchored && !text.include?("/") && File.fnmatch?(text, parts[index], flags))
          end
        end
      end

      def pruned?(folder, root, absolute, find)
        flags = folder.nocase ? File::FNM_CASEFOLD : 0
        rels = relatives(folder, absolute)
        return false if rels.empty?

        rels.all? do |rel|
          printed = "#{root.to_s.chomp('/')}/#{rel}"
          find[:prunes].any? { |item| find_match?(item, printed, File.basename(rel), flags) } ||
            find[:negations].any? { |item| !item[:test].end_with?("name") && File.fnmatch?(item[:value], "#{printed}/x", flags) }
        end
      end

      def find_match?(item, printed, base, flags)
        flags |= File::FNM_CASEFOLD if item[:test].start_with?("-i")
        return File.fnmatch?(item[:value], base, flags) if item[:test].end_with?("name") && !item[:test].end_with?("wholename")

        File.fnmatch?(item[:value], printed, flags)
      end
    end
  end
end
