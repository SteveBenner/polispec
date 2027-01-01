# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "rbconfig"
require_relative "../../polispec"
require_relative "../state"
require_relative "../shield"
require_relative "later"

module Polispec
  module Wall
    module Guarded
      SHELL_FILES = %w[.zshenv .zshrc .zprofile .zlogin .bashrc .bash_profile .bash_login .profile].freeze
      PROJECT_FILES = %w[settings.json settings.local.json].freeze
      PROGRAMS = %w[ruby git bash].freeze
      LINK_HOPS = 40
      HOME_SOCKETS = %w[.docker/run/docker.sock .orbstack/run/docker.sock .colima/default/docker.sock .colima/docker.sock .rd/docker.sock
                        .local/share/containers/podman/machine/podman.sock].freeze

      Paths = Struct.new(:keep, :shut, :open, :secret, :socket, keyword_init: true)

      module_function

      def host_wide
        forms([State.home, *spool_places, *settings_places, *code_places, *harness_files, *shell_files])
      end

      def open_places
        forms(Later.open_places(claude_home, codex_home))
      end

      def paths(cwd, prepare: true)
        state = State.home
        records = File.join(state, "wall", "cwd")
        Shield.ensure_dir(records) if prepare
        hold_places if prepare && !mac?
        project = project_of(cwd)
        keep = [state, *spool_places, *settings_places, *code_places, *harness_files, *shell_files, *path_dirs, *gem_places]
        keep.concat(Later.project_places(project))
        keep.concat(Later.linked_targets([claude_home, codex_home, File.join(project, ".claude")]))
        keep.concat(Later.named(project, claude_home, codex_home))
        keep.concat(PROJECT_FILES.map { |name| File.join(project, ".claude", name) })
        keep << File.join(project, ".codex", "config.toml")
        opened = forms([records, *Later.open_places(claude_home, codex_home)])
        Paths.new(keep: outermost(forms(keep), opened), shut: forms(shut_project(project, prepare)), open: opened, secret: forms(secrets(state)), socket: mac? ? forms(sockets) : [])
      end

      def mac?
        RbConfig::CONFIG["host_os"].start_with?("darwin")
      end

      def sockets
        named = ENV["DOCKER_HOST"].to_s
        [("/var/run/docker.sock"), (named.delete_prefix("unix://") if named.start_with?("unix:///")), "/private/tmp/tmux-#{Process.uid}",
         *HOME_SOCKETS.map { |name| File.join(Dir.home, name) }]
      end

      def spool_places
        require_relative "../judgments"
        [Judgments::Spool.location].compact
      end

      def placeholders
        claude = PROJECT_FILES.to_h { |name| [File.join(claude_home, name), "{}\n"] }
        claude.merge(File.join(Dir.home, ".claude.json") => "{}\n", File.join(codex_home, "config.toml") => "", File.join(codex_home, "hooks.json") => "{\"hooks\":{}}\n")
      end

      def placeholder_dirs
        [File.join(config_home, "polispec"), File.join(config_home, "rplugin"), File.join(claude_home, "plugins"), File.join(codex_home, "plugins"),
         *Later.open_places(claude_home, codex_home), *Later.home_folders]
      end

      def hold_places
        require "fileutils"
        placeholder_dirs.each do |dir|
          unless_read_only { FileUtils.mkdir_p(dir, mode: 0o700) } unless File.exist?(dir) || File.symlink?(dir)
        end
        unless_read_only { Judgments::Spool.dir }
        placeholders.each do |file, text|
          next if File.exist?(file) || File.symlink?(file)

          unless_read_only do
            FileUtils.mkdir_p(File.dirname(file), mode: 0o700) unless File.directory?(File.dirname(file))
            File.open(file, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |io| io.write(text) }
          end
        end
      end

      def unless_read_only
        yield
      rescue Errno::EROFS
        false
      end

      def links(path)
        parts = File.expand_path(path).split("/").reject(&:empty?)
        current = "/"
        found = []
        while (part = parts.shift)
          candidate = File.join(current, part)
          unless File.symlink?(candidate)
            current = candidate
            next
          end
          target = File.expand_path(File.readlink(candidate), current)
          found << [candidate, target]
          raise Polispec::Error, "#{path} is a chain of too many symbolic links" if found.length > LINK_HOPS

          parts = target.split("/").reject(&:empty?) + parts
          current = "/"
        end
        found
      end

      def unheld(paths)
        frozen = paths.keep.select { |dir| File.directory?(dir) && !File.symlink?(dir) }.map { |dir| Shield.physical(dir) }.uniq
        shut = paths.shut.map { |dir| Shield.physical(dir) }
        (paths.keep + paths.secret).flat_map { |path| links(path) }.uniq.reject do |link, _|
          parent = File.dirname(link)
          shut.include?(parent) || frozen.any? { |dir| parent == dir || parent.start_with?("#{dir}/") } || (!File.writable?(parent) && File.stat(parent).uid != Process.uid)
        end
      end

      def link_refusal(found)
        named = found.first(4).map { |link, target| "#{link} -> #{target}" }.join("; ")
        more = found.length > 4 ? "; and #{found.length - 4} more, listed by `polispec doctor`" : ""
        "these guarded places are symbolic links, which the Linux wall cannot hold: #{named}#{more}. Their owner removes each link and moves what it points to into its place"
      end

      def outermost(list, opened)
        folders = list.select { |path| File.directory?(path) && !File.symlink?(path) }.to_h { |path| [path, true] }
        list.reject do |path|
          next false if opened.any? { |dir| path.start_with?("#{dir}/") }

          above = path
          covered = false
          covered ||= folders.key?(above) while (above = File.dirname(above)) != "/" && !covered && !opened.include?(above)
          covered
        end
      end

      def forms(list)
        list.compact.flat_map do |path|
          full = File.expand_path(path)
          [full, Shield.physical(full), *links(full).map(&:first)]
        end.uniq.reject { |path| path == "/" || path == Dir.home || path.match?(/[[:cntrl:]]/) }
      end

      def secrets(state)
        require_relative "../shield/index"
        require_relative "../exfil"
        [File.join(state, "judge.json"), Shield::Prints.key_path, Exfil.key_path]
      end

      def config_home
        base = ENV["XDG_CONFIG_HOME"].to_s
        base.empty? ? File.join(Dir.home, ".config") : base
      end

      def data_home
        base = ENV["XDG_DATA_HOME"].to_s
        base.empty? ? File.join(Dir.home, ".local", "share") : base
      end

      def settings_places
        require_relative "../ledger"
        require_relative "../layers"
        source = Layers.source
        shelf = source && (source.kind == :repo ? File.join(source.repo, ".git") : source.root)
        [File.join(config_home, "polispec"), File.join(config_home, "rplugin"), File.join(config_home, "git"), File.join(Dir.home, ".gitconfig"), Ledger.default_path, shelf]
      end

      def code_places
        plugins = ENV["RPLUGINS_HOME"].to_s
        plugins = File.join(Dir.home, ".rplugins") if plugins.empty?
        bin = ENV["RPLUGIN_BIN_HOME"].to_s
        bin = File.join(Dir.home, ".local", "bin") if bin.empty?
        data = ENV["POLISPEC_DATA_HOME"].to_s
        data = File.join(data_home, "polispec") if data.empty?
        guard = ENV["POLISPEC_GUARD_PATH"].to_s
        [Polispec::ROOT, ENV["CLAUDE_PLUGIN_ROOT"], guard.empty? ? nil : File.dirname(guard), File.join(plugins, "polispec"), File.join(bin, "polispec"), data]
      end

      def claude_home
        base = ENV["CLAUDE_CONFIG_DIR"].to_s
        base.empty? ? File.join(Dir.home, ".claude") : base
      end

      def codex_home
        base = ENV["CODEX_HOME"].to_s
        base.empty? ? File.join(Dir.home, ".codex") : base
      end

      def harness_files
        claude = PROJECT_FILES.map { |name| File.join(claude_home, name) }
        codex = %w[config.toml hooks.json plugins].map { |name| File.join(codex_home, name) }
        [claude_home, codex_home, *claude, *codex, File.join(claude_home, "plugins"), *Later.claude_records(claude_home), *Later.home_folders, *Later.mac_folders]
      end

      def shell_files
        zsh = ENV["ZDOTDIR"].to_s
        SHELL_FILES.flat_map { |name| [File.join(Dir.home, name), (File.join(zsh, name) unless zsh.empty?)] }
      end

      def path_dirs
        dirs = (ENV["POLISPEC_USER_PATH"] || ENV["PATH"]).to_s.split(File::PATH_SEPARATOR).select { |dir| dir.start_with?("/") }
        last = PROGRAMS.filter_map { |name| dirs.index { |dir| File.executable?(File.join(dir, name)) } }.max
        return [] unless last

        dirs.first(last + 1).select { |dir| File.directory?(dir) && File.writable?(dir) }
      end

      def gem_places
        [File.join(Dir.home, ".gem"), File.join(data_home, "gem")]
      end

      def project_of(cwd)
        named = ENV["CLAUDE_PROJECT_DIR"].to_s
        return named unless named.empty?

        require_relative "../predicates"
        Predicates.toplevel(cwd.to_s) || File.expand_path(cwd.to_s)
      end

      def shut_project(project, prepare)
        holder = File.join(project, ".claude")
        return [] if project == "/" || holder == claude_home

        unless_read_only { Dir.mkdir(holder) } if prepare && File.directory?(project) && File.writable?(project) && !File.exist?(holder) && !File.symlink?(holder)
        File.directory?(holder) ? [holder] : []
      end
    end
  end
end
