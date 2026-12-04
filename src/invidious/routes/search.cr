{% skip_file if flag?(:api_only) %}

module Invidious::Routes::Search
  def self.opensearch(env)
    locale = env.get("preferences").as(Preferences).locale
    env.response.content_type = "application/opensearchdescription+xml"

    XML.build(indent: "  ", encoding: "UTF-8") do |xml|
      xml.element("OpenSearchDescription", xmlns: "http://a9.com/-/spec/opensearch/1.1/") do
        xml.element("ShortName") { xml.text "Invidious" }
        xml.element("LongName") { xml.text "Invidious Search" }
        xml.element("Description") { xml.text "Search for videos, channels, and playlists on Invidious" }
        xml.element("InputEncoding") { xml.text "UTF-8" }
        xml.element("Image", width: 48, height: 48, type: "image/x-icon") { xml.text "#{HOST_URL}/favicon.ico" }
        xml.element("Url", type: "text/html", method: "get", template: "#{HOST_URL}/search?q={searchTerms}")
      end
    end
  end

  def self.results(env)
    locale = env.get("preferences").as(Preferences).locale

    query = env.params.query["search_query"]?
    query ||= env.params.query["q"]?

    page = env.params.query["page"]?

    if query && !query.empty?
      if page && !page.empty?
        env.redirect "/search?q=" + URI.encode_www_form(query) + "&page=" + page
      else
        env.redirect "/search?q=" + URI.encode_www_form(query)
      end
    else
      env.redirect "/search"
    end
  end

  def self.search(env)
    preferences = env.get("preferences").as(Preferences)
    locale = preferences.locale

    search_disabled = !CONFIG.page_enabled?("search")

    uri_params = URI::Params.new
    if env.request.method == "GET"
      uri_params = env.params.query
    else
      uri_params = env.params.body
    end

    region = uri_params["region"]? || preferences.region

    query = Invidious::Search::Query.new(uri_params, :regular, region)

    if query.empty?
      # Display the full page search box implemented in #1977
      env.set "search", ""
      return templated "search_homepage", navbar_search: false
    end

    # Restricted mode: only the approved channels are searched, locally.
    # When YouTube search is disabled, search locally within the
    # user's subscriptions and playlists instead.
    approval = Invidious::RestrictedMode.approval(env)

    if approval || search_disabled
      user = env.get?("user").try &.as(User)

      if !user && !approval
        return Errors.error_template(403, "search_subscriptions_login_required")
      end

      begin
        if approval
          # Restricted mode: only the channels approved by an administrator
          # (the `channel:` one, if any, see `RestrictedMode.search_channels`)
          channels = Invidious::RestrictedMode.search_channels(approval, query.channel)
          items = Invidious::Search::Processors.approved_channels(query, channels, user)
        else
          items = Invidious::Search::Processors.subscriptions_and_playlists(query, user.not_nil!)
        end
      rescue ex
        return Errors.error_template(500, ex)
      end

      redirect_url = Invidious::Frontend::Misc.redirect_url(env)

      page_nav_html = Frontend::Pagination.nav_numeric(locale,
        base_url: "/search?#{query.to_http_params}",
        current_page: query.page,
        show_next: Invidious::Search::Processors.local_next_page?(query.page, items.size)
      )

      if approval && query.type.channel?
        # Keep the channel scope in the search box
        env.set "search", "channel:#{query.channel} #{query.text}"
      else
        env.set "search", query.text
      end
      env.set "subscription_only_search", true

      return templated "search"
    end

    user = env.get? "user"

    # An URL was copy/pasted in the search box.
    # Redirect the user to the appropriate page.
    if query.url?
      return env.redirect UrlSanitizer.process(query.text).to_s
    end

    begin
      if user
        items = query.process(user.as(User))
      else
        items = query.process
      end
    rescue ex : ChannelSearchException
      return Errors.error_template(404, "Unable to find channel with id of '#{HTML.escape(ex.channel)}'. Are you sure that's an actual channel id? It should look like 'UC4QobU6STFB0P71PMvOGN5A'.")
    rescue ex
      return Errors.error_template(500, ex)
    end

    redirect_url = Invidious::Frontend::Misc.redirect_url(env)

    # Pagination
    page_nav_html = Frontend::Pagination.nav_numeric(locale,
      base_url: "/search?#{query.to_http_params}",
      current_page: query.page,
      show_next: (items.size >= 20)
    )

    if query.type == Invidious::Search::Query::Type::Channel
      env.set "search", "channel:#{query.channel} #{query.text}"
    else
      env.set "search", query.text
    end

    templated "search"
  end

  def self.hashtag(env : HTTP::Server::Context)
    locale = env.get("preferences").as(Preferences).locale

    hashtag = env.params.url["hashtag"]?
    if hashtag.nil? || hashtag.empty?
      return Errors.error_template(400, "Invalid request")
    end

    page = env.params.query["page"]?
    if page.nil?
      page = 1
    else
      page = Math.max(1, page.to_i)
      env.params.query.delete_all("page")
    end

    begin
      items = Invidious::Search::Hashtag.fetch_hashtag(hashtag, page)
    rescue ex
      return Errors.error_template(500, ex)
    end

    # Pagination
    hashtag_encoded = URI.encode_www_form(hashtag, space_to_plus: false)
    page_nav_html = Frontend::Pagination.nav_numeric(locale,
      base_url: "/hashtag/#{hashtag_encoded}",
      current_page: page,
      show_next: (items.size >= 60)
    )

    templated "hashtag"
  end
end
