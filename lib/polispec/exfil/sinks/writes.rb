#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

module Polispec
  module Exfil
    module Sinks
      module Writes
        private

        def note_writes(cmd, name, args)
          redirected_writes(cmd, name)
          case name
          when "tee"
            content, sources = content_of(cmd)
            args.reject { |word| word.to_s.start_with?("-") || Classify::Support.dynamic?(word) }.each { |word| record(expand(word, cmd.cwd), content, sources) }
          when "cp", "mv", "install", "ln", "scp", "rsync" then copies(cmd, args)
          when "tar" then archive_tar(cmd, args)
          when "zip" then archive_first(cmd, args.reject { |word| word.to_s.start_with?("-") })
          when "7z", "7za", "7zr"
            positionals = args.reject { |word| word.to_s.start_with?("-") }
            archive_first(cmd, positionals.drop(1)) if %w[a u].include?(positionals.first.to_s)
          when "gzip", "bzip2", "xz", "zstd" then compress(cmd, name, args)
          when "openssl" then openssl_write(cmd, args)
          when "gpg" then gpg_write(cmd, args)
          when "dd"
            input = args.map { |word| word.to_s[/\Aif=(.+)/, 1] }.compact.first
            output = args.map { |word| word.to_s[/\Aof=(.+)/, 1] }.compact.first
            record(expand(output, cmd.cwd), [], [expand(input, cmd.cwd)]) if input && output
          end
        end

        def record(target, parts, sources, mode_from = nil)
          return if Classify::Support.discard?(target) || (parts.empty? && sources.empty?)

          @writes << Write.new(target: target, parts: parts, sources: sources, mode_from: mode_from)
        end

        def redirected_writes(cmd, name)
          return if NETWORK_PROGRAMS.include?(name)

          targets = cmd.redirects.select(&:write?).map(&:target).reject do |target|
            shown = target.to_s
            shown.match?(/\A(?:\d+|-)\z/) || shown.match?(%r{\A/dev/(?!shm/)}) || Classify::Support.dynamic?(target)
          end
          return if targets.empty?

          content, sources = content_of(cmd)
          targets.each { |target| record(expand(target, cmd.cwd), content, sources) }
        end

        def content_of(cmd)
          content = []
          sources = []
          stages = cmd.piped_in? ? cmd.upstream + [cmd] : [cmd]
          stages.each do |stage|
            stage.redirects.each do |redirect|
              case redirect.op
              when "<<", "<<-" then content << text(redirect.body.to_s)
              when "<<<" then content << text(redirect.target.to_s)
              when "<", "<>" then sources << expand(redirect.target, stage.cwd) unless Classify::Support.dynamic?(redirect.target)
              end
            end
            next if stage.argv.empty?

            if %w[echo printf].include?(stage.name)
              content << text(literal(stage.args).join(" "))
              sources.concat(substitution_parts(stage.args, stage.cwd).map(&:value))
            elsif stage.name != "tee"
              sources.concat(operands(stage.args, stage.cwd))
            end
          end
          [content, sources.uniq]
        end

        def copies(cmd, args)
          positionals, values = options(args, %w[-t --target-directory -S --suffix -m --mode -o --owner -g --group -e --rsh --exclude --include -P -i -F -J -l -c])
          return if positionals.any? { |word| remote?(word) }

          directory = values_of(values, "-t", "--target-directory").first
          target = directory || positionals.pop
          return unless target && !Classify::Support.dynamic?(target)

          base = expand(target, cmd.cwd)
          into = !directory.nil? || target.to_s.end_with?("/") || File.directory?(base)
          positionals.reject { |word| Classify::Support.dynamic?(word) }.each do |word|
            origin = expand(word, cmd.cwd)
            landing = into ? File.join(base, File.basename(origin)) : base
            record(landing, [], [origin], origin)
          end
        end

        def archive_tar(cmd, args)
          words = args.map(&:to_s)
          clusters = words.each_with_index.select { |word, at| word.match?(/\A-[A-Za-z]+\z/) || (at.zero? && word.match?(/\A[A-Za-z]+\z/)) }
          letters = clusters.map(&:first).join
          return unless letters.match?(/[cru]/) || words.include?("--create")

          at = clusters.find { |word, _| word.include?("f") }
          output = at ? words[at[1] + 1] : words.map { |word| word[/\A--file=(.+)\z/, 1] }.compact.first
          return unless output && output != "-"

          skip = [at && at[1], at && at[1] + 1].compact
          rest = args.each_with_index.reject { |word, index| skip.include?(index) || word.to_s.start_with?("-") || clusters.map(&:last).include?(index) }.map(&:first)
          record(expand(output, cmd.cwd), [], operands(rest, cmd.cwd))
        end

        def archive_first(cmd, positionals)
          output = positionals.first
          return unless output && !Classify::Support.dynamic?(output) && output.to_s != "-"

          target = expand(output, cmd.cwd)
          target += ".zip" if cmd.name == "zip" && File.extname(target).empty?
          record(target, [], operands(positionals.drop(1), cmd.cwd))
        end

        def compress(cmd, name, args)
          return if args.any? { |word| word.to_s == "--stdout" || word.to_s.match?(/\A-[a-z]*[cd]/) }

          suffix = { "gzip" => ".gz", "bzip2" => ".bz2", "xz" => ".xz", "zstd" => ".zst" }.fetch(name)
          operands(args, cmd.cwd).each { |path| record("#{path}#{suffix}", [], [path], path) }
        end

        def openssl_write(cmd, args)
          _, values = options(args.drop(1), %w[-in -out -k -pass -K -iv -md -S -iter -inkey -recip])
          output = values_of(values, "-out").first
          return unless output

          content, sources = content_of(cmd)
          input = values_of(values, "-in").first
          sources = [expand(input, cmd.cwd)] if input
          record(expand(output, cmd.cwd), content.reject { |part| part.value.empty? }, sources)
        end

        def gpg_write(cmd, args)
          positionals, values = options(args, %w[-o --output -r --recipient -u --local-user --passphrase --passphrase-file --cipher-algo])
          output = values_of(values, "-o", "--output").first
          encrypting = values.any? { |flag, _, _| flag.match?(/\A(?:-[a-z]*[ces]|--encrypt|--symmetric|--sign)\z/) }
          sources = operands(positionals, cmd.cwd)
          output ||= "#{sources.first}.gpg" if encrypting && sources.first
          return unless output && output != "-"

          content, piped = content_of(cmd)
          record(expand(output, cmd.cwd), content, (sources + piped).uniq)
        end
      end
    end
  end
end
