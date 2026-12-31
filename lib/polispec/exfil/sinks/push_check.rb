#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

module Polispec
  module Exfil
    module Sinks
      module PushCheck
        INERT_PROGRAMS = (%w[cd pwd true ls cat head tail wc grep echo printf test sleep] + ["["]).freeze
        INERT_GIT = %w[status log diff show rev-parse describe].freeze
        INSPECTED_FLAGS = %w[
          -u --set-upstream -f --force --force-with-lease --force-if-includes --atomic -q --quiet -v --verbose --progress
          --porcelain --no-verify -d --delete --all --branches --no-follow-tags --no-recurse-submodules --prune -4 --ipv4
          -6 --ipv6 --signed --no-signed -o --push-option
        ].freeze
        DELETE_FLAGS = %w[-d --delete].freeze
        REF_LIMIT = 16

        module_function

        def inert?(cmd)
          return false if cmd.sudo || cmd.host || cmd.xargs || cmd.recursive
          return false if cmd.env.to_h.keys.any? { |name| name.to_s.start_with?("GIT_") }
          return false unless cmd.redirects.all? { |redirect| harmless?(redirect) }
          return true if cmd.argv.empty?
          return false if cmd.argv.any? { |word| Classify::Support.dynamic?(word) }
          return inert_git?(cmd.args.map(&:to_s)) if cmd.name == "git"

          INERT_PROGRAMS.include?(cmd.name)
        end

        def harmless?(redirect)
          return true unless redirect.write?

          target = redirect.target.to_s
          target == "/dev/null" || (redirect.op.end_with?("&") && target.match?(/\A(?:\d|-)\z/))
        end

        def inert_git?(args)
          args = args.drop(2) while args.first == "-C"
          INERT_GIT.include?(args.first) && args.none? { |word| word.start_with?("--output") }
        end

        def covered?(cmd, dir, named:, refs:, values:, url:)
          return false if cmd.sudo || cmd.host || cmd.xargs || cmd.recursive
          return false if cmd.env.to_h.keys.any? { |name| name.to_s.start_with?("GIT_") }

          flags = values.map(&:first)
          return false unless url && flags.all? { |flag| INSPECTED_FLAGS.include?(flag) }

          remote = Visibility.remote_name(dir, named)
          configured?(dir, remote, url) && default_route?(dir, named) && plain_config?(dir, remote, refs) &&
            commits?(dir, refs, flags)
        end

        def configured?(dir, remote, url)
          return false if remote.include?("/") || remote.include?(":")

          pushed = Predicates.git_ok(dir, "remote", "get-url", "--push", "--all", remote).to_s.lines.map(&:strip)
          fetched = Predicates.git_ok(dir, "remote", "get-url", remote).to_s.strip
          pushed == [url] && fetched == url
        end

        def default_route?(dir, named)
          return true if named

          branch = Visibility.branch_of(dir)
          setting(dir, "remote.pushDefault").nil? && (branch.nil? || setting(dir, "branch.#{branch}.pushRemote").nil?)
        end

        def plain_config?(dir, remote, refs)
          return false if %w[core.hooksPath core.sshCommand].any? { |key| setting(dir, key) } || setting(dir, "remote.#{remote}.receivepack") || pre_push?(dir)
          return false if setting(dir, "remote.#{remote}.push") || setting(dir, "remote.#{remote}.mirror") == "true"
          return false if refs.empty? && setting(dir, "push.default") == "matching"
          return false if setting(dir, "push.followTags") == "true" || setting(dir, "submodule.recurse") == "true"
          return false unless [nil, "no", "false"].include?(setting(dir, "push.recurseSubmodules"))

          Predicates.git_ok(dir, "for-each-ref", "--count=1", "refs/replace") == ""
        end

        def pre_push?(dir)
          hook = Predicates.git_ok(dir, "rev-parse", "--git-path", "hooks/pre-push").to_s
          hook.empty? || File.executable?(File.expand_path(hook, dir))
        end

        def commits?(dir, refs, flags)
          return true if flags.any? { |flag| DELETE_FLAGS.include?(flag) }
          return false if refs.length > REF_LIMIT

          sources = refs.map { |ref| ref.sub(/\A\+/, "").split(":", 2).first.to_s }.reject(&:empty?)
          sources = ["HEAD"] if refs.empty? && !flags.include?("--all") && !flags.include?("--branches")
          sources.all? do |source|
            !source.start_with?("-") && Predicates.git_ok(dir, "cat-file", "-t", source) == "commit"
          end
        end

        def setting(dir, key)
          value = Predicates.git_ok(dir, "config", "--get", key).to_s
          value.empty? ? nil : value
        end
      end
    end
  end
end
