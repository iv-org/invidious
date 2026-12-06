{% skip_file if flag?(:api_only) %}

module Invidious::Routes::Feeds
  def self.view_all_playlists_redirect(env)
    env.redirect "/feed/playlists"
  end

  def self.playlists(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    referer = get_referer(env)

    return env.redirect "/" if user.nil?

    user = user.as(User)

    # TODO: make a single DB call and separate the items here?
    items_created = Invidious::Database::Playlists.select_like_iv(user.email)
    items_created.map! do |item|
      item.author = ""
      item
    end

    items_saved = Invidious::Database::Playlists.select_not_like_iv(user.email)
    items_saved.map! do |item|
      item.author = ""
      item
    end

    templated "feeds/playlists"
  end

  def self.popular(env)
    locale = env.get("preferences").as(Preferences).locale

    if CONFIG.popular_enabled
      templated "feeds/popular"
    else
      message = I18n.translate(locale, "The Popular feed has been disabled by the administrator.")
      templated "message"
    end
  end

  def self.trending(env)
    preferences = env.get("preferences").as(Preferences)
    locale = preferences.locale

    trending_type = env.params.query["type"]?
    trending_type ||= "Default"

    region = env.params.query["region"]?
    region ||= preferences.region

    begin
      trending, plid = Invidious::Feeds::Trending.fetch(trending_type, region, locale)
    rescue ex
      return Errors.error_template(500, ex)
    end

    templated "feeds/trending"
  end

  def self.subscriptions(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env)

    if !user
      return env.redirect referer
    end

    user = user.as(User)
    sid = sid.as(String)
    token = user.token

    if ack_notifications = env.params.query["ack_notifications"]?
      notification_ids = ack_notifications.split(',').reject(&.empty?)
      Invidious::Database::Users.clear_notifications(user, notification_ids)
      user.notifications -= notification_ids

      env.response.content_type = "application/json"
      return JSON.build do |json|
        json.object do
          json.field "ok", true
        end
      end
    end

    if user.preferences.unseen_only
      env.set "show_watched", true
    end

    # Refresh account
    headers = HTTP::Headers.new
    headers["Cookie"] = env.request.headers["Cookie"]

    max_results = env.params.query["max_results"]?.try &.to_i?.try &.clamp(0, MAX_ITEMS_PER_PAGE)
    max_results ||= user.preferences.max_results
    max_results ||= CONFIG.default_user_preferences.max_results

    page = env.params.query["page"]?.try &.to_i?
    page ||= 1

    notifications_acked = env.params.query["notifications_acked"]?.try &.to_i? || 0
    notifications_acked = 0 if notifications_acked < 0

    videos, notifications, has_more_notifications = Invidious::User::Users.get_subscription_feed(
      user, max_results, page, notifications_acked
    )
    has_more = if max_results <= 0
                 false
               elsif user.preferences.notifications_only && !notifications.empty?
                 has_more_notifications
               else
                 (videos.size + notifications.size) == max_results
               end

    if env.params.query["format"]? == "html"
      env.response.content_type = "application/json"
      content_html = render "src/invidious/views/feeds/subscription_items.ecr"

      return JSON.build do |json|
        json.object do
          json.field "contentHtml", content_html
          json.field "hasMore", has_more
          json.field "page", page
          json.field "notificationIds", notifications.map(&.id)
          json.field "notificationsAcked",
            user.preferences.notifications_only ? notifications_acked + notifications.size : 0
        end
      end
    end

    if CONFIG.enable_user_notifications
      # Notification delivery is gated by `feed_needs_update` in the
      # notification and feed-refresh jobs; this block only clears items that
      # have already been rendered. In notifications-only mode every rendered
      # page is acknowledged so later offsets continue over the pending items.
      if user.preferences.notifications_only || !has_more_notifications
        notification_ids = notifications.map(&.id)
        Invidious::Database::Users.clear_notifications(user, notification_ids)
        user.notifications -= notification_ids

        if user.preferences.notifications_only
          notifications_acked += notification_ids.size
        end
      end
    end
    env.set "user", user

    # Used for pagination links
    base_url = "/feed/subscriptions"
    base_url += "?max_results=#{max_results}" if env.params.query.has_key?("max_results")
    if user.preferences.notifications_only && notifications_acked > 0
      separator = env.params.query.has_key?("max_results") ? "&" : "?"
      base_url += "#{separator}notifications_acked=#{notifications_acked}"
    end

    templated "feeds/subscriptions"
  end

  def self.history(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    referer = get_referer(env)

    page = env.params.query["page"]?.try &.to_i?
    page ||= 1

    if !user
      return env.redirect referer
    end

    user = user.as(User)

    max_results = env.params.query["max_results"]?.try &.to_i?.try &.clamp(0, MAX_ITEMS_PER_PAGE)
    max_results ||= user.preferences.max_results
    max_results ||= CONFIG.default_user_preferences.max_results

    if user.watched[(page - 1) * max_results]?
      watched = user.watched.reverse[(page - 1) * max_results, max_results]
    end
    watched ||= [] of String

    # Used for pagination links
    base_url = "/feed/history"
    base_url += "?max_results=#{max_results}" if env.params.query.has_key?("max_results")

    templated "feeds/history"
  end

  # RSS feeds

  def self.rss_channel(env)
    env.response.headers["Content-Type"] = "application/atom+xml"
    env.response.content_type = "application/atom+xml"

    if env.params.url["ucid"].matches?(/^[\w-]+$/)
      ucid = env.params.url["ucid"]
    else
      return Errors.error_atom(400, InfoException.new("Invalid channel ucid provided."))
    end

    params = HTTP::Params.parse(env.params.query["params"]? || "")

    namespaces = {
      "yt"      => "http://www.youtube.com/xml/schemas/2015",
      "media"   => "http://search.yahoo.com/mrss/",
      "default" => "http://www.w3.org/2005/Atom",
    }

    response = YT_POOL.client &.get("/feeds/videos.xml?channel_id=#{ucid}")
    return Errors.error_atom(404, NotFoundException.new("Channel does not exist.")) if response.status_code == 404
    rss = XML.parse(response.body)

    videos = rss.xpath_nodes("//default:feed/default:entry", namespaces).map do |entry|
      video_id = entry.xpath_node("yt:videoId", namespaces).not_nil!.content
      title = entry.xpath_node("default:title", namespaces).not_nil!.content

      published = Time.parse_rfc3339(entry.xpath_node("default:published", namespaces).not_nil!.content)
      updated = Time.parse_rfc3339(entry.xpath_node("default:updated", namespaces).not_nil!.content)

      author = entry.xpath_node("default:author/default:name", namespaces).not_nil!.content
      video_ucid = entry.xpath_node("yt:channelId", namespaces).not_nil!.content
      description_html = entry.xpath_node("media:group/media:description", namespaces).not_nil!.to_s
      views = entry.xpath_node("media:group/media:community/media:statistics", namespaces).not_nil!.["views"].to_i64

      SearchVideo.new({
        title:              title,
        id:                 video_id,
        author:             author,
        ucid:               video_ucid,
        published:          published,
        views:              views,
        description_html:   description_html,
        length_seconds:     0,
        premiere_timestamp: nil,
        author_verified:    false,
        author_thumbnail:   nil,
        badges:             VideoBadges::None,
      })
    end

    author = ""
    author = videos[0].author if videos.size > 0

    XML.build(indent: "  ", encoding: "UTF-8") do |xml|
      xml.element("feed", "xmlns:yt": "http://www.youtube.com/xml/schemas/2015",
        "xmlns:media": "http://search.yahoo.com/mrss/", xmlns: "http://www.w3.org/2005/Atom",
        "xml:lang": "en-US") do
        xml.element("link", rel: "self", href: "#{HOST_URL}#{env.request.resource}")
        xml.element("id") { xml.text "yt:channel:#{ucid}" }
        xml.element("yt:channelId") { xml.text ucid }
        xml.element("title") { xml.text author }
        xml.element("link", rel: "alternate", href: "#{HOST_URL}/channel/#{ucid}")

        xml.element("author") do
          xml.element("name") { xml.text author }
          xml.element("uri") { xml.text "#{HOST_URL}/channel/#{ucid}" }
        end

        xml.element("image") do
          xml.element("url") { xml.text "" }
          xml.element("title") { xml.text author }
          xml.element("link", rel: "self", href: "#{HOST_URL}#{env.request.resource}")
        end

        videos.each do |video|
          video.to_xml(false, params, xml)
        end
      end
    end
  end

  def self.rss_private(env)
    locale = env.get("preferences").as(Preferences).locale

    env.response.headers["Content-Type"] = "application/atom+xml"
    env.response.content_type = "application/atom+xml"

    token = env.params.query["token"]?

    if !token
      haltf env, status_code: 403
    end

    user = Invidious::Database::Users.select(token: token.strip)
    if !user
      haltf env, status_code: 403
    end

    max_results = env.params.query["max_results"]?.try &.to_i?.try &.clamp(0, MAX_ITEMS_PER_PAGE)
    max_results ||= user.preferences.max_results
    max_results ||= CONFIG.default_user_preferences.max_results

    page = env.params.query["page"]?.try &.to_i?
    page ||= 1

    params = HTTP::Params.parse(env.params.query["params"]? || "")

    videos, notifications, _ = Invidious::User::Users.get_subscription_feed(user, max_results, page)

    XML.build(indent: "  ", encoding: "UTF-8") do |xml|
      xml.element("feed", "xmlns:yt": "http://www.youtube.com/xml/schemas/2015",
        "xmlns:media": "http://search.yahoo.com/mrss/", xmlns: "http://www.w3.org/2005/Atom",
        "xml:lang": "en-US") do
        xml.element("link", "type": "text/html", rel: "alternate", href: "#{HOST_URL}/feed/subscriptions")
        xml.element("link", "type": "application/atom+xml", rel: "self",
          href: "#{HOST_URL}#{env.request.resource}")
        xml.element("title") { xml.text I18n.translate(locale, "Invidious Private Feed for `x`", user.email) }

        (notifications + videos).each do |video|
          video.to_xml(locale, params, xml)
        end
      end
    end
  end

  def self.rss_playlist(env)
    locale = env.get("preferences").as(Preferences).locale

    env.response.headers["Content-Type"] = "application/atom+xml"
    env.response.content_type = "application/atom+xml"

    plid = env.params.url["plid"]

    params = HTTP::Params.parse(env.params.query["params"]? || "")
    path = env.request.path

    if plid.starts_with? "IV"
      if playlist = Invidious::Database::Playlists.select(id: plid)
        videos = Invidious::Playlists::Playlists.get_playlist_videos(playlist, offset: 0)

        user = env.get?("user").try &.as(User)
        if !playlist || playlist.privacy.private? && playlist.author != user.try &.email
          return Errors.error_atom(404, "Playlist does not exist.")
        end

        return XML.build(indent: "  ", encoding: "UTF-8") do |xml|
          xml.element("feed", "xmlns:yt": "http://www.youtube.com/xml/schemas/2015",
            "xmlns:media": "http://search.yahoo.com/mrss/", xmlns: "http://www.w3.org/2005/Atom",
            "xml:lang": "en-US") do
            xml.element("link", rel: "self", href: "#{HOST_URL}#{env.request.resource}")
            xml.element("id") { xml.text "iv:playlist:#{plid}" }
            xml.element("iv:playlistId") { xml.text plid }
            xml.element("title") { xml.text playlist.title }
            xml.element("link", rel: "alternate", href: "#{HOST_URL}/playlist?list=#{plid}")

            xml.element("author") do
              xml.element("name") { xml.text playlist.author }
            end

            videos.each do |video|
              if video.is_a? PlaylistVideo
                video.to_xml(xml)
              else
                video.to_xml(env, locale, xml)
              end
            end
          end
        end
      else
        haltf env, status_code: 404
      end
    end

    response = YT_POOL.client &.get("/feeds/videos.xml?playlist_id=#{plid}")
    return Errors.error_atom(404, NotFoundException.new("Playlist does not exist.")) if response.status_code == 404

    document = XML.parse(response.body)
    document.xpath_nodes(%q(//*[@href]|//*[@url])).each do |node|
      node.attributes.each do |attribute|
        case attribute.name
        when "url", "href"
          request_target = URI.parse(node[attribute.name]).request_target
          query_string_opt = request_target.starts_with?("/watch?v=") ? ("&#{params}" if !params.empty?) : ""
          node[attribute.name] = "#{HOST_URL}#{request_target}#{query_string_opt}"
        end
      end
    end

    document = document.to_xml(options: XML::SaveOptions::NO_DECL)

    document.scan(/<uri>(?<url>[^<]+)<\/uri>/).each do |match|
      content = "#{HOST_URL}#{URI.parse(match["url"]).request_target}"
      document = document.gsub(match[0], "<uri>#{content}</uri>")
    end
    document
  end

  def self.rss_videos(env)
    if ucid = env.params.query["channel_id"]?
      env.redirect "/feed/channel/#{ucid}"
    elsif user = env.params.query["user"]?
      env.redirect "/feed/channel/#{user}"
    elsif plid = env.params.query["playlist_id"]?
      env.redirect "/feed/playlist/#{plid}"
    end
  end

  # Push notifications via PubSub

  def self.push_notifications_get(env)
    verify_token = env.params.url["token"]

    mode = env.params.query["hub.mode"]?
    topic = env.params.query["hub.topic"]?
    challenge = env.params.query["hub.challenge"]?

    if !mode || !topic || !challenge
      haltf env, status_code: 400
    else
      mode = mode.not_nil!
      topic = topic.not_nil!
      challenge = challenge.not_nil!
    end

    case verify_token
    when .starts_with? "v1"
      _, time, nonce, signature = verify_token.split(":")
      data = "#{time}:#{nonce}"
    when .starts_with? "v2"
      time, signature = verify_token.split(":")
      data = "#{time}"
    else
      haltf env, status_code: 400
    end

    # The hub will sometimes check if we're still subscribed after delivery errors,
    # so we reply with a 200 as long as the request hasn't expired
    if Time.utc.to_unix - time.to_i > 432000
      haltf env, status_code: 400
    end

    if OpenSSL::HMAC.hexdigest(:sha1, HMAC_KEY, data) != signature
      haltf env, status_code: 400
    end

    if ucid = HTTP::Params.parse(URI.parse(topic).query.not_nil!)["channel_id"]?
      Invidious::Database::Channels.update_subscription_time(ucid)
    elsif plid = HTTP::Params.parse(URI.parse(topic).query.not_nil!)["playlist_id"]?
      Invidious::Database::Playlists.update_subscription_time(plid)
    else
      haltf env, status_code: 400
    end

    env.response.status_code = 200
    challenge
  end

  def self.push_notifications_post(env)
    locale = env.get("preferences").as(Preferences).locale

    token = env.params.url["token"]
    body = env.request.body.not_nil!.gets_to_end
    signature = env.request.headers["X-Hub-Signature"].lchop("sha1=")

    if signature != OpenSSL::HMAC.hexdigest(:sha1, HMAC_KEY, body)
      LOGGER.error("/feed/webhook/#{token} : Invalid signature")
      haltf env, status_code: 200
    end

    spawn do
      # TODO: unify this with the other almost identical looking parts in this and channels.cr somehow?
      namespaces = {
        "yt"      => "http://www.youtube.com/xml/schemas/2015",
        "default" => "http://www.w3.org/2005/Atom",
      }
      rss = XML.parse(body)
      rss.xpath_nodes("//default:feed/default:entry", namespaces).each do |entry|
        id = entry.xpath_node("yt:videoId", namespaces).not_nil!.content
        author = entry.xpath_node("default:author/default:name", namespaces).not_nil!.content
        published = Time.parse_rfc3339(entry.xpath_node("default:published", namespaces).not_nil!.content)
        updated = Time.parse_rfc3339(entry.xpath_node("default:updated", namespaces).not_nil!.content)

        begin
          video = get_video(id, force_refresh: true)
        rescue
          next # skip this video since it raised an exception (e.g. it is a scheduled live event)
        end

        video = ChannelVideo.new({
          id:                 id,
          title:              video.title,
          published:          published,
          updated:            updated,
          ucid:               video.ucid,
          author:             author,
          length_seconds:     video.length_seconds,
          live_now:           video.live_now,
          premiere_timestamp: video.premiere_timestamp,
          views:              video.views,
        })

        was_insert = Invidious::Database::ChannelVideos.insert(video, with_premiere_timestamp: true)
        if was_insert
          NOTIFICATION_CHANNEL.send(VideoNotification.from_video(video))
        end
      end
    end

    env.response.status_code = 200
  end
end
