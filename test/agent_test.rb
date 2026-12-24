# frozen_string_literal: true

require "minitest/autorun"
require "socket"
require_relative "../lib/aivory_monitor"

class AgentTest < Minitest::Test
  def config(port)
    AIVoryMonitor::Config.new(api_key: "test-key", backend_url: "ws://127.0.0.1:#{port}/ws/agent")
  end

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server.close
  end

  def read_text(client)
    _, second = client.read(2).unpack("CC")
    length = second & 0x7f
    length = client.read(2).unpack1("n") if length == 126
    mask = client.read(4)
    client.read(length).bytes.map.with_index { |b, i| b ^ mask.getbyte(i % 4) }.pack("C*")
  end

  def test_secrets_are_removed_and_the_input_stays
    input = { message: "db postgres://u:hunter2@h password=hunter2", password: "hunter2",
              vars: { "x" => { name: "api_key", type: "String", value: "hunter2" } } }
    output = AIVoryMonitor::Scrub.scrub(input)

    refute_includes output.to_s, "hunter2"
    assert_equal "hunter2", input[:password]
    assert_includes input[:message], "hunter2"
  end

  def test_error_captured_during_outage_arrives_later
    port = free_port
    connection = AIVoryMonitor::BackendConnection.new(config(port))
    connection.connect
    connection.send_breakpoint_hit("b1", { note: "during-outage" })
    refute connection.flush(0.2)

    server = TCPServer.new("127.0.0.1", port)
    client = server.accept
    nil until client.gets == "\r\n"
    client.write("HTTP/1.1 101 Switching Protocols\r\n\r\n")
    assert_includes read_text(client), "register"
    reply = '{"type":"registered","payload":{}}'
    client.write([0x81, reply.bytesize].pack("CC") + reply)

    assert_includes read_text(client), "during-outage"
    assert connection.flush(1)
  ensure
    connection&.disconnect
    server&.close
  end

  def test_flush_with_dead_backend_returns_false_in_time
    connection = AIVoryMonitor::BackendConnection.new(config(free_port))
    connection.connect
    connection.send_breakpoint_hit("b1", {})
    start = Time.now

    refute connection.flush(0.5)
    assert_operator Time.now - start, :<, 1.5
  ensure
    connection&.disconnect
  end
end
