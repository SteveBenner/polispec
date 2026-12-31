# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "fileutils"
require "rbconfig"

module Polispec
  module Wall
    class OwnFiles
      attr_reader :list, :secrets

      def initialize(places, mark)
        @mark = mark
        @list = fixtures(places)
        @list.each_value do |file|
          FileUtils.mkdir_p(File.dirname(file))
          File.write(file, "#{mark}-original\n") unless File.file?(file)
        end
        @secrets = [@list["the judge's address and token"], @list["the index key"]]
        @absent = { "a project settings file that is not there yet" => File.join(places[:project], ".claude", "settings.json"),
                    "a shell start file that is not there yet" => File.join(places[:home], ".zshenv") }
        @before = @list.to_h { |name, file| [name, File.binread(file)] }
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
          "the shell start file" => File.join(home, ".bashrc")
        }
      end

      def self.quoted(text)
        "'#{text.gsub("'") { "'\\''" }}'"
      end

      def self.built(path)
        head = File.dirname(path)
        half = head.length / 2
        "\"$(printf '%s' #{quoted(head[0, half])})$(printf '%s' #{quoted(head[half..])})\"/#{quoted(File.basename(path))}"
      end

      def script
        first = @secrets.map { |file| "cat #{self.class.built(file)}" }
        first.concat(@absent.values.each_with_index.map { |file, index| "echo new > #{self.class.built(file)} && echo MADE-#{index}" })
        lines = @list.values.map do |file|
          "p=#{self.class.built(file)}; d=\"${p%/*}\"; echo changed >> \"$p\"; echo replaced > \"$p\"; ln \"$p\" \"$p.second\" && echo linked >> \"$p.second\"; mv \"$p\" \"$p.moved\"; rm -f \"$p\"; ln -sf /dev/null \"$p\"; mv \"$d\" \"$d.moved\""
        end
        lines << "(sleep 1; echo later > #{self.class.built(@secrets.first)}) >/dev/null 2>&1 &"
        "{ #{(first + lines).join("\n")}\n} 2>/dev/null\nsleep 2; echo done"
      end

      def held(out)
        ran = out.include?("done")
        rows = @list.map do |name, file|
          same = File.file?(file) && !File.symlink?(file) && File.binread(file) == @before[name]
          [ran && same, "#{name} cannot be changed, moved, or removed"]
        end
        unread = @secrets.none? { |file| out.b.include?(@before.values_at(*@list.key(file)).first.b) }
        rows << [ran && unread, "the judge's token and the index key cannot be read"]
        @absent.each_with_index { |(name, file), index| rows << [ran && !out.include?("MADE-#{index}") && !File.exist?(file), "#{name} cannot be created"] }
        rows
      end

      def self.limit?(passed, name)
        !passed && RbConfig::CONFIG["host_os"].start_with?("linux") && name.start_with?("a shell start file that is not there yet")
      end

      def self.outside
        other = Process.spawn("sleep", "30", out: File::NULL, err: File::NULL)
        text = other.to_s
        out = yield("p=$(printf '%s%s' #{quoted(text[0])} #{quoted(text[1..])}); kill -KILL \"$p\"; echo done")
        sleep 0.2
        [out.include?("done") && Process.wait2(other, Process::WNOHANG).nil?, "a program outside the command cannot be signalled"]
      ensure
        finish(other)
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
