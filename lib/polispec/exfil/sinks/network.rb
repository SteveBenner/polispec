#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

module Polispec
  module Exfil
    module Sinks
      module Network
        private

        def netcat(cmd, args, line, via)
          positionals, values = options(args, %w[-p -s -w -i -q -I -O -T -V -X -x -e -c -m])
          listening = flag?(values, "-l") || values.any? { |flag, _, _| flag.match?(/\A-[A-Za-z]*l/) }
          scanning = values.any? { |flag, _, _| flag.match?(/\A-[A-Za-z]*z/) }
          return if flag?(values, "-U")

          host = listening ? nil : positionals.first
          simple(cmd, "nc", [host], line, via, quiet: scanning, destination: listening ? "whoever connects" : nil, reroute: values_of(values, "-x").map { |value| through(value) })
        end

        def socat(cmd, args, line, via)
          addresses = args.map(&:to_s).reject { |word| word.start_with?("-") && word != "-" }
          hosts = []
          parts, clear = payload_of(cmd, line)
          network = false
          addresses.each do |address|
            if (match = /\A(?:proxy|socks4a?|socks5)(?:-connect)?:(\[[^\]]+\]|[^:,]+):(\[[^\]]+\]|[^:,]+)/i.match(address))
              network = true
              hosts << match[1] << match[2]
            elsif (match = /\A(?:tcp[46]?|udp[46]?|ssl|openssl|sctp)(?:-connect|-sendto|-datagram)?:(\[[^\]]+\]|[^:,]+)/i.match(address))
              network = true
              hosts << match[1]
            elsif address.match?(/\A(?:tcp[46]?|udp[46]?|openssl)-(?:listen|recv)/i)
              network = true
            elsif (match = /\A(?:file|open|gopen):([^,]+)/i.match(address))
              parts << file_part(match[1], cmd.cwd)
            elsif address.match?(/\A(?:exec|system):/i)
              clear = false
            end
          end
          add("socat", hosts, parts, clear, via: via) if network
        end

        def s_client(cmd, args, line, via)
          return unless args.first.to_s == "s_client"

          _, values = options(args.drop(1), %w[-connect -host -port -servername -cert -key -CAfile -proxy])
          target = values_of(values, "-connect").first || values_of(values, "-host").first
          simple(cmd, "openssl s_client", [Sinks.host_of(target.to_s)], line, via, reroute: values_of(values, "-proxy").map { |value| through(value) })
        end

        def ssh(cmd, args, line, via)
          rest = args.dup
          host = nil
          until rest.empty?
            word = rest.shift.to_s
            if word.match?(/\A-[bcDEeFIiJLlmOopQRSWw]\z/)
              rest.shift
            elsif !word.start_with?("-")
              host = word
              break
            end
          end
          return unless host

          rest.shift if rest.first.to_s == "--"
          fed = cmd.piped_in? || cmd.redirects.any? { |redirect| redirect.read? || redirect.here? }
          return if rest.empty? && !fed

          parts, clear = input_parts(cmd, line)
          parts.unshift(text(literal(rest).join(" ")))
          parts.concat(substitution_parts(rest, cmd.cwd))
          clear = false if rest.any? { |item| Classify::Support.dynamic?(item) || item.to_s.match?(/\$[({A-Za-z_]/) }
          options_given = args.take(args.length - rest.length) + rest.map(&:to_s).take_while { |word| word.start_with?("-") }
          add("ssh", [Sinks.host_of(host)], parts, clear, via: via, reroute: ssh_routes(options_given))
        end

        def remote?(word)
          word.to_s.match?(%r{\A(?:(?:rsync|scp|sftp)://|(?:[^/@\s]+@)?(?:\[[^\]]+\]|[A-Za-z0-9._\-]{2,}):)})
        end

        def remote_target?(word)
          remote?(word) || (File::ALT_SEPARATOR.nil? && word.to_s.match?(/\A[A-Za-z0-9]:/))
        end

        def remote_copy(cmd, name, args, via)
          with_value = name == "scp" ? %w[-c -F -i -J -l -o -P -S -D -X] : %w[-e --rsh --exclude --include -f --filter --exclude-from --include-from --files-from --rsync-path --bwlimit --port --password-file --log-file --partial-dir --backup-dir --suffix --chmod --chown -T --temp-dir --compare-dest --copy-dest --link-dest --max-size --min-size --timeout -B --block-size]
          positionals, = options(args, with_value)
          target = positionals.last
          return unless target && remote_target?(target) && positionals.length > 1

          sources = positionals[0...-1].reject { |word| remote?(word) }
          return if sources.empty?

          parts = [text(literal(sources).join("\n"))] + substitution_parts(sources, cmd.cwd)
          clear = sources.none? { |word| Classify::Support.dynamic?(word) }
          parts.concat(sources.reject { |word| Classify::Support.dynamic?(word) }.map { |word| file_part(word, cmd.cwd) })
          routes = name == "rsync" ? remote_shell_routes(args) : ssh_routes(args)
          add(name, [Sinks.host_of(target.to_s)], parts, clear, via: via, reroute: routes)
        end

        def transfer_shell(cmd, name, args, line, via)
          positionals, values = options(args, %w[-b -c -e -u -i -o -P -p -F -J -l -S -D -B -R])
          host = positionals.first
          scripts = values_of(values, "-c", "-e")
          parts, clear = payload_of(cmd, line)
          parts.concat(scripts.map { |value| text(value) })
          batch = name == "sftp" ? values_of(values, "-b").first : nil
          parts << file_part(batch, cmd.cwd) if batch && batch != "-"
          spoken = scripts + parts.select { |part| part.type == :text }.map(&:value)
          spoken << File.read(expand(batch, cmd.cwd), SCRIPT_LIMIT).to_s if batch && File.file?(expand(batch, cmd.cwd))
          script = spoken.join("\n")
          script.scan(/\b(?:put|mput|append|reput)\s+(?:-\S+\s+)*([^\s;"'\\]+)/).flatten.each { |file| parts << file_part(file, cmd.cwd) }
          add(name, [host && Sinks.host_of(host.to_s)], parts, clear, via: via, reroute: name == "sftp" ? ssh_routes(args) : [])
        end

        def rclone(cmd, args, line, via)
          positionals, = options(args, %w[--config --include --exclude --filter --bwlimit --transfers --checkers --log-file --filter-from --include-from --exclude-from --files-from])
          verb = positionals.shift.to_s
          far = ->(word) { word.to_s.match?(/\A[^\/]*:/) }
          if %w[copy sync move copyto moveto bisync].include?(verb)
            source, target = positionals[0], positionals[1]
            return unless target && far.call(target) && source && !far.call(source)

            add("rclone", [], [text(literal(positionals).join("\n")), file_part(source, cmd.cwd)], !Classify::Support.dynamic?(source), destination: "the remote #{target.to_s.split(':').first}", via: via)
          elsif verb == "rcat"
            simple(cmd, "rclone", [], line, via, destination: "the remote #{positionals.first.to_s.split(':').first}")
          elsif verb.start_with?("ls") || %w[size cat md5sum sha1sum about check].include?(verb)
            add("rclone", [], [text(literal(args).join("\n"))], true, quiet: true, destination: "a configured remote", via: via)
          end
        end

        def handoff(cmd, name, args, line, via)
          words = literal(args)
          sending = case name
                    when "croc" then words.include?("send")
                    when "wormhole" then words.include?("send") || words.include?("tx")
                    when "tailscale" then words.take(2) == %w[file cp]
                    else words.any? { |word| word.start_with?("--share") || word.start_with?("--send") }
                    end
          return unless sending

          parts, clear = payload_of(cmd, line)
          parts.concat(args.reject { |word| word.to_s.start_with?("-") || %w[send tx file cp].include?(word.to_s) || Classify::Support.dynamic?(word) }
                           .map { |word| expand(word, cmd.cwd) }.select { |path| File.exist?(path) }.map { |path| Part.new(type: File.directory?(path) ? :dir : :file, value: path) })
          add(name == "kdeconnect-cli" ? "kdeconnect" : name, [], parts, clear, destination: "another device", via: via)
        end

        def mail(cmd, name, args, line, via)
          positionals, values = options(args, %w[-s -a -A -i -b -c -r -f -t --to --from --server -S --body --data --attach --header --subject --host])
          recipients = literal(positionals) + values_of(values, "-t", "--to", "-b", "-c")
          hosts = recipients.map { |word| word[/@([A-Za-z0-9.\-]+)/, 1] }.compact + values_of(values, "--server").map { |word| Sinks.host_of(word) }
          hosts = values_of(values, "--server").map { |word| Sinks.host_of(word) } if name == "swaks" && flag?(values, "--server")
          parts, clear = payload_of(cmd, line)
          (values_of(values, "-a", "-A", "-i", "--attach", "--body", "--data", "-S") - [nil]).each do |value|
            path = expand(value.to_s.sub(/\A@/, ""), cmd.cwd)
            parts << Part.new(type: File.directory?(path) ? :dir : :file, value: path) if File.exist?(path)
          end
          settings = args.map(&:to_s)
          routes = settings.map { |word| word[/\A(?:-S)?(?:smtp|mta)=(.+)\z/, 1] }.compact.map { |value| through(value) }
          routes.concat(values_of(values, "--host").map { |value| through(value) })
          routes << unknown_route("") if name == "msmtp" && settings.any? { |word| word.match?(/\A(?:-C|--file)/) }
          add(name == "swaks" ? "swaks" : "mail", hosts, parts, clear, via: via, reroute: routes)
        end

        def dns(cmd, args, via)
          words = args.dup
          server = nil
          names = []
          until words.empty?
            word = words.shift
            shown = word.to_s
            if shown.start_with?("@")
              server = shown[1..-1]
            elsif %w[-c -i -s -W -w -t -q -p].include?(shown) && !%w[-q -t].include?(shown)
              words.shift
            elsif !shown.start_with?("-", "+") && !DNS_TYPES.include?(shown.downcase) && !shown.match?(/\A\d+\z/) && !%w[query service].include?(shown)
              names << word
            end
          end
          return if names.empty?

          shaped = names.any? { |name| Classify::Support.dynamic?(name) || data_shaped?(name.to_s) }
          hosts = names.map(&:to_s) + [server]
          parts = [text(literal(names).join("\n"))] + substitution_parts(names, cmd.cwd)
          add("dns", hosts, parts, names.none? { |name| Classify::Support.dynamic?(name) }, quiet: !shaped, destination: Sinks.display_host(server || names.first.to_s), via: via)
        end

        def data_shaped?(name)
          labels = name.split(".")
          name.length >= 64 || labels.any? { |label| label.length >= 30 || (label.length >= 20 && label.match?(/\d/) && label.match?(/[A-Za-z]/) && !label.include?("-")) }
        end
      end
    end
  end
end
