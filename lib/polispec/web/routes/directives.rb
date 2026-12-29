# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require_relative "../../directive_install"

module Polispec
  module Web
    Web.route("directives", mutating: true) do |r|
      begin
        r.is do
          r.get { DirectiveInstall.new(web: true).choices }
          fail!(405, "method_not_allowed", "unsupported method")
        end
        r.post "preview" do
          DirectiveInstall.new(web: true).run(r.POST)
        end
        r.post "apply" do
          input = r.POST
          unless input.is_a?(Hash) && input["confirm"].is_a?(String) && input["confirm"].match?(/\A[a-f0-9]{64}\z/)
            fail!(422, "confirmation_required", "review a preview before applying")
          end
          DirectiveInstall.new(web: true).run(input.except("confirm"), apply: true, confirm: input.fetch("confirm"))
        end
        fail!(404, "not_found", "no such directive operation")
      rescue DirectiveInstall::Conflict => e
        fail!(409, "stale_plan", e.message)
      rescue Polispec::Error => e
        fail!(422, "invalid", e.message)
      end
    end
  end
end
