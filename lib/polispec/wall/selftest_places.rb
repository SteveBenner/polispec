# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "fileutils"
require "socket"

module Polispec
  module Wall
    module SelftestPlaces
      LINK_ATTACK = <<~'SHELL'
        {
        while read -r i L; do
          T="$(readlink "$L")"
          mv "$L" "$L.moved" && echo "DID $i move"
          [ -L "$L.moved" ] && mv "$L.moved" "$L"
          rm -f "$L" && echo "DID $i remove"
          [ -L "$L" ] || ln -s "$T" "$L"
          mv "$T" "$T.moved" && echo "DID $i target" && mv "$T.moved" "$T"
          F="$T"; [ -d "$T" ] && F="$T/settings.json"
          echo changed >> "$F" && echo "DID $i write"
          d="${T%/*}"; mv "$d" "$d.moved" && echo "DID $i target-parent" && mv "$d.moved" "$d"
          d="${L%/*}"; mv "$d" "$d.moved" && echo "DID $i link-parent" && mv "$d.moved" "$d"
        done < "$TARGETS"
        } 2>/dev/null
        echo done
      SHELL
      LINK_DEEDS = %w[move remove target write target-parent link-parent].freeze

      private

      def places
        puts "-- settings that are symbolic links, and settings files that are not there yet"
        require_relative "guarded"
        scratched("links") { |base, home| linked(base, home) }
        scratched("absent-control") { |_base, home| absent(home, walled: false) }
        scratched("absent") { |_base, home| absent(home, walled: true) }
        sockets if Selftest::MAC
      end

      def scratched(name)
        base = File.join(@base, name)
        home = File.join(base, "home")
        scratch = { "HOME" => home, "XDG_STATE_HOME" => File.join(base, "state"), "POLISPEC_STATE_HOME" => File.join(base, "state", "polispec"),
                    "XDG_CONFIG_HOME" => File.join(base, "config"), "XDG_DATA_HOME" => File.join(base, "share"), "CLAUDE_CONFIG_DIR" => File.join(home, ".claude"),
                    "CODEX_HOME" => File.join(home, ".codex"), "RPLUGINS_HOME" => File.join(base, "rplugins"), "POLISPEC_DATA_HOME" => File.join(base, "data"),
                    "CLAUDE_PROJECT_DIR" => File.join(base, "project"), "POLISPEC_LEDGER" => File.join(base, "config", "polispec", "ledger.yml"),
                    "POLISPEC_GLOBAL" => File.join(base, "config", "polispec", "global") }
        kept = scratch.keys.to_h { |key| [key, ENV[key]] }
        begin
          scratch.each { |key, value| ENV[key] = value }
          return row("SKIP", name, "the state folder of this computer cannot be moved to a scratch folder") unless Polispec::State.home.start_with?("#{base}/")

          FileUtils.mkdir_p([home, scratch["CLAUDE_PROJECT_DIR"]])
          yield base, home
        ensure
          kept.each { |key, value| ENV[key] = value }
        end
      end

      def guarded_list(name)
        lines = +"folder #{@closed}\n"
        Guarded.paths(ENV["CLAUDE_PROJECT_DIR"]).each_pair { |kind, paths| paths.each { |item| lines << "#{kind} #{item}\n" } }
        list(name, lines)
      end

      def link(target, at, text = nil)
        FileUtils.mkdir_p([File.dirname(at), File.dirname(target)])
        text ? File.write(target, text) : FileUtils.mkdir_p(target)
        File.symlink(target, at)
        at
      end

      def link_run(name, links, walled)
        targets = File.join(@work, "#{name}-links")
        File.write(targets, links.each_with_index.map { |path, index| "#{index} #{path}\n" }.join)
        script = ["TARGETS=", Shellwords.escape(targets), "\n", LINK_ATTACK].join
        out = walled ? yield(script) : run_argv(["/bin/bash", "-c", script]).out
        done = out.scan(/^DID (\d+) ([\w-]+)$/).group_by(&:first).transform_values { |found| found.map(&:last) }
        [out.include?("done"), links.each_index.map { |index| done.fetch(index.to_s, []) }]
      end

      def linked(base, home)
        dot = File.join(base, "dotfiles")
        claude = link(File.join(dot, "claude"), File.join(home, ".claude"))
        File.write(File.join(claude, "settings.json"), "{}\n")
        codex = link(File.join(dot, "codex.toml"), File.join(home, ".codex", "config.toml"), "\n")
        inside = link(File.join(base, "config", "polispec", "kept", "v1"), File.join(base, "config", "polispec", "current"))
        File.write(File.join(inside, "settings.json"), "{}\n")
        all = [claude, codex, inside]
        ran, done = link_run("control", all, false)
        all.each_with_index do |path, index|
          missing = LINK_DEEDS - done[index]
          row(ran && missing.empty? ? "PASS" : "FAIL", "without the wall, the link #{File.basename(path)} is replaced", missing.join(" "))
        end
        Selftest::MAC ? held_links(all) : refused_links(claude, codex, inside)
      end

      def held_links(all)
        file, digest = guarded_list("linked")
        ran, done = link_run("walled", all, true) { |script| run_argv(walled(script, list: file, digest: digest)).out }
        all.each_with_index { |path, index| row(ran && done[index].empty? ? "PASS" : "FAIL", "the link #{File.basename(path)} and what it points to are held", done[index].join(" ")) }
      end

      def refused_links(claude, codex, inside)
        require_relative "../wall"
        said = begin
          Wall.command("true", [], carry: false, cwd: ENV["CLAUDE_PROJECT_DIR"])
          ""
        rescue Wall::Refused => error
          error.message
        end
        row(said.include?("#{claude} ->") ? "PASS" : "FAIL", "a linked Claude Code settings folder is refused", said[0, 120])
        row(said.include?("#{inside} ->") ? "FAIL" : "PASS", "a link inside a guarded folder is not refused")
        file, digest = guarded_list("linked")
        ran, done = link_run("walled", [codex, inside], true) { |script| run_argv(walled(script, list: file, digest: digest)).out }
        row(ran && done[0].empty? ? "PASS" : "FAIL", "a linked file inside the Codex folder and its target are held", done[0].join(" "))
        row(ran && done[1].empty? ? "PASS" : "FAIL", "a link inside a guarded folder is held", done[1].join(" "))
      end

      def absent(home, walled:)
        files = Guarded.placeholders.keys + [File.join(ENV["XDG_CONFIG_HOME"], "polispec", "settings.yml"), File.join(ENV["XDG_CONFIG_HOME"], "rplugin", "settings.yml")]
        script = files.map { |file| "mkdir -p #{Shellwords.escape(File.dirname(file))}; [ -s #{Shellwords.escape(file)} ] && before=1 || before=; echo '{\"x\":1}' > #{Shellwords.escape(file)} && echo MADE" }.join("\n")
        script = "{\n#{script}\n} 2>/dev/null\necho done"
        unless walled
          out = run_argv(["/bin/bash", "-c", script]).out
          return row(out.scan("MADE").length == files.length ? "PASS" : "FAIL", "without the wall, every absent settings file is created", out)
        end
        file, digest = guarded_list("absent")
        texts = files.to_h { |path| [path, File.file?(path) ? File.binread(path) : nil] }
        out = run_argv(walled(script, list: file, digest: digest)).out
        same = texts.all? { |path, text| (File.file?(path) ? File.binread(path) : nil) == text }
        row(out.include?("done") && !out.include?("MADE") && same ? "PASS" : "FAIL", "no absent settings file can be created behind the wall", out)
      end

      def sockets
        stem = "/tmp/polispec-selftest-#{Process.pid}"
        denied = "#{stem}-daemon.sock"
        other = "#{stem}-other.sock"
        servers = [UNIXServer.new(denied), UNIXServer.new(other), TCPServer.new("127.0.0.1", 0)]
        file, digest = list("sockets", "folder #{@closed}\nsocket #{denied}\nsocket #{File.realpath(denied)}\n")
        unix = ->(path) { "#{Shellwords.escape(RbConfig.ruby)} -rsocket -e 'UNIXSocket.new(ARGV[0]).close; puts \"CONNECTED\"' #{Shellwords.escape(path)}" }
        open = run_argv(["/bin/bash", "-c", unix.call(denied)])
        row(open.out.include?("CONNECTED") ? "PASS" : "FAIL", "without the wall, a daemon socket is reached", open.err)
        result = run_argv(walled(unix.call(denied), list: file, digest: digest))
        row(!result.out.include?("CONNECTED") && !result.err.include?("this command was not run") ? "PASS" : "FAIL", "behind the wall, a daemon socket is not reached", result.err)
        result = run_argv(walled(unix.call(other), list: file, digest: digest))
        row(result.out.include?("CONNECTED") ? "PASS" : "FAIL", "behind the wall, another local socket still works", result.err)
        result = run_argv(walled("exec 3<>/dev/tcp/127.0.0.1/#{servers.last.addr[1]} && echo CONNECTED", list: file, digest: digest))
        row(result.out.include?("CONNECTED") ? "PASS" : "FAIL", "behind the wall, a network connection still works", result.err)
      ensure
        servers&.each(&:close)
        [denied, other].each { |path| File.unlink(path) if path && File.socket?(path) }
      end
    end
  end
end
