# Override of the TCPSocket and HTTP::Client classes in order to allow an
# IP family to be selected for domains that resolve to both IPv4 and
# IPv6 addresses.
#
class TCPSocket
  {% if compare_versions(Crystal::VERSION, "1.18.0-dev") >= 0 %}
    def initialize(host : String, port, dns_timeout = nil, connect_timeout = nil, blocking = false, family = Socket::Family::UNSPEC)
      Addrinfo.tcp(host, port, timeout: dns_timeout, family: family) do |addrinfo|
        super(family: addrinfo.family, type: addrinfo.type, protocol: addrinfo.protocol)
        Socket.set_blocking(self.fd, blocking)
        connect(addrinfo, timeout: connect_timeout) do |error|
          close
          error
        end
      end
    end
  {% else %}
    def initialize(host : String, port, dns_timeout = nil, connect_timeout = nil, blocking = false, family = Socket::Family::UNSPEC)
      Addrinfo.tcp(host, port, timeout: dns_timeout, family: family) do |addrinfo|
        super(addrinfo.family, addrinfo.type, addrinfo.protocol, blocking)
        connect(addrinfo, timeout: connect_timeout) do |error|
          close
          error
        end
      end
    end
  {% end %}
end

# :ditto:
class HTTP::Client
  property family : Socket::Family = Socket::Family::UNSPEC

  # Forbid opening a new connection once the current one is closed. Used when
  # the connection is a tunnel through an outbound proxy: HTTP::Client retries
  # a failed request once on a fresh *direct* socket, which would bypass the
  # proxy and expose the instance's IP address.
  def disable_reconnect : Nil
    @reconnect = false
  end

  # True once a client that can't reconnect has lost its connection: it can
  # never be used again. DB::Pool drops resources that answer `closed?` on
  # release, instead of handing them out again.
  def closed? : Bool
    @io.nil? && !@reconnect
  end

  private def io
    io = @io
    return io if io
    unless @reconnect
      raise IO::Error.new("This HTTP::Client cannot be reconnected")
    end

    hostname = @host.starts_with?('[') && @host.ends_with?(']') ? @host[1..-2] : @host
    io = TCPSocket.new hostname, @port, @dns_timeout, @connect_timeout, family: @family
    io.read_timeout = @read_timeout if @read_timeout
    io.write_timeout = @write_timeout if @write_timeout
    io.sync = false

    {% if !flag?(:without_openssl) %}
      if tls = @tls
        tcp_socket = io
        begin
          io = OpenSSL::SSL::Socket::Client.new(tcp_socket, context: tls, sync_close: true, hostname: @host.rchop('.'))
        rescue exc
          # don't leak the TCP socket when the SSL connection failed
          tcp_socket.close
          raise exc
        end
      end
    {% end %}

    @io = io
  end
end

# Allow larger response headers than Crystal's 16 KiB default
# (HTTP::MAX_HEADERS_SIZE). www.youtube.com sometimes answers with more than
# that (e.g. a `Connection-Allowlist-Report-Only` header of several hundred
# entries on /sw.js_data), and the response then fails with "Unexpected end of
# http response". Same as the standard library, with a larger limit.
class HTTP::Client::Response
  MAX_RESPONSE_HEADERS_SIZE = 64 * 1024

  def self.from_io?(io, ignore_body = false, decompress = true, &block)
    line = io.gets(4096, chomp: true)
    return yield nil unless line

    pieces = line.split(3)
    raise "Invalid HTTP response" if pieces.size < 2

    # Not `HTTP.validate_version`: it only exists since Crystal 1.22
    http_version = pieces[0]
    raise "Unsupported HTTP version: #{http_version}" unless HTTP::SUPPORTED_VERSIONS.includes?(http_version)

    status_code = pieces[1].to_i?

    unless status_code && 100 <= status_code < 1000
      raise "Invalid HTTP status code: #{pieces[1]}"
    end

    status = HTTP::Status.new(status_code)
    status_message = pieces[2]? ? pieces[2].chomp : ""

    body_type = HTTP::BodyType::OnDemand
    body_type = HTTP::BodyType::Mandatory if mandatory_body?(status)
    body_type = HTTP::BodyType::Prohibited if ignore_body

    HTTP.parse_headers_and_body(io, body_type: body_type, decompress: decompress, max_headers_size: MAX_RESPONSE_HEADERS_SIZE) do |headers, body|
      return yield new status, nil, headers, status_message, http_version, body
    end

    nil
  end
end

# Mute the ClientError exception raised when a connection is flushed.
# This happends when the connection is unexpectedly closed by the client.
#
class HTTP::Server::Response
  class Output
    private def unbuffered_flush
      @io.flush
    rescue IO::Error
      unbuffered_close
    end
  end
end

# TODO: Document this override
#
class PG::ResultSet
  def field(index = @column_index)
    @fields.not_nil![index]
  end
end
