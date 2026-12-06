require "json"

module Polispec
  module Author
    class WebSubprocess
      LIMIT = 2 * 1024 * 1024
      TIMEOUT = 160
      Handle = Struct.new(:id, :pid, :input, :output, :buffer, :prompt, :ready, :closed, keyword_init: true)

      def self.command
        path = ENV["POLISPEC_WEB_AUTHOR_COMMAND"].to_s
        return nil if Process.euid.zero? || !path.start_with?("/") || !File.file?(path) || !File.executable?(path)

        path
      end

      def open(context)
        executable = self.class.command
        raise Unavailable.new("backend_unavailable", "rLLM Author is not configured") unless executable

        prompt = Prompt.system_prompt(context[:kind], context).sub("Read the project and the shelf with Read, Grep and Glob using absolute paths; you may not run commands or write files.", "Use only the information provided in this conversation. You have no tools or file access.")
        input_r, input_w = IO.pipe
        output_r, output_w = IO.pipe
        pid = Process.spawn({ "POLISPEC_AUTHOR_ROOT" => ROOT }, [executable, executable], in: input_r, out: output_w, err: File::NULL, close_others: true)
        input_r.close
        output_w.close
        Handle.new(id: context[:session_id], pid: pid, input: input_w, output: output_r, buffer: +"", prompt: prompt, ready: false, closed: false)
      rescue SystemCallError, IOError => e
        raise Unavailable.new("backend_unavailable", "rLLM Author could not start: #{e.class}")
      ensure
        if !pid
          [input_r, input_w, output_r, output_w].compact.each { |io| io.close unless io.closed? }
        end
      end

      def turn(handle, text)
        deadline = clock + TIMEOUT
        unless handle.ready
          write(handle, { version: 1, type: "open", system: handle.prompt }, deadline)
          raise IOError, "invalid ready" unless read(handle, deadline) == { "version" => 1, "type" => "ready" }
          handle.ready = true
          handle.prompt = nil
        end
        write(handle, { version: 1, type: "turn", text: text }, deadline)
        received = 0
        loop do
          message = read(handle, deadline)
          raise IOError, "invalid version" unless message["version"] == 1
          case message["type"]
          when "delta"
            raise IOError, "invalid delta" unless message.keys.sort == %w[text type version] && message["text"].is_a?(String)
            received += message["text"].bytesize
            raise IOError, "turn output too large" if received > LIMIT
            yield(type: "delta", text: message["text"]) if block_given?
          when "done"
            raise IOError, "invalid completion" unless message.keys.sort == %w[text type version] && message["text"].is_a?(String)
            return { text: message["text"] }
          else
            raise IOError, "invalid message"
          end
        end
      rescue SystemCallError, IOError, JSON::ParserError
        close(handle)
        raise Unavailable.new("backend_failed", "rLLM Author could not complete the turn")
      end

      def close(handle)
        return false if !handle || handle.closed

        handle.closed = true
        handle.input.close unless handle.input.closed?
        handle.output.close unless handle.output.closed?
        return true if Process.waitpid(handle.pid, Process::WNOHANG)

        Process.kill("TERM", handle.pid)
        deadline = clock + 1
        loop do
          return true if Process.waitpid(handle.pid, Process::WNOHANG)
          break if clock >= deadline
          sleep 0.02
        end
        Process.kill("KILL", handle.pid)
        Process.detach(handle.pid)
        true
      rescue Errno::ECHILD, Errno::ESRCH
        false
      end

      private

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def write(handle, value, deadline)
        line = JSON.generate(value) + "\n"
        raise IOError, "message too large" if line.bytesize > LIMIT
        until line.empty?
          remaining = deadline - clock
          raise IOError, "write timeout" if handle.closed || remaining <= 0 || !IO.select(nil, [handle.input], nil, remaining)
          written = handle.input.write_nonblock(line, exception: false)
          next if written == :wait_writable
          raise IOError, "write failed" unless written.is_a?(Integer) && written.positive?
          line = line.byteslice(written..-1) || ""
        end
      end

      def read(handle, deadline)
        loop do
          if (index = handle.buffer.index("\n"))
            line = handle.buffer.slice!(0..index)
            raise IOError, "message too large" if line.bytesize > LIMIT
            value = JSON.parse(line)
            raise IOError, "invalid message" unless value.is_a?(Hash)
            return value
          end
          remaining = deadline - clock
          raise IOError, "read timeout or oversized message" if handle.buffer.bytesize >= LIMIT || handle.closed || remaining <= 0
          raise IOError, "read timeout" unless IO.select([handle.output], nil, nil, remaining)
          chunk = handle.output.read_nonblock(16384, exception: false)
          next if chunk == :wait_readable
          raise IOError, "truncated message" if chunk.nil?
          handle.buffer << chunk
        end
      end
    end
  end
end
