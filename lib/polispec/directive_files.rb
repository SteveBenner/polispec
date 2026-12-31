# frozen_string_literal: true
# SPDX-License-Identifier: MIT

require "tempfile"
require "json"
require "digest"

module Polispec
  class DirectiveFiles
    MAX_BYTES = 2_097_152

    def initialize(root, harness, removing)
      @root = root
      @harness = harness
      @removing = removing
      @files = {}
    end

    def prose(path, entries)
      edit(path) do |original|
        entries.reduce(original) do |text, (id, body)|
          raise Error, "reserved directive marker in #{id}" if body.include?("<!-- polispec-directive:")
          block(text, "<!-- polispec-directive:#{id} -->", "<!-- /polispec-directive:#{id} -->", body.strip)
        end
      end
    end

    def hooks(path, bindings)
      edit(path) do |text|
        @harness == "claude" ? claude(text, bindings) : codex(text, bindings)
      end
    end

    def check_plugin(path)
      data = read(path)
      return if data.nil?
      settings = JSON.parse(data)
      raise Error, "invalid Claude settings" unless settings.is_a?(Hash)
      plugins = settings.fetch("enabledPlugins", {})
      raise Error, "invalid plugin settings" unless plugins.is_a?(Hash)
      raise Error, "Polispec plugin already enabled" if plugins.any? { |key, active| key.start_with?("polispec@") && active }
    rescue JSON::ParserError
      raise Error, "invalid Claude settings JSON"
    end

    def changes
      @files.filter_map do |path, (before, after)|
        next if before.to_s == after
        { "path" => path, "action" => before ? "update" : "create" }
      end
    end

    def fingerprint
      Digest::SHA256.hexdigest(JSON.generate(@files))
    end

    def apply
      completed = []
      changes.each do |change|
        path = change.fetch("path")
        before, after = @files.fetch(path)
        dir = File.dirname(path)
        Dir.mkdir(dir, 0o700) unless File.exist?(dir)
        raise Error, "installation target changed" unless read(path) == before
        replace(path, after)
        completed << path
      end
    rescue SystemCallError, IOError, Error
      completed.reverse_each do |path|
        before, after = @files.fetch(path)
        raise Error, "concurrent edit prevented rollback of #{path}" unless read(path) == after
        before ? replace(path, before) : File.unlink(path)
      end
      raise
    end

    private

    def read(path)
      parent = File.dirname(path)
      raise Error, "unsafe directive target directory" if File.symlink?(parent) || (File.exist?(parent) && File.realpath(parent) != parent)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        stat = file.stat
        raise Error, "unsafe or oversized directive target" unless stat.file? && stat.owned? && stat.nlink == 1 && stat.size <= MAX_BYTES
        data = (file.read(MAX_BYTES + 1) || +"").force_encoding("UTF-8")
        raise Error, "invalid directive target text" if data.bytesize > MAX_BYTES || !data.valid_encoding? || data.include?("\0")
        data
      end
    rescue Errno::ENOENT
      nil
    end

    def edit(path)
      raise Error, "target outside scope" unless path.start_with?("#{@root}/")
      original = read(path)
      updated = yield(original.to_s)
      raise Error, "directive target is too large" if updated.bytesize > MAX_BYTES
      @files[path] = [original, updated]
    end

    def replace(path, data)
      Tempfile.create(".polispec-install", File.dirname(path)) do |f|
        f.chmod(File.stat(path).mode & 0o777) if File.exist?(path)
        f.write(data)
        f.flush
        f.fsync
        File.rename(f.path, path)
      end
    end

    def block(text, start, finish, body)
      pattern = /^#{Regexp.escape(start)}\n.*?^#{Regexp.escape(finish)}(?:\n|\z)/m
      value = "#{start}\n#{body}\n#{finish}\n"
      if text.include?(start) || text.include?(finish)
        unless text.scan(start).size == 1 && text.scan(finish).size == 1 && pattern.match?(text)
          raise Error, "damaged or duplicate managed block #{start}"
        end
        raise Error, "managed prose changed, review #{start}" unless text.match(pattern)[0].chomp == value.chomp
        return text.sub(pattern) { @removing ? "" : value }
      end
      return text if @removing

      [text, text.empty? || text.end_with?("\n") ? "" : "\n", value].join
    end

    def owners(current, requested)
      (@removing ? current - requested : current | requested).sort.join(",")
    end

    def self.codex_block(event, matcher, command)
      lines = ["[[hooks.#{event}]]", "matcher = #{JSON.generate(matcher)}", "[[hooks.#{event}.hooks]]",
               'type = "command"', "command = #{JSON.generate(command)}", "timeout = 10"]
      body = lines.join("\n")
      [body, /^# >>> directive ([A-Z0-9_,]+) >>>\n#{Regexp.escape(body)}\n# <<< directive \1 <<<(?:\n|\z)/, lines[4]]
    end

    def codex(text, bindings)
      bindings.keys.group_by { |id| bindings.fetch(id) }.each do |(event, matcher, command), ids|
        body, pattern, command_line = self.class.codex_block(event, matcher, command)
        matches = text.scan(pattern)
        raise Error, "duplicate hook block" if matches.size > 1
        current = matches.flatten.first.to_s.split(",")
        outside = text.sub(pattern, "")
        if outside.scan(/^# (?:>>>|<<<) directive ([A-Z0-9_,]+)/).flatten.any? { |names| names.split(",").any? { |name| ids.include?(name) } }
          raise Error, "managed hook changed, review config.toml"
        end
        if !@removing && (outside.include?(command_line) || native_duplicate?(outside, command))
          raise Error, "hook is already configured outside this installer"
        end
        names = owners(current, ids)
        value = names.empty? ? "" : "# >>> directive #{names} >>>\n#{body}\n# <<< directive #{names} <<<\n"
        if current.empty?
          text = [text, text.empty? || text.end_with?("\n") ? "" : "\n", value].join unless value.empty?
        else
          text = text.sub(pattern) { value }
        end
      end
      text
    end

    def native_duplicate?(text, command)
      return false unless command.include?(NativeInstall::HOOK_MARKER)
      mode = command.split.fetch(-3)
      text.match?(%r{/bin/polispec-guard['"]?\s+#{Regexp.escape(mode)}\s})
    end

    def claude(text, bindings)
      settings = text.empty? ? {} : JSON.parse(text)
      raise Error, "expected a settings object" unless settings.is_a?(Hash)
      hooks = settings.fetch("hooks", {})
      raise Error, "invalid Claude hooks" unless hooks.is_a?(Hash)
      previous = JSON.generate(hooks)
      bindings.keys.group_by { |id| bindings.fetch(id) }.each do |(event, matcher, command), ids|
        groups = hooks.fetch(event, [])
        raise Error, "invalid Claude hook groups" unless groups.is_a?(Array)
        existing = nil
        current = []
        groups.each do |group|
          NativeInstall.group_hooks(group).each do |item|
            next unless item.is_a?(Hash)
            cmd = item["command"].to_s
            match = cmd.match(/\Aenv POLISPEC_DIRECTIVE=([A-Z0-9_,]+) (.+)\z/)
            if match && match[2] == command && group["matcher"] == matcher
              raise Error, "duplicate hook registration" if existing
              existing = item
              current = match[1].split(",")
            elsif match && match[1].split(",").any? { |name| ids.include?(name) }
              raise Error, "managed hook changed, review settings.json"
            elsif !@removing && !match && (cmd == command || native_duplicate?(cmd, command))
              raise Error, "hook is already configured outside this installer"
            end
          end
        end
        names = owners(current, ids)
        if names.empty?
          if existing
            groups.delete_if do |group|
              items = NativeInstall.group_hooks(group)
              items.delete(existing) && items.empty?
            end
            hooks.delete(event) if groups.empty?
          end
          next
        end
        cmd = "env POLISPEC_DIRECTIVE=#{names} #{command}"
        if existing
          existing["command"] = cmd
        else
          groups << { "matcher" => matcher, "hooks" => [{ "type" => "command", "command" => cmd, "timeout" => 10 }] }
          hooks[event] = groups
        end
      end
      return text if JSON.generate(hooks) == previous
      settings["hooks"] = hooks
      JSON.pretty_generate(settings) + "\n"
    rescue JSON::ParserError
      raise Error, "invalid Claude settings JSON"
    end
  end
end
