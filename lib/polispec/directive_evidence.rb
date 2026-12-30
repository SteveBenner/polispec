# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "digest"
require "json"

module Polispec
  class DirectiveEvidence
    LIMIT = 2_097_152
    STATES = %w[declared supported installed configured verified missing incompatible].freeze
    MAX_AGE = 3600

    def self.path(folder)
      File.join(Dir.home, ".local/state/polispec/directives", Digest::SHA256.hexdigest(folder) + ".json")
    end

    def initialize(folder)
      return unless folder
      @folder = File.realpath(folder)
      path = self.class.path(@folder)
      return unless File.exist?(path)
      report = JSON.parse(read(path, private_file: true))
      unless report.is_a?(Hash) && report["schema"] == "polispec.directive-evidence/v1" &&
             report["at"].is_a?(Integer) && report["harnesses"].is_a?(Hash)
        raise Error, "invalid directive evidence schema"
      end
      if !(Time.now.to_i - report["at"]).between?(0, MAX_AGE) || !current?(report["dependencies"])
        @warning = "Evidence expired or handler changed. Refresh probes."
        return
      end
      @snapshots = report["harnesses"]
      @configs = {}
    rescue JSON::ParserError, SystemCallError, IOError, Error
      @warning = "Evidence unreadable or invalid. Refresh probes."
    end

    def lookup(harness, id, row, path)
      return ["declared", @warning] if @warning
      snapshot = @snapshots && @snapshots[harness]
      return unless snapshot
      return ["declared", "Invalid evidence snapshot"] unless snapshot.is_a?(Hash) && snapshot["rows"].is_a?(Hash)
      entry = snapshot["rows"][id]
      return unless entry
      @configs[path] ||= Digest::SHA256.hexdigest(read(File.realpath(path)))
      unless entry.is_a?(Hash) && snapshot["config"] == @configs[path] && entry["source"] == row[:digest] &&
             STATES.include?(entry["status"]) && entry["probe"] == row[:probe]
        return ["declared", "Configuration or directive changed. Refresh probes."]
      end
      status = entry["status"]
      if status == "verified" && (!row[:probe] || entry["passed"] != true)
        return ["declared", "No passing behavioral probe"]
      end
      detail = entry["detail"].to_s.gsub(/[[:cntrl:]]/, " ")[0, 512]
      [status, detail]
    rescue SystemCallError, IOError, Error
      ["declared", "Cannot check harness configuration"]
    end

    private

    def current?(files)
      return false unless files.is_a?(Hash) && files.size.between?(1, 256)
      root = File.dirname(@folder)
      files.all? do |name, digest|
        next false unless name.match?(%r{\A(?:[\w-]+/){1,4}[\w.-]+\.(?:sh|py|rb|js)\z})
        path = File.join(root, name)
        File.realpath(path) == path && Digest::SHA256.hexdigest(read(path)) == digest
      end
    end

    def read(path, private_file: false)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        stat = file.stat
        raise Error, "invalid evidence input" unless stat.file? && stat.size <= LIMIT
        if private_file && (!stat.owned? || (stat.mode & 0o077).positive? || stat.nlink != 1)
          raise Error, "unsafe evidence report"
        end
        data = file.read(LIMIT + 1).to_s
        raise Error, "oversized evidence" if data.bytesize > LIMIT
        data
      end
    end
  end
end
