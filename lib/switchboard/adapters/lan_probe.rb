# frozen_string_literal: true

require "ipaddr"
require "shellwords"
require "socket"
require "timeout"

module Switchboard
  # Can this process reach the local network, by macOS's Local Network permission? One mDNS
  # query sent to 224.0.0.251:5353: macOS refuses it with EHOSTUNREACH (65) while the
  # permission is denied or still being asked, and sends it once allowed. No device needs to
  # answer. The default gateway is exempt from the permission, so it can't be the probe.
  #
  # The send is pinned to the primary physical interface. VM bridges (Docker, OrbStack, UTM)
  # keep default routes with Wi-Fi off, and a send through one returns 0 with no network at
  # all, so a send that didn't leave through a physical interface never counts as allowed;
  # with no physical address the answer is offline, and nothing is sent.
  module LanProbe
    MDNS = ["224.0.0.251", 5353].freeze
    QUERY = ([0, 0, 1, 0, 0, 0].pack("n6") + "\x05_http\x04_tcp\x05local\x00".b + [12, 1].pack("n2")).freeze
    PHYSICAL = /\Aen\d+\z/ # Wi-Fi and Ethernet; bridges, tunnels and awdl have other names
    EHOSTUNREACH = Errno::EHOSTUNREACH::Errno
    OFFLINE = [Errno::ENETUNREACH::Errno, Errno::EADDRNOTAVAIL::Errno, Errno::ENETDOWN::Errno].freeze

    module_function

    # The IPv4 address of the first physical interface that's up, or nil.
    def physical_address(ifaddrs = Socket.getifaddrs)
      ifaddrs.select { |i| i.name.match?(PHYSICAL) && i.addr&.ipv4? && up?(i) }
             .map { |i| i.addr.ip_address }
             .reject { |ip| ip.start_with?("169.254.") }
             .min_by { |ip| ip.split(".").map(&:to_i) }
    rescue SystemCallError
      nil
    end

    def up?(ifaddr)
      flags = ifaddr.flags.to_i
      flags.anybits?(Socket::IFF_UP) && flags.anybits?(Socket::IFF_RUNNING)
    end

    # One send from `from`: 0, or the errno it failed with.
    def send_once(from)
      sock = UDPSocket.new
      sock.setsockopt(Socket::IPPROTO_IP, Socket::IP_MULTICAST_IF, IPAddr.new(from).hton)
      sock.send(QUERY, 0, *MDNS)
      0
    rescue SystemCallError => e
      e.errno
    ensure
      sock&.close
    end

    # { "outcome" => allowed|undecided|offline|unchecked, "errno" => n|nil, "waited" => secs }.
    # Retries while macOS answers 65 (asking, or denied: the two look alike) up to `budget`
    # seconds; never raises.
    def check(budget:, interval: 0.5, address: -> { physical_address }, sender: method(:send_once),
              clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, sleeper: ->(s) { sleep s })
      start = clock.call
      from = address.call
      return result("offline", nil, 0) unless from

      loop do
        e = sender.call(from)
        waited = (clock.call - start).round
        return result("allowed", 0, waited) if e.zero?
        return result("offline", e, waited) if OFFLINE.include?(e)
        return result("unchecked", e, waited) unless e == EHOSTUNREACH
        return result("undecided", e, waited) if clock.call - start + interval > budget

        sleeper.call(interval)
      end
    rescue StandardError
      result("unchecked", nil, 0)
    end

    # Asked from inside the running tmux server, which is what its panes get (the asking
    # process proves nothing about them): one `run-shell` of the hidden `__lan-probe`. Its last
    # line (0, an errno, offline) or "timeout" after `cap` seconds; the probe stops itself at 3.
    def in_server(cap = 5)
      out, w = IO.pipe
      pid = Process.spawn("tmux", "-u", "run-shell", "#{Shellwords.escape(ENV['SWITCHBOARD_BIN'].to_s)} __lan-probe", out: w, err: File::NULL)
      w.close
      Timeout.timeout(cap) do
        text = out.read
        Process.wait(pid)
        text.to_s.lines.last.to_s.strip
      end
    rescue Timeout::Error
      reap(pid)
      "timeout"
    rescue SystemCallError
      "timeout"
    ensure
      out&.close
    end

    # The client may have exited on its own just as the cap fired.
    def reap(pid)
      Process.kill("KILL", pid)
      Process.wait(pid)
    rescue SystemCallError
      nil
    end

    def result(outcome, errno, waited) = { "outcome" => outcome, "errno" => errno, "waited" => waited }
  end
end
