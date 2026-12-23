require "socket"
require "ipaddr"

# Decides whether a tenant-supplied host may be contacted from this server.
# The server sits next to internal services (the contacts API, the Whisper
# sidecar, a cloud metadata endpoint); a URL a tenant typed must never reach
# them.
class SsrfGuard
  # Beyond loopback / private / link-local, which IPAddr knows: "this host",
  # carrier-grade NAT, and the unspecified addresses.
  EXTRA_INTERNAL = [
    IPAddr.new("0.0.0.0/8"),
    IPAddr.new("100.64.0.0/10"),
    IPAddr.new("::/128")
  ].freeze

  # The system resolver, not Resolv: it is what the HTTP client will use, and
  # it also understands forms like "2130706433" or "127.1" that Resolv returns
  # nothing for and libc connects to 127.0.0.1.
  SYSTEM_RESOLVER = lambda do |host|
    Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address).uniq
  end

  class << self
    # Replaceable so tests never depend on real DNS.
    attr_writer :resolver

    def resolver
      @resolver || SYSTEM_RESOLVER
    end

    # Hosts the operator named in the environment: the push server itself, which
    # often sits on the private network, and any listed in NTFY_TRUSTED_HOSTS.
    def trusted?(host)
      host.present? && trusted_hosts.include?(host.downcase)
    end

    # Every address the host resolves to; empty when it does not resolve.
    def addresses(host)
      resolver.call(host.to_s)
    rescue SocketError
      []
    end

    # True when the host resolves to at least one internal address. A host
    # that does not resolve is not internal — there is nothing to connect to.
    def internal?(host)
      addresses(host).any? { |address| internal_address?(address) }
    end

    # An address to connect to, or nil unless the host resolves and every
    # address is public. Connect to this address, not to the host again: a
    # second lookup may answer differently.
    def public_address(host)
      found = addresses(host)
      found.first if found.none? { |address| internal_address?(address) }
    end

    def internal_address?(address)
      ip = IPAddr.new(address.to_s.split("%").first).native
      ip.loopback? || ip.private? || ip.link_local? || EXTRA_INTERNAL.any? { |range| range.include?(ip) }
    rescue IPAddr::InvalidAddressError
      true
    end

    private

    def trusted_hosts
      hosts = ENV["NTFY_TRUSTED_HOSTS"].to_s.split(",").map(&:strip)
      hosts << ntfy_host
      hosts.compact_blank.map(&:downcase)
    end

    def ntfy_host
      URI.parse(ENV["NTFY_URL"].to_s.strip).hostname
    rescue URI::InvalidURIError
      nil
    end
  end
end
