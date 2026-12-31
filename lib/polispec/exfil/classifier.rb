#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "rbconfig"
require "timeout"
require_relative "../exfil"
require_relative "adapters/none"
require_relative "adapters/command"
require_relative "session"
require_relative "fingerprint"

module Polispec
  module Exfil
    module Classifier
      SCHEMA = "polispec.sensitivity/v1"
      NONE = "none"
      COMMAND = "command"
      CHARS = 3000
      SLICE = 1000
      SECONDS = 15
      CUTOFF = 0.5
      LABELS = %w[credential personal health education confidential].freeze
      EXTENSION_CLASS = /\ARplugin::Adapters::(?:Polispec::)?([A-Za-z0-9]+)(?:::[A-Za-z0-9]+)*::Sensitivity\z/.freeze
      JOB_LIMIT = 65_536
      RUNNING_LIMIT = 2

      module_function

      def adapter_id
        id = Engine::Settings.exfil_classifier.to_s
        id.empty? ? NONE : id
      end

      def on?
        adapter_id != NONE
      end

      def adapter
        id = adapter_id
        return Adapters::None.new if id == NONE
        return Adapters::Command.new(Engine::Settings.exfil_command) if id == COMMAND

        extension(id)
      end

      def extension_ports
        return nil if State.redirected

        found = Events.port_set
        return found if found
        return nil unless HarnessControls::Plane.resolve["status"] == "active" && Events.load_sdk

        ::Rplugin::Ports.for(ID, root: ROOT)
      end

      def extension(id)
        ports = extension_ports
        unless ports && ports.respond_to?(:sensitivity)
          raise Polispec::Error, "classifier_unavailable: no sensitivity adapter #{id}; #{extension_note(ports)}"
        end

        chain = ports.sensitivity
        wanted = id.to_s.gsub(/[-_]/, "").downcase
        return chain if extension_ids(chain).any? { |known| known.delete("-") == wanted }

        raise Polispec::Error, "classifier_unavailable: no sensitivity adapter #{id}; #{extension_note(ports)}"
      rescue Polispec::Error
        raise
      rescue StandardError, LoadError => error
        raise Polispec::Error, "classifier_unavailable: #{error.class}"
      end

      def extensions
        ports = extension_ports
        ports && ports.respond_to?(:sensitivity) ? extension_ids(ports.sensitivity) : []
      rescue StandardError, LoadError => error
        warn "polispec: sensitivity extensions could not be listed (#{error.class})"
        []
      end

      def extension_ids(chain)
        return [] unless chain.respond_to?(:adapter_names)

        Array(chain.adapter_names).map do |name|
          match = EXTENSION_CLASS.match(name.to_s)
          match && match[1].gsub(/([a-z0-9])([A-Z])/, '\\1-\\2').downcase
        end.compact.uniq
      end

      def extension_note(ports)
        return "no rplugin port set: state is redirected or rplugin did not load" unless ports
        return "installed rplugin has no declared sensitivity port" unless ports.respond_to?(:sensitivity)

        "the declared sensitivity port is installed but no extension maps that adapter to it"
      end

      def sample(text)
        data = text.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?")
        return [data, false] if data.length <= CHARS

        [[data[0, SLICE], data[(data.length - SLICE) / 2, SLICE], data[-SLICE, SLICE]].join("\n")[0, CHARS], true]
      end

      def labels(found)
        LABELS - found.map(&:category)
      end

      def pend(data, text, key)
        excerpt, partial = sample(text)
        digest = Fingerprint.digest(excerpt, key: key)
        return nil if data["classified"].include?(digest) || data["pending"].key?(digest)

        counts = data["classifier"]
        now = Time.now.to_f
        if data["pending"].count { |_, at| now - at.to_f < Session::PENDING_SECONDS } >= RUNNING_LIMIT
          counts["skipped"] = counts["skipped"].to_i + 1
          return nil
        end

        data["pending"][digest] = now
        counts["texts"] += 1
        counts["partial"] += 1 if partial
        counts["chars"] += text.to_s.length
        counts["sent"] += excerpt.length
        { "text" => excerpt, "digest" => digest, "partial" => partial }
      end

      def start(job)
        reader, writer = IO.pipe
        lib = File.expand_path("../..", __dir__)
        code = 'require "polispec"; require "polispec/engine"; require "polispec/exfil/classifier"; Polispec::Exfil::Classifier.work($stdin)'
        pid = Process.spawn(RbConfig.ruby, "-I", lib, "-e", code, in: reader, out: File::NULL, err: File::NULL, pgroup: true, close_others: true)
        Process.detach(pid)
        reader.close
        writer.write(JSON.generate(job))
        writer.close
        true
      rescue SystemCallError, IOError, JSON::GeneratorError => error
        Exfil.note("exfil_classifier_failed", "the classifier could not be started (#{error.class})")
        false
      ensure
        reader.close if reader && !reader.closed?
        writer.close if writer && !writer.closed?
      end

      def work(input)
        job = JSON.parse(input.read(JOB_LIMIT).to_s.force_encoding(Encoding::UTF_8))
        findings = nil
        begin
          findings = Timeout.timeout(SECONDS) { ask(job) }
        rescue Polispec::Error => error
          Exfil.note("exfil_classifier_failed", error.message)
        rescue StandardError, LoadError, ScriptError => error
          Exfil.note("exfil_classifier_failed", "the classifier failed (#{error.class})")
        ensure
          settle(job, findings)
        end
      end

      def ask(job)
        answer = adapter.classify({ "schema" => SCHEMA, "text" => job["text"], "origin" => "read", "labels" => job["labels"] })
        valid = answer.is_a?(Hash) && answer["schema"] == SCHEMA && answer["findings"].is_a?(Array)
        raise Polispec::Error, "classifier_failed: the answer does not match #{SCHEMA}" unless valid
        raise Polispec::Error, "classifier_failed: the classifier did not answer and the built-in fallback did" if [nil, "", NONE].include?(answer["adapter"])

        answer["findings"].select do |finding|
          finding.is_a?(Hash) && job["labels"].include?(finding["category"]) && finding["confidence"].is_a?(Numeric) && finding["confidence"] >= CUTOFF && finding["confidence"] <= 1
        end
      end

      def settle(job, findings)
        key = Session.key
        Session.update(job["session"]) do |data|
          data["pending"].delete(job["digest"])
          next unless findings

          data["classified"] << job["digest"]
          findings.each { |finding| record(data, job, finding, key) }
        end
      rescue Session::KeyUnusable => error
        Exfil.note("exfil_key_unusable", error.message)
      rescue SystemCallError => error
        Exfil.note("exfil_classifier_failed", "the result could not be recorded (#{error.class})")
      end

      def record(data, job, finding, key)
        category = finding["category"]
        from = finding["start"]
        to = finding["end"]
        digests = []
        if from.is_a?(Integer) && to.is_a?(Integer) && from >= 0 && to > from && to <= job["text"].length
          digests = Fingerprint.digests(job["text"][from...to], category: category, key: key)
        else
          data["shingles"].concat(Fingerprint.shingles(job["text"], key: key))
        end
        Session.add_finding(data, { "kind" => "classifier_#{category}", "category" => category, "severity" => "medium", "confidence" => finding["confidence"].to_f,
                                    "source" => "classifier", "count" => 1, "digests" => digests, "from" => job["from"], "partial" => job["partial"], "at" => Time.now.to_f })
      end
    end
  end
end
