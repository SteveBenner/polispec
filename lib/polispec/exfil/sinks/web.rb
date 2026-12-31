#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

module Polispec
  module Exfil
    module Sinks
      module Web
        private

        def curl(cmd, args, line, via)
          state = { urls: [], parts: [], through: [], clear: true, method: nil, body: false, auth: false, stdin: false, local: false, loud: false }
          rest = args.dup
          until rest.empty?
            word = rest.shift
            shown = word.to_s
            if shown.start_with?("--") && shown != "--"
              flag, inline = shown.split("=", 2)
              value = inline
              if CURL_VALUE_LONG.include?(flag) && value.nil?
                taken = rest.shift
                state[:clear] = false if Classify::Support.dynamic?(taken)
                state[:loud] = true if Classify::Support.dynamic?(taken) && flag == "--header"
                value = taken.to_s
              end
              curl_option(cmd, flag, value, state)
              state[:clear] = false if Classify::Support.dynamic?(word)
            elsif shown.start_with?("-") && shown.length > 1
              letters = shown[1..-1]
              letters.each_char.with_index do |letter, at|
                unless CURL_VALUE_SHORT.include?(letter)
                  curl_option(cmd, "-#{letter}", nil, state)
                  next
                end
                value = letters[(at + 1)..-1]
                if value.empty?
                  taken = rest.shift
                  value = taken.to_s
                  state[:clear] = false if Classify::Support.dynamic?(taken)
                  state[:loud] = true if Classify::Support.dynamic?(taken) && letter == "H"
                else
                  state[:clear] = false if Classify::Support.dynamic?(word)
                end
                curl_option(cmd, "-#{letter}", value, state)
                break
              end
            else
              curl_url(word, state)
            end
          end
          return if state[:urls].empty?

          parts = [text((state[:urls]).join("\n"))] + state[:parts] + substitution_parts(args, cmd.cwd)
          if state[:stdin] || cmd.xargs
            more, ok = input_parts(cmd, line)
            parts.concat(more)
            state[:clear] &&= ok
          end
          state[:clear] = false if cmd.xargs
          quiet = !state[:body] && !state[:auth] && !state[:loud] && [nil, "GET", "HEAD"].include?(state[:method]) && state[:clear] &&
                  state[:urls].all? { |url| url.bytesize <= QUIET_URL && !Sinks.userinfo?(url) }
          hosts = state[:local] ? ["localhost"] : state[:urls].map { |url| Sinks.host_of(url) || "$" }
          add("curl", hosts, parts, state[:clear], quiet: quiet, via: via, reroute: state[:through])
        end

        def curl_url(word, state)
          state[:clear] = false if Classify::Support.dynamic?(word)
          state[:urls] << word.to_s
        end

        def curl_option(cmd, flag, value, state)
          case flag
          when "--url" then curl_url(value, state)
          when "-X", "--request" then state[:method] = value.to_s.upcase
          when "-I", "--head" then state[:method] ||= "HEAD"
          when "-G", "--get" then state[:method] ||= "GET"
          when "-d", "--data", "--data-ascii", "--data-binary", "--data-urlencode", "--json", "--url-query", "--data-raw"
            state[:body] = true
            file = flag == "--data-raw" ? nil : value.to_s[/\A@(.+)\z/m, 1] || (%w[--data-urlencode --url-query].include?(flag) ? value.to_s[/\A[^=@]*@(.+)\z/, 1] : nil)
            file ? source(cmd, file, state) : state[:parts] << text(value)
          when "-F", "--form", "--form-string"
            state[:body] = true
            file = flag == "--form-string" ? nil : value.to_s[/\A[^=]*=[@<]([^;]+)/, 1]
            state[:parts] << text(value)
            source(cmd, file.delete('"'), state) if file
          when "-T", "--upload-file"
            state[:body] = true
            %w[- .].include?(value.to_s) ? state[:stdin] = true : source(cmd, value, state)
          when "-H", "--header"
            value.to_s.start_with?("@") ? source(cmd, value.to_s[1..-1], state) : state[:parts] << text(value)
          when "-b", "--cookie"
            value.to_s.include?("=") ? state[:parts] << text(value) : source(cmd, value, state)
          when "-K", "--config"
            state[:loud] = true
            state[:through] << unknown_route(value)
            source(cmd, value, state)
            configured(cmd, value, state)
          when *CURL_THROUGH then state[:through] << through(value) unless value.to_s.empty?
          when "--connect-to" then state[:through] << connect_route(value.to_s)
          when "--resolve" then state[:through].concat(resolve_routes(value.to_s))
          when "--dns-servers" then value.to_s.split(",").each { |server| state[:through] << [server, server] }
          when "-U", "--proxy-user", "--proxy-header" then state[:parts] << text(value)
          when "-u", "--user", "--oauth2-bearer"
            state[:auth] = true
            state[:parts] << text(value)
          when "-n", "--netrc", "--netrc-file" then state[:auth] = true
          when "-A", "--user-agent", "-e", "--referer" then state[:parts] << text(value)
          when "--unix-socket", "--abstract-unix-socket" then state[:local] = true
          when "--variable" then state[:clear] = false
          end
        end

        def configured(cmd, value, state)
          path = expand(value.to_s, cmd.cwd)
          return unless value.to_s != "-" && File.file?(path) && !Shield.sealed?(path) && File.size(path) <= CONFIG_BYTES

          File.binread(path).force_encoding(Encoding::UTF_8).scrub("?").each_line do |line|
            item = line[CONFIG_FILE, 1] || line[CONFIG_UPLOAD, 1]
            state[:parts] << file_part(item, cmd.cwd) if item
          end
        rescue SystemCallError
          state[:parts] << text("")
        end

        def source(cmd, value, state)
          return state[:stdin] = true if value.to_s == "-" || value.to_s == "."

          state[:parts] << file_part(value, cmd.cwd)
        end

        def wget(cmd, args, line, via)
          urls, values = options(args, %w[-O -o -P -U -i -e --post-data --post-file --body-data --body-file --header --method --user --password --http-user --http-password --input-file --execute --config --dns-servers --bind-dns-address --bind-address])
          settings = values_of(values, "-e", "--execute")
          routes = settings.map { |value| value[/\A\s*(?:https?|ftp)_proxy\s*=\s*(.+)\z/i, 1] }.compact.map { |value| through(value) }
          routes.concat(values_of(values, "--dns-servers").flat_map { |value| value.split(",") }.map { |server| [server, server] })
          routes << unknown_route("") if flag?(values, "--config", "-i", "--input-file")
          parts = [text(literal(urls).join("\n"))] + settings.map { |value| text(value) }
          parts.concat(values_of(values, "--post-data", "--body-data", "--header", "--password", "--http-password").map { |value| text(value) })
          files = values_of(values, "--post-file", "--body-file", "-i", "--input-file")
          parts.concat(files.map { |value| file_part(value, cmd.cwd) })
          clear = args.none? { |word| Classify::Support.dynamic?(word) }
          body = flag?(values, "--post-data", "--post-file", "--body-data", "--body-file", "--user", "--password", "--http-user", "--http-password")
          method = values_of(values, "--method").first.to_s.upcase
          quiet = !body && ["", "GET", "HEAD"].include?(method) && clear && literal(urls).all? { |url| url.bytesize <= QUIET_URL && !Sinks.userinfo?(url) }
          return if urls.empty? && files.empty?

          add("wget", urls.map { |url| Sinks.host_of(url) || "$" }, parts, clear, quiet: quiet, via: via, reroute: routes)
        end

        def httpie(cmd, name, args, line, via)
          positionals, values = options(args, %w[-a --auth -o --output --raw --session --verify --cert --cert-key -A --auth-type --proxy --resolve])
          routes = values_of(values, "--proxy").map { |value| through(value.sub(%r{\A(?:https?|all|ftp):(?!//)}i, "")) }
          routes.concat(values_of(values, "--resolve").map { |value| [value.split(":", 2).last.to_s.delete("[]"), value] })
          method = positionals.first.to_s.match?(/\A[A-Z]+\z/) ? positionals.shift.to_s : nil
          url = positionals.shift
          return unless url

          parts = [text(url.to_s)] + values_of(values, "-a", "--auth", "--raw").map { |value| text(value) }
          body = flag?(values, "-a", "--auth", "--raw")
          positionals.each do |item|
            shown = item.to_s
            if (file = shown[/\A(?:[^=@:]*(?::=|=)?@)(.+)\z/, 1])
              parts << file_part(file, cmd.cwd)
              body = true
            else
              parts << text(shown)
              body = true if shown.match?(/\A[^=:]+:?=(?!=)/)
            end
          end
          piped = cmd.piped_in? || cmd.redirects.any? { |redirect| redirect.read? || redirect.here? }
          clear = args.none? { |word| Classify::Support.dynamic?(word) }
          if piped
            more, ok = input_parts(cmd, line)
            parts.concat(more)
            clear &&= ok
          end
          address = url.to_s.start_with?(":") ? "localhost" : Sinks.host_of(url.to_s)
          quiet = !body && !piped && clear && [nil, "GET", "HEAD"].include?(method) && url.to_s.bytesize <= QUIET_URL && !Sinks.userinfo?(url.to_s)
          add(name == "https" ? "httpie" : name, [address || "$"], parts, clear, quiet: quiet, via: via, reroute: routes)
        end

        def aria(cmd, args, line, via)
          urls = args.reject { |word| word.to_s.start_with?("-") }
          return if urls.empty?

          clear = args.none? { |word| Classify::Support.dynamic?(word) }
          quiet = clear && literal(urls).all? { |url| url.bytesize <= QUIET_URL && !Sinks.userinfo?(url) } && args.none? { |word| word.to_s.start_with?("--header", "--http-passwd") }
          words = args.map(&:to_s)
          routes = words.map { |word| word[/\A--(?:all-proxy|http-proxy|https-proxy|ftp-proxy|async-dns-server)=(.+)\z/, 1] }.compact.map { |value| through(value) }
          routes << unknown_route("") if words.any? { |word| word.match?(/\A(?:-i|--input-file|--conf-path)/) }
          add("aria2c", urls.map { |url| Sinks.host_of(url) || "$" }, [text(literal(args).join("\n"))], clear, quiet: quiet, via: via, reroute: routes)
        end

        def browser(cmd, args, via)
          urls = args.select { |word| word.to_s.match?(%r{\Ahttps?://}i) }
          files = args.map(&:to_s).grep(%r{\Afile://}i)
          files.each { |url| read(Classify::Tool.percent_decoded(url.sub(%r{\Afile://(?:localhost)?}i, "")), cmd.cwd) }
          return if urls.empty?

          clear = urls.none? { |word| Classify::Support.dynamic?(word) }
          quiet = clear && literal(urls).all? { |url| url.bytesize <= QUIET_URL && !Sinks.userinfo?(url) }
          routes = args.map { |word| word.to_s[/\A--proxy-server=(.+)\z/, 1] }.compact.map { |value| through(value) }
          add("browser", urls.map { |url| Sinks.host_of(url) || "$" }, [text(literal(urls).join("\n"))] + substitution_parts(urls, cmd.cwd), clear, quiet: quiet, via: via, reroute: routes)
        end
      end
    end
  end
end
