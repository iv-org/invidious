{% skip_file if flag?(:api_only) %}

module Invidious::Routes::Playlists
  def self.new(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env)

    return env.redirect "/" if user.nil?

    user = user.as(User)
    sid = sid.as(String)
    csrf_token = Invidious::Helpers::Tokens.generate_response(sid, {":create_playlist"}, HMAC_KEY)

    templated "create_playlist"
  end

  def self.create(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env)

    return env.redirect "/" if user.nil?

    user = user.as(User)
    sid = sid.as(String)
    token = env.params.body["csrf_token"]?

    begin
      Invidious::Helpers::Tokens.validate_request(token, sid, env.request, HMAC_KEY, locale)
    rescue ex
      return Errors.error_template(400, ex)
    end

    title = env.params.body["title"]?.try &.as(String)
    if !title || title.empty?
      return Errors.error_template(400, "Title cannot be empty.")
    end

    privacy = PlaylistPrivacy.parse?(env.params.body["privacy"]?.try &.as(String) || "")
    if !privacy
      return Errors.error_template(400, "Invalid privacy setting.")
    end

    if Invidious::Database::Playlists.count_owned_by(user.email) >= 100
      return Errors.error_template(400, "User cannot have more than 100 playlists.")
    end

    playlist = Invidious::Playlists::Playlists.create_playlist(title, privacy, user)

    env.redirect "/playlist?list=#{playlist.id}"
  end

  def self.subscribe(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    referer = get_referer(env)

    return env.redirect "/" if user.nil?

    user = user.as(User)

    playlist_id = env.params.query["list"]
    begin
      playlist = Invidious::Playlists::Playlists.get_playlist(playlist_id)
    rescue ex : NotFoundException
      return Errors.error_template(404, ex)
    rescue ex
      return Errors.error_template(500, ex)
    end
    Invidious::Playlists::Playlists.subscribe_playlist(user, playlist)

    env.redirect "/playlist?list=#{playlist.id}"
  end

  def self.delete_page(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env)

    return env.redirect "/" if user.nil?

    user = user.as(User)
    sid = sid.as(String)

    plid = env.params.query["list"]?
    if !plid || plid.empty?
      return Errors.error_template(400, "A playlist ID is required")
    end

    playlist = Invidious::Database::Playlists.select(id: plid)
    if !playlist || playlist.author != user.email
      return env.redirect referer
    end

    csrf_token = Invidious::Helpers::Tokens.generate_response(sid, {":delete_playlist"}, HMAC_KEY)

    templated "delete_playlist"
  end

  def self.delete(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env)

    return env.redirect "/" if user.nil?

    plid = env.params.query["list"]?
    return env.redirect referer if plid.nil?

    user = user.as(User)
    sid = sid.as(String)
    token = env.params.body["csrf_token"]?

    begin
      Invidious::Helpers::Tokens.validate_request(token, sid, env.request, HMAC_KEY, locale)
    rescue ex
      return Errors.error_template(400, ex)
    end

    playlist = Invidious::Database::Playlists.select(id: plid)
    if !playlist || playlist.author != user.email
      return env.redirect referer
    end

    # The owner is checked again under the lock of the playlist
    if !Invidious::Database::Playlists.delete(plid, user.email).deleted?
      return env.redirect referer
    end

    env.redirect "/feed/playlists"
  end

  def self.edit(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env)

    return env.redirect "/" if user.nil?

    user = user.as(User)
    sid = sid.as(String)

    plid = env.params.query["list"]?
    if !plid || !plid.starts_with?("IV")
      return env.redirect referer
    end

    page = env.params.query["page"]?.try &.to_i?
    page ||= 1

    playlist = Invidious::Database::Playlists.select(id: plid)
    if !playlist || playlist.author != user.email
      return env.redirect referer
    end

    playlist = Invidious::RestrictedMode.restrict_playlist(playlist, Invidious::RestrictedMode.approval(env))

    begin
      items = Invidious::Playlists::Playlists.get_playlist_videos(playlist, offset: (page - 1) * 100)
    rescue
      items = [] of PlaylistVideo
    end

    csrf_token = Invidious::Helpers::Tokens.generate_response(sid, {":edit_playlist"}, HMAC_KEY)

    # Pagination
    page_nav_html = Frontend::Pagination.nav_numeric(locale,
      base_url: "/playlist?list=#{playlist.id}",
      current_page: page,
      show_next: (items.size == 100)
    )

    templated "edit_playlist"
  end

  def self.update(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env)

    return env.redirect "/" if user.nil?

    plid = env.params.query["list"]?
    return env.redirect referer if plid.nil?

    user = user.as(User)
    sid = sid.as(String)
    token = env.params.body["csrf_token"]?

    begin
      Invidious::Helpers::Tokens.validate_request(token, sid, env.request, HMAC_KEY, locale)
    rescue ex
      return Errors.error_template(400, ex)
    end

    playlist = Invidious::Database::Playlists.select(id: plid)
    if !playlist || playlist.author != user.email
      return env.redirect referer
    end

    title = env.params.body["title"]?.try &.delete("<>") || ""
    privacy = PlaylistPrivacy.parse(env.params.body["privacy"]? || "Public")
    description = env.params.body["description"]?.try &.delete("\r") || ""

    if title != playlist.title ||
       privacy != playlist.privacy ||
       description != playlist.description
      updated = Time.utc
    else
      updated = playlist.updated
    end

    Invidious::Database::Playlists.update(plid, title, privacy, description, updated)

    env.redirect "/playlist?list=#{plid}"
  end

  def self.add_playlist_items_page(env)
    preferences = env.get("preferences").as(Preferences)
    locale = preferences.locale

    region = env.params.query["region"]? || preferences.region

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env)

    return env.redirect "/" if user.nil?

    user = user.as(User)
    sid = sid.as(String)

    plid = env.params.query["list"]?
    if !plid || !plid.starts_with?("IV")
      return env.redirect referer
    end

    page = env.params.query["page"]?.try &.to_i?
    page ||= 1

    playlist = Invidious::Database::Playlists.select(id: plid)
    if !playlist || playlist.author != user.email
      return env.redirect referer
    end

    begin
      query = Invidious::Search::Query.new(env.params.query, :playlist, region)

      # This page searches YouTube: honor the search page toggle and
      # restricted mode
      if CONFIG.page_enabled?("search") && Invidious::RestrictedMode.approval(env).nil?
        items = query.process.select(SearchVideo).map(&.as(SearchVideo))
      else
        items = [] of SearchVideo
      end
    rescue
      items = [] of SearchVideo
    end

    # Pagination
    query_encoded = URI.encode_www_form(query.try &.text || "", space_to_plus: true)
    page_nav_html = Frontend::Pagination.nav_numeric(locale,
      base_url: "/add_playlist_items?list=#{playlist.id}&q=#{query_encoded}",
      current_page: page,
      show_next: (items.size >= 20)
    )

    env.set "add_playlist_items", plid
    templated "add_playlist_items"
  end

  def self.playlist_ajax(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env, "/")

    redirect = env.params.query["redirect"]?
    redirect ||= "true"
    redirect = redirect == "true"

    if !user
      if redirect
        return env.redirect referer
      else
        return Errors.error_json(403, "No such user")
      end
    end

    user = user.as(User)
    sid = sid.as(String)
    token = env.params.body["csrf_token"]?

    begin
      Invidious::Helpers::Tokens.validate_request(token, sid, env.request, HMAC_KEY, locale)
    rescue ex
      if redirect
        return Errors.error_template(400, ex)
      else
        return Errors.error_json(400, ex)
      end
    end

    begin
      playlist_id = env.params.query["playlist_id"]
      playlist = Invidious::Playlists::Playlists.get_playlist(playlist_id).as(InvidiousPlaylist)
      raise "Invalid user" if playlist.author != user.email
    rescue ex : NotFoundException
      return Errors.error_json(404, ex)
    rescue ex
      if redirect
        return Errors.error_template(400, ex)
      else
        return Errors.error_json(400, ex)
      end
    end

    case action = env.params.query["action"]?
    when "add_video"
      video_id = env.params.query["video_id"]

      # Prevent duplicate videos in the same playlist (checked before the
      # length limit: a video that is already there is a no-op even when
      # the playlist is full).
      #
      # This first check only spares the request to YouTube below: it is
      # made again, on the current state of the playlist, by
      # `Database::Playlists.add_video`.
      check = Invidious::Playlists::Playlists.add_video_check(playlist.index.size, CONFIG.playlist_length_limit) do
        !Invidious::Database::PlaylistVideos.select_index(playlist_id, video_id).nil?
      end
      case check
      in .duplicate?
        if redirect
          return env.redirect referer
        else
          return Errors.error_json(409, "Video already exists in this playlist")
        end
      in .full?
        if redirect
          return Errors.error_template(400, "Playlist cannot have more than #{CONFIG.playlist_length_limit} videos")
        else
          return Errors.error_json(400, "Playlist cannot have more than #{CONFIG.playlist_length_limit} videos")
        end
      in .ok?
      end

      begin
        video = get_video(video_id)
      rescue ex : NotFoundException
        return Errors.error_json(404, ex)
      rescue ex
        if redirect
          return Errors.error_template(500, ex)
        else
          return Errors.error_json(500, ex)
        end
      end

      playlist_video = PlaylistVideo.new({
        title:          video.title,
        id:             video.id,
        author:         video.author,
        ucid:           video.ucid,
        length_seconds: video.length_seconds,
        published:      video.published,
        plid:           playlist_id,
        live_now:       video.live_now,
        index:          Random::Secure.rand(0_i64..Int64::MAX),
      })

      # Owner, duplicate and length limit are checked again and the video
      # is added in one transaction, under the lock of the playlist
      case Invidious::Database::Playlists.add_video(playlist_video, user.email, CONFIG.playlist_length_limit).status
      in .added?
      in .duplicate?
        if redirect
          return env.redirect referer
        else
          return Errors.error_json(409, "Video already exists in this playlist")
        end
      in .full?
        if redirect
          return Errors.error_template(400, "Playlist cannot have more than #{CONFIG.playlist_length_limit} videos")
        else
          return Errors.error_json(400, "Playlist cannot have more than #{CONFIG.playlist_length_limit} videos")
        end
      in .not_found?
        return Errors.error_json(404, "Playlist does not exist.")
      in .not_owner?
        if redirect
          return Errors.error_template(400, "Invalid user")
        else
          return Errors.error_json(400, "Invalid user")
        end
      end
    when "remove_video"
      index = env.params.query["set_video_id"].to_i64?
      if index.nil? || !playlist.index.includes? index
        return Errors.error_json(404, "Playlist does not contain index")
      end

      # Owner and index are checked again and the video is removed in one
      # transaction, under the lock of the playlist
      case Invidious::Database::Playlists.remove_video(playlist_id, user.email, index)
      in .removed?
      in .missing?
        return Errors.error_json(404, "Playlist does not contain index")
      in .not_found?
        return Errors.error_json(404, "Playlist does not exist.")
      in .not_owner?
        if redirect
          return Errors.error_template(400, "Invalid user")
        else
          return Errors.error_json(400, "Invalid user")
        end
      end
    when "move_video_before"
      # TODO: Playlist stub
    when nil
      return Errors.error_json(400, "Missing action")
    else
      return Errors.error_json(400, "Unsupported action #{action}")
    end

    if redirect
      env.redirect referer
    else
      env.response.content_type = "application/json"
      "{}"
    end
  end

  def self.show(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get?("user").try &.as(User)
    referer = get_referer(env)

    plid = env.params.query["list"]?.try &.gsub(/[^a-zA-Z0-9_-]/, "")
    plid ||= env.params.url["id"]?.try &.[2..]
    if !plid
      return env.redirect "/"
    end

    page = env.params.query["page"]?.try &.to_i?
    page ||= 1

    if plid.starts_with? "RD"
      return env.redirect "/mix?list=#{plid}"
    end

    begin
      playlist = Invidious::Playlists::Playlists.get_playlist(plid)
    rescue ex : NotFoundException
      return Errors.error_template(404, ex)
    rescue ex
      return Errors.error_template(500, ex)
    end

    playlist = Invidious::RestrictedMode.restrict_playlist(playlist, Invidious::RestrictedMode.approval(env))

    if playlist.is_a? InvidiousPlaylist
      page_count = (playlist.video_count / 100).to_i
      page_count += 1 if (playlist.video_count % 100) > 0
      # Restricted mode (filtered count): an empty listing still has a page 1
      page_count = 1 if page_count == 0 && playlist.approved_channels
    else
      page_count = (playlist.video_count / 200).to_i
      page_count += 1 if (playlist.video_count % 200) > 0
    end

    if page > page_count
      return env.redirect "/playlist?list=#{plid}&page=#{page_count}"
    end

    if playlist.privacy == PlaylistPrivacy::Private && playlist.author != user.try &.email
      return Errors.error_template(403, "This playlist is private.")
    end

    begin
      if playlist.is_a? InvidiousPlaylist
        items = Invidious::Playlists::Playlists.get_playlist_videos(playlist, offset: (page - 1) * 100)
      else
        items = Invidious::Playlists::Playlists.get_playlist_videos(playlist, offset: (page - 1) * 200)
      end
    rescue ex
      return Errors.error_template(500, "Error encountered while retrieving playlist videos.<br>#{ex.message}")
    end

    if playlist.author == user.try &.email
      env.set "remove_playlist_items", plid
    end

    # Pagination
    page_nav_html = Frontend::Pagination.nav_numeric(locale,
      base_url: "/playlist?list=#{playlist.id}",
      current_page: page,
      show_next: (page_count != 1 && page < page_count)
    )

    templated "playlist"
  end

  def self.mix(env)
    locale = env.get("preferences").as(Preferences).locale

    rdid = env.params.query["list"]?
    if !rdid
      return env.redirect "/"
    end

    continuation = env.params.query["continuation"]?
    continuation ||= rdid.lchop("RD")

    begin
      mix = fetch_mix(rdid, continuation, locale: locale)
    rescue ex
      return Errors.error_template(500, ex)
    end

    templated "mix"
  end

  # Undocumented, creates anonymous playlist with specified 'video_ids', max 50 videos
  def self.watch_videos(env)
    response = YT_POOL.client &.get(env.request.resource)
    if url = response.headers["Location"]?
      url = URI.parse(url).request_target
      return env.redirect url
    end

    env.response.status_code = response.status_code
  end
end
