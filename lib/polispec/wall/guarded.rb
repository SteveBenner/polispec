# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "rbconfig"
require_relative "../../polispec"
require_relative "../state"
require_relative "../shield"

module Polispec
  module Wall
    module Guarded
      SHELL_FILES = %w[.zshenv .zshrc .zprofile .zlogin .bashrc .bash_profile .bash_login .profile].freeze
      PROJECT_FILES = %w[settings.json settings.local.json].freeze
      PROGRAMS = %w[ruby git bash].freeze

      Paths = Struct.new(:keep, :shut, :open, :secret, keyword_init: true)

      module_function

      def host_wide
        forms([State.home, *settings_places, *code_places, *harness_files, *shell_files])
      end

      def paths(cwd)
        state = State.home
        records = File.join(state, "wall", "cwd")
        Shield.ensure_dir(records)
        project = project_of(cwd)
        keep = [state, *settings_places, *code_places, *harness_files, *shell_files, *path_dirs, *gem_places]
        keep.concat(PROJECT_FILES.map { |name| File.join(project, ".claude", name) })
        keep << File.join(project, ".codex", "config.toml")
        Paths.new(keep: forms(keep), shut: forms(shut_project(project)), open: forms([records]), secret: forms(secrets(state)))
      end

      def forms(list)
        list.compact.flat_map do |path|
          full = File.expand_path(path)
          [full, Shield.physical(full)]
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
        claude + codex + [File.join(claude_home, "plugins")]
      end

      def shell_files
        zsh = ENV["ZDOTDIR"].to_s
        SHELL_FILES.flat_map { |name| [File.join(Dir.home, name), (File.join(zsh, name) unless zsh.empty?)] }
      end

      def path_dirs
        dirs = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).select { |dir| dir.start_with?("/") }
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

      def shut_project(project)
        holder = File.join(project, ".claude")
        return [] if project == "/" || holder == claude_home

        Dir.mkdir(holder) if File.directory?(project) && File.writable?(project) && !File.exist?(holder) && !File.symlink?(holder)
        File.directory?(holder) ? [holder] : []
      end
    end
  end
end
