# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "fileutils"
require_relative "../exfil"
require_relative "session"
require_relative "../predicates"

module Polispec
  module Exfil
    module Remotes
      REPOS = 32
      TIPS = 2000
      MAX_BYTES = 1024 * 1024

      module_function

      def record(session_id, cwd)
        top = !session_id.to_s.empty? && Predicates.toplevel(cwd.to_s)
        return unless top

        now = state(top)
        all = load(session_id)
        return if now.nil? || all[top] == now

        all.delete(top)
        all[top] = now
        all.shift while all.length > REPOS
        save(session_id, all)
      end

      def recorded?(session_id, spec)
        top = Predicates.toplevel(spec["dir"].to_s)
        seen = top && load(session_id)[top]
        now = seen && state(top)
        return false unless now

        remote = spec["remote"].to_s
        url = now["urls"][remote]
        !url.nil? && seen["urls"][remote] == url && (now["tips"].fetch(remote, []) - seen["tips"].fetch(remote, [])).empty?
      end

      def state(top)
        config = Predicates.git_ok(top, "config", "--get-regexp", "^remote\\..*url$")
        refs = Predicates.git_ok(top, "for-each-ref", "--count=#{TIPS}", "--format=%(objectname) %(refname)", "refs/remotes")
        return nil if config.nil? || refs.nil?

        urls = {}
        config.each_line(chomp: true) do |line|
          key, value = line.split(" ", 2)
          name = key.to_s[/\Aremote\.(.+)\.(?:push)?url\z/m, 1]
          (urls[name] ||= []) << "#{key.end_with?('pushurl') ? 'push ' : ''}#{value}" if name
        end
        tips = {}
        refs.each_line(chomp: true) do |line|
          sha, ref = line.split(" ", 2)
          name = ref.to_s[%r{\Arefs/remotes/([^/]+)/}, 1]
          (tips[name] ||= []) << sha if name
        end
        { "urls" => urls, "tips" => tips }
      end

      def path(session_id)
        File.join(Exfil.dir, "remotes-#{Session.digest_of(session_id)}")
      end

      def load(session_id)
        file = path(session_id)
        secret = Session.read_key
        return {} unless secret && File.file?(file) && File.size(file) <= MAX_BYTES

        outer = JSON.parse(File.binread(file))
        body = outer["body"].to_s
        Session.secure_equal?(Session.sign(body, secret), outer["hmac"].to_s) ? JSON.parse(body) : {}
      rescue SystemCallError, JSON::ParserError, TypeError
        {}
      end

      def save(session_id, all)
        secret = Session.key
        body = JSON.generate(all)
        return if body.bytesize > MAX_BYTES

        FileUtils.mkdir_p(Exfil.dir, mode: 0o700)
        file = path(session_id)
        temp = "#{file}.#{Process.pid}"
        File.write(temp, JSON.generate("body" => body, "hmac" => Session.sign(body, secret)), perm: 0o600)
        File.rename(temp, file)
      end
    end
  end
end
