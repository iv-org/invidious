# HTTP Proxy route for SABR streaming
# This is a "dumb" proxy that forwards requests to googlevideo.com and other YouTube services
# Used by the client-side SABR player to proxy segment requests.
#
# The SABR player runs on the same origin, so no CORS headers are sent: other
# websites can't read the responses of this route.

module Invidious::Routes::Proxy
  extend self

  # Request headers that the client may forward upstream through `__headers`.
  # These are the headers set by youtubei.js, googlevideo, bgutils-js and the
  # SABR player. Anything else (Cookie, Host, Connection, X-Forwarded-*,
  # Proxy-*, Authorization, ...) is dropped.
  ALLOWED_REQUEST_HEADERS = Set{
    "accept",
    "accept-language",
    "content-type",
    "origin",
    "range",
    "referer",
    "user-agent",
    "x-origin",
    "x-user-agent",
  }

  # Prefixes of the Google/YouTube specific headers (e.g. `x-goog-visitor-id`,
  # `x-goog-api-key`, `x-youtube-client-name`, `x-youtube-client-version`).
  ALLOWED_REQUEST_HEADER_PREFIXES = {"x-goog-", "x-youtube-"}

  CONTENT_HEADERS = [
    "content-length",
    "content-type",
    "content-disposition",
    "accept-ranges",
    "content-range",
    "content-encoding",
    # For cache. Cache-Control takes precedence over Expires: forward it too, so
    # the browser follows YouTube's caching rules (e.g. no-store) exactly.
    "age",
    "cache-control",
    "expires",
    "last-modified",
  ]

  # Allowed hosts for proxying (security measure).
  # Anchored with \A and \z: `$` would also match before a trailing newline.
  ALLOWED_HOST_PATTERNS = [
    /\A[a-z0-9-]+(\.[a-z0-9-]+)*\.googlevideo\.com\z/,
    /\A[a-z0-9-]+(\.[a-z0-9-]+)*\.youtube\.com\z/,
    /\A[a-z0-9-]+(\.[a-z0-9-]+)*\.ytimg\.com\z/,
    /\A[a-z0-9-]+(\.[a-z0-9-]+)*\.ggpht\.com\z/,
    /\Ajnn-pa\.googleapis\.com\z/,
    /\Aplay\.googleapis\.com\z/,
    # BotGuard interpreter JS is served from www.google.com / gstatic (session-bound
    # PO token attestation via the InnerTube att/get flow).
    /\A([a-z0-9-]+\.)*google\.com\z/,
    /\A([a-z0-9-]+\.)*gstatic\.com\z/,
  ]

  # Characters allowed in the upstream path (RFC 3986 `pchar` and `/`).
  # Rejects whitespace and control characters (request splitting).
  VALID_PATH = /\A\/[A-Za-z0-9\-._~!$&'()*+,;=:@%\/]*\z/

  # RFC 7230 token, as used for header names
  VALID_HEADER_NAME = /\A[A-Za-z0-9!#$%&'*+\-.^_`|~]+\z/

  # Visible ASCII characters, spaces and tabs (no CR/LF or other control characters)
  VALID_HEADER_VALUE = /\A[\x20-\x7E\t]*\z/

  # Maximum size of a POST body (SABR/Innertube requests are a few KB)
  MAX_BODY_SIZE = 2 * 1024 * 1024

  # Upstream redirects followed for one request
  MAX_REDIRECTS = 3

  def host_allowed?(host : String) : Bool
    ALLOWED_HOST_PATTERNS.any?(&.matches?(host))
  end

  def header_allowed?(name : String) : Bool
    name = name.downcase
    ALLOWED_REQUEST_HEADERS.includes?(name) ||
      ALLOWED_REQUEST_HEADER_PREFIXES.any? { |prefix| name.starts_with?(prefix) }
  end

  def valid_header?(name : String, value : String) : Bool
    VALID_HEADER_NAME.matches?(name) && VALID_HEADER_VALUE.matches?(value)
  end

  # SABR streams video through this route, like DASH does through
  # /videoplayback, so it obeys the same `disable_proxy` setting.
  def disabled? : Bool
    CONFIG.disabled?("dash")
  end

  # OPTIONS /proxy
  def options(env)
    if disabled?
      env.response.status_code = 403
      return "Proxying is disabled on this instance."
    end

    env.response.headers["Allow"] = "GET, POST, OPTIONS"
    env.response.status_code = 204
    ""
  end

  # GET /proxy
  # POST /proxy
  def proxy(env)
    if disabled?
      env.response.status_code = 403
      return "Proxying is disabled on this instance."
    end

    query_params = env.params.query

    # Get target host from __host parameter
    target_host = query_params["__host"]?

    if target_host.nil? || target_host.empty?
      env.response.status_code = 400
      return "Request is formatted incorrectly. Please include __host in the query string."
    end

    # Security check: only allow proxying to known YouTube/Google domains
    if !host_allowed?(target_host)
      env.response.status_code = 403
      return "Proxying to this host is not allowed."
    end

    # Get target path from __path parameter, or fall back to the request path
    target_path = query_params["__path"]? || env.request.path.sub("/proxy", "")
    if target_path.empty?
      target_path = "/"
    end

    if !VALID_PATH.matches?(target_path)
      env.response.status_code = 400
      return "Invalid __path."
    end

    # Build request headers
    request_headers = HTTP::Headers.new

    # Copy the allowed custom headers from the __headers parameter
    if headers_param = query_params["__headers"]?
      begin
        JSON.parse(headers_param).as_a.each do |header|
          name = header[0]?.try &.as_s?
          value = header[1]?.try &.as_s?
          next if name.nil? || value.nil?

          if !valid_header?(name, value)
            env.response.status_code = 400
            return "Invalid header in __headers."
          end

          request_headers[name] = value if header_allowed?(name)
        end
      rescue ex
        # Ignore malformed headers (not a JSON array of [name, value] pairs)
        LOGGER.debug("Proxy: Failed to parse __headers: #{ex.message}")
      end
    end

    # Copy range header from original request
    if range = env.request.headers["Range"]?
      request_headers["Range"] = range if VALID_HEADER_VALUE.matches?(range)
    end

    # Copy content-type header for POST requests
    if content_type = env.request.headers["Content-Type"]?
      if !request_headers["Content-Type"]? && VALID_HEADER_VALUE.matches?(content_type)
        request_headers["Content-Type"] = content_type
      end
    end

    if target_path == "/videoplayback"
      # The SABR scheme plugin reads UMP parts incrementally from the response
      # stream, so make sure the upstream sends us raw bytes (no gzip/deflate).
      # The upstream Content-Encoding isn't forwarded, so this can't be changed.
      request_headers["Accept-Encoding"] = "identity"
    else
      # Copy Accept-Encoding header for other requests so Youtube serves us
      # a compressed version of the files. (Like base.js, which is the player
      # and it weights ~2.8MiB uncompressed and ~700MiB compressed)
      if accept_encoding = env.request.headers["Accept-Encoding"]?
        request_headers["Accept-Encoding"] = accept_encoding if VALID_HEADER_VALUE.matches?(accept_encoding)
      end
    end

    # Force a User-Agent: the one from __headers (the SABR player always sends
    # YT_DEFAULT_USER_AGENT, or a client-specific one set by youtubei.js such as
    # VISIONOS), else Invidious' own. The viewer's browser User-Agent request
    # header is never forwarded: for a Firefox User-Agent, www.youtube.com answers
    # with more than 16 KB of headers, which exceeds HTTP::MAX_HEADERS_SIZE
    # ("Unexpected end of http response").
    request_headers["User-Agent"] ||= YT_DEFAULT_USER_AGENT

    # Set origin/referer for YouTube and Google domains (only if not already set)
    if target_host.includes?("youtube") || target_host.includes?("googlevideo") || target_host.includes?("googleapis")
      if !request_headers["Origin"]?
        request_headers["Origin"] = "https://www.youtube.com"
      end
      if !request_headers["Referer"]?
        request_headers["Referer"] = "https://www.youtube.com/"
      end
    end

    # Build the target URL
    target_url = URI.new(
      scheme: "https",
      host: target_host,
      port: 443,
      path: target_path,
      query: build_query_without_proxy_params(query_params)
    )

    # CRITICAL: Set Content-Type for POST requests to videoplayback (SABR protocol)
    # YouTube requires application/x-protobuf for SABR videoplayback requests
    if env.request.method == "POST" && target_url.path.includes?("videoplayback")
      request_headers["Content-Type"] = "application/x-protobuf"
    end

    method = env.request.method
    if method != "GET" && method != "POST"
      env.response.status_code = 405
      return "Method not allowed"
    end

    # Build a raw request so we control streaming + binary POST body.
    request = HTTP::Request.new(method, target_url.request_target, request_headers)
    request_body = nil

    if method == "POST" && (body_io = env.request.body)
      if (env.request.content_length || 0) > MAX_BODY_SIZE
        env.response.status_code = 413
        return "Request body too large."
      end

      body = IO::Memory.new
      IO.copy(body_io, body, MAX_BODY_SIZE + 1)
      if body.size > MAX_BODY_SIZE
        env.response.status_code = 413
        return "Request body too large."
      end

      request_body = body.to_slice
      request.body = request_body
      request.content_length = body.size
    end

    # Make the proxied request, streaming the upstream body straight to the
    # client instead of buffering response.body. This is required so the SABR
    # scheme plugin can read UMP parts incrementally and abort a fetch
    # mid-stream (backoff / reload / seek).
    streaming = false
    # Whether a byte of the body was written: before that, the status and the
    # headers can still be replaced by an error
    committed = false
    begin
      redirects = 0
      loop do
        redirect_status = nil
        location = nil

        # Check out a client from the per-host SABR pool, which enables reusing
        # connections across requests instead of opening a new one each time. The
        # pool factory (`make_sabr_client`) already applies the `force_resolve`
        # IP family, the outbound proxy (if configured), the timeouts and the
        # `compress` setting for this host. The pool owns the connection: it
        # returns it for reuse on success, and closes it if the block raises.
        #
        # A reused connection may have been closed by the upstream while idle.
        # HTTP::Client doesn't retry a POST with a body (SABR requests), nor
        # anything through an outbound proxy (it can't reconnect), so retry once
        # on a new connection, as long as nothing was sent to the browser yet.
        # Timeouts aren't retried: they wouldn't be faster the second time.
        fresh = false
        loop do
          # A redirect only counts once its body was read: an attempt that failed
          # while reading it must not leave its target to the retry
          redirect_status = nil
          location = nil
          begin
            get_sabr_pool(target_host).client(fresh: fresh) do |client|
              client.exec(request) do |response|
                # Follow upstream redirects here, so the browser never gets a Google
                # URL (and every hop goes through the same host checks and egress).
                if response.status.redirection? && (loc = response.headers["Location"]?)
                  # Drain the redirect body so the pooled connection is clean for
                  # reuse when we follow the redirect with a fresh client.
                  response.body_io?.try &.skip_to_end
                  redirect_status = response.status
                  location = loc
                  next
                end

                env.response.status_code = response.status_code

                CONTENT_HEADERS.each do |header|
                  if value = response.headers[header]?
                    env.response.headers[header] = value
                  end
                end

                # Stream the upstream body through without buffering, so the client's
                # UmpReader can consume parts as they arrive and so backoff/abort
                # actually cancels the transfer.
                # From here on the upstream answered: a failure isn't retried.
                streaming = true
                # Flush after each chunk, before waiting for more: IO.copy only
                # flushes at the end, so a chunk followed by a pause upstream (a
                # live segment, a MEDIA_END part) would wait in our buffer.
                # A response without a body (e.g. 204) has no body_io: keep its status
                if body_io = response.body_io?
                  # The client doesn't decompress: the bytes read are the ones the
                  # upstream Content-Length counts
                  expected = response.headers["Content-Length"]?.try &.to_i64?
                  received = 0_i64
                  buffer = Bytes.new(16 * 1024)
                  while (read = body_io.read(buffer)) > 0
                    committed = true
                    received += read
                    env.response.output.write(buffer[0, read])
                    env.response.output.flush
                  end
                  # The upstream closed the connection before the end of the body:
                  # fail like an interrupted stream (the browser connection is
                  # closed), instead of ending the response normally and leaving the
                  # browser waiting for the missing bytes on a kept-alive connection.
                  if expected && received < expected
                    raise IO::EOFError.new("upstream body ended after #{received} of #{expected} bytes")
                  end
                end
              end
            end
            break
          rescue ex : IO::Error | OpenSSL::SSL::Error
            raise ex if streaming || fresh || ex.is_a?(IO::TimeoutError)
            LOGGER.debug("Proxy: request to #{target_host} failed on a reused connection, retrying: #{ex.message}")
            fresh = true
            # The body of the failed request was read: send a new request
            headers = request.headers.dup
            headers.delete("Host")
            request = HTTP::Request.new(request.method, request.resource, headers, request_body)
          end
        end

        break if location.nil? || redirect_status.nil?

        redirects += 1
        next_url = target_url.resolve(location)
        next_host = next_url.host
        if redirects > MAX_REDIRECTS || next_url.scheme != "https" || next_host.nil? ||
           !host_allowed?(next_host) || (next_url.port || 443) != 443
          LOGGER.warn("Proxy: refusing upstream redirect from #{target_host} (hop #{redirects})")
          env.response.status_code = 502
          return "Proxy error: upstream redirect not allowed."
        end

        target_host = next_host
        target_url = next_url
        headers = request.headers.dup
        # Let HTTP::Client set the Host header of the new target
        headers.delete("Host")
        method = request.method
        # Like browsers: 301/302/303 turn a POST into a GET without a body,
        # 307/308 replay the request (and its body) as is.
        if method == "POST" && {301, 302, 303}.includes?(redirect_status.code)
          method = "GET"
          request_body = nil
          headers.delete("Content-Length")
          headers.delete("Content-Type")
        end
        request = HTTP::Request.new(method, next_url.request_target, headers, request_body)
      end
      nil
    rescue ex
      if committed
        # The status and headers may already be sent: the status can't be
        # changed and no error body can be written anymore. Either the client
        # disconnected mid-stream (seek / quality change / abort, which is
        # expected), or the upstream failed. Close the connection after this
        # response, so that a truncated body can't be mistaken for a complete one.
        LOGGER.debug("Proxy: stream to #{target_host} interrupted: #{ex.message}")
        env.response.headers["Connection"] = "close"
        nil
      else
        LOGGER.warn("Proxy: request to #{target_host} failed: #{ex.message}")
        # Drop the upstream headers copied before the body failed
        CONTENT_HEADERS.each { |header| env.response.headers.delete(header) }
        env.response.status_code = 502
        "Proxy error"
      end
    end
  end

  private def build_query_without_proxy_params(params : HTTP::Params) : String?
    filtered = HTTP::Params.new
    params.each do |key, value|
      next if key == "__host" || key == "__headers" || key == "__path"
      filtered.add(key, value)
    end
    filtered.empty? ? nil : filtered.to_s
  end
end
