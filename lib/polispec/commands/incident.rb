#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require_relative "../incidents"

module Polispec
  class IncidentCommand
    USAGE = [
      "usage: polispec incident add --date YYYY-MM-DD --severity near_miss|minor|major --summary TEXT [--project ID] [--cause agent|human|infrastructure] [--caught-by RULE_ID] [--escaped] [--source TEXT]",
      "       polispec incident list [--since 60d] [--json]"
    ].join("\n")
    UNITS = { "m" => 60, "h" => 3600, "d" => 86_400 }.freeze
    ADD_FLAGS = { "--date" => :date, "--severity" => :severity, "--summary" => :summary, "--project" => :project, "--cause" => :cause, "--caught-by" => :caught_by, "--source" => :source }.freeze

    def self.run(args)
      new.run(args)
    end

    def run(args)
      args = args.dup
      case args.shift
      when "add" then add(args)
      when "list" then list(args)
      else usage
      end
    rescue Incidents::Invalid => error
      warn "polispec incident: #{error.message}"
      2
    end

    private

    def add(args)
      fields = { escaped: false }
      until args.empty?
        flag = args.shift
        if flag == "--escaped"
          fields[:escaped] = true
        elsif ADD_FLAGS.key?(flag) && !args.empty? && !fields.key?(ADD_FLAGS[flag])
          fields[ADD_FLAGS[flag]] = args.shift
        else
          return usage
        end
      end
      return usage unless fields[:date] && fields[:severity] && fields[:summary]

      row = Incidents.add(**fields)
      puts "recorded #{row['id']} (#{row['severity']}, #{row['date']})"
      0
    end

    def list(args)
      json = args.delete("--json")
      index = args.index("--since")
      since = "60d"
      if index
        since = args[index + 1].to_s
        args.slice!(index, 2)
      end
      match = since.match(/\A(\d+)([mhd])\z/)
      return usage unless match && args.empty?

      cutoff = (Time.now - match[1].to_i * UNITS[match[2]]).utc.to_date
      rows = Incidents.read(since: cutoff)
      if json
        puts JSON.generate("since" => since, "incidents" => rows)
      else
        puts "polispec incidents, last #{since}: #{rows.length}"
        rows.each do |row|
          tail = [row["project"], row["cause"], row["caught_by"] && "caught by #{row['caught_by']}", row["escaped"] && "escaped"].compact.join(", ")
          puts "#{row['id']} #{row['date']} #{row['severity']} #{row['summary']}#{tail.empty? ? '' : " (#{tail})"}"
        end
      end
      0
    end

    def usage
      warn USAGE
      2
    end
  end
end

Polispec::CLI.register("incident", Polispec::IncidentCommand, summary: "record and list incidents the guard caught or missed")
