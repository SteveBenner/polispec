#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

module Polispec
  module Exfil
    module Adapters
      class None
        SCHEMA = "polispec.sensitivity/v1"

        def initialize(**); end

        def classify(_request)
          { "schema" => SCHEMA, "findings" => [], "adapter" => "none" }
        end
      end
    end
  end
end
