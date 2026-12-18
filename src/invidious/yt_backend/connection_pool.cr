# Mapping of subdomain => YoutubeConnectionPool
# This is needed as we may need to access arbitrary subdomains of ytimg
private YTIMG_POOLS = {} of String => YoutubeConnectionPool
private TLS_CONTEXT = OpenSSL::SSL::Context::Client.new

struct YoutubeConnectionPool
  property! url : URI
  property! capacity : Int32
  property! timeout : Float64
  property pool : DB::Pool(HTTP::Client)

  def initialize(url : URI, @capacity = 5, @timeout = 5.0)
    @url = url
    @pool = build_pool()
  end

  def client(&)
    conn = pool.checkout
    # Proxy needs to be reinstated every time we get a client from the pool
    configure_proxy(conn) if CONFIG.http_proxy

    begin
      response = yield conn
    rescue
      conn.close
      conn = make_client(url, force_resolve: true)

      response = yield conn
    ensure
      pool.release(conn)
    end

    response
  end

  private def build_pool
    options = DB::Pool::Options.new(
      initial_pool_size: 0,
      max_pool_size: capacity,
      max_idle_pool_size: capacity,
      checkout_timeout: timeout
    )

    DB::Pool(HTTP::Client).new(options) do
      next make_client(url, force_resolve: true)
    end
  end
end

# Packages a `HTTP::Client` to an Invidious companion instance alongside the configuration for that instance.
#
# This is used as the resource for the `CompanionPool` as to allow the ability to
# proxy the requests to Invidious companion from Invidious directly.
# Instead of setting up routes in a reverse proxy.
struct CompanionWrapper
  property client : HTTP::Client
  property companion : Config::CompanionConfig

  def initialize(companion : Config::CompanionConfig)
    @companion = companion
    @client = make_client(companion.private_url, use_http_proxy: false, allow_unix: true)
  end

  def close
    @client.close
  end
end

struct CompanionConnectionPool
  property pool : DB::Pool(CompanionWrapper)

  def initialize(capacity = 5, timeout = 5.0)
    options = DB::Pool::Options.new(
      initial_pool_size: 0,
      max_pool_size: capacity,
      max_idle_pool_size: capacity,
      checkout_timeout: timeout
    )

    @pool = DB::Pool(CompanionWrapper).new(options) do
      companion = CONFIG.invidious_companion.sample
      make_client(companion.private_url, use_http_proxy: false, allow_unix: true)
      CompanionWrapper.new(companion: companion)
    end
  end

  def client(&)
    wrapper = pool.checkout

    begin
      response = yield wrapper
    rescue
      wrapper.close

      companion = CONFIG.invidious_companion.sample
      make_client(companion.private_url, use_http_proxy: false, allow_unix: true)
      wrapper = CompanionWrapper.new(companion: companion)

      response = yield wrapper
    ensure
      pool.release(wrapper)
    end

    response
  end
end

# Registry of pools per SABR target host (googlevideo.com, youtube.com,
# ytimg.com, ...). A separate pool per host is needed because the /proxy route
# connects to the arbitrary (validated) host passed in the `__host` parameter.
private SABR_POOLS = {} of String => SabrConnectionPool

# Connection pool for the SABR streaming proxy (/proxy route).
#
# Unlike `YoutubeConnectionPool` this is not tied to a single fixed URL: each
# instance serves one SABR target host, and a pool is created per host as needed
# via `get_sabr_pool(host)`. Use that instead of constructing a pool directly.
#
# At most `capacity` (`pool_size`) requests to one host run at the same time;
# more wait up to `timeout` seconds for a free connection, then fail.
class SabrConnectionPool
  # Idle connections kept per host. There are many googlevideo hosts
  # (rrN---sn-xxxx.googlevideo.com), so don't keep up to `capacity` idle
  # connections open for each of them.
  MAX_IDLE = 4

  getter url : URI
  getter pool : DB::Pool(HTTP::Client)
  # Requests running (or waiting for a connection), and when one last started:
  # `prune_sabr_pools` only drops a pool that is unused.
  getter in_use = 0
  getter last_used : Time = Time.utc

  # One entry per running request, at most `capacity`. The limit is kept here
  # rather than by `DB::Pool`, which doesn't wake a waiting request when a
  # closed client is released, and must open a client to hold a slot.
  @slots : Channel(Nil)
  @timeout : Time::Span

  def initialize(@url : URI, capacity : Int32 = 5, timeout : Float64 = 5.0)
    @slots = Channel(Nil).new(capacity)
    @timeout = timeout.seconds
    # Never waits: at most `capacity` requests hold a slot
    options = DB::Pool::Options.new(
      initial_pool_size: 0,
      max_pool_size: capacity,
      max_idle_pool_size: Math.min(capacity, MAX_IDLE),
      checkout_timeout: timeout
    )
    @pool = DB::Pool(HTTP::Client).new(options) { make_sabr_client(@url) }
  end

  # Yields a checked-out pooled client and returns it to the pool once the block
  # completes. If the block raises, the connection is closed so a half-streamed
  # connection can never be reused. A client that can't reconnect (outbound
  # proxy tunnel) is then dropped by the pool, see `HTTP::Client#closed?`.
  #
  # With `fresh: true`, a new client is used and closed afterwards, within the
  # same `capacity` limit: the /proxy route uses it to retry a request that
  # failed on a reused connection, which may have gone stale while idle.
  #
  # The block is not re-run here on failure: the /proxy route decides whether
  # a retry is safe (nothing streamed to the browser yet).
  def client(fresh : Bool = false, &)
    @in_use += 1
    @last_used = Time.utc
    begin
      acquire_slot
      begin
        if fresh
          conn = make_sabr_client(@url)
          begin
            yield conn
          ensure
            conn.close
          end
        else
          conn = pool.checkout
          begin
            yield conn
          rescue ex
            conn.close
            raise ex
          ensure
            pool.release(conn)
          end
        end
      ensure
        release_slot
      end
    ensure
      @in_use -= 1
    end
  end

  private def acquire_slot : Nil
    select
    when @slots.send(nil)
    when timeout(@timeout)
      raise DB::PoolTimeout.new("No free connection to #{@url.host} after #{@timeout.total_seconds}s")
    end
  end

  private def release_slot : Nil
    @slots.receive
  end

  def close : Nil
    pool.close
  end
