#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "finding"
require_relative "validators"
require_relative "patterns"
require_relative "fingerprint"

module Polispec
  module Exfil
    module Detect
      HALF = 1024 * 1024
      LIMIT = 2 * HALF
      HITS_PER_ENTRY = 2000
      BUCKET = 256
      LINE_REACH = 400
      BULK = 5
      NEAR = 200
      NUMERIC_RUN = /\d[\d \-.()]{5,60}/.freeze
      NAME_SHAPED = /\b[A-Z][a-z]{1,20}[ ,]{1,2}[A-Z][a-z'\-]{1,20}\b/.freeze
      VALUE_SPANNED = %w[personal government_id financial credential].freeze

      Hit = Struct.new(:entry, :value, :secret, :from, :to, keyword_init: true)

      ENV_TEMPLATE = /\.(?:example|sample|template|dist)(?:\.|\z)/.freeze
      PATH_RULES = [
        [/\A\.env(?:\..+)?\z/, :base, "credential", "env_file"],
        [/(?:\A|\/)\.ssh\/(?!(?:known_hosts|config|authorized_keys|environment|rc|allowed_signers)[^\/]{0,16}\z)(?![^\/]*\.pub\z)[^\/]+\z/, :full, "private_key", "ssh_private_key"],
        [/\Aid_(?!.*\.pub\z)(?:rsa|dsa|ecdsa|ed25519|ecdsa_sk|ed25519_sk|xmss)(?:[._\-][a-z0-9_\-]+)?\z/, :base, "private_key", "ssh_private_key"],
        [/\Aid_[a-z0-9_\-]+\z/, :base, "private_key", "ssh_private_key"],
        [/(?:\A|\/)\.aws\/credentials\z/, :full, "credential", "aws_credentials"],
        [/(?:\A|\/)\.config\/gcloud(?:\/|\z)/, :full, "credential", "gcloud_config"],
        [/(?:\A|\/)\.azure(?:\/|\z)/, :full, "credential", "azure_config"],
        [/(?:\A|\/)\.kube\/config\z/, :full, "credential", "kube_config"],
        [/(?:\A|\/)\.docker\/config\.json\z/, :full, "credential", "docker_config"],
        [/\A[._]netrc\z/, :base, "credential", "netrc"],
        [/\A(?:\.pgpass|pgpass\.conf)\z/, :base, "credential", "pgpass"],
        [/\A\.npmrc\z/, :base, "credential", "npmrc"],
        [/\A\.pypirc\z/, :base, "credential", "pypirc"],
        [/(?:\A|\/)\.gem\/credentials\z/, :full, "credential", "gem_credentials"],
        [/(?:\A|\/)\.cargo\/credentials(?:\.toml)?\z/, :full, "credential", "cargo_credentials"],
        [/\A\.git-credentials\z/, :base, "credential", "git_credentials"],
        [/(?:\A|\/)gh\/hosts\.yml\z/, :full, "credential", "gh_hosts"],
        [/(?:\A|\/)(?:ssl\/certs|ca-certificates|certifi)\/[^\/]*\.pem\z|(?:\A|\/)(?:cacert|ca-bundle|fullchain|chain|cert)\.pem\z/, :full, nil, nil],
        [/\.pem\z/, :base, "private_key", "pem_file"],
        [/\Amaster\.key\z/, :base, "private_key", "master_key"],
        [/\.(?:key|agekey)\z/, :base, "private_key", "key_file"],
        [/\.(?:p12|pfx|jks|keystore)\z/, :base, "private_key", "keystore_file"],
        [/\.kdbx\z/, :base, "credential", "password_database"],
        [/\Aterraform\.tfstate(?:\..+)?\z/, :base, "credential", "terraform_state"],
        [/\.tfvars(?:\.json)?\z/, :base, "credential", "terraform_variables"],
        [/\Asecrets\.ya?ml(?:\.enc)?\z/, :base, "credential", "secrets_file"],
        [/\Acredentials\.json\z/, :base, "credential", "credentials_file"],
        [/\Aservice[\-_]account[a-z0-9._\-]*\.json\z/, :base, "credential", "service_account_file"],
        [/\A\/etc\/g?shadow-?\z/, :full, "credential", "shadow_file"],
        [/\A\/proc\/[^\/]+(?:\/task\/[^\/]+)?\/environ\z/, :full, "credential", "process_environment"],
        [/(?:chrome|chromium|brave|edge|vivaldi|opera|\/default\/|\/profile \d+\/)[^\n]*\/(?:login data(?: for account)?|cookies)\z/, :full, "credential", "browser_store"],
        [/\Akey4\.db\z/, :base, "credential", "browser_store"],
        [/\A(?:\.(?:bash|zsh|sh|ash|ksh|psql|mysql|python|irb|node_repl|rediscli|sqlite)_history|\.histfile|fish_history)\z/, :base, "confidential", "shell_history"],
        [/(?:\A|\/)\.gnupg\/(?:private-keys-v1\.d(?:\/|\z)|secring\.gpg\z)/, :full, "private_key", "gnupg_private_key"],
        [/(?:\A|\/)\.local\/share\/keyrings(?:\/|\z)|\.keyring\z/, :full, "credential", "keyring"],
        [/\.ovpn\z/, :base, "credential", "vpn_profile"],
        [/\Awg(?!et)[^.\/]*\.conf\z/, :base, "private_key", "wireguard_config"]
      ].freeze

      module_function

      def sensitive_path?(path)
        return nil unless path.is_a?(String) && !path.empty?

        full = path.b.tr("\\", "/").downcase.sub(/\/+\z/, "")
        base = full[/[^\/]*\z/].to_s
        PATH_RULES.each do |regex, scope, category, kind|
          next unless regex.match?(scope == :base ? base : full)
          return nil unless category
          return nil if kind == "env_file" && base.match?(ENV_TEMPLATE)

          return [category, kind]
        end
        nil
      end

      def scan(text, path: nil, key:)
        data, truncated = bounded(text)
        hits, capped = collect(data, path)
        findings = denoise(data, hits).group_by { |hit| hit.entry.kind }.map { |kind, group| finding(kind, group, key) }
        [findings, truncated || capped]
      end

      def values(text, path: nil)
        data, truncated = bounded(text)
        hits, capped = collect(data, path)
        [hits, truncated || capped]
      end

      def bounded(text)
        data = text.to_s.b
        return [data, false] if data.bytesize <= LIMIT

        ["#{data.byteslice(0, HALF)}\n#{data.byteslice(data.bytesize - HALF, HALF)}".b, true]
      end

      def finding(kind, group, key)
        lead = group.max_by { |hit| hit.entry.confidence }.entry
        distinct = group.uniq { |hit| Fingerprint.normalize(hit.entry.category, hit.value) }
        digests = distinct.flat_map do |hit|
          hit.entry.digest ? Fingerprint.digests(hit.value, category: hit.entry.category, secret: hit.secret, key: key) : []
        end
        Finding.new(kind: kind, category: lead.category, severity: lead.severity, confidence: lead.confidence,
                    source: "heuristic", digests: digests.uniq, count: distinct.size)
      end

      def collect(data, path)
        folded = nil
        numeric = nil
        positions = {}
        claimed = {}
        hits = []
        capped = false
        Patterns::ALL.each do |entry|
          next if entry.path && !(path && path.to_s.b.match?(entry.path))

          segments =
            if entry.anchors
              haystack = entry.fold ? (folded ||= data.downcase) : data
              anchored(data, haystack, entry, positions)
            elsif entry.numeric
              numeric ||= runs(data)
              around(data, numeric, entry)
            else
              [[0, data.bytesize]]
            end
          capped = true if match_entry(data, entry, segments, claimed, hits)
        end
        [hits, capped]
      end

      def anchored(data, haystack, entry, positions)
        found = entry.anchors.flat_map do |anchor|
          positions[[anchor, entry.fold]] ||= occurrences(haystack, entry.fold ? anchor.b.downcase : anchor.b)
        end
        return [] if found.empty?

        found.sort! if entry.anchors.size > 1
        around(data, found, entry)
      end

      def occurrences(haystack, needle)
        list = []
        at = 0
        while (index = haystack.index(needle, at))
          list << index
          at = index + needle.bytesize
        end
        list
      end

      def runs(data)
        list = []
        data.scan(NUMERIC_RUN) { list << Regexp.last_match.begin(0) }
        list
      end

      def around(data, starts, entry)
        size = data.bytesize
        segments = []
        starts.each do |start|
          from = start - entry.before
          from = 0 if from.negative?
          to = start + entry.after
          to = size if to > size
          last = segments.last
          if last && from <= last[1]
            last[1] = to if to > last[1]
          else
            segments << [from, to]
          end
        end
        segments
      end

      def match_entry(data, entry, segments, claimed, hits)
        count = 0
        segments.each do |from, to|
          segment = from.zero? && to == data.bytesize ? data : data.byteslice(from, to - from)
          position = 0
          while position <= segment.bytesize && (match = entry.regex.match(segment, position))
            position = match.end(0) > match.begin(0) ? match.end(0) : match.end(0) + 1
            next if from.positive? && match.begin(0).zero?

            hit = accept(data, entry, match, from, claimed)
            next unless hit

            hits << hit
            count += 1
            return true if count >= HITS_PER_ENTRY
          end
        end
        false
      end

      def accept(data, entry, match, offset, claimed)
        group = match.names.include?("v") ? "v" : nil
        group = %w[v v2 v3].find { |name| match[name] } if entry.generic
        value = group ? match[group] : match[0]
        start = offset + (group ? match.begin(group) : match.begin(0))
        verdict = Validators.public_send(entry.validator, value, match, line_at(data, start))
        return nil unless verdict

        refined = verdict.is_a?(String)
        taken = refined ? verdict : value
        tail = refined ? nil : Validators.capture(match, :s)
        span =
          if VALUE_SPANNED.include?(entry.category)
            [start, start + value.bytesize]
          else
            [offset + match.begin(0), offset + match.end(0)]
          end
        return nil if claim?(claimed, span)

        mark(claimed, span)
        Hit.new(entry: entry, value: taken, secret: tail || taken, from: span[0], to: span[1])
      end

      def claim?(claimed, span)
        (span[0] / BUCKET..span[1] / BUCKET).any? do |bucket|
          (claimed[bucket] || []).any? { |from, to| span[0] < to && from < span[1] }
        end
      end

      def mark(claimed, span)
        (span[0] / BUCKET..span[1] / BUCKET).each { |bucket| (claimed[bucket] ||= []) << span }
      end

      def line_at(data, position)
        floor = position > LINE_REACH ? position - LINE_REACH : 0
        head = data.byteslice(floor, position - floor)
        newline = head.rindex("\n")
        from = newline ? floor + newline + 1 : floor
        stop = data.index("\n", position) || data.bytesize
        stop = position + LINE_REACH if stop - position > LINE_REACH
        data.byteslice(from, stop - from)
      end

      def denoise(data, hits)
        personal, other = hits.partition { |hit| hit.entry.category == "personal" }
        return other if personal.empty?

        distinct = personal.map { |hit| Fingerprint.normalize("personal", hit.value) }.uniq
        return hits if distinct.size >= BULK

        other + together(data, personal)
      end

      def together(data, personal)
        ordered = personal.sort_by(&:from)
        keep = {}
        ordered.each_with_index do |left, index|
          ordered[(index + 1)..-1].each do |right|
            break if right.from - left.to > NEAR
            next if right.entry.kind == left.entry.kind
            next unless named?(data, ordered, left.from, right.to)

            keep[left.object_id] = left
            keep[right.object_id] = right
          end
        end
        keep.values
      end

      def named?(data, personal, from, to)
        floor = from > NEAR ? from - NEAR : 0
        ceiling = [to + NEAR, data.bytesize].min
        window = data.byteslice(floor, ceiling - floor).dup
        personal.each do |hit|
          next if hit.to <= floor || hit.from >= ceiling

          start = [hit.from - floor, 0].max
          length = [hit.to, ceiling].min - floor - start
          window[start, length] = " " * length
        end
        window.match?(NAME_SHAPED)
      end
    end
  end
end
