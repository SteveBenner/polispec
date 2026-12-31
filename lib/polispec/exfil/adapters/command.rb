#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"

module Polispec
  module Exfil
    module Adapters
      class Command
        ANSWER_LIMIT = 1024 * 1024
        SECONDS = 14
        KEPT_ENV = %w[PATH HOME LANG].freeze

        def initialize(argv, seconds: SECONDS)
          @argv = argv
          @seconds = seconds
        end

        def program
          name = @argv.first.to_s
          raise Polispec::Error, "classifier_unavailable: polispec.exfil.command is empty" if name.empty?

          found = if name.include?("/")
                    File.expand_path(name)
                  else
                    ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, name) }.find { |path| File.file?(path) && File.executable?(path) }
                  end
          raise Polispec::Error, "classifier_unavailable: the classifier program was not found" unless found && File.file?(found) && File.executable?(found)
          raise Polispec::Error, "classifier_unavailable: the classifier program is writable by group or others" unless (File.stat(found).mode & 0o022).zero?

          found
        end

        def classify(request)
          answer = JSON.parse(run(program, JSON.generate(request)).force_encoding(Encoding::UTF_8))
          raise Polispec::Error, "classifier_failed: the answer is not an object" unless answer.is_a?(Hash)

          answer
        rescue JSON::ParserError, EncodingError
          raise Polispec::Error, "classifier_failed: the answer is not JSON", cause: nil
        end

        private

        def run(path, body)
          input, feed = IO.pipe
          output, sink = IO.pipe
          env = KEPT_ENV.to_h { |name| [name, ENV[name]] }.compact
          pid = Process.spawn(env, [path, path], *@argv.drop(1), in: input, out: sink, err: File::NULL, pgroup: true, unsetenv_others: true, close_others: true, chdir: "/")
          input.close
          sink.close
          writer = Thread.new do
            feed.write(body)
            feed.close
          rescue IOError, SystemCallError
            feed.close unless feed.closed?
          end
          answer, status = collect(output, pid)
          pid = nil
          writer.join(1)
          raise Polispec::Error, "classifier_failed: the classifier program exited #{status.exitstatus.inspect}" unless status.success?

          answer
        ensure
          [input, feed, output, sink].compact.each { |io| io.close unless io.closed? }
          stop(pid) if pid
        end

        def collect(output, pid)
          deadline = clock + @seconds
          data = String.new(encoding: Encoding::BINARY)
          loop do
            left = deadline - clock
            raise Polispec::Error, "classifier_failed: no answer within #{@seconds} s" if left <= 0 || !IO.select([output], nil, nil, left)

            chunk = output.read_nonblock(65_536, exception: false)
            break if chunk.nil?
            next if chunk == :wait_readable

            data << chunk
            raise Polispec::Error, "classifier_failed: the answer is over #{ANSWER_LIMIT} bytes" if data.bytesize > ANSWER_LIMIT
          end
          loop do
            done = Process.wait2(pid, Process::WNOHANG)
            return [data, done[1]] if done
            raise Polispec::Error, "classifier_failed: the classifier program did not exit within #{@seconds} s" if clock > deadline

            sleep 0.02
          end
        end

        def stop(pid)
          Process.kill("KILL", -pid)
          Process.wait(pid)
        rescue Errno::ESRCH, Errno::ECHILD
          nil
        end

        def clock
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
    end
  end
end
