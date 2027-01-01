#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT

module Polispec
  module Judge
    class Server
      POLL = 5.0
      STOP_BYTE = "t"
      CHILD_BYTE = "c"
      STOP_SIGNALS = %w[TERM INT HUP USR1].freeze
      DRAIN_BYTES = 4096
      RECORDER_WAIT = Recorder::EMIT_DRAIN + 1
      OWNER_CHECK = 5.0
      MARKER_LIMIT = 32

      attr_reader :token

      def self.run
        new.run
      end

      def initialize
        @token = SecureRandom.hex(16)
        @idle = Judge.idle_seconds
        @count = Judge.worker_count
        @children = {}
        @due = []
        @early = 0
        @stopping = false
        @published = false
        @recording = Judge.recorder?
        @recorder_pid = nil
        @recorder_born = nil
        @recorder_due = nil
        @recorder_early = 0
        @supervised = Judge.supervised?
        @owner_due = nil
        @reported = {}
        @started = Time.now.utc.iso8601
      end

      def run
        state = Judge.read_state
        other = state if state && state["pid"] != Process.pid && Judge.listening?(state)
        if other
          unless @supervised
            warn "polispec: judge already listening on 127.0.0.1:#{other['port']}"
            return 0
          end
          return 1 unless replaceable?(other)
        end

        FileUtils.mkdir_p(State.home, mode: 0o700)
        write_atomic(Judge.supervised_path, Process.pid.to_s) if @supervised
        return 0 if give_way?

        @listener = TCPServer.new("127.0.0.1", 0)
        @listener.listen(LISTEN_BACKLOG)
        @wake_r, @wake_w = IO.pipe
        @activity_r, @activity_w = IO.pipe
        @life_r, @life_w = IO.pipe
        @notify_r, @notify_w, @log_r, @log_w = [*IO.pipe, *IO.pipe] if @recording
        STOP_SIGNALS.each { |name| Signal.trap(name) { wake(STOP_BYTE) } }
        Signal.trap("CHLD") { wake(CHILD_BYTE) }
        Judgments.hold_settle!
        Judge.preload
        fork_recorder if @recording
        return 0 if give_way?

        publish
        @count.times { fork_worker }
        take_over(other) if other
        supervise
        0
      ensure
        retire
      end

      private

      def replaceable?(state)
        return true if judge_process?(state["pid"])

        warn "polispec: judge on 127.0.0.1:#{state['port']} names pid #{state['pid'].inspect}, which is not a judge serve of this user; not taking over"
        false
      end

      def take_over(state)
        pid = state["pid"]
        return unless replaceable?(state)

        warn "polispec: taking over from unsupervised judge #{pid} on 127.0.0.1:#{state['port']}"
        signal(pid, "TERM")
      end

      def give_way?
        return false if @supervised

        pid = claimant
        return false unless pid

        warn "polispec: supervised judge #{pid} has the place; giving way"
        true
      end

      def claimant
        pid = File.read(Judge.supervised_path, MARKER_LIMIT).to_i
        pid if pid != Process.pid && judge_process?(pid)
      rescue Errno::ENOENT
        nil
      end

      def keep_place
        return if clock < @owner_due

        @owner_due = clock + OWNER_CHECK
        state = Judge.read_state
        return if state && state["token"] == @token && (!@supervised || supervised_own?)

        @supervised ? reclaim_place(state) : yield_place(state)
      rescue SystemCallError => error
        return if @reported[error.class]

        @reported[error.class] = true
        warn "polispec: judge place not kept: #{error.class}"
      end

      def reclaim_place(state)
        publish
        pid = state && state["pid"]
        return if pid == Process.pid || !judge_process?(pid)

        warn "polispec: taking the place back from judge #{pid}"
        signal(pid, "TERM")
      end

      def yield_place(state)
        if claimant || Judge.listening?(state)
          warn "polispec: another judge has the place; stopping"
          @stopping = true
        else
          publish
        end
      end

      def judge_process?(pid)
        return false unless pid.is_a?(Integer) && pid.positive?
        return false unless File.stat("/proc/#{pid}").uid == Process.uid

        File.binread("/proc/#{pid}/cmdline").split("\0").each_cons(2).any? { |word, nxt| word == "judge" && nxt == "serve" }
      rescue Errno::ENOENT, Errno::ESRCH, Errno::EACCES
        false
      end

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def wake(byte)
        @wake_w.write_nonblock(byte)
      rescue IO::WaitWritable, SystemCallError, IOError
        nil
      end

      def publish
        record = { "port" => @listener.addr[1], "token" => @token, "pid" => Process.pid, "runtime" => Judge.own_runtime, "version" => Polispec.version, "started" => @started, "workers" => @count }
        record["recorder"] = @recorder_pid if @recorder_pid
        write_atomic(Judge.state_path, JSON.generate(record))
        write_atomic(Judge.supervised_path, Process.pid.to_s) if @supervised
        @published = true
      end

      def write_atomic(path, text)
        temp = "#{path}.#{Process.pid}.tmp"
        File.open(temp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |file| file.write("#{text}\n") }
        File.chmod(0o600, temp)
        File.rename(temp, path)
      end

      def fork_worker
        pid = fork do
          status = 1
          begin
            (STOP_SIGNALS + %w[CHLD]).each { |name| Signal.trap(name, "DEFAULT") }
            [@wake_r, @wake_w, @activity_r, @life_w, @notify_r, @log_r].compact.each(&:close)
            status = Worker.new(listener: @listener, token: @token, master: Process.ppid, life: @life_r, activity: @activity_w, notify: @notify_w, log: @log_w).run
          ensure
            warn "polispec: judge worker failed: #{$!.class}" if $!
            exit!(status)
          end
        end
        @children[pid] = clock
      rescue SystemCallError => error
        warn "polispec: judge worker fork failed: #{error.class}"
        @due << clock + RESPAWN_BACKOFF
      end

      def fork_recorder
        pid = fork do
          status = 1
          begin
            (STOP_SIGNALS + %w[CHLD]).each { |name| Signal.trap(name, "DEFAULT") }
            [@listener, @wake_r, @wake_w, @activity_r, @activity_w, @life_w, @notify_w, @log_w].each(&:close)
            status = Recorder.new(notify: @notify_r, log: @log_r, life: @life_r).run
          ensure
            warn "polispec: judge recorder failed: #{$!.class}: #{$!.message.to_s[0, 200]}" if $!
            exit!(status)
          end
        end
        @recorder_pid = pid
        @recorder_born = clock
      rescue SystemCallError => error
        warn "polispec: judge recorder fork failed: #{error.class}"
        @recorder_due = clock + RESPAWN_BACKOFF
      end

      def supervise
        @last_activity = clock
        @owner_due = clock + OWNER_CHECK
        until @stopping
          reap_children
          spawn_due
          ready = IO.select([@wake_r, @activity_r], nil, nil, timeout)
          if ready
            @last_activity = clock if ready[0].include?(@activity_r) && !drain(@activity_r).empty?
            @stopping = true if ready[0].include?(@wake_r) && drain(@wake_r).include?(STOP_BYTE)
          end
          keep_place unless @stopping
          @stopping = true if idle_expired?
        end
      end

      def timeout
        waits = [POLL, @owner_due - clock]
        waits << (@due.min - clock) unless @due.empty?
        waits << (@recorder_due - clock) if @recorder_due
        waits << (@last_activity + @idle - clock) unless @idle == IDLE_NEVER
        [waits.min, 0.0].max
      end

      def idle_expired?
        @idle != IDLE_NEVER && clock - @last_activity >= @idle
      end

      def drain(io)
        io.read_nonblock(DRAIN_BYTES)
      rescue IO::WaitReadable, EOFError, SystemCallError, IOError
        ""
      end

      def reap_children
        loop do
          pid, status = Process.wait2(-1, Process::WNOHANG)
          break unless pid

          if pid == @recorder_pid
            lost_recorder
          else
            started = @children.delete(pid)
            schedule_respawn(started, status) if started && !@stopping
          end
        end
      rescue Errno::ECHILD
        nil
      end

      def lost_recorder
        born = @recorder_born
        @recorder_pid = nil
        return if @stopping

        @recorder_early = clock - born < EARLY_DEATH ? @recorder_early + 1 : 0
        @recorder_due = clock + (@recorder_early >= EARLY_DEATH_LIMIT ? RESPAWN_BACKOFF : RESPAWN_DELAY)
      end

      def schedule_respawn(started, status)
        recycled = status.exitstatus == RECYCLED_STATUS
        if !recycled && clock - started < EARLY_DEATH
          @early += 1
        else
          @early = 0
        end
        delay = if recycled then 0.0
                elsif @early >= EARLY_DEATH_LIMIT then RESPAWN_BACKOFF
                else RESPAWN_DELAY
                end
        @due << clock + delay
      end

      def spawn_due
        return if @stopping

        now = clock
        ready, @due = @due.partition { |at| at <= now }
        ready.each { fork_worker }
        respawn_recorder if @recorder_due && @recorder_due <= now
      end

      def respawn_recorder
        @recorder_due = nil
        fork_recorder
        state = Judge.read_state
        publish if state && state["token"] == @token
      rescue SystemCallError => error
        warn "polispec: judge state not rewritten: #{error.class}"
      end

      def retire_recorder
        return unless @recorder_pid

        signal(@recorder_pid, "TERM")
        stop = clock + RECORDER_WAIT
        until Process.wait(@recorder_pid, Process::WNOHANG)
          if clock >= stop
            signal(@recorder_pid, "KILL")
            Process.wait(@recorder_pid)
            break
          end
          sleep(0.02)
        end
        @recorder_pid = nil
      rescue Errno::ECHILD
        @recorder_pid = nil
      end

      def retire
        @stopping = true
        @children.each_key { |pid| signal(pid, "TERM") }
        @listener.close if @listener && !@listener.closed?
        wait_children
        retire_recorder
        state = Judge.read_state if @published
        File.delete(Judge.state_path) if state && state["token"] == @token
        File.delete(Judge.supervised_path) if supervised_own?
      rescue SystemCallError
        nil
      end

      def supervised_own?
        File.file?(Judge.supervised_path) && File.read(Judge.supervised_path, MARKER_LIMIT).to_s.strip == Process.pid.to_s
      rescue SystemCallError
        false
      end

      def signal(pid, name)
        Process.kill(name, pid)
      rescue Errno::ESRCH
        nil
      end

      def wait_children
        stop = clock + HookCommand::HOOK_BUDGET + 1
        until @children.empty?
          begin
            pid = Process.wait(-1, Process::WNOHANG)
          rescue Errno::ECHILD
            break
          end
          if pid
            lost_recorder if pid == @recorder_pid
            @children.delete(pid)
          elsif clock >= stop
            @children.each_key { |left| signal(left, "KILL") }
            break
          else
            sleep(0.02)
          end
        end
        reap_after_kill
      end

      def reap_after_kill
        @children.each_key do |pid|
          Process.wait(pid)
        rescue Errno::ECHILD
          next
        end
        @children.clear
      end
    end
  end
end
