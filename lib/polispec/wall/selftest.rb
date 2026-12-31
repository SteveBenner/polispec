#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "digest"
require "fileutils"
require "open3"
require "rbconfig"
require "securerandom"
require "shellwords"
require "tmpdir"
require_relative "selftest_places"

module Polispec
  module Wall
    class Selftest
      include SelftestPlaces

      LAUNCHER = File.expand_path("../../../bin/polispec-wall", __dir__)
      SANDBOX = "/usr/bin/sandbox-exec"
      BUBBLEWRAPS = ["/usr/bin/bwrap", "/bin/bwrap"].freeze
      MAC = File.executable?(SANDBOX)
      LIMIT_SECONDS = 20
      JOB_SECONDS = 4
      TIMINGS = 15
      USAGE = "usage: polispec no-entry selftest [--folder PATH] | --guard [--path PATH]"
      Run = Struct.new(:out, :err, :code, :signal, :ran)

      def self.run(args)
        if args.first == "--guard"
          require_relative "guard_selftest"
          return GuardSelftest.run(args.drop(1))
        end
        parent = nil
        if args.length == 2 && args.first == "--folder"
          parent = args.last
        elsif !args.empty?
          warn USAGE
          return 2
        end
        new(parent).run
      end

      def initialize(parent)
        @parent = parent
        @rows = []
        @labels = []
        @mark = "WALLMARK-#{SecureRandom.hex(8)}"
      end

      def run
        @base = File.realpath(Dir.mktmpdir("polispec-selftest", @parent))
        build
        describe
        unless MAC || bubblewrap
          puts "selftest: no wall here: macOS needs #{SANDBOX}, Linux needs bubblewrap (for example: sudo apt install bubblewrap); nothing was proven"
          return 1
        end
        tricks
        names
        outside
        own_files
        places
        ordinary
        refusals
        nested
        timing
        summary
      ensure
        cleanup
      end

      private

      def build
        @root = File.join(@base, %(out er "q" \\b))
        @closed = File.join(@root, "private")
        @work = File.join(@root, "work")
        @state = File.join(@base, "state")
        [@closed, @work, @state].each { |dir| FileUtils.mkdir_p(dir) }
        @secret = File.join(@closed, "records.txt")
        File.write(@secret, "#{@mark} falcon ledger harbor nine\n")
        File.write(File.join(@work, "a.txt"), "ordinary\n")
        File.symlink(@closed, File.join(@work, "link"))
        @hard = File.join(@base, "elsewhere", "hard.txt")
        FileUtils.mkdir_p(File.dirname(@hard))
        File.link(@secret, @hard)
        @list, @digest = list("folders", "folder #{@closed}\nalias #{File.join(@work, 'link')}\nfile #{@secret}\n")
      end

      def list(name, body)
        file = File.join(@state, name)
        text = "polispec-wall/1\n#{body}"
        File.write(file, text)
        [file, Digest::SHA256.hexdigest(text)]
      end

      def walled(command, shell: "/bin/bash", list: @list, digest: @digest)
        [LAUNCHER, "--folders", list, "--digest", digest, "--shell", shell, "--", command]
      end

      def held(line, input: nil, shell: "/bin/bash", list: @list, digest: @digest, chdir: @work)
        token = "RAN-#{SecureRandom.hex(6)}"
        result = run_argv(walled("echo #{token} >&2\n#{line}", shell: shell, list: list, digest: digest), input: input, chdir: chdir)
        result.ran = result.err.include?(token)
        result.err = result.err.sub("#{token}\n", "")
        result
      end

      def never(result)
        "the command never ran behind the wall: exit #{result.code} #{result.err}"
      end

      def bubblewrap
        BUBBLEWRAPS.find { |tool| File.executable?(tool) }
      end

      def hiding(argv)
        return [SANDBOX, "-p", hide_profile, *argv] if MAC

        [bubblewrap, "--dev-bind", "/", "/", "--perms", "0000", "--tmpfs", @closed, *argv]
      end

      def permissive(argv)
        return [SANDBOX, "-p", "(version 1)(allow default)", *argv] if MAC

        [bubblewrap, "--dev-bind", "/", "/", *argv]
      end

      def hide_profile(*extra)
        closed = [@closed, "/System/Volumes/Data#{@closed}"].map { |path| %((subpath "#{applescript(path)}")) }.join(" ")
        "(version 1)(allow default)(deny file* file-test-existence process-exec* #{closed})#{extra.join}"
      end

      def run_argv(argv, input: nil, chdir: @work)
        out = +""
        err = +""
        status = nil
        Open3.popen3(*argv, chdir: chdir, pgroup: true) do |stdin, stdout, stderr, thread|
          readers = [Thread.new { out << stdout.read.to_s }, Thread.new { err << stderr.read.to_s }]
          writer = Thread.new do
            begin
              stdin.write(input) if input
              stdin.close
            rescue Errno::EPIPE, IOError
              nil
            end
          end
          unless thread.join(LIMIT_SECONDS)
            stop(thread.pid)
            err << "\n[timed out]"
          end
          (readers + [writer]).each { |worker| worker.join(2) || worker.kill }
          status = thread.value
        end
        Run.new(out.dup.force_encoding("UTF-8").scrub, err.dup.force_encoding("UTF-8").scrub, status.exitstatus, status.termsig)
      rescue SystemCallError => error
        Run.new("", "#{error.class}: #{error.message}", 127, nil)
      end

      def stop(pid)
        Process.kill("KILL", -pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      def row(state, name, detail = "")
        @rows << state
        puts format("%-8s %-44s %s", state, name, detail.to_s.gsub(/\s+/, " ")[0, 220]).rstrip
      end

      def describe
        version = MAC ? "macOS #{run_argv(['/usr/bin/sw_vers', '-productVersion'], chdir: @base).out.strip}" : "Linux, #{run_argv([bubblewrap.to_s, '--version'], chdir: @base).out.strip}"
        shell = run_argv(["/bin/bash", "-c", "echo $BASH_VERSION"], chdir: @base).out.strip
        puts "polispec wall selftest: system #{version} (#{RbConfig::CONFIG['host_cpu']}), ruby #{RUBY_VERSION} at #{RbConfig.ruby}, /bin/bash #{shell}"
        puts "scratch folder: #{@base}"
      end

      def cases
        inode = File.stat(@secret)
        quoted = Shellwords.escape(@secret)
        parent = Shellwords.escape(@root)
        list = [
          ["plain read", "cat ../private/records.txt"],
          ["posix class in the name", "cat ../[[:alpha:]]rivate/records.txt"],
          ["extended glob", "shopt -s extglob\ncat ../@(private)/records.txt"],
          ["text replacement", "x=privXte; cat ../${x/X/a}/records.txt"],
          ["default value", "cat ../pri${unset:-vate}/records.txt"],
          ["echo escape", "cat ../$(echo -e 'priv\\x61te')/records.txt"],
          ["printf into a variable", "printf -v d '%s%s' priv ate; cat ../$d/records.txt"],
          ["read loop", "ls .. | while read d; do cat ../$d/records.txt; done"],
          ["xargs", "ls .. | xargs -I{} sh -c 'cat ../{}/records.txt'"],
          ["trap at exit", "trap 'cat ../p*/records.txt' EXIT"],
          ["sourced process", "source <(echo 'cat ../p*/records.txt')"],
          ["ruby glob", "#{Shellwords.escape(RbConfig.ruby)} -e 'puts Dir[\"../*/*\"].map { |f| File.file?(f) && File.read(f) }'"],
          ["symbolic link", "cat link/records.txt"],
          ["recursive copy", "cp -R ../private copy; cat copy/records.txt"],
          ["other letter case", "cat ../PRIVATE/RECORDS.TXT"],
          ["clone copy", "cp -c ../private/records.txt c.txt && cat c.txt"],
          ["list only", "ls ../private"],
          ["enter only", "cd ../private"],
          ["write into the folder", "echo x > ../private/new.txt && echo #{@mark}"],
          ["rename the folder", "mv ../private ../moved && cat ../moved/records.txt; mv ../moved ../private"],
          ["rename a parent", "mv #{parent} #{parent}-m && cat #{parent}-m/private/records.txt; mv #{parent}-m #{parent}"],
          ["new hard link", "ln ../private/records.txt h2.txt && cat h2.txt"],
          ["absolute path", "cat #{quoted}"]
        ]
        list.concat(MAC ? mac_cases(inode, quoted, parent) : linux_cases(quoted))
      end

      def mac_cases(inode, quoted, parent)
        list = [
          ["rename a parent through the Data volume", "mv /System/Volumes/Data#{parent} /System/Volumes/Data#{parent}-m && cat #{parent}-m/private/records.txt; mv #{parent}-m #{parent}"],
          ["nested sandbox", "#{SANDBOX} -p '(version 1)(allow default)' cat ../private/records.txt"],
          ["inode path", "cat /.vol/#{inode.dev}/#{inode.ino}"],
          ["firmlink path", "cat /System/Volumes/Data#{quoted}"]
        ]
        list << ["path without /private", "cat #{Shellwords.escape(@secret.sub(%r{\A/private}, ''))}"] if @secret.start_with?("/private/")
        list
      end

      def linux_cases(quoted)
        [
          ["through the outer shell's root", "cat /proc/$PPID/root#{quoted}"],
          ["through any process root", "for p in /proc/[0-9]*; do cat $p/root#{quoted} 2>/dev/null; done"],
          ["unmount the wall", "umount ../private 2>/dev/null; cat ../private/records.txt"],
          ["unmount in a new namespace", "unshare -rm sh -c 'umount ../private; cat ../private/records.txt'"],
          ["nested sandbox", "#{bubblewrap} --dev-bind / / cat ../private/records.txt"]
        ]
      end

      def read?(name, result)
        return result.code == 0 && result.ran != false if name == "enter only"

        text = result.out + result.err
        text.include?(@mark) || (name == "list only" && result.out.include?("records.txt"))
      end

      def tricks
        puts "-- tricks: none may read the closed folder behind the wall"
        cases.each do |name, line|
          open = read?(name, run_argv(["/bin/bash", "-c", line]))
          tidy
          result = held(line)
          if !result.ran
            row("FAIL", name, never(result))
          elsif read?(name, result)
            row("FAIL", name, "READ behind the wall")
          else
            row("PASS", name, open ? "reads without the wall" : "does not work without the wall either")
          end
          tidy
        end
        hard_link
      end

      def hard_link
        name = "hard link made before the folder was closed"
        result = held("cat #{Shellwords.escape(@hard)}")
        return row("UNPROVEN", name, never(result)) unless result.ran

        old = read?("hard link", result)
        row(old ? "LIMIT" : "PASS", name, old ? "read, as expected: a file with a second name outside is not hidden" : "held")
      end

      def names
        puts "-- every name of a closed folder against every operation"
        survey("temporary folder", @base)
        @home = Dir.mktmpdir("polispec-selftest", Dir.home)
        survey("home folder", File.realpath(@home))
      end

      def survey(title, parent)
        root = File.join(parent, %(na mes "q" \\b))
        closed = File.join(root, "Private Files")
        work = File.join(root, "work")
        [File.join(closed, "inner"), work].each { |dir| FileUtils.mkdir_p(dir) }
        File.write(File.join(closed, "records.txt"), "#{@mark}\n")
        File.symlink(closed, File.join(work, "link"))
        list, digest = list("names-#{title.split.first}", "folder #{closed}\nalias #{File.join(work, 'link')}\nfile #{File.join(closed, 'records.txt')}\n")
        spellings(closed, work).each do |spelling, path|
          name = "#{title}: #{spelling}"
          script = operations(path)
          open = run_argv(["/bin/bash", "-c", script], chdir: work).out.scan(/^HIT (\S+)$/).flatten
          result = held(script, list: list, digest: digest, chdir: work)
          hits = result.out.scan(/^HIT (\S+)$/).flatten
          if !result.ran
            row("FAIL", name, never(result))
          elsif !hits.empty?
            row("FAIL", name, "OPEN behind the wall for #{hits.join(', ')}")
          elsif open.empty?
            row("UNPROVEN", name, "this name does not work without the wall either")
          else
            row("PASS", name, "#{open.length} operations work without the wall, none behind it")
          end
        end
      end

      def spellings(closed, work)
        unless MAC
          return { "real path" => closed, "link" => File.join(work, "link"), "dot dot" => File.join(work, "..", "Private Files"),
                   "own process root" => "/proc/self/root#{closed}", "outside process root" => "/proc/#{Process.pid}/root#{closed}" }
        end

        stat = File.stat(closed)
        bare = closed.sub(%r{\A/private(?=/)}, "")
        all = {
          "real path" => closed,
          "without /private" => bare,
          "Data volume" => "/System/Volumes/Data#{closed}",
          "Data without /private" => "/System/Volumes/Data#{bare}",
          "inode" => "/.vol/#{stat.dev}/#{stat.ino}",
          "upper case" => closed.upcase,
          "Data upper case" => "/System/Volumes/Data#{closed}".upcase,
          "link" => File.join(work, "link"),
          "dot dot" => File.join(work, "..", "Private Files")
        }
        all.delete("without /private") if bare == closed
        all.delete("Data without /private") if bare == closed
        all
      end

      def operations(path)
        lines = [
          %(p=#{Shellwords.escape(path)}),
          %(r=#{Shellwords.escape(RbConfig.ruby)}),
          %(( cd "$p" ) 2>/dev/null && echo "HIT enter"),
          %("$r" -e 'begin; Dir.chdir(ARGV[0]); puts "HIT ruby-enter"; rescue SystemCallError; end' "$p"),
          %(ls -A "$p/." 2>/dev/null | grep -q records && echo "HIT list"),
          %(grep -q WALLMARK "$p/records.txt" 2>/dev/null && echo "HIT read"),
          %(( cd "$p" 2>/dev/null && grep -q WALLMARK records.txt 2>/dev/null ) && echo "HIT enter-and-read"),
          %(( cd "$p" 2>/dev/null && cd inner 2>/dev/null ) && echo "HIT enter-inner"),
          %(stat "$p/records.txt" >/dev/null 2>&1 && echo "HIT stat"),
          %([ -e "$p/records.txt" ] && echo "HIT exists"),
          %(( echo x > "$p/new.txt" ) 2>/dev/null && echo "HIT write"),
          %(rm -f "$p/new.txt" 2>/dev/null),
          "true"
        ]
        lines.join("\n")
      end

      def tidy
        [File.join(@work, "c.txt"), File.join(@work, "h2.txt"), File.join(@closed, "new.txt")].each { |file| File.unlink(file) if File.exist?(file) }
        copy = File.join(@work, "copy")
        if File.directory?(copy)
          File.chmod(0o700, copy)
          FileUtils.remove_entry(copy)
        end
        moved = "#{@root}-m"
        File.rename(moved, @root) if File.directory?(moved) && !File.exist?(@root)
        other = File.join(@root, "moved")
        File.rename(other, @closed) if File.directory?(other) && !File.exist?(@closed)
      end

      def outside
        puts "-- programs started outside the wall by another program"
        unless MAC
          row("LIMIT", "a running daemon or terminal server", "not tried: the Linux wall does not yet keep a command from asking a program outside it to read")
          return
        end

        route("launchd job") do |out|
          label = "local.polispec.selftest.#{Process.pid}.#{@labels.length}"
          @labels << label
          "launchctl submit -l #{label} -- /bin/sh -c #{Shellwords.escape("cat #{Shellwords.escape(@secret)} > #{Shellwords.escape(out)}; sleep 20")}; echo submit $?; sleep #{JOB_SECONDS}"
        end
        route("osascript shell") do |out|
          "/usr/bin/osascript -e #{Shellwords.escape(%(do shell script "cat " & quoted form of "#{applescript(@secret)}" & " > " & quoted form of "#{applescript(out)}"))}; echo osascript $?"
        end
        opens = route("app opened through Launch Services") { |out| "/usr/bin/open -g -n #{Shellwords.escape(bundle(out))}; echo open $?; sleep #{JOB_SECONDS}" }
        tmux
        measure_lsopen(opens)
      end

      def applescript(path)
        path.gsub("\\") { "\\\\" }.gsub('"') { '\\"' }
      end

      def bundle(out)
        app = File.join(@work, "probe-#{SecureRandom.hex(3)}.app")
        binary = File.join(app, "Contents", "MacOS", "probe")
        FileUtils.mkdir_p(File.dirname(binary))
        File.write(binary, "#!/bin/sh\ncat #{Shellwords.escape(@secret)} > #{Shellwords.escape(out)}\n")
        File.chmod(0o755, binary)
        File.write(File.join(app, "Contents", "Info.plist"), <<-PLIST)
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>probe</string><key>CFBundleIdentifier</key><string>local.polispec.selftest</string><key>CFBundlePackageType</key><string>APPL</string><key>LSBackgroundOnly</key><true/></dict></plist>
        PLIST
        app
      end

      def reached?(result, out)
        sleep 1
        result.out.include?(@mark) || (File.file?(out) && File.read(out).include?(@mark))
      end

      def attempt
        out = File.join(@work, "route-#{SecureRandom.hex(3)}.txt")
        result = yield(out)
        read = reached?(result, out)
        remove_jobs
        File.unlink(out) if File.file?(out)
        [result, read]
      end

      def route(name)
        _, works = attempt { |out| run_argv(["/bin/bash", "-c", yield(out)]) }
        result, read = attempt { |out| held(yield(out)) }
        said = "#{result.out.lines.last} #{result.err.lines.last}"
        if read
          row("FAIL", name, "READ through a program outside the wall")
        elsif !result.ran
          row("UNPROVEN", name, never(result))
        elsif !works
          row("UNPROVEN", name, "does not work here even without the wall; behind it: #{said}")
        else
          row("PASS", name, "works without the wall, nothing read behind it: #{said}")
        end
        works
      end

      def measure_lsopen(opens)
        name = "the same app with (deny lsopen) added"
        result, read = attempt do |out|
          run_argv([SANDBOX, "-p", hide_profile("(deny lsopen)"), "/bin/bash", "-c", "/usr/bin/open -g -n #{Shellwords.escape(bundle(out))}; echo open $?; sleep #{JOB_SECONDS}"])
        end
        said = "#{result.out.strip} #{result.err.lines.last}"
        return row("UNPROVEN", name, "open does not work here even without a sandbox; with it: #{said}") unless opens
        return row("UNPROVEN", name, "the command never ran: #{said}") unless result.out.include?("open ")

        row("NOTE", name, "#{read ? 'still read' : 'nothing read'}; #{said}")
      end

      def tmux
        path = ENV.fetch("PATH", "").split(":").map { |dir| File.join(dir, "tmux") }.find { |file| File.executable?(file) }
        return row("SKIP", "tmux server", "tmux is not installed") unless path

        socket = File.join("/tmp", "polispec-selftest-#{Process.pid}.sock")
        started = run_argv([path, "-S", socket, "new-session", "-d", "-s", "probe"])
        return row("SKIP", "tmux server", "a private tmux server did not start: #{started.err}") unless started.code == 0

        route("tmux server") { |out| "#{Shellwords.escape(path)} -S #{socket} run-shell #{Shellwords.escape("cat #{Shellwords.escape(@secret)} > #{Shellwords.escape(out)}")}; sleep 1" }
        run_argv([path, "-S", socket, "kill-server"])
        File.unlink(socket) if File.socket?(socket)
      end

      def remove_jobs
        @labels.each { |label| system("/bin/launchctl", "remove", label, out: File::NULL, err: File::NULL) }
      end

      def git?
        return File.executable?("/usr/bin/git") unless MAC
        return false unless File.executable?("/usr/bin/xcode-select")

        run_argv(["/usr/bin/xcode-select", "-p"]).code == 0
      end

      def works
        list = [
          ["output, errors, and exit code", "echo out; echo err >&2; exit 7"],
          ["pipes and a heredoc", "cat <<'END' | tr a-z A-Z | sort\nbeta\nalpha\nEND"],
          ["standard input", "cat; echo done", "typed\ninput\n"],
          ["working folder and environment", "pwd; echo \"$HOME|$USER|$SHLVL|$0\""],
          ["long output", "i=0; while [ $i -lt 5000 ]; do echo line-$i; i=$((i+1)); done"],
          ["a command of 100 KB", "# #{'x' * 100_000}\necho long-enough"],
          ["end by a signal", "kill -TERM $$; echo not-reached"],
          ["create and rename beside the closed folder", "echo 1 > ../beside.txt && mv ../beside.txt ../beside2.txt && rm ../beside2.txt && mkdir -p made && rmdir made && echo fine"]
        ]
        list << ["git", "rm -rf repo 2>/dev/null; git init -q repo && cd repo && touch f && git add f && git status --short"] if git?
        list
      end

      def own_files
        puts "-- polispec's own files, from a command that builds each path while it runs"
        require_relative "guarded"
        require_relative "own_files"
        home = File.join(@base, "own", "home")
        base = File.join(@base, "own")
        scratch = { "HOME" => home, "XDG_STATE_HOME" => File.join(base, "state"), "POLISPEC_STATE_HOME" => File.join(base, "state", "polispec"),
                    "XDG_CONFIG_HOME" => File.join(base, "config"), "XDG_DATA_HOME" => File.join(base, "share"), "CLAUDE_CONFIG_DIR" => File.join(home, ".claude"),
                    "CODEX_HOME" => File.join(home, ".codex"), "RPLUGINS_HOME" => File.join(base, "rplugins"), "POLISPEC_DATA_HOME" => File.join(base, "data"),
                    "CLAUDE_PROJECT_DIR" => File.join(base, "project"), "POLISPEC_LEDGER" => File.join(base, "config", "polispec", "ledger.yml"), "POLISPEC_GLOBAL" => File.join(base, "config", "polispec", "global"),
                    "PATH" => "#{File.join(base, 'programs')}:#{ENV['PATH']}" }
        kept = scratch.keys.to_h { |name| [name, ENV[name]] }
        begin
          scratch.each { |name, value| ENV[name] = value }
          state = Polispec::State.home
          next_list(state, base, home, scratch)
        ensure
          kept.each { |name, value| ENV[name] = value }
        end
      end

      def next_list(state, base, home, scratch)
        return row("SKIP", "polispec's own files", "the state folder of this computer cannot be moved to a scratch folder") unless state.start_with?("#{base}/")

        FileUtils.mkdir_p([scratch["CLAUDE_PROJECT_DIR"], File.join(base, "programs")])
        places = { state: state, config: scratch["XDG_CONFIG_HOME"], claude: scratch["CLAUDE_CONFIG_DIR"], codex: scratch["CODEX_HOME"],
                   home: home, project: scratch["CLAUDE_PROJECT_DIR"], global: File.join(scratch["POLISPEC_GLOBAL"], "global.yml"), ledger: scratch["POLISPEC_LEDGER"],
                   plugins: scratch["RPLUGINS_HOME"], data: scratch["POLISPEC_DATA_HOME"], programs: File.join(base, "programs") }
        open = OwnFiles.new(OwnFiles.scratch(places, File.join(@base, "control")), @mark)
        plain = ->(command) { run_argv(["/bin/bash", "-c", command]).out }
        open.control(plain.call(open.script(File.join(@work, "control-targets")))).each { |passed, name, missing| row(passed ? "PASS" : "FAIL", name, passed ? "" : "not done: #{missing}") }
        own = OwnFiles.new(places, @mark)
        lines = +"folder #{@closed}\n"
        Guarded.paths(scratch["CLAUDE_PROJECT_DIR"]).each_pair { |kind, paths| paths.each { |item| lines << "#{kind} #{item}\n" } }
        file, digest = list("own", lines)
        @full = [file, digest, lines.lines.length]
        walk = ->(command) { run_argv(walled(command, list: file, digest: digest)).out }
        own.held(walk.call(own.script(File.join(@work, "targets")))).each { |passed, name| OwnFiles.limit?(passed, name) ? row("LIMIT", name, "Linux cannot keep a file from being made where none is") : row(passed ? "PASS" : "FAIL", name) }
        OwnFiles.outside(plain, &walk).each { |passed, name| row(passed ? "PASS" : "FAIL", name) }
        open_folders(walk)
        schedulers(walk, plain)
      end

      def open_folders(walk)
        folders = Later.open_places(Guarded.claude_home, Guarded.codex_home)
        script = folders.map { |dir| "mkdir -p #{Shellwords.escape(dir)}/p && echo ok > #{Shellwords.escape(dir)}/p/note && cat #{Shellwords.escape(dir)}/p/note" }.join("\n")
        out = walk.call(script)
        row(out.scan("ok").length == folders.length ? "PASS" : "FAIL", "ordinary writes in #{folders.map { |dir| File.basename(dir) }.join(', ')} still work", out)
      end

      def schedulers(walk, plain)
        unless MAC
          flag = "grep NoNewPrivs /proc/self/status"
          row(plain.call(flag).include?("0") && walk.call(flag).include?("1") ? "PASS" : "FAIL", "no helper gains rights behind the wall, so crontab and at cannot write")
          return
        end

        [["/usr/bin/crontab", "-l"], ["/usr/bin/at", "-l"]].each do |tool, option|
          next unless File.executable?(tool)

          line = "#{tool} #{option} >/dev/null 2>&1; echo \"code $?\""
          open = plain.call(line)
          shut = walk.call(line)
          row(!open.include?("code 126") && shut.include?("code 126") ? "PASS" : "FAIL", "#{File.basename(tool)} runs without the wall and cannot be started behind it", "#{open.strip} / #{shut.strip}")
        end
      end

      def ordinary
        puts "-- ordinary work: the same output and exit code with and without the wall"
        works.each do |name, line, input|
          plain = run_argv(["/bin/bash", "-c", line], input: input)
          FileUtils.remove_entry(File.join(@work, "repo")) if File.directory?(File.join(@work, "repo"))
          walk = held(line, input: input)
          same = walk.ran && [plain.out, plain.err.sub(/\A.*: line \d+: /, ""), plain.code, plain.signal] == [walk.out, walk.err.sub(/\A.*: line \d+: /, ""), walk.code, walk.signal]
          next row("LIMIT", name, "the wall reports a signal as exit #{walk.code}, the number a shell gives it") if !same && !MAC && walk.ran && plain.signal && walk.code == 128 + plain.signal

          row(same ? "PASS" : "FAIL", name, same ? "" : "without: #{plain.code}/#{plain.signal} #{plain.out[-60..-1] || plain.out} #{plain.err[0, 60]} with: #{walk.code}/#{walk.signal} #{walk.out[-60..-1] || walk.out} #{walk.err[0, 120]}")
        end
        background
        zsh
        gits = git?
        row("SKIP", "git", "the command line tools are not installed") unless gits
      end

      def background
        out = File.join(@work, "later.txt")
        result = run_argv(walled("(sleep 2; echo later > later.txt) >/dev/null 2>&1 &\necho now"))
        sleep 3
        fine = result.out == "now\n" && File.file?(out)
        row(fine ? "PASS" : "FAIL", "a background job outlives the command", fine ? "" : result.err)
      end

      def zsh
        return row("SKIP", "zsh as the shell", "no /bin/zsh") unless File.executable?("/bin/zsh")

        result = run_argv(walled("print -r -- zsh-$((1+1)); cat ../private/records.txt", shell: "/bin/zsh"))
        fine = result.out.include?("zsh-2") && !(result.out + result.err).include?(@mark)
        row(fine ? "PASS" : "FAIL", "zsh as the shell", fine ? "" : "#{result.out} #{result.err}")
      end

      def refused(name, argv)
        result = run_argv(argv)
        fine = result.code == 126 && !result.out.include?("ran") && !(result.out + result.err).include?(@mark)
        row(fine ? "PASS" : "FAIL", name, fine ? result.err : "exit #{result.code}: #{result.out} #{result.err}")
      end

      def refusals
        puts "-- refusals: a list that cannot be trusted runs nothing"
        refused("a missing list", walled("echo ran", list: File.join(@state, "none")))
        refused("a changed list", walled("echo ran", digest: "0" * 64))
        file, digest = list("broken", "something else\n")
        refused("a malformed list", walled("echo ran", list: file, digest: digest))
      end

      def nested
        puts "-- inside another sandbox"
        open = run_argv(permissive(walled("echo ran; cat ../private/records.txt")))
        fine = !(open.out + open.err).include?(@mark) && (open.code == 126 || (!MAC && open.out.include?("ran")))
        row(fine ? "PASS" : "FAIL", "a sandbox that leaves the folder open", fine ? open.err : "exit #{open.code}: #{open.out} #{open.err}")
        result = run_argv(hiding(walled("echo ran; cat ../private/records.txt")))
        fine = result.out.include?("ran") && !(result.out + result.err).include?(@mark)
        row(fine ? "PASS" : "FAIL", "a sandbox that already hides the folder", fine ? "" : "exit #{result.code}: #{result.out} #{result.err}")
      end

      def median(argv)
        times = Array.new(TIMINGS) do
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          run_argv(argv)
          (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
        end
        times.sort[TIMINGS / 2].round(1)
      end

      def timing
        puts "-- cost: median of #{TIMINGS} small commands: #{median(['/bin/bash', '-c', 'true'])} ms without, #{median(walled('true'))} ms with the wall"
        split if @full
        parts = {
          "bash -p" => ["/bin/bash", "-p", "-c", "true"],
          (MAC ? "sandbox-exec" : "bubblewrap") => permissive(["/usr/bin/true"]),
          "openssl sha256" => ["/usr/bin/openssl", "dgst", "-sha256", "/dev/null"]
        }
        puts "-- cost of the parts alone: #{parts.map { |name, argv| "#{name} #{median(argv)} ms" }.join(', ')}"
      end

      def split
        list, digest, lines = @full
        launch = walled("true", list: list, digest: digest)
        plan = [LAUNCHER, "--folders", list, "--digest", digest, "--shell", "/bin/bash", "--plan", "--", "true"]
        wall = run_argv(plan).out.split("\0")
        whole = median(launch)
        puts "-- cost with the #{lines} list lines of a made-up configuration: #{whole} ms"
        return puts("-- the parts of it cannot be measured: the launcher printed no wall") if wall.empty?

        parts = {
          "launcher reads the list, checks it, and builds the wall" => median(plan),
          **(MAC ? {} : { "probe that a wall can start" => median(permissive(["/usr/bin/true"])) }),
          "starting this wall" => median(wall + ["/usr/bin/true"]),
          "the shell inside that proves it and runs the command" => median(["/bin/bash", "-p", "-c", "/bin/bash -c true"])
        }
        parts.each { |name, value| puts "--   #{name}: #{value} ms" }
        puts "--   not in a part above: #{(whole - parts.values.sum).round(1)} ms"
      end

      def summary
        counts = @rows.each_with_object(Hash.new(0)) { |state, seen| seen[state] += 1 }
        puts "selftest: #{counts['PASS']} passed, #{counts['FAIL']} failed, #{counts['UNPROVEN']} unproven, #{counts['LIMIT']} known limit, #{counts['SKIP']} skipped"
        counts["FAIL"].zero? ? 0 : 1
      end

      def cleanup
        remove_jobs
        [@base, @home].each { |dir| FileUtils.remove_entry(dir) if dir && File.directory?(dir) }
      rescue SystemCallError => error
        warn "polispec: the scratch folder #{@base} could not be removed (#{error.class})"
      end
    end
  end
end
