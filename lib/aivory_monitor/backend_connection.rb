# frozen_string_literal: true

require "socket"
require "openssl"
require "json"
require "securerandom"
require "base64"
require "uri"
require_relative "scrub"

module AIVoryMonitor
  # WebSocket connection to the AIVory backend.
  class BackendConnection
    MAX_QUEUE = 100
    MAX_BACKOFF = 60
    CONNECT_TIMEOUT = 10

    attr_reader :connected, :authenticated

    def initialize(config)
      @config = config
      @socket = nil
      @ssl_socket = nil
      @connected = false
      @authenticated = false
      @reconnect_attempts = 0
      @agent_id = generate_agent_id
      @message_queue = []
      @event_handlers = {}
      @mutex = Mutex.new
      @worker = nil
      @stopped = false
      @buffer = "".b
    end

    # Starts the connection thread. It reconnects until disconnect or a rejected key.
    def connect
      @mutex.synchronize do
        next if @worker&.alive?

        @stopped = false
        @connected = false
        @authenticated = false
        @worker = Thread.new { run }
      end
      true
    end

    # Disconnects from the backend.
    def disconnect
      @stopped = true
      worker = @worker
      if worker && worker != Thread.current
        worker.kill unless worker.join(0.5)
        close_sockets
      end
      @connected = false
      @authenticated = false

      puts "[AIVory Monitor] Disconnected" if @config.debug
    end

    # Waits until all queued messages are sent.
    #
    # @param timeout [Numeric] seconds
    # @return [Boolean] false if messages are still queued
    def flush(timeout = 3)
      deadline = now + timeout
      until @message_queue.empty?
        return false if @stopped || !@worker&.alive? || now >= deadline

        sleep(0.02)
      end
      true
    end

    # Sends an exception to the backend.
    def send_exception(data)
      payload = data.to_h
      payload[:agent_id] = @agent_id
      payload[:environment] = @config.environment
      payload[:hostname] = Socket.gethostname

      send_message("exception", payload)
    end

    # Sends a snapshot to the backend.
    def send_snapshot(data)
      payload = data.to_h
      payload[:agent_id] = @agent_id

      send_message("snapshot", payload)
    end

    # Sends a breakpoint hit to the backend.
    def send_breakpoint_hit(breakpoint_id, payload)
      payload[:breakpoint_id] = breakpoint_id
      payload[:agent_id] = @agent_id

      send_message("breakpoint_hit", payload)
    end

    # Registers a callback for breakpoint commands from the backend.
    def set_breakpoint_callback(&block)
      @breakpoint_callback = block
    end

    # Registers an event handler.
    def on(event, &block)
      @event_handlers[event.to_s] = block
    end

    # Checks if connected and authenticated.
    def connected?
      @connected && @authenticated
    end

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def active_socket
      @ssl_socket || @socket
    end

    def close_sockets
      @ssl_socket&.close rescue nil
      @socket&.close rescue nil
      @ssl_socket = nil
      @socket = nil
    end

    def send_message(type, payload)
      message = {
        type: type,
        payload: Scrub.scrub(payload),
        timestamp: (Time.now.to_f * 1000).to_i
      }

      json = JSON.generate(message)

      @mutex.synchronize do
        @message_queue << json
        @message_queue.shift if @message_queue.size > MAX_QUEUE
      end

      # A forked process has no connection thread
      connect if @worker && !@stopped && !@worker.alive?
    end

    # The connection thread. It is the only user of the socket.
    def run
      # The agent must not report its own network errors
      Thread.current[:aivory_internal] = true

      until @stopped
        begin
          open_socket
          serve
        rescue StandardError => e
          puts "[AIVory Monitor] Connection error: #{e.message}" if @config.debug
        end

        @connected = false
        @authenticated = false
        close_sockets
        wait_before_reconnect unless @stopped
      end
    end

    def open_socket
      uri = URI.parse(@config.backend_url)
      host = uri.host || "api.aivory.net"
      port = uri.port || (uri.scheme == "wss" ? 443 : 80)
      path = uri.path.empty? ? "/ws/agent" : uri.path

      @socket = Socket.tcp(host, port, connect_timeout: CONNECT_TIMEOUT)

      if uri.scheme == "wss"
        ssl_context = OpenSSL::SSL::SSLContext.new
        ssl_context.set_params(verify_mode: OpenSSL::SSL::VERIFY_PEER)
        @ssl_socket = OpenSSL::SSL::SSLSocket.new(@socket, ssl_context)
        @ssl_socket.hostname = host
        @ssl_socket.connect
      end

      ws_key = Base64.strict_encode64(SecureRandom.random_bytes(16))
      handshake = [
        "GET #{path} HTTP/1.1",
        "Host: #{host}",
        "Upgrade: websocket",
        "Connection: Upgrade",
        "Sec-WebSocket-Key: #{ws_key}",
        "Sec-WebSocket-Version: 13",
        "Authorization: Bearer #{@config.api_key}"
      ].join("\r\n") + "\r\n\r\n"

      active_socket.write(handshake)

      @buffer = "".b
      deadline = now + CONNECT_TIMEOUT
      until (head_end = @buffer.index("\r\n\r\n"))
        raise IOError, "WebSocket handshake timed out" if now >= deadline

        receive(0.05)
      end
      raise IOError, "WebSocket handshake failed" unless @buffer[0, head_end].lines.first.to_s.include?("101")

      @buffer = @buffer.byteslice(head_end + 4, @buffer.bytesize)
      @connected = true
      puts "[AIVory Monitor] WebSocket connected" if @config.debug
    end

    def serve
      authenticate
      next_heartbeat = now + (@config.heartbeat_interval_ms / 1000.0)

      until @stopped
        receive(0.05)
        while !@stopped && (frame = next_frame)
          handle_message(frame)
        end
        next unless @authenticated && !@stopped

        send_queued
        if now >= next_heartbeat
          send_heartbeat
          next_heartbeat = now + (@config.heartbeat_interval_ms / 1000.0)
        end
      end
    end

    # Reads what is there into the buffer. Raises when the peer is gone.
    def receive(timeout)
      IO.select([@socket], nil, nil, timeout)
      loop do
        chunk = active_socket.read_nonblock(65_536, exception: false)
        break if chunk.is_a?(Symbol)
        raise EOFError, "connection closed" if chunk.nil?

        @buffer << chunk
      end
    end

    def next_frame
      loop do
        return nil if @buffer.bytesize < 2

        byte1, byte2 = @buffer.unpack("CC")
        length = byte2 & 0x7f
        offset = 2
        if length == 126
          return nil if @buffer.bytesize < 4

          length = @buffer.byteslice(2, 2).unpack1("n")
          offset = 4
        elsif length == 127
          return nil if @buffer.bytesize < 10

          length = @buffer.byteslice(2, 8).unpack1("Q>")
          offset = 10
        end
        mask = nil
        if byte2.anybits?(0x80)
          mask = @buffer.byteslice(offset, 4)
          offset += 4
        end
        return nil if @buffer.bytesize < offset + length

        payload = @buffer.byteslice(offset, length)
        @buffer = @buffer.byteslice(offset + length, @buffer.bytesize)
        payload = payload.bytes.map.with_index { |b, i| b ^ mask.getbyte(i % 4) }.pack("C*") if mask

        case byte1 & 0x0f
        when 0x8 then raise EOFError, "closed by the backend"
        when 0x9 then send_websocket_frame(payload, 0xA)
        when 0x1 then return payload.force_encoding(Encoding::UTF_8)
        end
      end
    end

    # A message leaves the queue only after it was written.
    def send_queued
      while (json = @mutex.synchronize { @message_queue.first })
        send_websocket_frame(json)
        @mutex.synchronize { @message_queue.shift if @message_queue.first.equal?(json) }
      end
    end

    def send_heartbeat
      send_websocket_frame(JSON.generate(
        type: "heartbeat",
        payload: {
          timestamp: (Time.now.to_f * 1000).to_i,
          agent_id: @agent_id,
          metrics: { memory_mb: get_memory_usage }
        },
        timestamp: (Time.now.to_f * 1000).to_i
      ))
    end

    def wait_before_reconnect
      @reconnect_attempts += 1
      delay = [2**[@reconnect_attempts - 1, 6].min, MAX_BACKOFF].min
      puts "[AIVory Monitor] Reconnecting in #{delay}s (attempt #{@reconnect_attempts})" if @config.debug

      deadline = now + delay
      sleep(0.05) while !@stopped && now < deadline
    end

    def authenticate
      payload = {
        api_key: @config.api_key,
        agent_id: @agent_id,
        hostname: Socket.gethostname,
        environment: @config.environment,
        runtime: "ruby",
        runtime_version: RUBY_VERSION,
        agent_version: VERSION
      }

      payload[:application_name] = @config.application_name if @config.application_name

      message = {
        type: "register",
        payload: payload,
        timestamp: (Time.now.to_f * 1000).to_i
      }

      send_websocket_frame(JSON.generate(message))
    end

    def handle_message(data)
      message = JSON.parse(data)
      type = message["type"]

      puts "[AIVory Monitor] Received: #{type}" if @config.debug

      case type
      when "heartbeat_ack"
        # Known message, nothing to do
      when "registered"
        handle_registered(message["payload"])
      when "error"
        handle_error(message["payload"])
      when "set_breakpoint"
        @breakpoint_callback&.call("set", message["payload"])
        emit("set_breakpoint", message["payload"])
      when "remove_breakpoint"
        @breakpoint_callback&.call("remove", message["payload"])
        emit("remove_breakpoint", message["payload"])
      end
    rescue JSON::ParserError => e
      puts "[AIVory Monitor] JSON parse error: #{e.message}" if @config.debug
    end

    def handle_registered(payload)
      @authenticated = true
      @reconnect_attempts = 0
      @agent_id = payload["agent_id"] if payload && payload["agent_id"]

      puts "[AIVory Monitor] Agent registered" if @config.debug
    end

    def handle_error(payload)
      code = payload&.fetch("code", nil) || "unknown"
      message = payload&.fetch("message", nil) || "Unknown error"

      warn "[AIVory Monitor] Backend error: #{code} - #{message}"

      return unless %w[auth_error invalid_api_key].include?(code)

      warn "[AIVory Monitor] Authentication failed, disabling reconnect"
      disconnect
    end

    def emit(event, data)
      handler = @event_handlers[event]
      handler&.call(data)
    end

    def generate_agent_id
      "#{Socket.gethostname}-#{SecureRandom.hex(4)}-#{Process.pid}"
    end

    def get_memory_usage
      if File.exist?("/proc/self/statm")
        (File.read("/proc/self/statm").split[1].to_i * 4096) / (1024.0 * 1024.0)
      else
        0
      end
    rescue StandardError
      0
    end

    # Raises on a write error, so that the message stays in the queue.
    def send_websocket_frame(payload, opcode = 0x1)
      length = payload.bytesize
      frame = [0x80 | opcode].pack("C")

      if length <= 125
        frame += [(length | 0x80)].pack("C")
      elsif length <= 65_535
        frame += [126 | 0x80, length].pack("Cn")
      else
        frame += [127 | 0x80, length].pack("CQ>")
      end

      # Generate and apply mask
      mask = SecureRandom.random_bytes(4)
      frame += mask

      masked_payload = payload.bytes.map.with_index { |b, i| b ^ mask.getbyte(i % 4) }.pack("C*")
      frame += masked_payload

      active_socket.write(frame)
    end
  end
end
