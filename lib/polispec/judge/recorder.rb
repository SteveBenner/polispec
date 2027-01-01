#!/usr/bin/env ruby
# frozen_string_literal: true
# SPDX-License-Identifier: MIT

module Polispec
  module Judge
    class Recorder
      DRAIN_WAIT = 1.0
      DRAIN_ROUNDS = 64
      EMIT_QUEUE = 10_000
      EMIT_DRAIN = 2.0
      READ_BYTES = 65_536
      LOG_ROUNDS = 16
      FAILURES = Judgments::DRAIN_FAILURES

      def initialize(notify:, log:, life:)
        @notify = notify
        @log = log
        @life = life
        @queue = Thread::Queue.new
        @carry = "".b
        @retry_at = 0.0
        @stopping = false
        @failing = false
        @inflight = nil
        @stamp = nil
      end

      def run
        @wake_r, @wake_w = IO.pipe
        %w[TERM INT HUP USR1].each { |name| Signal.trap(name) { wake } }
        Signal.trap("CHLD", "DEFAULT")
        Judgments.hold_settle!
        @emitter = Thread.new { emit_queued }
        drain_spool
        step until @stopping
        finish
        0
      end

      private

      def wake
        @wake_w.write_nonblock("w", exception: false)
      rescue SystemCallError, IOError
        nil
      end

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def step
        watched = [@log, @life, @wake_r]
        watched << @notify unless clock < @retry_at
        found = IO.select(watched, nil, nil, DRAIN_WAIT)
        ready = found ? found[0] : []
        @stopping = true if ready.include?(@life) || ready.include?(@wake_r)
        @notify.read_nonblock(READ_BYTES, exception: false) if ready.include?(@notify)
        write_logs
        drain_spool unless @stopping || clock < @retry_at
      end

      def drain_spool
        DRAIN_ROUNDS.times do
          break unless Judgments::Spool.pending?

          pairs = Judgments.drain(wait: DRAIN_WAIT)
          break if pairs.nil? || pairs.empty?

          pairs.each { |entry, spooled| hand_out(entry, spooled) }
          write_logs
        end
        @failing = false
      rescue *FAILURES => error
        Judgments.note_stall(error)
        warn "polispec: judge recorder could not drain the spool (#{error.class}: #{error.message[0, 200]})" unless @failing
        @failing = true
        @retry_at = clock + DRAIN_WAIT
      end

      def hand_out(entry, spooled)
        enqueue(Judgments::EVENT, Judgments.event_of(entry)) if entry
        Array(spooled["events"]).each { |type, fields| enqueue(type, fields) }
        Judgments.note_ask(entry, spooled["ask"])
      end

      def enqueue(type, fields)
        return append_event(type, fields) if @queue.size >= EMIT_QUEUE

        @queue << [type, fields]
      end

      def emit_queued
        while (item = @queue.pop)
          @inflight = item
          emit_one(item)
          @inflight = nil
        end
      end

      def emit_one(item)
        refresh_port
        Events.emit(*item)
      rescue StandardError, ScriptError => error
        warn "polispec: judge recorder could not emit an event (#{error.class})"
      end

      def refresh_port
        stamp = port_inputs.map { |path| stat_row(path) }
        return if stamp == @stamp

        Events.instance_variable_set(:@port_set, nil)
        @stamp = stamp
      end

      def port_inputs
        config = ENV["XDG_CONFIG_HOME"].to_s
        config = File.join(Dir.home, ".config") if config.empty?
        state = ENV["XDG_STATE_HOME"].to_s
        state = File.join(Dir.home, ".local", "state") if state.empty?
        list = [File.join(config, "rplugin", "polispec", "settings.yml"), File.join(state, "rplugin", "polispec", "settings.resolved.json"),
                NativeSettings.path.to_s, HarnessControls::Plane::ACTIVE_PATH]
        if defined?(::Rplugin::Extensions) && ::Rplugin::Extensions.respond_to?(:catalogue_path)
          root = ::Rplugin::Extensions.catalogue_path.to_s
          list << root
          list.concat(Dir.glob(File.join(root, "*", "extension.yml")).sort)
        end
        list
      end

      def stat_row(path)
        stat = File.stat(path)
        [path, stat.ino, stat.size, stat.mtime.to_r, stat.ctime.to_r]
      rescue SystemCallError
        [path]
      end

      def append_event(type, fields)
        EventLog.append({ "ts" => Time.now.utc.iso8601, "kind" => type.to_s, "plugin" => ID, "payload" => Events.shape(type.to_s, fields) })
      rescue SystemCallError, IOError, JSON::JSONError, EncodingError => error
        warn "polispec: judge recorder lost an event (#{error.class})"
      end

      def write_logs
        LOG_ROUNDS.times do
          chunk = @log.read_nonblock(READ_BYTES, exception: false)
          break unless chunk.is_a?(String)

          @carry << chunk
          cut = @carry.rindex("\n")
          next unless cut

          Judge.append_log_text(@carry.byteslice(0, cut + 1))
          @carry = @carry.byteslice(cut + 1, @carry.bytesize - cut - 1)
        end
        @carry = "".b if @carry.bytesize > READ_BYTES
      end

      def finish
        write_logs
        drain_spool
        @queue.close
        return if @emitter.join(EMIT_DRAIN)

        left = [@inflight].compact
        while (item = @queue.pop)
          left << item
        end
        @emitter.kill
        left.each { |type, fields| append_event(type, fields) }
      end
    end
  end
end
