#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

module Polispec
  module Exfil
    module Sinks
      module Services
        private

        def cloud(cmd, name, args, line, via)
          positionals = literal(args).reject { |word| word.start_with?("-") }
          files = operand_parts(args, cmd.cwd)
          parts, clear = payload_of(cmd, line)
          reading = files.empty? && positionals.first(3).any? { |word| word.match?(CLOUD_READ) }
          clear = false if (positionals.first(3) & CLOUD_BUILD).any?
          add(name, [], parts + files, clear, quiet: reading, destination: "#{name} cloud", via: via)
        end

        def forge(cmd, name, args, line, via)
          positionals = literal(args).reject { |word| word.start_with?("-") }
          area, verb = positionals[0], positionals[1]
          return unless area

          writing = if area == "api"
                      method = args.each_cons(2).find { |flag, _| %w[-X --method].include?(flag.to_s) }
                      method ? method[1].to_s.upcase != "GET" : args.any? { |word| word.to_s.match?(/\A(?:-f|-F|--field|--raw-field|--input)(?:=|\z)/) }
                    else
                      !FORGE_READ.include?(verb.to_s) && !%w[search status browse version help].include?(area)
                    end
          parts, clear = payload_of(cmd, line)
          args.each_with_index do |word, at|
            shown = word.to_s
            value = if %w[--body-file --notes-file --input].include?(shown) || (shown == "-F" && area != "api")
                      args[at + 1].to_s
                    elsif (inline = shown[/\A(?:--body-file|--notes-file|--input)=(.+)\z/, 1])
                      inline
                    else
                      shown[/\A[^=]+=@(.+)\z/, 1] || (args[at - 1].to_s.match?(/\A(?:-F|--field)\z/) ? shown[/\A[^=]+=@(.+)\z/, 1] : nil)
                    end
            parts << file_part(value, cmd.cwd) if value && !value.empty? && value != "-"
          end
          parts.concat(operand_parts(args, cmd.cwd).select { |part| part.type == :file }) if %w[gist release].include?(area)
          add(name, [name == "glab" ? "gitlab.com" : "github.com"], parts, clear, quiet: !writing, via: via)
        end

        def git(cmd, args, line, via)
          words = args.dup
          dir = cmd.cwd
          routes = []
          plain = true
          until words.empty? || !words.first.to_s.start_with?("-")
            option = words.shift.to_s
            if option == "-C"
              dir = expand(words.shift.to_s, dir)
              next
            end
            plain = false unless %w[--no-pager --no-optional-locks --literal-pathspecs].include?(option)
            if %w[-c --git-dir --work-tree --namespace --config-env --exec-path].include?(option)
              value = words.shift.to_s
              routes.concat(git_routes(value)) if option == "-c"
            end
          end
          verb = words.shift.to_s
          carrying(routes) { git_verb(cmd, verb, dir, words, line, via, plain) }
        end

        def git_verb(cmd, verb, dir, words, line, via, plain)
          case verb
          when "push" then git_push(cmd, dir, words, via, plain)
          when "commit", "tag" then git_message(cmd, dir, words, line, via)
          when "fetch", "pull", "clone"
            urls = literal(words).grep(%r{://|\A[^/\s]+@[^/\s]+:})
            add("git #{verb}", urls.map { |url| Sinks.host_of(url) }, [text(literal(words).join("\n"))], true, quiet: true,
                destination: urls.empty? ? "a git remote" : nil, via: via)
          end
        end

        def git_push(cmd, dir, words, via, plain)
          positionals, values = options(words, %w[-o --push-option --repo --receive-pack --exec])
          return if flag?(values, "--dry-run", "-n")

          remote = values_of(values, "--repo").first || positionals.first
          refs = positionals.drop(1)
          url = remote && Classify::Support.dynamic?(remote) ? nil : Visibility.remote_url(dir, remote && remote.to_s)
          return if url && url.start_with?("/", ".", "file://", "~")

          spec = { "dir" => dir, "remote" => (remote || Visibility.remote_name(dir, nil)).to_s, "refs" => literal(refs),
                   "all" => flag?(values, "--all", "--branches", "--mirror"), "tags" => flag?(values, "--tags", "--mirror") }
          clear = words.none? { |word| Classify::Support.dynamic?(word) }
          named = remote && remote.to_s
          complete = plain && clear && !via && !@unsettled && values_of(values, "--repo").empty? &&
                     PushCheck.covered?(cmd, dir, named: named, refs: literal(refs), values: values, url: url)
          add("git push", [url && Sinks.host_of(url)], [Part.new(type: :git, value: spec), text(literal(words).join("\n"))], clear,
              destination: url ? nil : "an unresolved remote", via: via, complete: complete)
        end

        def git_message(cmd, dir, words, line, via)
          parts = []
          clear = true
          rest = words.dup
          until rest.empty?
            word = rest.shift
            shown = word.to_s
            if shown == "-m" || shown == "--message" || shown.match?(/\A-[a-ln-z]*m\z/)
              value = rest.shift
              clear = false if Classify::Support.dynamic?(value)
              parts << text(value)
              parts.concat(substitution_parts([value].compact, cmd.cwd))
            elsif (inline = shown[/\A(?:--message=|-m)(.+)\z/m, 1])
              clear = false if Classify::Support.dynamic?(word)
              parts << text(inline)
            elsif shown == "-F" || shown == "--file"
              value = rest.shift.to_s
              if value == "-"
                more, ok = input_parts(cmd, line)
                parts.concat(more)
                clear &&= ok
              else
                parts << file_part(value, dir)
              end
            elsif (inline = shown[/\A--file=(.+)\z/, 1])
              parts << file_part(inline, dir)
            end
          end
          return if parts.empty?

          url = Visibility.remote_url(dir, nil)
          return unless url && !url.start_with?("/", ".", "file://", "~")

          add("git commit message", [Sinks.host_of(url)], parts, clear, gate: -> { Visibility.public?(url) }, via: via)
        end

        def package(cmd, name, args, line, via)
          positionals = literal(args).reject { |word| word.start_with?("-") }
          verb = positionals.first.to_s
          publishing = %w[publish push upload].include?(verb) || (verb == "compose" && positionals.include?("push")) || (verb == "buildx" && literal(args).include?("--push"))
          if publishing
            files = operand_parts(args, cmd.cwd).reject { |part| part.type == :dir }
            clear = !files.empty? && args.none? { |word| Classify::Support.dynamic?(word) }
            registry = literal(args).each_cons(2).find { |flag, _| %w[--registry --repository-url --index-url --publish-url].include?(flag) }
            proxies = literal(args).each_cons(2).select { |flag, _| %w[--proxy --https-proxy].include?(flag) }.map { |_, value| through(value) }
            proxies.concat(literal(args).map { |word| word[/\A--(?:https-)?proxy=(.+)\z/, 1] }.compact.map { |value| through(value) })
            add("#{name} #{verb}", [registry && Sinks.host_of(registry[1])], [text(literal(args).join("\n"))] + files, clear, destination: registry ? nil : "the #{name} registry", via: via, reroute: proxies)
          elsif %w[install add i ci pull].include?(verb)
            add("#{name} #{verb}", [], [text(literal(args).join("\n"))], true, quiet: true, destination: "the #{name} registry", via: via)
          end
        end

        def hub(cmd, args, line, via)
          positionals = literal(args).reject { |word| word.start_with?("-") }
          return unless (positionals.first(2) & %w[upload upload-large-folder]).any?

          parts, clear = payload_of(cmd, line, stdin: false)
          add("huggingface upload", [], parts + operand_parts(args, cmd.cwd), clear, destination: "the Hugging Face hub", via: via)
        end

        def database(cmd, name, args, line, via)
          with_value = %w[-h --host -p --port -U --username -d --dbname -c --command -f --file -e --execute -u --user -a -n --eval --uri -P -D --database --password -v --set -o --output]
          positionals, values = options(args, with_value)
          address = values_of(values, "-h", "--host").first
          urls = (literal(positionals) + values_of(values, "-u", "-d", "--uri", "--dbname")).grep(%r{://|\bhost=})
          address ||= urls.map { |url| url[/\bhost=(\S+)/, 1] || Sinks.host_of(url) }.compact.first
          return unless address && !address.start_with?("/")

          parts = [text(literal(args).join("\n"))]
          parts.concat(values_of(values, "-c", "--command", "-e", "--execute", "--eval").map { |value| text(value) })
          parts.concat(values_of(values, "-f", "--file").map { |value| file_part(value, cmd.cwd) }) unless name == "redis-cli"
          more, clear = input_parts(cmd, line)
          clear &&= args.none? { |word| Classify::Support.dynamic?(word) }
          routes = args.map(&:to_s).join(" ").scan(/\bhostaddr=([^\s'\"]+)/).flatten.map { |value| [value, value] }
          add(name, [address], parts + more, clear, via: via, reroute: routes)
        end

        def clipboard(cmd, name, args, line, via)
          shown = literal(args)
          return if name == "xclip" && shown.any? { |word| %w[-o -out].include?(word) }
          return if name == "xsel" && shown.any? { |word| %w[-o --output].include?(word) }

          parts, clear = payload_of(cmd, line)
          add("clipboard", [], parts + operand_parts(args, cmd.cwd), clear, destination: "the clipboard", via: via)
        end
      end
    end
  end
end
