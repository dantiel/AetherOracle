# frozen_string_literal: true

require 'net/http'
require 'json'

# AetherWire — the single remote implementation shared by both AetherLink tiers.
#
# The brain tier (ruby/aether_link.rb) and the pure-stdlib LINK tier
# (lib/aetheroracle/link.rb) each carried their own copy of the base-URI / auth /
# HTTP logic. This module is that logic in exactly one place: a context hash
# ({ url:, token:, token_env: } for a remote/cloud daemon, or { port: } for a
# LAN peer) is turned into an authorized HTTPS/HTTP request.
#
# stdlib-only (net/http + json), so the link tier stays gem-free on any OS.
#
# http_get / http_post return the parsed JSON body (symbolized keys) on a 200
# and nil on any other status. Network and parse errors raise, so each caller
# chooses its own policy (mark_stale vs. swallow-and-warn).
module AetherWire
  CONNECT_TIMEOUT = 2
  READ_TIMEOUT = 180 # Oracle invocations can take significant reasoning time

  module_function

  # Base URI for a context endpoint: a remote `url` (https) wins over the
  # local `http://127.0.0.1:port` LAN address.
  def base_uri(ctx, endpoint)
    if ctx && ctx[:url] && !ctx[:url].to_s.empty?
      URI("#{ctx[:url].to_s.sub(%r{/+$}, '')}#{endpoint}")
    else
      URI("http://127.0.0.1:#{ctx[:port]}#{endpoint}")
    end
  end

  # Authorization header for a context carrying a token — a literal `token:`
  # or a `token_env:` naming an environment variable.
  def auth_header(ctx)
    token = ctx && (ctx[:token] || (ctx[:token_env] && ENV[ctx[:token_env].to_s]))
    token = token.to_s.strip
    token.empty? ? {} : { 'Authorization' => "Bearer #{token}" }
  end

  def build_http(uri, timeout:, read_timeout:)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = true if uri.scheme == 'https'
    http.open_timeout = timeout
    http.read_timeout = read_timeout
    http
  end

  def http_get(ctx, endpoint, timeout: CONNECT_TIMEOUT, read_timeout: READ_TIMEOUT)
    uri = base_uri(ctx, endpoint)
    request = Net::HTTP::Get.new(uri.request_uri)
    auth_header(ctx).each { |k, v| request[k] = v }
    response = build_http(uri, timeout: timeout, read_timeout: read_timeout).request(request)
    return nil unless response.code.to_i == 200

    JSON.parse(response.body, symbolize_names: true)
  end

  def http_post(ctx, endpoint, payload = {}, timeout: CONNECT_TIMEOUT, read_timeout: READ_TIMEOUT)
    uri = base_uri(ctx, endpoint)
    request = Net::HTTP::Post.new(uri, 'Content-Type' => 'application/json')
    auth_header(ctx).each { |k, v| request[k] = v }
    request.body = payload.to_json
    response = build_http(uri, timeout: timeout, read_timeout: read_timeout).request(request)
    return nil unless response.code.to_i == 200

    JSON.parse(response.body, symbolize_names: true)
  end
end