end

YT_DEFAULT_USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36"

def add_yt_headers(request, no_cookies)
  request.headers.delete("User-Agent") if request.headers["User-Agent"] == "Crystal"
  request.headers["User-Agent"] ||= YT_DEFAULT_USER_AGENT

  request.headers["Accept-Charset"] ||= "ISO-8859-1,utf-8;q=0.7,*;q=0.7"
  request.headers["Accept"] ||= "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
  request.headers["Accept-Language"] ||= "en-us,en;q=0.5"

  unless no_cookies
    # Preserve original cookies and add new YT consent cookie for EU servers
    request.headers["Cookie"] = "#{request.headers["cookie"]?}; CONSENT=PENDING+#{Random.rand(100..999)}"
    if !CONFIG.cookies.empty?
      request.headers["Cookie"] = "#{(CONFIG.cookies.map { |c| "#{c.name}=#{c.value}" }).join("; ")}; #{request.headers["cookie"]?}"
    end
  end
end

def make_client(url : URI, region = nil, force_resolve : Bool = false, force_youtube_headers : Bool = false, use_http_proxy : Bool = true, allow_unix : Bool = false)
  if allow_unix && url.scheme == "http+unix"
    socket = UNIXSocket.new(url.host.not_nil!)
    socket.write_timeout = 10.seconds
    socket.read_timeout = 10.seconds
    client = HTTP::Client.new(socket)
  else
    client = url.scheme == "https" ? HTTP::Client.new(url, tls: TLS_CONTEXT) : HTTP::Client.new(url)

    configure_proxy(client) if CONFIG.http_proxy && use_http_proxy

    # Force the usage of a specific configured IP Family
    if force_resolve
      client.family = CONFIG.force_resolve
      client.family = Socket::Family::INET if client.family == Socket::Family::UNSPEC
    end

    # ytimg.com does not contain any cookies, so we skip the youtube cookies
    # for that domain and subdomains (i9.ytimg.com, i.ytimg.com, etc)
    yt = url.host.try { |host| host == "youtube.com" || host.ends_with?(".youtube.com") }
    ytimg = url.host.try { |host| host == "ytimg.com" || host.ends_with?(".ytimg.com") }
    youtube_domain = yt || ytimg

    client.before_request do |r|
      add_yt_headers(r, ytimg) if youtube_domain || force_youtube_headers
    end

  end

  client.read_timeout = 10.seconds
  client.connect_timeout = 10.seconds
  return client
end

def make_client(url : URI, region = nil, force_resolve : Bool = false, use_http_proxy : Bool = true, allow_unix : Bool = false, &)
  client = make_client(url, region, force_resolve: force_resolve, use_http_proxy: use_http_proxy, allow_unix: allow_unix)
  begin
    yield client
  ensure
    client.close
  end
end

# Builds an HTTP client for a SABR target host (googlevideo.com, youtube.com,
# ytimg.com, ...) with the settings the /proxy route needs: TLS from the URL's
# scheme, the configured `force_resolve` IP family (defaulting to IPv4), the
# configured outbound proxy (with HTTP::Client's retry disabled so it can't fall
# back to a direct connection), generous timeouts, and no transparent
# Content-Encoding handling — the SABR scheme plugin streams raw bytes / UMP
# parts incrementally.
def make_sabr_client(url : URI) : HTTP::Client
  client = HTTP::Client.new(url)

  # Set before the outbound proxy: setting it opens the tunnel, which must
  # time out too
  client.connect_timeout = 10.seconds
  client.read_timeout = 30.seconds

  if CONFIG.http_proxy
    configure_proxy(client)
    # Never let HTTP::Client's retry fall back to a direct connection.
    client.disable_reconnect
  end

  # Force the usage of a specific configured IP Family
  client.family = CONFIG.force_resolve
  client.family = Socket::Family::INET if client.family == Socket::Family::UNSPEC

  # Don't let HTTP::Client advertise/auto-decode a Content-Encoding; we forward
  # the plugin's identity header and stream raw bytes.
  client.compress = false

  return client
