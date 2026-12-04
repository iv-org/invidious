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

    return if {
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
              }.any? { |r| env.request.resource.starts_with? r }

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
        preferences = env.get("preferences").as(Preferences)
        locale = preferences.locale
        dark_mode = preferences.dark_mode
        theme_class = dark_mode.blank? ? "no" : dark_mode
        error_message = I18n.translate(locale, "#{page_key}_page_disabled")

        env.response.content_type = "text/html"
        env.set "halted_body", <<-HTML
        <!DOCTYPE html>
        <html lang="#{locale}">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>Error - Invidious</title>
          <link rel="stylesheet" href="/css/pure-min.css">
          <link rel="stylesheet" href="/css/grids-responsive-min.css">
          <link rel="stylesheet" href="/css/ionicons.min.css">
          <link rel="stylesheet" href="/css/default.css">
        </head>
        <body class="#{theme_class}-theme">
          <div class="pure-g">
            <div class="pure-u-1 pure-u-xl-20-24" id="contents">
              <div class="pure-g navbar h-box">
                <div class="pure-u-1 pure-u-md-16-24">
                  <a href="/" class="index-link pure-menu-heading">Invidious</a>
                </div>
              </div>
              <div class="h-box" style="margin-top: 2em;">
                <p>#{error_message}</p>
                <p><a href="/">← #{I18n.translate(locale, "Back")}</a></p>
              </div>
            </div>
          </div>
        </body>
        </html>
        HTML
      end

      env.set "halted_status", 403
      return
    end
  end
end
