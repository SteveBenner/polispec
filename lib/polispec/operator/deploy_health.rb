# frozen_string_literal: true

module Polispec
  module Operator
    module Deploy
      module_function

      def verify_health_source(git, sha, settings)
        return if sha == settings[:health_commit] && git.head == sha && !git.dirty?

        raise Failure.new("invalid_health_source", "test checkout must be clean and match the approved commit")
      end

      def bootstrap_health(project, config, sha, dry_run)
        settings = config["deploy"]
        placeholder = "polispec-placeholder-health-check-replace-it-in-specs-polispec-environments-yml"
        unless config["tier"] == "test" && config["branch"] == "test" && settings.is_a?(Hash) &&
            settings.fetch("strategy", "in_place") == "in_place" && !settings["drain"] &&
            settings.dig("health", "run") == placeholder
          raise Failure.new("invalid_health_source", "only the in-place test scaffold health placeholder can be bootstrapped")
        end
        Gates.require_terminal!("bootstrap test health") unless dry_run
        git = Git.new(project.repo)
        git.fetch
        raise Failure.new("invalid_health_source", "commit differs from origin/test") unless git.rev("origin/test") == sha

        candidate = Polispec::PolicySource.at_ref(project.entry, sha)
        command = candidate&.policy&.dig("environments", "test", "deploy", "health", "run")
        unless command.is_a?(String) && command.bytesize.between?(1, 1024) && !command.match?(/[[:cntrl:]]/) && !command.strip.empty? && command != placeholder
          raise Failure.new("invalid_health_source", "expected a concrete test health command")
        end
        unless dry_run
          warn "Test health for #{project.id} at #{sha}: #{command.dump}"
          Gates.confirm!("bootstrap #{project.id} test health #{sha}")
        end
        settings.merge("health" => settings.fetch("health").merge("run" => command), health_commit: sha)
      end
    end
  end
end
