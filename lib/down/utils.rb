if RUBY_VERSION >= "4.0"
  require "cgi/escape"
else
  require "cgi/util"
end

require "socket"
require "ipaddr"
require "timeout"

require "down/errors"

module Down
  module Utils
    # Special-purpose address ranges that aren't publicly routable, which are
    # refused when the :allow_private option is disabled.
    #
    # https://www.iana.org/assignments/iana-ipv4-special-registry/iana-ipv4-special-registry.xhtml
    # https://www.iana.org/assignments/iana-ipv6-special-registry/iana-ipv6-special-registry.xhtml
    NON_PUBLIC_RANGES = [
      "0.0.0.0/8",       # current network
      "10.0.0.0/8",      # private network
      "100.64.0.0/10",   # shared address space (carrier-grade NAT)
      "127.0.0.0/8",     # loopback
      "169.254.0.0/16",  # link-local
      "172.16.0.0/12",   # private network
      "192.0.0.0/24",    # IETF protocol assignments
      "192.0.2.0/24",    # documentation (TEST-NET-1)
      "192.88.99.0/24",  # 6to4 relay anycast
      "192.168.0.0/16",  # private network
      "198.18.0.0/15",   # benchmarking
      "198.51.100.0/24", # documentation (TEST-NET-2)
      "203.0.113.0/24",  # documentation (TEST-NET-3)
      "224.0.0.0/4",     # multicast
      "240.0.0.0/4",     # reserved, includes broadcast
      "::/128",          # unspecified address
      "::1/128",         # loopback
      "64:ff9b:1::/48",  # local-use IPv4/IPv6 translation
      "100::/64",        # discard-only
      "100:0:0:1::/64",  # dummy prefix
      "2001::/32",       # Teredo
      "2001:2::/48",     # benchmarking
      "2001:10::/28",    # ORCHID
      "2001:20::/28",    # ORCHIDv2
      "2001:db8::/32",   # documentation
      "3fff::/20",       # documentation
      "5f00::/16",       # segment routing
      "fc00::/7",        # unique local
      "fe80::/10",       # link-local
      "fec0::/10",       # site-local
      "ff00::/8",        # multicast
    ].map { |range| IPAddr.new(range) }.freeze #: Array[IPAddr]
    private_constant :NON_PUBLIC_RANGES

    # IPv6 ranges that embed an IPv4 address, which is the one that gets
    # checked. Values are positions of the IPv4 address from the right.
    EMBEDDED_IPV4_RANGES = {
      "::/96"           => 0,  # IPv4-compatible
      "::ffff:0:0/96"   => 0,  # IPv4-mapped
      "::ffff:0:0:0/96" => 0,  # IPv4-translated
      "64:ff9b::/96"    => 0,  # NAT64
      "2002::/16"       => 80, # 6to4
    }.transform_keys { |range| IPAddr.new(range) }.freeze #: Hash[IPAddr, Integer]
    private_constant :EMBEDDED_IPV4_RANGES

    module_function

    # Retrieves potential filename from the "Content-Disposition" header.
    #: (_ToS content_disposition) -> String?
    def filename_from_content_disposition(content_disposition)
      content_disposition = content_disposition.to_s

      escaped_filename =
        content_disposition[/filename\*=UTF-8''(\S+)/, 1] ||
        content_disposition[/filename="([^"]*)"/, 1] ||
        content_disposition[/filename=([^\s;]+)/, 1]

      filename = CGI.unescape(escaped_filename.to_s)

      filename unless filename.empty?
    end

    # Retrieves potential filename from the URL path.
    #: (String path) -> String?
    def filename_from_path(path)
      filename = path.split("/").last
      CGI.unescape(filename) if filename
    end

    # Resolves the host and returns its IP addresses that are publicly
    # routable, raising an exception if there are none.
    #: (String host, ?timeout: Numeric?) -> Array[String]
    def public_addresses(host, timeout: nil)
      addresses = Timeout.timeout(timeout, Down::TimeoutError, "timed out waiting for connection to open") do
        Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address)
      end

      addresses = addresses.uniq.select { |address| public_address?(address) }
      raise Down::ForbiddenAddress, "#{host} doesn't resolve to a public IP address" if addresses.empty?

      addresses
    end

    # Returns whether the IP address is publicly routable, as opposed to
    # loopback, private, link-local and other special-purpose addresses.
    #: (String address) -> bool
    def public_address?(address)
      ip = IPAddr.new(address.sub(/%.*\z/, "")) # strip IPv6 zone identifier

      return false if NON_PUBLIC_RANGES.any? { |range| range.include?(ip) }

      _, position = EMBEDDED_IPV4_RANGES.find { |range, _| range.include?(ip) }
      return true unless position

      ipv4 = IPAddr.new_ntoh([(ip.to_i >> position) & 0xffffffff].pack("N"))

      NON_PUBLIC_RANGES.none? { |range| range.include?(ipv4) }
    rescue IPAddr::InvalidAddressError
      false
    end
  end
end
