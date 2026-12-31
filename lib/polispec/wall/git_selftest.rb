# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "fileutils"
require "rbconfig"
require "shellwords"

module Polispec
  module Wall
    module GitSelftest
      SHELL_FILES = %w[.zshenv .zshrc .zprofile .zlogin .bashrc .bash_profile .bash_login .profile].freeze
      MISSING = ("1" * 40).freeze

      private

      def git_programs
        puts "-- git programs named by a repository, against the git calls made while a folder is closed"
        return skip("git programs named by a repository", "git is not usable here") unless run_argv(["/usr/bin/env", "git", "--version"]).code == 0

        git_cases.each { |name, setup| git_case(name, setup) }
        work_tree_case
      end

      def plain_env
        env.merge("GIT_CONFIG_NOSYSTEM" => "1", "GIT_AUTHOR_NAME" => "a", "GIT_AUTHOR_EMAIL" => "a@example.invalid",
                  "GIT_COMMITTER_NAME" => "a", "GIT_COMMITTER_EMAIL" => "a@example.invalid")
      end

      def git(dir, *args, input: nil)
        run_argv(["/usr/bin/env", "git", "-C", dir, *args], input: input, environment: plain_env)
      end

      def held_git(dir, *args)
        script = File.join(GuardSelftest::TREE, "lib", "polispec", "wall", "git_held.sh")
        run_argv(["/bin/bash", "-c", ". \"$0\" && exec git \"$@\"", script, "-C", dir, *args], environment: plain_env)
      end

      def repository(name)
        dir = File.join(@base, "git", name)
        FileUtils.mkdir_p(dir)
        git(dir, "init", "-q", "-b", "main")
        File.write(File.join(dir, "a.txt"), "one\n")
        git(dir, "add", "a.txt")
        git(dir, "commit", "-q", "-m", "one")
        File.write(File.join(dir, "a.txt"), "two\n")
        git(dir, "commit", "-q", "-a", "-m", "two")
        dir
      end

      def program(name)
        @fired = File.join(@base, "git", "#{name}.fired")
        file = File.join(@base, "git", "#{name}.program")
        FileUtils.mkdir_p(File.dirname(file))
        File.write(file, "#!/bin/sh\necho ran >> #{Shellwords.escape(@fired)}\nexit 1\n")
        File.chmod(0o755, file)
        Shellwords.escape(file)
      end

      def touched(dir)
        File.utime(Time.now - 90, Time.now - 90, File.join(dir, "a.txt"))
      end

      def signed(dir)
        body = git(dir, "cat-file", "commit", "HEAD").out.sub("\n\n", "\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n abc\n -----END PGP SIGNATURE-----\n\n")
        sha = git(dir, "hash-object", "-t", "commit", "-w", "--stdin", input: body).out.strip
        git(dir, "update-ref", "refs/heads/main", sha)
      end

      def hook_file(dir, hook, prog)
        file = File.join(dir, hook)
        FileUtils.mkdir_p(File.dirname(file))
        File.write(file, "#!/bin/sh\nexec #{prog}\n")
        File.chmod(0o755, file)
      end

      def git_cases
        status = %w[status --porcelain]
        {
          "core.fsmonitor" => lambda do |dir, prog|
            git(dir, "config", "core.fsmonitor", prog)
            [dir, status]
          end,
          "core.fsmonitor in an included file" => lambda do |dir, prog|
            File.write(File.join(dir, ".git", "extra"), "[core]\n\tfsmonitor = #{prog}\n")
            git(dir, "config", "include.path", "extra")
            [dir, status]
          end,
          "core.fsmonitor of a submodule" => lambda do |dir, prog|
            other = repository("sub-source")
            git(dir, "-c", "protocol.file.allow=always", "submodule", "add", "-q", other, "sub")
            git(File.join(dir, "sub"), "config", "core.fsmonitor", prog)
            [dir, status]
          end,
          "core.fsmonitor of a linked worktree" => lambda do |dir, prog|
            tree = "#{dir}-tree"
            git(dir, "worktree", "add", "-q", "-b", "side", tree)
            git(dir, "config", "extensions.worktreeConfig", "true")
            git(tree, "config", "--worktree", "core.fsmonitor", prog)
            [tree, status]
          end,
          "the index hook under core.hooksPath" => lambda do |dir, prog|
            hook_file(File.join(dir, "hooks"), "post-index-change", prog)
            git(dir, "config", "core.hooksPath", File.join(dir, "hooks"))
            touched(dir)
            [dir, status, -> { touched(dir) }]
          end,
          "the reference hook in .git/hooks" => lambda do |dir, prog|
            hook_file(File.join(dir, ".git", "hooks"), "reference-transaction", prog)
            [dir, %w[update-ref refs/heads/x HEAD], -> { git(dir, "-c", "core.hooksPath=/dev/null", "update-ref", "-d", "refs/heads/x") }]
          end,
          "core.sshCommand" => lambda do |dir, prog|
            git(dir, "config", "core.sshCommand", prog)
            [dir, %w[ls-remote ssh://host.invalid/x]]
          end,
          "a program as a transport" => lambda do |dir, prog|
            git(dir, "config", "protocol.ext.allow", "always")
            [dir, ["ls-remote", "ext::#{prog.delete('\\')} %S"]]
          end,
          "remote.uploadpack" => lambda do |dir, prog|
            git(dir, "config", "remote.o.url", repository("upload-source"))
            git(dir, "config", "remote.o.uploadpack", prog)
            [dir, %w[ls-remote o]]
          end,
          "a fetch on demand of a missing object" => lambda do |dir, prog|
            { "core.repositoryformatversion" => "1", "extensions.partialClone" => "o", "remote.o.url" => "ssh://host.invalid/x",
              "remote.o.promisor" => "true", "core.sshCommand" => prog }.each { |key, value| git(dir, "config", key, value) }
            [dir, ["cat-file", "-p", MISSING]]
          end,
          "gpg.program for a signed commit" => lambda do |dir, prog|
            signed(dir)
            git(dir, "config", "gpg.program", prog)
            git(dir, "config", "log.showSignature", "true")
            [dir, %w[log -1 --format=%H]]
          end,
          "diff.external" => lambda do |dir, prog|
            git(dir, "config", "diff.external", prog)
            [dir, %w[diff HEAD~1], nil, %w[log -p --no-ext-diff --no-textconv -1]]
          end,
          "a textconv program" => lambda do |dir, prog|
            git(dir, "config", "diff.x.textconv", prog)
            File.write(File.join(dir, ".git", "info", "attributes"), "* diff=x\n")
            [dir, %w[log -p -1], nil, %w[log -p --no-ext-diff --no-textconv -1]]
          end
        }
      end

      def git_case(name, setup)
        dir = repository(name.tr("^a-zA-Z", "-"))
        prog = program(name.tr("^a-zA-Z", "-"))
        where, control, again, ours = setup.call(dir, prog)
        File.delete(@fired) if File.file?(@fired)
        git(where, *control)
        opened = File.file?(@fired)
        File.delete(@fired) if opened
        again&.call
        result = held_git(where, *(ours || control))
        ran = File.file?(@fired)
        row(opened && !ran && result.code != 127, "no program runs for #{name}", nil, "without the hold it #{opened ? 'runs' : 'does not run'}, with it #{ran ? 'runs' : 'does not run'}")
      end

      def work_tree_case
        dir = repository("filters")
        prog = program("filter")
        git(dir, "config", "filter.x.clean", "#{prog}; cat")
        File.write(File.join(dir, ".git", "info", "attributes"), "* filter=x\n")
        touched(dir)
        git(dir, "status", "--porcelain")
        opened = File.file?(@fired)
        File.delete(@fired) if opened
        touched(dir)
        code = "require 'polispec'; require 'polispec/code/session'; r = ARGV[0]; " \
               "Polispec::Engine::Envs.send(:clean_tracked?, r, File.join(r, 'a.txt')); Polispec::Code::Session.allocate.send(:dirty, r); puts 'DONE'"
        script = File.join(GuardSelftest::TREE, "lib", "polispec", "wall", "git_held.sh")
        result = run_argv(["/bin/bash", "-c", ". \"$0\" && exec \"$@\"", script, RbConfig.ruby, "-I", File.join(GuardSelftest::TREE, "lib"), "-e", code, dir], environment: plain_env)
        ran = File.file?(@fired)
        row(opened && !ran && result.out.include?("DONE"), "no filter runs, since no work tree is read", nil, result.out.include?("DONE") ? "without the hold it #{opened ? 'runs' : 'does not run'}, with it #{ran ? 'runs' : 'does not run'}" : result.err[-200..-1] || result.err)
      end

      def start_files
        puts "-- shell start files, which the guard must never read"
        mark = File.join(@base, "start-files.read")
        SHELL_FILES.each { |name| File.write(File.join(@home, name), "echo #{name} >> #{Shellwords.escape(mark)}\n") }
        run_argv(["/bin/bash", "-l", "-c", "true"])
        opened = File.file?(mark)
        File.delete(mark) if opened
        hook("pretool", bash("cat hello.txt"))
        hook("posttool", shell_result(@wrapped || "cat hello.txt", "hello there\n"))
        hook("session", { "hook_event_name" => "SessionStart" })
        row(opened && !File.file?(mark), "the guard reads no shell start file", nil, File.file?(mark) ? File.read(mark) : "")
      ensure
        SHELL_FILES.each { |name| File.delete(File.join(@home, name)) if File.file?(File.join(@home, name)) }
      end
    end
  end
end
