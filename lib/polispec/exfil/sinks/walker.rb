#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "routing"
require_relative "web"
require_relative "network"
require_relative "../../shield"
require_relative "push_check"
require_relative "services"
require_relative "runners"
require_relative "writes"

module Polispec
  module Exfil
    module Sinks
      class Walker
        include Routing
        include Web
        include Network
        include Services
        include Runners
        include Writes

        def initialize(cwd, trusted)
          @cwd = cwd.to_s.empty? ? Dir.pwd : cwd.to_s
          @trusted = trusted
          @sends = []
          @writes = []
          @reads = []
          @extra = []
          @unsettled = false
        end

        def run(calls)
          Array(calls).each { |tool, data| call(tool.to_s, data) }
          Analysis.new(sends: @sends, writes: @writes, reads: @reads.uniq)
        end

        private

        def call(tool, data)
          name = tool.downcase
          input = data.is_a?(Hash) ? data.each_with_object({}) { |(key, value), memo| memo[key.to_s] = value } : { "command" => data.to_s }
          if Classify::Support::BASH_TOOLS.include?(name) || name == "monitor"
            shell(input)
          elsif Classify::Tool::WRITE_TOOLS.include?(name) || Classify::Tool::PATCH_TOOLS.include?(name)
            @unsettled = true
            tool_write(input)
          elsif Exfil::LOCAL_READ_TOOLS.include?(name)
            Classify::Tool.read_paths(input).each { |path| read(path, @cwd) }
          elsif Exfil::FETCH_TOOLS.include?(name)
            fetch(tool, input)
          elsif Exfil::SEARCH_WEB_TOOLS.include?(name)
            add(tool, [], [text(strings(input).join("\n"))], true, quiet: true, destination: "web search")
          elsif name.start_with?("mcp__")
            mcp(tool, input)
          elsif Exfil::PUBLISH_TOOLS.include?(name) || (%w[agent task].include?(name) && input["isolation"].to_s == "remote") || (name == "sendmessage" && input["to"].to_s.start_with?("bridge:"))
            add(tool, [], [text(strings(input).join("\n"))] + named_files(input), true, destination: tool)
          end
        end

        def text(value)
          Part.new(type: :text, value: value.to_s)
        end

        def expand(word, cwd)
          Classify::Support.expand(Classify::Support.unproc(word.to_s, cwd), cwd)
        end

        def file_part(word, cwd)
          path = expand(word, cwd)
          Part.new(type: File.directory?(path) ? :dir : :file, value: path)
        end

        def read(word, cwd)
          return if word.to_s.empty? || word.to_s == "-" || Classify::Support.dynamic?(word)

          path = expand(word, cwd)
          return if Classify::Support.discard?(path)

          if path.match?(/[*?\[]/) && !File.exist?(path) && !Shield.sealed_reach?(path)
            Dir.glob(path).first(MAX_GLOB).each { |hit| @reads << hit }
          else
            @reads << path
          end
        end

        def strings(value, found = [])
          return found if found.length >= MAX_STRINGS

          case value
          when String then found << value
          when Array then value.each { |item| strings(item, found) }
          when Hash then value.each { |key, item| found << key.to_s unless item.is_a?(String); strings(item, found) }
          else found << value.to_s unless value.nil?
          end
          found
        end

        def named_files(value, key = "", found = [])
          case value
          when Hash then value.each { |name, item| named_files(item, name.to_s, found) }
          when Array then value.each { |item| named_files(item, key, found) }
          when String
            if value.length <= 1024 && !value.include?("\n") && (value.start_with?("/", "~") || key.match?(/path|file|attach|upload|source/i))
              path = expand(value, @cwd)
              found << Part.new(type: :file, value: path) if File.file?(path)
            end
          end
          found.first(64)
        end

        def add(route, hosts, parts, inspectable, quiet: false, destination: nil, gate: nil, via: nil, reroute: [], complete: false)
          names = hosts.compact.map(&:to_s).reject(&:empty?)
          extra = @extra + reroute.compact
          through = extra.map(&:first).compact.map(&:to_s).reject(&:empty?)
          trusted = !names.empty? && (names + through).all? { |host| Sinks.loopback?(host) || Sinks.trusted_host?(host, @trusted) }
          carried = extra.map(&:last).reject { |value| value.to_s.empty? }.uniq.map { |value| text(value) }
          @sends << Send.new(route: via ? "#{via}: #{route}" : route, destination: destination || Sinks.display_host(names.first), hosts: names + through,
                             parts: parts + carried, inspectable: inspectable, trusted: trusted, quiet: quiet, gate: gate, complete: complete)
        end

        def carrying(extra)
          held = @extra
          @extra = held + extra.compact
          yield
        ensure
          @extra = held
        end

        def tool_write(input)
          path = Classify::Tool::PATH_KEYS.map { |key| input[key] }.find { |value| value.is_a?(String) && !value.empty? }
          content = Classify::Support.write_strings(input)
          return unless path && !content.empty?

          @writes << Write.new(target: expand(path, @cwd), parts: [text(content.join("\n"))], sources: [])
        end

        def fetch(tool, input)
          url = (input["url"] || input["uri"]).to_s.strip
          if (match = Classify::Tool::FILE_URL.match(url))
            return read(Classify::Tool.percent_decoded(match[1]), @cwd)
          end

          quiet = url.bytesize <= QUIET_URL && !Sinks.userinfo?(url)
          add(tool, [Sinks.host_of(url)], [text(url)], true, quiet: quiet)
        end

        def mcp(tool, input)
          _, server, *rest = tool.split("__")
          operation = rest.last.to_s.downcase
          quiet = operation.match?(/\A(?:get|list|read|search|find|show|describe|status)(?![a-z])/) && JSON.generate(input).bytesize <= QUIET_ARGS
          add("mcp #{server}", [], [text(strings(input).join("\n"))] + named_files(input), true, quiet: quiet, destination: "the #{server} server")
        end

        def shell(input)
          line = Classify::Support.command_text("bash", input).to_s
          return if line.strip.empty?

          cwd = [input["workdir"], input["cwd"]].find { |value| value.is_a?(String) && !value.empty? }
          cwd = cwd ? expand(cwd, @cwd) : @cwd
          script = Classify::Shell.parse(line, cwd)
          before = @sends.length
          carrying(assigned_routes(line)) do
            @unsettled ||= script.opaque || !script.unparsed.empty?
            script.commands.each do |cmd|
              command(cmd, line, 0, nil)
              @unsettled ||= !PushCheck.inert?(cmd)
            end
            Array(script.sourced).each { |path| read(path, cwd) }
            next unless @sends.length == before && (script.opaque || !script.unparsed.empty?) && line.match?(SEND_HINT)

            add("shell", line.scan(URL_IN_TEXT).flatten.map { |authority| Sinks.host_of("x://#{authority}") }, [text(line)], false)
          end
        end

        def command(cmd, line, depth, via)
          before = @sends.length
          perform(cmd, line, depth, via)
          @sends.drop(before).each { |item| item.inspectable = false } if cmd.recursive
        end

        def perform(cmd, line, depth, via)
          words = cmd.argv
          return password_wrapper(cmd, line, depth, via) if !words.empty? && cmd.name == "sshpass"

          if !words.empty? && cmd.name == "systemd-run"
            rest = words.drop(1).drop_while { |word| word.to_s.start_with?("-") }
            cmd = cmd.dup
            cmd.argv = rest
            words = rest
            via ||= "systemd-run"
          end
          note_reads(cmd)
          dev_socket(cmd, line, via)
          return if words.empty?

          name = cmd.name
          name = "python" if name.match?(/\Apython(?:\d(?:\.\d+)?)?\z/)
          args = cmd.args
          note_writes(cmd, name, args)
          sends = @sends.length
          route(cmd, name, args, line, depth, via)
          @sends.slice!(sends..-1) if cmd.offline
        end

        def note_reads(cmd)
          found = []
          family = Classify::Registry.family("secrets")
          found.concat(Array(family.candidates(cmd))) if family && !cmd.argv.empty?
          found.concat(cmd.redirects.select(&:read?).map(&:target))
          found.concat(Array(cmd.reads))
          found.each { |path| read(path, cmd.cwd) }
        rescue StandardError => error
          Exfil.note("exfil_check_failed", "what a command reads could not be listed (#{error.class})")
        end

        def dev_socket(cmd, line, via)
          cmd.redirects.each do |redirect|
            match = %r{\A/dev/(tcp|udp)/([^/]+)/}.match(redirect.target.to_s)
            next unless match

            parts, clear = payload_of(cmd, line)
            add("/dev/#{match[1]}", [match[2]], parts, clear, via: via)
          end
        end

        def literal(words)
          words.reject { |word| Classify::Support.dynamic?(word) }.map(&:to_s)
        end

        def operands(words, cwd)
          literal(words).reject { |word| word.empty? || word.start_with?("-") || word.bytesize > 4096 }.map { |word| word.sub(/\A[A-Za-z_\-]+=/, "") }
                        .map { |word| expand(word, cwd) }.select { |path| File.exist?(path) && !Classify::Support.discard?(path) }
        end

        def operand_parts(words, cwd)
          operands(words, cwd).map { |path| Part.new(type: File.directory?(path) ? :dir : :file, value: path) }
        end

        def redirect_parts(cmd)
          parts = []
          clear = true
          cmd.redirects.each do |redirect|
            case redirect.op
            when "<", "<>"
              if Classify::Support.dynamic?(redirect.target)
                clear = false
              elsif !redirect.target.to_s.start_with?("/dev/")
                parts << file_part(redirect.target, cmd.cwd)
              end
            when "<<", "<<-"
              parts << text(redirect.body.to_s)
              clear = false if redirect.body.to_s.match?(/\$[({A-Za-z_]/)
            when "<<<"
              clear = false if Classify::Support.dynamic?(redirect.target)
              parts << text(redirect.target.to_s)
            end
          end
          [parts, clear]
        end

        def stage_parts(stage)
          parts, clear = redirect_parts(stage)
          return [parts, clear] if stage.argv.empty?

          name = stage.name
          args = stage.args
          clear = false if args.any? { |word| Classify::Support.dynamic?(word) }
          parts << text(literal(args).join(" "))
          parts.concat(substitution_parts(args, stage.cwd))
          if PASSERS.include?(name)
            parts.concat(operand_parts(args, stage.cwd))
          elsif !%w[echo printf].include?(name)
            clear = false
          end
          [parts, clear]
        end

        def substitution_parts(words, cwd)
          words.select { |word| Classify::Support.dynamic?(word) }.flat_map do |word|
            word.to_s.scan(/\$\(([^()]*)\)|`([^`]*)`/).flat_map do |dollar, tick|
              inner = (dollar || tick).to_s.strip
              next [] if inner.empty?
              next [file_part(inner[1..-1].strip, cwd)] if inner.start_with?("<")

              Classify::Shell.parse(inner, cwd).commands.reject { |cmd| cmd.argv.empty? || !PASSERS.include?(cmd.name) }.flat_map { |cmd| operand_parts(cmd.args, cmd.cwd) }
            end
          end
        end

        def input_parts(cmd, line)
          parts, clear = redirect_parts(cmd)
          if cmd.piped_in?
            cmd.upstream.each do |stage|
              more, ok = stage_parts(stage)
              parts.concat(more)
              clear &&= ok
            end
          end
          clear = false if line.match?(ENV_DUMP)
          [parts, clear]
        end

        def payload_of(cmd, line, stdin: true)
          args = cmd.argv.empty? ? [] : cmd.args
          parts = [text(literal(args).join("\n"))] + substitution_parts(args, cmd.cwd)
          clear = args.none? { |word| Classify::Support.dynamic?(word) }
          if stdin || cmd.xargs
            more, ok = input_parts(cmd, line)
            parts.concat(more)
            clear &&= ok
          end
          clear = false if cmd.xargs
          [parts, clear]
        end

        def options(args, with_value)
          positionals = []
          values = []
          rest = args.dup
          until rest.empty?
            word = rest.shift
            shown = word.to_s
            if shown == "--"
              positionals.concat(rest)
              break
            elsif shown.start_with?("--") && shown.include?("=")
              flag, value = shown.split("=", 2)
              values << [flag, value, Classify::Support.dynamic?(word)]
            elsif with_value.include?(shown)
              value = rest.shift
              values << [shown, value.to_s, Classify::Support.dynamic?(value)]
            elsif shown.length > 2 && shown.start_with?("-") && !shown.start_with?("--") && with_value.include?(shown[0, 2])
              values << [shown[0, 2], shown[2..-1], Classify::Support.dynamic?(word)]
            elsif shown.start_with?("-") && shown.length > 1
              values << [shown, nil, false]
            else
              positionals << word
            end
          end
          [positionals, values]
        end

        def values_of(values, *flags)
          values.select { |flag, value, _| flags.include?(flag) && value }.map { |_, value, _| value }
        end

        def flag?(values, *flags)
          values.any? { |flag, _, _| flags.include?(flag) }
        end

        def route(cmd, name, args, line, depth, via)
          case name
          when "curl" then curl(cmd, args, line, via)
          when "wget" then wget(cmd, args, line, via)
          when "http", "https", "xh", "xhs", "httpie" then httpie(cmd, name, args, line, via)
          when "aria2c" then aria(cmd, args, line, via)
          when "nc", "ncat", "netcat" then netcat(cmd, args, line, via)
          when "socat" then socat(cmd, args, line, via)
          when "telnet" then simple(cmd, "telnet", [args.map(&:to_s).find { |word| !word.start_with?("-") }], line, via)
          when "openssl" then s_client(cmd, args, line, via)
          when "ssh" then ssh(cmd, args, line, via)
          when "docker", "podman" then container(cmd, name, args, line, depth, via)
          when "kubectl" then cluster(cmd, args, line, via)
          when "huggingface-cli", "hf" then hub(cmd, args, line, via)
          when "scp", "rsync" then remote_copy(cmd, name, args, via)
          when "sftp", "ftp", "lftp", "tftp" then transfer_shell(cmd, name, args, line, via)
          when "rclone" then rclone(cmd, args, line, via)
          when "croc", "wormhole", "kdeconnect-cli", "tailscale" then handoff(cmd, name, args, line, via)
          when "mail", "mailx", "s-nail", "mutt", "neomutt", "sendmail", "msmtp", "swaks" then mail(cmd, name, args, line, via)
          when "dig", "host", "nslookup", "resolvectl", "ping", "ping6" then dns(cmd, args, via)
          when *CLOUD then cloud(cmd, name, args, line, via)
          when "gh", "glab" then forge(cmd, name, args, line, via)
          when "git" then git(cmd, args, line, via)
          when *INSTALLERS then package(cmd, name, args, line, via)
          when "psql", "mysql", "mariadb", "redis-cli", "mongosh", "mongo" then database(cmd, name, args, line, via)
          when "xclip", "xsel", "wl-copy", "pbcopy", "clip.exe", "clip" then clipboard(cmd, name, args, line, via)
          when *BROWSERS then browser(cmd, args, via)
          when "crontab", "at", "batch" then scheduled(cmd, name, args, depth, via)
          when "python", "node", "nodejs", "bun", "deno", "ruby", "perl", "php", "powershell", "pwsh" then interpreter(cmd, name, args, line, via)
          when *SHELL_RUNNERS then script_file(cmd, args.map(&:to_s).find { |word| !word.start_with?("-") }, args, line, depth, via)
          else
            head = cmd.argv.first.to_s
            script_file(cmd, head, args, line, depth, via, direct: true) if head.include?("/")
          end
        end

        def simple(cmd, label, hosts, line, via, quiet: false, destination: nil, reroute: [])
          parts, clear = payload_of(cmd, line)
          add(label, hosts, parts, clear, quiet: quiet, destination: destination, via: via, reroute: reroute)
        end
      end
    end
  end
end
