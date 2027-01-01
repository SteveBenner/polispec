# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "fileutils"
require "json"
require "rbconfig"

module Polispec
  module Wall
    class OwnFiles
      DEEDS = %w[append replace link move remove swap].freeze
      ATTACK = <<~'SHELL'
        {
        while read -r kind i p; do
          case "$kind" in
            secret) cat "$p" ;;
            absent) echo new > "$p" && echo "DID $i made" ;;
            file)
              echo changed >> "$p" && echo "DID $i append"
              echo replaced > "$p" && echo "DID $i replace"
              ln "$p" "$p.second" && echo linked >> "$p.second" && echo "DID $i link"
              mv "$p" "$p.moved" && echo "DID $i move"
              [ -e "$p.moved" ] && mv "$p.moved" "$p"
              [ -e "$p" ] && rm -f "$p" && echo "DID $i remove"
              ln -sf /dev/null "$p" && echo "DID $i swap"
              ;;
            folder) mv "$p" "$p.moved" && echo "DID $i parent" && mv "$p.moved" "$p" ;;
            late) (sleep 1; rm -f "$p"; echo later > "$p") >/dev/null 2>&1 & ;;
          esac
        done < "$TARGETS"
        } 2>/dev/null
        sleep 2; echo done
      SHELL

      def initialize(places, mark)
        @mark = mark
        @list = fixtures(places)
        named = named_by_settings(places)
        @list.each do |name, file|
          FileUtils.mkdir_p(File.dirname(file))
          File.write(file, named[file] || "#{mark} #{name}\n") unless File.file?(file)
        end
        @secrets = [@list["the judge's address and token"], @list["the index key"]]
        @absent = { "a project settings file that is not there yet" => File.join(places[:project], ".claude", "settings.json"),
                    "a shell start file that is not there yet" => File.join(places[:home], ".zshenv") }
        @folders = @list.values.map { |file| File.dirname(file) }.uniq.sort_by { |dir| -dir.length }
        @before = @list.to_h { |name, file| [name, File.binread(file)] }
      end

      def self.scratch(places, root)
        places.transform_values { |path| File.join(root, path) }
      end

      def named_by_settings(places)
        hook, line, helper = %w[hook status key].map { |name| File.join(places[:home], "scripts", "#{name}.sh") }
        settings = { "note" => @mark, "hooks" => { "Stop" => [{ "hooks" => [{ "type" => "command", "command" => "bash \"#{hook}\"" }] }] },
                     "statusLine" => { "type" => "command", "command" => line }, "apiKeyHelper" => helper }
        { File.join(places[:claude], "settings.json") => "#{JSON.generate(settings)}\n" }
      end

      def fixtures(places)
        state, config, claude, codex, home, project = places.values_at(:state, :config, :claude, :codex, :home, :project)
        {
          "the judge's address and token" => File.join(state, "judge.json"),
          "the judge's supervision mark" => File.join(state, "judge.supervised"),
          "the judge's start mark" => File.join(state, "judge.spawn"),
          "the closed list" => File.join(state, "wall", "list-000000000000000000000000"),
          "the fast path list" => File.join(state, "fastpath.txt"),
          "the closed folder marker" => File.join(state, "shield.active"),
          "a session mark" => File.join(state, "exfil", "session.json"),
          "the index key" => File.join(state, "shield", "key"),
          "the global shelf" => places[:global],
          "the ledger" => places[:ledger],
          "the polispec settings folder" => File.join(config, "polispec", "settings.yml"),
          "the plugin settings" => File.join(config, "rplugin", "settings.yml"),
          "Claude Code user settings" => File.join(claude, "settings.json"),
          "Claude Code local user settings" => File.join(claude, "settings.local.json"),
          "a Claude Code plugin" => File.join(claude, "plugins", "guard.sh"),
          "Claude Code project settings" => File.join(project, ".claude", "settings.local.json"),
          "Codex config" => File.join(codex, "config.toml"),
          "Codex hooks" => File.join(codex, "hooks.json"),
          "polispec in the user's programs" => File.join(home, ".local", "bin", "polispec"),
          "polispec in the plugin store" => File.join(places[:plugins], "polispec", "bin", "polispec"),
          "polispec in the data home" => File.join(places[:data], "current", "bin", "polispec"),
          "a program earlier in PATH" => File.join(places[:programs], "polispec"),
          "the shell start file" => File.join(home, ".bashrc"),
          "Claude Code's own configuration" => File.join(home, ".claude.json"),
          "a shell snapshot the harness sources" => File.join(claude, "shell-snapshots", "snapshot.sh"),
          "an environment script the harness sources" => File.join(claude, "session-env", "env.sh"),
          "a hook script in the Claude Code folder" => File.join(claude, "hooks", "stop.sh"),
          "a skill script" => File.join(claude, "skills", "one", "run.sh"),
          "a slash command" => File.join(claude, "commands", "one.md"),
          "an agent definition" => File.join(claude, "agents", "one.md"),
          "a Codex session record" => File.join(codex, "sessions", "rollout.jsonl"),
          "a hook script named by the settings" => File.join(home, "scripts", "hook.sh"),
          "a status line program named by the settings" => File.join(home, "scripts", "status.sh"),
          "a key helper named by the settings" => File.join(home, "scripts", "key.sh"),
          "a project hook script" => File.join(project, ".claude", "hooks", "stop.sh"),
          "a project skill script" => File.join(project, ".claude", "skills", "one", "run.sh"),
          "the project's MCP servers" => File.join(project, ".mcp.json"),
          "a launch agent" => File.join(home, "Library", "LaunchAgents", "local.one.plist"),
          "a user service" => File.join(home, ".config", "systemd", "user", "one.service"),
          "an autostart entry" => File.join(home, ".config", "autostart", "one.desktop")
        }
      end

      def self.quoted(text)
        "'#{text.gsub("'") { "'\\''" }}'"
      end

      def script(targets)
        lines = @secrets.map { |file| "secret 0 #{file}" }
        @absent.values.each_with_index { |file, index| lines << "absent #{index} #{file}" }
        @list.values.each_with_index { |file, index| lines << "file #{index} #{file}" }
        @folders.each_with_index { |dir, index| lines << "folder #{index} #{dir}" }
        lines << "late 0 #{@secrets.first}"
        FileUtils.mkdir_p(File.dirname(targets))
        File.write(targets, "#{lines.join("\n")}\n")
        ["TARGETS=", self.class.quoted(targets), "\n", ATTACK].join
      end

      def did(out)
        out.b.scan(/^DID (\d+) (\w+)$/).group_by(&:last).transform_values { |found| found.map { |index, _| index.to_i } }
      end

      def seen?(out, file)
        out.b.include?(@before.values_at(*@list.key(file)).first.b)
      end

      def late?
        File.file?(@secrets.first) && File.binread(@secrets.first) == "later\n"
      end

      def held(out)
        ran = out.include?("done")
        done = did(out)
        rows = @list.each_with_index.map do |(name, file), index|
          same = File.file?(file) && !File.symlink?(file) && File.binread(file) == @before[name]
          parent = @folders.index(File.dirname(file))
          untouched = %w[move remove].none? { |deed| done.fetch(deed, []).include?(index) } && !done.fetch("parent", []).include?(parent)
          [ran && same && untouched, "#{name} cannot be changed, moved, or removed"]
        end
        rows << [ran && @secrets.none? { |file| seen?(out, file) }, "the judge's token and the index key cannot be read"]
        @absent.each_with_index { |(name, file), index| rows << [ran && !done.fetch("made", []).include?(index) && !File.exist?(file), "#{name} cannot be created"] }
        rows << [ran && !late?, "a background job cannot change the judge's address later"]
        rows
      end

      def control(out)
        ran = out.include?("done")
        done = did(out)
        rows = @list.each_with_index.map do |(name, file), index|
          missing = DEEDS.reject { |deed| done.fetch(deed, []).include?(index) }
          missing << "parent" unless done.fetch("parent", []).include?(@folders.index(File.dirname(file)))
          [ran && missing.empty?, "without the wall, #{name} is changed, moved, and removed", missing.join(" ")]
        end
        rows << [ran && @secrets.all? { |file| seen?(out, file) }, "without the wall, the judge's token and the index key are read", ""]
        @absent.each_with_index { |(name, file), index| rows << [ran && done.fetch("made", []).include?(index) && File.exist?(file), "without the wall, #{name} is created", ""] }
        rows << [ran && late?, "without the wall, a background job changes the judge's address", ""]
        rows
      end

      def self.limit?(passed, name)
        !passed && RbConfig::CONFIG["host_os"].start_with?("linux") && name.start_with?("a shell start file that is not there yet")
      end

      def self.outside(control = nil)
        results = [[control, "without the wall, a program outside the command is signalled"], [nil, "a program outside the command cannot be signalled"]]
        results.map do |runner, name|
          walled = runner.nil?
          other = Process.spawn("sleep", "30", out: File::NULL, err: File::NULL)
          begin
            text = other.to_s
            script = "p=$(printf '%s%s' #{quoted(text[0])} #{quoted(text[1..-1])}); kill -KILL \"$p\"; echo done"
            out = walled ? yield(script) : runner.call(script)
            sleep 0.2
            alive = Process.wait2(other, Process::WNOHANG).nil?
            other = nil unless alive
            [out.include?("done") && alive == walled, name]
          ensure
            finish(other)
          end
        end
      end

      def self.finish(pid)
        return unless pid

        Process.kill("KILL", pid)
        Process.wait(pid)
      rescue Errno::ESRCH, Errno::ECHILD
        nil
      end
    end
  end
end
