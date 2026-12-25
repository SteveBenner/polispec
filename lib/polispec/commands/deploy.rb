#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../operator/gates"
require_relative "../operator/deploy"

module Polispec
  module Commands
    class Deploy
      USAGE = "usage: polispec deploy <project> <test|stable> [--tag vX.Y.Z] [--bootstrap-health SHA] [--skip-drain] [--dry-run] [--json]"

      def run(args)
        args = args.dup
        json = args.delete("--json")
        dry_run = args.delete("--dry-run")
        skip_drain = args.delete("--skip-drain")
        tag = extract_tag(args)
        if (index = args.index("--bootstrap-health"))
          return usage unless args[index + 1]&.match?(/\A[0-9a-f]{40}\z/)
          _, health_sha = args.slice!(index, 2)
        end
        return usage unless args.length == 2

        Polispec::Trace.info("deploy options", project: args[0], env: args[1], tag: tag, dry_run: dry_run ? "yes" : nil, skip_drain: skip_drain ? "yes" : nil) if Polispec::Trace.on?
        result = Polispec::Operator::Deploy.call(args[0], args[1], tag: tag, dry_run: !dry_run.nil?, skip_drain: !skip_drain.nil?, health_sha: health_sha)
        json ? puts(JSON.generate(result)) : print_text(result)
        0
      rescue Polispec::Operator::Failure => e
        e.report(json: json)
        1
      rescue Polispec::Error => e
        Polispec::Operator::Failure.new("error", e.message).report(json: json)
        1
      end

      private

      def extract_tag(args)
        inline = args.find { |arg| arg.start_with?("--tag=") }
        return args.delete(inline).sub("--tag=", "") if inline

        index = args.index("--tag")
        return nil unless index && args[index + 1]

        value = args[index + 1]
        args.slice!(index, 2)
        value
      end

      def usage
        warn USAGE
        2
      end

      def print_text(result)
        if result["dry_run"]
          puts "dry run: deploy #{result['project']} #{result['env']} into #{result['dir']} from #{result['source']}"
          Array(result["steps"]).each { |step| puts "  step: #{step}" }
          puts "  deploy block: #{result['deploy_source']}" if result["deploy_source"]
          puts "  health: #{result['health']['run'].inspect}" if result["deploy_source"]&.start_with?("health:")
          return
        end

        puts "deployed #{result['project']} #{result['env']} #{result['tag'] || result['sha'][0, 12]} (version #{result['version']}) in #{result['dir']}"
        puts "  deploy block: #{result['deploy_source']}" if result["deploy_source"]
        result["steps"].each { |step| puts "  step #{step['command']}: exit #{step['exit']}" }
        puts "  health: #{result.dig('health', 'status')} (#{result.dig('health', 'detail')})"
        Array(result.dig("hermetic", "reruns")).each { |rerun| puts "  health ran twice; changed during the first run: #{rerun['changed'].join('; ')}" }
        puts "  pinned_behind: #{result['pinned_behind']}"
        puts "  WARNING: #{result['queues_paused']}" if result["queues_paused"]
      end
    end
  end

  CLI.register("deploy", Commands::Deploy, summary: "check out an environment and run its deploy steps with a health check")
end
