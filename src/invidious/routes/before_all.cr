module Invidious::Routes::BeforeAll
  extend self

  struct CompanionCSP
    property companion_urls : String = ""

    def initialize
      self.companion_urls = CONFIG.invidious_companion.reject(&.builtin_proxy).map do |companion|
        "#{companion.public_url.scheme}://#{companion.public_url.host}#{companion.public_url.port ? ":#{companion.public_url.port}" : ""}"
      end.join(" ")
    end
  end

  private COMPANION_CSP = CompanionCSP.new

  # Routes that don't need the user session (mostly media proxies)
  private MEDIA_ROUTES = {
    "/sb/",
    "/vi/",
    "/s_p/",
    "/yts/",
    "/ggpht/",
    "/api/manifest/",
    "/videoplayback",
    "/latest_version",
    "/download",
    "/companion/",
  }

  def self.handle(env)
    preferences = Preferences.from_json("{}")

    begin
      if prefs_cookie = env.request.cookies["PREFS"]?
        preferences = Preferences.from_json(URI.decode_www_form(prefs_cookie.value))
      else
        if language_header = env.request.headers["Accept-Language"]?
          if language = ANG.language_negotiator.best(language_header, I18n::LOCALES.keys)
            preferences.locale = language.header
          end
        end
      end
    rescue
      preferences = Preferences.from_json("{}")
    end

    env.set "preferences", preferences
    env.response.headers["X-XSS-Protection"] = "1; mode=block"
    env.response.headers["X-Content-Type-Options"] = "nosniff"

    env.set "header_x-forwarded-host", env.request.headers["X-Forwarded-Host"]?

    # Only allow the pages at /embed/* to be embedded
    if env.request.resource.starts_with?("/embed")
      frame_ancestors = "'self' file: http: https:"
    else
      frame_ancestors = "'none'"
    end

    # TODO: Remove style-src's 'unsafe-inline', requires to remove all
    # inline styles (<style> [..] </style>, style=" [..] ")
    env.response.headers["Content-Security-Policy"] = {
      "default-src 'none'",
      "script-src 'self'",
      "style-src 'self' 'unsafe-inline'",
      "img-src 'self' data:",
      "font-src 'self' data:",
      "connect-src 'self' " + COMPANION_CSP.companion_urls,
      "manifest-src 'self'",
      "media-src 'self' blob: " + COMPANION_CSP.companion_urls,
      "child-src 'self' blob:",
      "frame-src 'self'",
      "frame-ancestors " + frame_ancestors,
    }.join("; ")

    env.response.headers["Referrer-Policy"] = "same-origin"

    # Ask the chrom*-based browsers to disable FLoC
    # See: https://blog.runcloud.io/google-floc/
    env.response.headers["Permissions-Policy"] = "interest-cohort=()"

    if (Kemal.config.ssl || CONFIG.https_only) && CONFIG.hsts
      env.response.headers["Strict-Transport-Security"] = "max-age=31536000; includeSubDomains; preload"
    end

    if MEDIA_ROUTES.any? { |r| env.request.resource.starts_with? r }
      check_media_route(env)
      return
    end

    if env.request.cookies.has_key? "SID"
      sid = env.request.cookies["SID"].value

      if sid.starts_with? "v1:"
        raise "Cannot use token as SID"
      end

      if email = Database::SessionIDs.select_email(sid)
        user = Database::Users.select!(email: email)
        csrf_token = Invidious::Helpers::Tokens.generate_response(sid, {
          ":authorize_token",
          ":playlist_ajax",
          ":signout",
          ":subscription_ajax",
          ":token_ajax",
          ":watch_ajax",
        }, HMAC_KEY, 1.week)

        preferences = user.preferences
        env.set "preferences", preferences

        env.set "sid", sid
        env.set "csrf_token", csrf_token
        env.set "user", user
      end
    end

    dark_mode = Invidious::User::Converters.convert_theme(env.params.query["dark_mode"]?) || preferences.dark_mode.to_s
    thin_mode = env.params.query["thin_mode"]?
    thin_mode = (thin_mode == "true") || preferences.thin_mode
    locale = env.params.query["hl"]? || preferences.locale

    preferences.dark_mode = dark_mode
    preferences.thin_mode = thin_mode
    preferences.locale = locale
    env.set "preferences", preferences

    path = env.request.path

    # Allow media resources to be loaded from google servers
    # TODO: check if *.youtube.com can be removed
    #
    # `!preferences.local` has to be checked after setting and
    # reading `preferences` from the "PREFS" cookie and
    # saved user preferences from the database, otherwise
    # `https://*.googlevideo.com:443 https://*.youtube.com:443`
    # will not be set in the CSP header if
    # `default_user_preferences.local` is set to true on the
    # configuration file, causing preference “Proxy Videos”
    # not to work while having it disabled and using medium quality.
    if CONFIG.disabled?("local") || !preferences.local
      env.response.headers["Content-Security-Policy"] = env.response.headers["Content-Security-Policy"].gsub("media-src", "media-src https://*.googlevideo.com:443 https://*.youtube.com:443")
    end

    current_page = path
    if env.request.query
      query = HTTP::Params.parse(env.request.query.not_nil!)

      if query["referer"]?
        query["referer"] = get_referer(env, "/")
      end

      current_page += "?#{query}"
    end

    env.set "current_page", URI.encode_www_form(current_page)

    page_key = case path
               when "/feed/popular", "/api/v1/popular"
                 "popular"
               when "/feed/trending", "/api/v1/trending"
                 "trending"
               when "/api/v1/search", "/api/v1/search/suggestions"
                 "search"
               when .starts_with?("/api/v1/hashtag/")
                 "search"
               when "/search", "/results"
                 # Handled by the search route (subscription-only mode when search disabled)
                 nil
               when .starts_with?("/hashtag/")
                 "search"
               else
                 nil
               end

    if page_key && !CONFIG.page_enabled?(page_key)
      if path.starts_with?("/api/")
        env.response.content_type = "application/json"
        env.set "halted_body", {error: "Administrator has disabled this endpoint."}.to_json
      else
        env.set "halted_body", Errors.error_template_helper(env, 403, "#{page_key}_page_disabled")
        env.response.content_type = "text/html"
      end

      env.set "halted_status", 403
      return
    end

    # Restricted ("family") mode: only channels approved by an
    # administrator can be browsed, searched and watched.
    Invidious::RestrictedMode.check(env) { env.get?("user").try &.as(User) }
  end

  # Media routes skip the session lookup above for performance reasons.
  # In restricted mode, the ones that are bound to a video ID still need
  # to be checked (administrators are exempt, hence the session lookup,
  # which only happens for the requests that are checked).
  private def check_media_route(env) : Bool
    return Invidious::RestrictedMode.check(env) do
      sid = env.request.cookies["SID"]?.try &.value
      if sid && !sid.starts_with?("v1:")
        Database::SessionIDs.select_email(sid).try { |email| Database::Users.select(email: email) }
      end
    end
  end
end
