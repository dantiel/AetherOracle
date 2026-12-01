# frozen_string_literal: true

require 'socket'
require 'json'

# DaemonClient — the Dialog-Kammer's thin-client attachment to the standalone
# daemon (the aethercodex-win backend). Mirrors RubyBridge.cs: connect to the
# per-project ÆtherLimen Unix socket, exchange newline-delimited JSON frames, and
# relay an oracle turn while streaming status frames back to the caller.
#
# Wire protocol (one JSON object per line):
#   → request  { "command": "oracle", "arguments": {…}, "request_id": N }
#   ← ready    { "type": "ready", … }                       (on connect)
#   ← stream   { "type": "stream", "method": "status", "payload": { "type": …, "data": {…} } }
#   ← result   { "type": "result", "request_id": N, "success": true, "result": {…} }
#   ← notify   { "type": "notify", "session_id": …, "revision": … }   (ignore)
class DaemonClient
  # The per-project ÆtherLimen socket — one daemon binds it, every window/client
  # connects to the same path (see standalone_daemon.rb's --listen dispatch).
  def self.socket_path_for(project_root)
    File.join(project_root.to_s, '.aether', 'aether-limen.sock')
  end

  attr_reader :session_id, :messages

  def initialize(socket_path:, session_id:, messages: nil)
    @socket_path = socket_path
    @session_id = session_id.to_s
    @messages = (messages || []).map { |m| m.transform_keys(&:to_sym) }
    @socket = nil
    @request_seq = 0
  end

  def attached?
    !@socket.nil?
  end

  # Connect and drain the daemon's `ready` frame. Raises on failure — the caller
  # treats that as "daemon is dead, fall back to resurrect".
  def connect!
    return self if attached?

    sock = UNIXSocket.new(@socket_path)
    @socket = sock
    # The ready frame is informational; a missing/partial one is harmless.
    begin
      line = @socket.gets
      JSON.parse(line) if line && !line.strip.empty?
    rescue JSON::ParserError, StandardError
      nil
    end
    self
  rescue SystemCallError, IOError => e
    @socket&.close rescue nil
    @socket = nil
    raise
  end

  def close
    @socket&.close rescue nil
    @socket = nil
  end

  # Send one oracle turn, streaming every status frame to +on_stream+ until the
  # matching result frame arrives. Returns { answer:, tool_results:, logs:,
  # error: } (deep-symbolized) or nil when the connection dropped mid-turn.
  def ask(prompt, &on_stream)
    @messages << { role: 'user', content: prompt }
    request_id = next_request_id
    write_frame(
      command: 'oracle',
      arguments: { messages: @messages, session_id: @session_id, history: false },
      request_id: request_id
    )

    loop do
      frame = read_frame
      return nil unless frame

      case frame['type']
      when 'stream'
        on_stream&.call(frame)
      when 'result'
        next unless frame['request_id'].to_s == request_id.to_s

        result = parse_result(frame)
        if result[:answer] && !result[:answer].empty? && !result[:error]
          @messages << { role: 'assistant', content: result[:answer] }
        end
        return result
      end
    end
  end

  # Answer a pending `ask_user` raised mid-turn (the daemon's oracle pauses in
  # `await_user_response`; this unblocks it). Fire-and-forget — its result frame
  # carries a different request_id and is ignored by the `ask` read loop.
  def send_user_response(uuid, response)
    write_frame(
      command: 'user_response',
      arguments: { uuid: uuid.to_s, response: response.to_s },
      request_id: next_request_id
    )
  end

  private

  def next_request_id
    @request_seq += 1
  end

  def write_frame(hash)
    @socket.write(JSON.generate(hash) + "\n")
    @socket.flush
  end

  def read_frame
    line = @socket.gets
    return nil if line.nil? || line.strip.empty?

    JSON.parse(line)
  rescue JSON::ParserError, SystemCallError, IOError
    nil
  end

  def parse_result(frame)
    if frame['success'] == false
      return { answer: nil, tool_results: [], logs: [], error: frame['error'].to_s }
    end

    result = frame['result'] || {}
    response = result['response']
    unless response.is_a?(Hash)
      return { answer: nil, tool_results: [], logs: [], error: response.to_s }
    end

    {
      answer: response['answer'].to_s,
      tool_results: deep_symbolize(response['tool_results'] || []),
      logs: deep_symbolize(response['logs'] || []),
      error: nil
    }
  end

  def deep_symbolize(obj)
    case obj
    when Hash then obj.each_with_object({}) { |(k, v), h| h[k.to_sym] = deep_symbolize(v) }
    when Array then obj.map { |v| deep_symbolize(v) }
    else obj
    end
  end
end