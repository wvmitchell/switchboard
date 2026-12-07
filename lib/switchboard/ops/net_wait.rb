# frozen_string_literal: true

require "socket"
require "uri"

module Switchboard
  # Whether an agent's provider can be reached yet, for a restore that shouldn't spend a
  # resumed conversation's first turn offline. A TCP connect only says trying is worthwhile:
  # a proxy can accept while its upstream is down, and an agent still has to authenticate.
  module NetWait
    PROVIDERS = { "claude" => ["api.anthropic.com", 443], "codex" => ["api.openai.com", 443] }.freeze
    TIMEOUT = 5 # seconds, for the DNS lookup and for the connect

    module_function

    # [host, port] to try for an agent: SWITCHBOARD_NET_PROBE, else the proxy, else its provider.
    def target(agent)
      forced = ENV["SWITCHBOARD_NET_PROBE"].to_s
      return [Regexp.last_match(1), Regexp.last_match(2).to_i] if forced =~ /\A(.+):(\d+)\z/

      host, port = PROVIDERS.fetch(agent.to_s, PROVIDERS["claude"])
      proxy(host) || [host, port]
    end

    def proxy(host)
      raw = ENV["HTTPS_PROXY"].to_s.empty? ? ENV["https_proxy"].to_s : ENV["HTTPS_PROXY"].to_s
      return nil if raw.empty? || no_proxy?(host)

      uri = URI(raw.include?("://") ? raw : "http://#{raw}")
      uri.host ? [uri.host, uri.port || 80] : nil
    rescue URI::Error
      nil
    end

    def no_proxy?(host)
      list = (ENV["NO_PROXY"] || ENV["no_proxy"]).to_s.split(",").map { |h| h.strip.sub(/\A\*?\./, "") }
      list.include?("*") || list.any? { |h| !h.empty? && (host == h || host.end_with?(".#{h}")) }
    end

    # nil when a connection opened, else the failure's class name.
    def probe(host, port)
      Socket.tcp(host, port, connect_timeout: TIMEOUT, resolv_timeout: TIMEOUT, &:close)
      nil
    rescue StandardError => e
      e.class.name
    end
  end
end
