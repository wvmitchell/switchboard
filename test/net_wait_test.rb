# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # NetWait: which host a restore probes before resuming an agent. No socket is opened.
  class NetWaitTest < SandboxTest
    def test_each_agent_probes_its_own_provider
      assert_equal ["api.anthropic.com", 443], NetWait.target("claude")
      assert_equal ["api.openai.com", 443], NetWait.target("codex")
    end

    # Value: protects=behind a proxy the probe asks the proxy, since the provider itself is unreachable directly (D7); fails_when=proxy env ignored or NO_PROXY not honored; why_new=new; seam=env; no_claim=proxy auth
    def test_a_proxy_is_probed_instead_unless_no_proxy_covers_the_host
      ENV["HTTPS_PROXY"] = "http://proxy.corp:3128"
      assert_equal ["proxy.corp", 3128], NetWait.target("claude")
      ENV["NO_PROXY"] = "localhost,.anthropic.com"
      assert_equal ["api.anthropic.com", 443], NetWait.target("claude")
      assert_equal ["proxy.corp", 3128], NetWait.target("codex")
    end

    def test_the_probe_override_wins
      ENV["HTTPS_PROXY"] = "proxy.corp:8080"
      ENV["SWITCHBOARD_NET_PROBE"] = "1.1.1.1:53"
      assert_equal ["1.1.1.1", 53], NetWait.target("codex")
    end

    def test_a_failed_probe_names_the_error
      stub_method(Socket, :tcp, ->(*, **) { raise SocketError, "nope" }) do
        assert_equal "SocketError", NetWait.probe("x.invalid", 443)
      end
    end
  end
end
