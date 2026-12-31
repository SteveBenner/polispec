#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

module Polispec
  module Exfil
    module Sinks
      module Runners
        private

        def password_wrapper(cmd, line, depth, via)
          rest = cmd.args.dup
          secret = cmd.env.to_h["SSHPASS"].to_s
          until rest.empty? || !rest.first.to_s.start_with?("-")
            word = rest.shift.to_s
            letter = word[1]
            next unless %w[p f d P].include?(letter)

            value = word.length > 2 ? word[2..-1] : rest.shift.to_s
            secret = value if letter == "p"
            read(value, cmd.cwd) if letter == "f"
          end
          return if rest.empty?

          inner = cmd.dup
          inner.argv = rest
          carrying([[nil, secret]]) { perform(inner, line, depth, via) }
        end

        def scheduled(cmd, name, args, depth, via)
          shown = literal(args)
          return if depth >= MAX_DEPTH || (name == "crontab" && shown.any? { |word| %w[-l -r -e].include?(word) })

          texts = []
          file = name == "crontab" ? shown.find { |word| !word.start_with?("-") } : shown.each_cons(2).find { |flag, _| flag == "-f" }&.last
          body = file && read_script(expand(file, cmd.cwd))
          texts << body if body
          cmd.redirects.each { |redirect| texts << (redirect.op == "<<<" ? redirect.target.to_s : redirect.body.to_s) if redirect.here? }
          cmd.upstream.each { |stage| texts << literal(stage.args).join(" ") if !stage.argv.empty? && %w[echo printf].include?(stage.name) }
          texts.each do |content|
            content = content.gsub(/^[ \t]*(?:@\w+|(?:[\d*\/,\-]+[ \t]+){5})[ \t]*/, "") if name == "crontab"
            nested(content, cmd.cwd, depth, via ? "#{via}: #{name}" : name)
          end
        end

        def nested(content, cwd, depth, via)
          Classify::Shell.parse(content, cwd).commands.each { |inner| command(inner, content, depth + 1, via) }
        end

        def read_script(path)
          return nil unless File.file?(path) && File.size(path) <= SCRIPT_LIMIT

          body = File.binread(path)
          body.include?("\0") ? nil : body.force_encoding(Encoding::UTF_8).scrub("?")
        rescue SystemCallError
          nil
        end

        def script_file(cmd, operand, args, line, depth, via, direct: false)
          return if operand.nil? || depth >= MAX_DEPTH

          path = expand(operand, cmd.cwd)
          body = read_script(path)
          return unless body

          head = body.lines.first.to_s
          shellish = direct ? head.match?(Classify::Shell::SHELL_SHEBANG) || path.end_with?(".sh", ".bash") : true
          if shellish
            nested(body, cmd.cwd, depth, via ? "#{via}: script" : "script")
          elsif head.start_with?("#!") || path.match?(/\.(?:py|rb|js|mjs|cjs|ts|pl|php|ps1)\z/)
            program(cmd, "script", body, args, line, via)
          end
        end

        def interpreter(cmd, name, args, line, via)
          code_flags = INTERPRETERS.fetch(name)
          codes = []
          file = nil
          rest = args.dup
          until rest.empty?
            word = rest.shift
            shown = word.to_s
            if code_flags.include?(shown)
              codes << rest.shift.to_s
            elsif name == "python" && (flags = shown[/\A-[BbdEhiIOPqsSuv]*m/])
              module_name = shown.length > flags.length ? shown[flags.length..-1] : rest.shift.to_s
              return python_module(cmd, module_name, rest, line, via)
            elsif shown == "-m"
              return
            elsif shown != "-" && !shown.start_with?("-")
              file = shown if codes.empty?
              break
            end
          end
          fed = []
          fed, = input_parts(cmd, line) if codes.empty? && file.nil?
          codes.concat(fed.select { |part| part.type == :text }.map(&:value))
          body = file ? read_script(expand(file, cmd.cwd)) : nil
          program(cmd, "#{name} inline", codes.join("\n"), args, line, via) unless codes.empty?
          program(cmd, "script", body, args, line, via) if body
        end

        def python_module(cmd, module_name, args, line, via)
          case module_name
          when "twine" then package(cmd, "twine", args, line, via)
          when "pip" then package(cmd, "pip", args, line, via)
          when "awscli" then cloud(cmd, "aws", args, line, via)
          when "gsutil", "s3cmd" then cloud(cmd, module_name, args, line, via)
          when "httpie" then httpie(cmd, "http", args, line, via)
          when "wormhole" then handoff(cmd, "wormhole", args, line, via)
          when "smtplib", "ftplib" then simple(cmd, "python #{module_name}", [literal(args).find { |word| !word.start_with?("-") } || "localhost"], line, via)
          when "http.server" then serve(cmd, args, via)
          end
        end

        def serve(cmd, args, via)
          _, values = options(args, %w[-b --bind -d --directory -p --protocol])
          bind = values_of(values, "-b", "--bind").last.to_s
          root = expand(values_of(values, "-d", "--directory").last || ".", cmd.cwd)
          local = Sinks.loopback?(bind) && !%w[0.0.0.0 ::].include?(bind)
          add("python http.server", local ? [bind] : [], [Part.new(type: :dir, value: root)], true, destination: "whoever connects", via: via)
        end

        def container(cmd, name, args, line, depth, via)
          rest = args.dup
          rest.shift if rest.first.to_s == "container"
          return package(cmd, name, args, line, via) unless rest.first.to_s == "run"

          rest.shift
          values = container_values(rest)
          image = rest.shift.to_s
          return if image.empty? || values.any? { |flag, value| %w[--network --net].include?(flag) && value == "none" }

          program = values.select { |flag, _| flag == "--entrypoint" }.map(&:last).last
          base = image.split("@").first.to_s.split("/").last.to_s.split(":").first.to_s
          program ||= IMAGE_PROGRAMS.include?(base) && !IMAGE_PROGRAMS.include?(rest.first.to_s) ? base : rest.shift
          return if program.to_s.empty?

          values.each { |flag, value| read(value, cmd.cwd) if flag == "--env-file" }
          opaque = values.any? { |flag, _| %w[-v --volume --mount --env-file --volumes-from].include?(flag) }
          contained(cmd, [program] + rest, container_routes(values), line, depth, via ? "#{via}: #{name} run" : "#{name} run", opaque)
        end

        def container_values(rest)
          values = []
          while rest.first.to_s.start_with?("-")
            flag, inline = rest.shift.to_s.split("=", 2)
            if flag.length > 2 && !flag.start_with?("--") && CONTAINER_VALUE.include?(flag[0, 2])
              values << [flag[0, 2], inline ? "#{flag[2..-1]}=#{inline}" : flag[2..-1]]
            elsif inline
              values << [flag, inline]
            elsif CONTAINER_VALUE.include?(flag)
              values << [flag, rest.shift.to_s]
            elsif flag.match?(/\A-[A-Za-z]{2,}\z/) && CONTAINER_VALUE.include?("-#{flag[-1]}")
              values << ["-#{flag[-1]}", rest.shift.to_s]
            end
          end
          values
        end

        def contained(cmd, argv, routes, line, depth, via, opaque)
          inner = cmd.dup
          inner.argv = argv
          sends = @sends.length
          writes = @writes.length
          carrying(routes) do
            name = inner.name.match?(/\Apython(?:\d(?:\.\d+)?)?\z/) ? "python" : inner.name
            script = SHELL_RUNNERS.include?(name) ? inner.args.map(&:to_s).each_cons(2).find { |flag, _| flag.match?(/\A-[a-z]*c\z/) } : nil
            script ? nested(script.last, cmd.cwd, depth, via) : route(inner, name, inner.args, line, depth, via)
          end
          @writes.slice!(writes..-1)
          @sends.drop(sends).each { |item| item.inspectable = false } if opaque
        end

        def cluster(cmd, args, line, via)
          split = args.map(&:to_s).index("--")
          positionals, values = options(split ? args.take(split) : args, CLUSTER_VALUE)
          verb = positionals.shift.to_s
          hosts = values_of(values, "-s", "--server").map { |value| Sinks.host_of(value) }
          tokens = values_of(values, "--token").map { |value| text(value) }
          destination = hosts.empty? ? "the cluster" : nil
          case verb
          when "create", "apply", "replace", "patch", "run", "set", "annotate", "label"
            return if values_of(values, "--dry-run").include?("client") || args.any? { |arg| arg.to_s == "--dry-run=client" }

            named = args.map(&:to_s).each_cons(2).select { |flag, _| %w[-f --filename --from-file --from-env-file].include?(flag) }.map(&:last)
            named += args.map(&:to_s).filter_map { |arg| arg[/\A--(?:filename|from-file|from-env-file)=(?:[^=]+=)?(.+)\z/, 1] }
            files = named.reject { |item| item == "-" || item.include?("://") }.map { |item| file_part(item[/\A[^=]+=(.+)\z/, 1] || item, cmd.cwd) }
            parts, clear = payload_of(cmd, line, stdin: named.include?("-"))
            add("kubectl #{verb}", hosts, parts + files + tokens, clear, destination: destination, via: via)
          when "cp"
            origin, target = positionals[0], positionals[1]
            return unless origin && target.to_s.include?(":") && !origin.to_s.include?(":")

            parts = [text(literal(positionals).join("\n")), file_part(origin, cmd.cwd)] + substitution_parts([origin], cmd.cwd)
            add("kubectl cp", hosts, parts + tokens, !Classify::Support.dynamic?(origin), destination: destination, via: via)
          when "exec"
            words = split ? args.drop(split + 1) : positionals.drop(1)
            fed = cmd.piped_in? || cmd.redirects.any? { |redirect| redirect.read? || redirect.here? }
            return if words.empty? && !fed

            parts, clear = input_parts(cmd, line)
            clear &&= words.none? { |word| Classify::Support.dynamic?(word) || word.to_s.match?(/\$[({A-Za-z_]/) }
            parts = [text(literal(words).join(" "))] + substitution_parts(words, cmd.cwd) + parts + tokens
            add("kubectl exec", hosts, parts, clear, destination: destination, via: via)
          end
        end

        def program(cmd, label, code, args, line, via)
          quoted = code.scan(CODE_PATH).map { |single, double| single || double }
          files = quoted.reject { |item| item.include?("://") }.map { |item| expand(item, cmd.cwd) }.select { |path| File.file?(path) }.uniq.first(16)
          files.each { |path| read(path, cmd.cwd) } if label.end_with?("inline")
          return unless code.match?(NETWORK_CODE)

          hosts = code.scan(URL_IN_TEXT).flatten.map { |authority| Sinks.host_of("x://#{authority}") }
          parts = [text(code), text(literal(args).join("\n")), text(cmd.env.to_h.values.map(&:to_s).join("\n"))]
          parts.concat(files.map { |path| Part.new(type: :file, value: path) })
          more, clear = input_parts(cmd, line)
          clear &&= !code.match?(RUNTIME_DATA) && args.none? { |word| Classify::Support.dynamic?(word) }
          add(label, hosts, parts + more, clear, destination: hosts.empty? ? "a host the code chooses" : nil, via: via)
        end
      end
    end
  end
end
