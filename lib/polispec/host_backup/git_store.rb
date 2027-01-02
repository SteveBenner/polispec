#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "digest"
require "fileutils"
require_relative "error"
require_relative "process"
require_relative "store"

module Polispec
  module HostBackup
    class GitStore
      TIMEOUT_S = 600
      PROBE_S = 20
      STALE_LOCK_S = 60
      ATTRIBUTES = "* -text -filter -ident !eol !working-tree-encoding\n"
      MANIFEST = "manifest.json"
      CONFIG = [
        "core.hooksPath=/dev/null", "core.autocrlf=false", "core.safecrlf=false", "core.quotePath=false", "core.fsmonitor=false",
        "core.untrackedCache=false", "core.excludesFile=/dev/null", "core.attributesFile=/dev/null", "core.protectNTFS=false",
        "core.protectHFS=false", "core.precomposeUnicode=false", "commit.gpgSign=false", "tag.gpgSign=false", "gc.auto=0",
        "maintenance.auto=false", "user.name=polispec", "user.email=polispec@localhost", "safe.bareRepository=explicit"
      ].flat_map { |pair| ["-c", pair] }.freeze

      def self.version
        outcome = Run.capture(["git", "--version"], timeout: PROBE_S)
        outcome.ok ? outcome.out.to_s.strip : nil
      rescue Errno::ENOENT, Errno::EACCES
        nil
      end

      def self.environment(home)
        cleared = ENV.keys.grep(/\AGIT_/).to_h { |name| [name, nil] }
        cleared.merge(
          "GIT_CONFIG_NOSYSTEM" => "1", "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_ATTR_NOSYSTEM" => "1", "GIT_TERMINAL_PROMPT" => "0",
          "HOME" => home, "XDG_CONFIG_HOME" => File.join(home, "no-config")
        )
      end

      def initialize
        @dir = Store.repo_dir
        @files = File.join(@dir, "files")
        @written = {}
      end

      def git(*args, input: nil)
        argv = ["git", *CONFIG, "--git-dir", File.join(@dir, ".git"), "--work-tree", @dir, *args]
        outcome = Run.capture(argv, env: self.class.environment(Store.root).merge("PWD" => @dir), timeout: TIMEOUT_S, input: input, dir: Store.root)
        raise Failed, "git #{args.first} failed in #{@dir}: #{outcome.err.lines.last.to_s.strip}" unless outcome.ok

        outcome.out
      end

      def open!
        Store.safe_dir!(@dir, create: true)
        dot = File.join(@dir, ".git")
        unless Store.safe_dir!(dot)
          outcome = Run.capture(["git", "init", "--quiet", "--template=", @dir], env: self.class.environment(Store.root), timeout: TIMEOUT_S, dir: Store.root)
          raise Failed, "git init failed in #{@dir}: #{outcome.err.lines.last.to_s.strip}" unless outcome.ok

          Store.safe_dir!(dot)
        end
        clear_stale_lock(dot)
        refuse_remote!
        info = File.join(dot, "info")
        Store.safe_dir!(info, create: true)
        attributes = File.join(info, "attributes")
        Store.safe_file!(attributes)
        File.open(attributes, File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0o600) { |handle| handle.write(ATTRIBUTES) }
        Store.safe_dir!(@files, create: true)
        self
      end

      def clear_stale_lock(dot)
        lock = File.join(dot, "index.lock")
        stat = Store.lstat(lock)
        return unless stat
        raise Failed, "#{lock} exists; another git process is working in the backup repository" if Time.now - stat.mtime < STALE_LOCK_S

        File.delete(lock)
      end

      def remote?
        !git("config", "--local", "--list", "--name-only").lines.grep(/\Aremote\./).empty?
      end

      def refuse_remote!
        return unless remote? || !git("remote").strip.empty?

        raise Failed, "the backup repository #{@dir} has a remote; polispec never adds one and never pushes, so remove it with git -C #{@dir} remote remove <name>"
      end

      def add(stored, bytes)
        target = File.join(@dir.b, stored)
        make_parents(stored)
        stat = Store.lstat(target)
        FileUtils.remove_entry(target) if stat && !stat.file?
        unless stat && stat.file? && stat.size == bytes.bytesize && File.binread(target) == bytes
          File.open(target, File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0o600) do |handle|
            handle.binmode
            handle.write(bytes)
          end
        end
        @written[stored] = blob(bytes)
      end

      def make_parents(stored)
        current = @dir.b
        stored.split("/".b)[0...-1].each do |part|
          current = File.join(current, part)
          stat = Store.lstat(current)
          next if stat && stat.directory?

          File.delete(current) if stat
          Dir.mkdir(current, 0o700)
        end
      end

      def blob(bytes)
        Digest::SHA1.new.update("blob #{bytes.bytesize}\0").update(bytes).hexdigest
      end

      def prune(dir = @files.b, relative = "files".b)
        Dir.children(dir, encoding: Encoding::ASCII_8BIT).each do |name|
          path = File.join(dir, name)
          stored = File.join(relative, name)
          stat = File.lstat(path)
          if stat.directory?
            prune(path, stored)
            Dir.rmdir(path) if Dir.empty?(path)
          elsif !@written.key?(stored)
            File.delete(path)
          end
        end
      end

      def finish(manifest, subject)
        prune
        path = File.join(@dir, MANIFEST)
        Store.safe_file!(path)
        File.open(path, File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0o600) { |handle| handle.write(manifest) }
        git("add", "-A", "-f", "--", ".")
        git("commit", "--quiet", "--allow-empty", "--allow-empty-message", "--no-verify", "--no-gpg-sign", "-m", subject)
        commit = git("rev-parse", "HEAD").strip
        verify_tree(commit, manifest.b)
        commit
      end

      def tree(commit)
        git("ls-tree", "-r", "-z", "--full-tree", commit).split("\0".b).map do |row|
          meta, path = row.split("\t".b, 2)
          [path, meta.split(" ".b)[2]]
        end.to_h
      end

      def verify_tree(commit, manifest)
        expected = @written.merge(MANIFEST.b => blob(manifest))
        found = tree(commit)
        wrong = expected.find { |path, id| found[path] != id }
        raise Failed, "the commit does not hold the bytes that were read for #{wrong.first.dup.force_encoding(Encoding::UTF_8).scrub}" if wrong
        raise Failed, "the commit holds #{found.length - expected.length} files that this backup did not write" unless found.length == expected.length
      end

      def manifest_of(commit)
        git("cat-file", "blob", "#{commit}:#{MANIFEST}").force_encoding(Encoding::UTF_8)
      end

      def abort
        Trace.info("harness backup commit not made", repo: Trace.path(@dir))
      end

      def each_content(commit, wanted)
        ids = tree(commit)
        present = wanted.select { |path| ids.key?(path) }
        return if present.empty?

        stream = git("cat-file", "--batch", input: present.map { |path| "#{ids[path]}\n" }.join)
        offset = 0
        present.each do |path|
          newline = stream.index("\n".b, offset)
          raise Failed, "git cat-file returned a short answer" unless newline

          size = stream.byteslice(offset, newline - offset).split(" ".b)[2].to_i
          yield path, stream.byteslice(newline + 1, size)
          offset = newline + size + 2
        end
      end
    end
  end
end
