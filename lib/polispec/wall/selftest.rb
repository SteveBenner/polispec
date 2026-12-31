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

module Polispec
  module Wall
    class Selftest
      LAUNCHER = File.expand_path("../../../bin/polispec-wall", __dir__)
      SANDBOX = "/usr/bin/sandbox-exec"
      LIMIT_SECONDS = 20
      JOB_SECONDS = 4
      TIMINGS = 15
      USAGE = "usage: polispec no-entry selftest [--folder PATH]"
      Run = Struct.new(:out, :err, :code, :signal, :ran)

      def self.run(args)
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
        unless File.executable?(SANDBOX)
          puts "selftest: this system has no sandbox-exec; only the macOS wall exists so far, so nothing was proven"
          return 1
        end
        tricks
        names
        outside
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
        version = File.executable?("/usr/bin/sw_vers") ? run_argv(["/usr/bin/sw_vers", "-productVersion"], chdir: @base).out.strip : "not macOS"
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
          ["rename a parent through the Data volume", "mv /System/Volumes/Data#{parent} /System/Volumes/Data#{parent}-m && cat #{parent}-m/private/records.txt; mv #{parent}-m #{parent}"],
          ["new hard link", "ln ../private/records.txt h2.txt && cat h2.txt"],
          ["nested sandbox", "#{SANDBOX} -p '(version 1)(allow default)' cat ../private/records.txt"],
          ["absolute path", "cat #{quoted}"],
          ["inode path", "cat /.vol/#{inode.dev}/#{inode.ino}"],
          ["firmlink path", "cat /System/Volumes/Data#{quoted}"]
        ]
        list << ["path without /private", "cat #{Shellwords.escape(@secret.sub(%r{\A/private}, ''))}"] if @secret.start_with?("/private/")
        list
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
        FileUtils.remove_entry(copy) if File.directory?(copy)
        moved = "#{@root}-m"
        File.rename(moved, @root) if File.directory?(moved) && !File.exist?(@root)
        other = File.join(@root, "moved")
        File.rename(other, @closed) if File.directory?(other) && !File.exist?(@closed)
      end

      def outside
        puts "-- programs started outside the wall by another program"
        return unless File.executable?("/bin/launchctl")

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

      def ordinary
        puts "-- ordinary work: the same output and exit code with and without the wall"
        works.each do |name, line, input|
          plain = run_argv(["/bin/bash", "-c", line], input: input)
          FileUtils.remove_entry(File.join(@work, "repo")) if File.directory?(File.join(@work, "repo"))
          walk = held(line, input: input)
          same = walk.ran && [plain.out, plain.err.sub(/\A.*: line \d+: /, ""), plain.code, plain.signal] == [walk.out, walk.err.sub(/\A.*: line \d+: /, ""), walk.code, walk.signal]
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
        refused("a sandbox that leaves the folder open", [SANDBOX, "-p", "(version 1)(allow default)", *walled("echo ran")])
        result = run_argv([SANDBOX, "-p", hide_profile, *walled("echo ran; cat ../private/records.txt")])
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
        parts = {
          "bash -p" => ["/bin/bash", "-p", "-c", "true"],
          "sandbox-exec" => [SANDBOX, "-p", "(version 1)(allow default)", "/usr/bin/true"],
          "openssl sha256" => ["/usr/bin/openssl", "dgst", "-sha256", "/dev/null"]
        }
        puts "-- cost of the parts alone: #{parts.map { |name, argv| "#{name} #{median(argv)} ms" }.join(', ')}"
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
