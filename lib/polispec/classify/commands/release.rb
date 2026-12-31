#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

require_relative "support"
require_relative "../../native_settings"

module Polispec
  module Classify
    module Release
      extend Support::Family

      NAMES = %w[polispec].freeze
      PUBLISHERS = { "gem" => "push", "npm" => "publish", "yarn" => "publish", "pnpm" => "publish", "cargo" => "publish", "twine" => "upload" }.freeze
      RELEASE_SCRIPT = /(?:release_stable|stable_promote|promote_stable|release_publish)\.rb\z/.freeze
      ENV_NAMES = { "stable" => "prod", "prod" => "prod", "production" => "prod", "test" => "test", "dev" => "dev", "main" => "dev" }.freeze
      OPERATOR_VERBS = %w[promote deploy].freeze
      APPLY_VALUE_FLAGS = %w[--to --tag --minutes --reason --since --role --pipeline --phase --profile --policy --ledger --confirm --repo --variant --param --from --bind --port --actor --vocabulary --runner --format --surface --out].freeze
      GOVERNED_TARGETS = %w[global ledger].freeze
      DELEGATE_GOVERNED = %w[grant revoke serve].freeze
      INSTALL_SETTINGS = { "--classifier" => "polispec.exfil.classifier", "--classifier-command" => "polispec.exfil.command" }.freeze
      CLASSIFIER_ENV = "POLISPEC_EXFIL_CLASSIFIER"
      CLASSIFIER_EXPORTED = /(?:\A|[\n;&|({])[ \t]*(?:export|declare[ \t]+-x|typeset[ \t]+-x)(?:[ \t]+[^\s;&|]+)*?[ \t]+POLISPEC_EXFIL_CLASSIFIER\b/.freeze
      CLASSIFIER_ASSIGNED = /(?<![A-Za-z0-9_])POLISPEC_EXFIL_CLASSIFIER=("[^"]*"|'[^']*'|[^\s;&|()<>]+)/.freeze

      class << self
        def call(tool_name, tool_input, cwd)
          found = super
          script = Support.script_for(tool_name, tool_input, cwd)
          return found unless script && script.text.match?(CLASSIFIER_EXPORTED)

          value = script.text.scan(CLASSIFIER_ASSIGNED).flatten.last.to_s.delete("\"'")
          value.empty? ? found : found + [setting(script.text, INSTALL_SETTINGS.fetch("--classifier"), value)]
        end

        def classify(cmd)
          handed = handed_classifier(cmd)
          return handed + operator(cmd) if cmd.name == "polispec"

          handed + (publish(cmd) ? [Support.act("release.publish", cmd.text, "path" => cmd.cwd, "channel" => "latest")] : [])
        end

        def handed_classifier(cmd)
          value = cmd.env.to_h[CLASSIFIER_ENV].to_s
          value.empty? ? [] : [setting(cmd.text, INSTALL_SETTINGS.fetch("--classifier"), value)]
        end

        def operator(cmd)
          pos, = Support.split_args(cmd.args, APPLY_VALUE_FLAGS)
          verb = pos.first
          return apply(cmd, pos) if verb == "apply"
          return delegate(cmd, pos) if verb == "delegate"
          return web(cmd, pos) if verb == "web"
          return contract(cmd, pos) if verb == "contract"
          return settings(cmd, pos) if verb == "settings"
          return install(cmd) if verb == "install"
          return [] unless OPERATOR_VERBS.include?(verb)

          project = pos[1]
          target = verb == "promote" ? Support.option_value(cmd.args, "--to") : pos[2]
          env = ENV_NAMES[target.to_s]
          [Support.act(verb, cmd.text, "path" => cmd.cwd, "project" => project, "env" => env)]
        end

        def settings(cmd, pos)
          sub = pos[1].to_s
          return [] unless %w[set unset].include?(sub)

          [setting(cmd.text, pos[2], sub == "set" ? pos[3] : "(unset)")]
        end

        def install(cmd)
          INSTALL_SETTINGS.map do |flag, key|
            value = Support.option_value(cmd.args, flag)
            value && setting(cmd.text, key, value)
          end.compact
        end

        def setting(text, key, value)
          Support.act("policy.edit", text, "path" => NativeSettings.path, "settings_change" => true, "settings_key" => key, "settings_value" => value)
        end

        def contract(cmd, pos)
          return [] unless pos[1] == "approve"

          target = pos[2] ? Support.expand(pos[2], cmd.cwd.to_s) : cmd.cwd
          [Support.act("policy.edit", cmd.text, "path" => target)]
        end

        def apply(cmd, pos)
          target = pos[1].to_s
          confirmed = !Support.option_value(cmd.args, "--confirm").nil?
          return [] unless confirmed || GOVERNED_TARGETS.include?(target)

          repo = Support.option_value(cmd.args, "--repo")
          attrs = { "path" => repo ? Support.expand(repo, cmd.cwd.to_s) : cmd.cwd }
          attrs["project"] = target.delete_prefix("project:") if target.start_with?("project:")
          [Support.act("policy.edit", cmd.text, attrs)]
        end

        def web(cmd, pos)
          return [] if pos[1] == "unit" || (cmd.args & %w[--help -h]).any?

          [Support.act("policy.edit", cmd.text, "path" => cmd.cwd)]
        end

        def delegate(cmd, pos)
          return [] unless DELEGATE_GOVERNED.include?(pos[1].to_s)

          [Support.act("policy.edit", cmd.text, "path" => cmd.cwd)]
        end

        def publish(cmd)
          return true if cmd.argv.any? { |arg| RELEASE_SCRIPT.match?(arg) }

          words = cmd.argv.first(4).map { |arg| File.basename(arg) }
          rake_release?(cmd, words) || publisher?(cmd, words)
        end

        def rake_release?(cmd, words)
          idx = words.index("rake")
          return false unless idx

          cmd.argv.drop(idx + 1).any? { |arg| arg == "release" || arg.start_with?("release:") }
        end

        def publisher?(cmd, words)
          PUBLISHERS.any? do |tool, verb|
            idx = words.index(tool)
            idx && cmd.argv.drop(idx + 1).first == verb
          end
        end
      end
    end

    Registry.register("release", Release)
  end
end
