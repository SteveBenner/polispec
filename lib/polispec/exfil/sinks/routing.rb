#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

module Polispec
  module Exfil
    module Sinks
      module Routing
        private

        def through(value)
          shown = value.to_s
          host = shown.match?(/[$`]/) ? nil : Sinks.host_of(shown)
          [host.to_s.empty? ? "$" : host, shown]
        end

        def unknown_route(value)
          ["$", value.to_s]
        end

        def assigned_routes(line)
          line.scan(ASSIGNED_ROUTE).map do |name, raw|
            value = raw.sub(/\A(["'])(.*)\1\z/m, '\2')
            next if value.empty? || name.casecmp("no_proxy").zero?

            name.match?(/\A(?:GIT_SSH|RSYNC_RSH)/i) ? unknown_route(value) : through(value)
          end.compact
        end

        def jump_hosts(value)
          value.to_s == "none" ? [] : value.to_s.split(",").map { |hop| through(hop) }
        end

        def ssh_routes(args)
          rest = args.map(&:to_s)
          found = []
          until rest.empty?
            match = SSH_ROUTE.match(rest.shift)
            next unless match

            value = match[2]
            value = rest.first.to_s.start_with?("-") ? "" : rest.shift.to_s if value.empty?
            found.concat(ssh_route(match[1], value))
          end
          found
        end

        def ssh_route(letter, value)
          return [] if value.empty? || value == "none" || value == "/dev/null"

          case letter
          when "J" then jump_hosts(value)
          when "W" then [through(value)]
          when "o"
            option, setting = value.split(/[ \t]*=[ \t]*|[ \t]+/, 2)
            return [] if setting.to_s.empty? || setting == "none"

            case option.to_s.downcase
            when "proxyjump" then jump_hosts(setting)
            when "proxycommand" then [unknown_route(setting)]
            when "hostname" then [through(setting)]
            else []
            end
          else [unknown_route(value)]
          end
        end

        def remote_shell_routes(args)
          words = args.map(&:to_s)
          at = words.index { |word| word == "--rsh" || word.match?(/\A-[A-Za-z]*e\z/) }
          value = at ? words[at + 1] : words.map { |word| word[/\A--rsh=(.*)\z/m, 1] }.compact.first
          return [] if value.to_s.empty?

          program = value.split(/[ \t]+/)
          return [unknown_route(value)] unless File.basename(program.first.to_s) == "ssh"

          ssh_routes(program.drop(1))
        end

        def connect_route(value)
          return unknown_route(value) if value.match?(/[$`]/)

          match = /\A(?:\[[^\]]*\]|[^:\[\]]*):[^:]*:(\[[^\]]*\]|[^:\[\]]*):[^:]*\z/.match(value)
          return unknown_route(value) unless match

          target = match[1].delete("[]")
          target.empty? ? nil : [target, value]
        end

        def resolve_routes(value)
          return [] if value.start_with?("-")

          match = /\A\+?(?:\[[^\]]*\]|[^:\[\]]*):\d+:(.+)\z/.match(value)
          return [unknown_route(value)] unless match && !value.match?(/[$`]/)

          match[1].split(",").map { |address| [address.delete("[]"), value] }
        end

        def git_routes(setting)
          if (value = setting[/\A(?:http(?:\..+)?\.proxy|remote\..+\.proxy)=(.+)\z/i, 1])
            [through(value)]
          elsif setting.match?(/\A(?:core\.sshcommand|url\..+\.(?:push)?insteadof|remote\..+\.(?:push)?url)=/i)
            [unknown_route(setting)]
          else
            []
          end
        end

        def container_routes(values)
          values.map do |flag, value|
            case flag
            when "-e", "--env" then value.include?("=") ? [nil, value.split("=", 2).last] : nil
            when "--add-host" then [value.split(/[:=]/, 2).last.to_s.delete("[]"), value]
            when "--dns" then [value, value]
            end
          end.compact
        end
      end
    end
  end
end