end

# Attaches the configured outbound proxy (HTTP CONNECT or SOCKS5) to a client.
# Only called when an outbound proxy is configured.
def configure_proxy(client : HTTP::Client) : Nil
  config_proxy = CONFIG.http_proxy.not_nil!

  case config_proxy.type.downcase
  when "http"
    client.proxy = make_configured_http_proxy_client
  when "socks5", "socks5h"
    client.socks_proxy = SOCKS5::ProxyClient.new(
      config_proxy.host,
      config_proxy.port,
      username: config_proxy.user,
      password: config_proxy.password,
    )
  else
    raise %(Invalid http_proxy.type #{config_proxy.type.inspect} (expected "http", "socks5", or "socks5h"))
  end
end

def make_configured_http_proxy_client
  # This method is only called when configuration for an HTTP proxy are set
  config_proxy = CONFIG.http_proxy.not_nil!

  return HTTP::Proxy::Client.new(
    config_proxy.host,
    config_proxy.port,

    username: config_proxy.user,
    password: config_proxy.password,
  )
end

# Fetches a HTTP pool for the specified subdomain of ytimg.com
#
# Creates a new one when the specified pool for the subdomain does not exist
def get_ytimg_pool(subdomain)
  if pool = YTIMG_POOLS[subdomain]?
    return pool
  else
    LOGGER.info("ytimg_pool: Creating a new HTTP pool for \"https://#{subdomain}.ytimg.com\"")
    pool = YoutubeConnectionPool.new(URI.parse("https://#{subdomain}.ytimg.com"), capacity: CONFIG.pool_size)
    YTIMG_POOLS[subdomain] = pool

    return pool
  end
end

# Pools unused for this long are closed and removed, see `prune_sabr_pools`.
SABR_POOL_MAX_UNUSED = 10.minutes

# Most pools kept at once: /proxy accepts any subdomain of the allowed domains,
# so without a limit, requests to many made-up hosts would add pools faster than
# `prune_sabr_pools` removes them. See `evict_sabr_pool`.
SABR_POOLS_MAX = 256

private SABR_POOLS_LAST_PRUNE = [Time.utc]

# Fetches a SABR pool for the specified target host (googlevideo.com,
# youtube.com, ytimg.com, ...).
#
# Creates a new one when the specified pool for the host does not exist
def get_sabr_pool(host : String) : SabrConnectionPool
  prune_sabr_pools

  if pool = SABR_POOLS[host]?
    return pool
  else
    if SABR_POOLS.size >= SABR_POOLS_MAX
      evict_sabr_pool
      # Closing the evicted pool can yield: another request may have added a
      # pool for this host meanwhile. No yield from here to the insertion.
      if pool = SABR_POOLS[host]?
        return pool
      end
    end
    LOGGER.debug("sabr_pool: Creating a new HTTP pool for \"https://#{host}\"")
    pool = SabrConnectionPool.new(URI.parse("https://#{host}"), capacity: CONFIG.pool_size)
    SABR_POOLS[host] = pool

    return pool
  end
end

# Closes and removes the pools that have not been used for a while: the
# googlevideo host of a video changes, so without this the registry (and the
# idle connections of each pool) would only grow. Runs at most once a minute.
private def prune_sabr_pools : Nil
  now = Time.utc
  return if now - SABR_POOLS_LAST_PRUNE[0] < 1.minute
  SABR_POOLS_LAST_PRUNE[0] = now

  unused = SABR_POOLS.select { |_, pool| pool.in_use == 0 && now - pool.last_used > SABR_POOL_MAX_UNUSED }
  # All removed before closing any: closing can yield to another fiber, which
  # must then create a new pool instead of getting one about to be closed.
  unused.each_key { |host| SABR_POOLS.delete(host) }
  unused.each do |host, pool|
    pool.close
    LOGGER.debug("sabr_pool: Closed the unused HTTP pool for \"https://#{host}\"")
  end
end

# Closes and removes the least recently used pool that no request is using, to
# make room for a new one. When every pool is in use, none is removed: the
# registry then goes over `SABR_POOLS_MAX` until requests end.
private def evict_sabr_pool : Nil
  idle = SABR_POOLS.select { |_, pool| pool.in_use == 0 }
  return if idle.empty?
  host, pool = idle.min_by { |_, pool| pool.last_used }
  # Removed before closing, like in `prune_sabr_pools`
  SABR_POOLS.delete(host)
  pool.close
  LOGGER.debug("sabr_pool: Closed the least recently used HTTP pool for \"https://#{host}\"")
end
