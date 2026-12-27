{% skip_file if flag?(:api_only) %}

module Invidious::Routes::Watch
  def self.handle(env)
    preferences = env.get("preferences").as(Preferences)
    locale = preferences.locale
    region = env.params.query["region"]?

    if env.params.query.to_s.includes?("%20") || env.params.query.to_s.includes?("+")
      url = "/watch?" + env.params.query.to_s.gsub("%20", "").delete("+")
      return env.redirect url
    end

    if env.params.query["v"]?
      id = env.params.query["v"]

      if env.params.query["v"].empty?
        return Errors.error_template(400, "Invalid parameters.")
      end

      unless validate_video_id(id)
        return Errors.error_template(400, InvalidVideoID.new(id))
      end
    else
      return env.redirect "/"
    end

    plid = env.params.query["list"]?.try &.gsub(/[^a-zA-Z0-9_-]/, "")
    continuation = process_continuation(env.params.query, plid, id)

    nojs = env.params.query["nojs"]?

    nojs ||= "0"
    nojs = nojs == "1"

    user = env.get?("user").try &.as(User)
    if user
      subscriptions = user.subscriptions
      watched = user.watched
      notifications = user.notifications
    end
    subscriptions ||= [] of String

    params = Invidious::Videos.process_video_params(env.params.query, preferences)
    env.params.query.delete_all("listen")

    begin
      video = get_video(id, region: params.region)
    rescue ex : NotFoundException
      LOGGER.error("get_video not found: #{id} : #{ex.message}")
      return Errors.error_template(404, ex)
    rescue ex
      LOGGER.error("get_video: #{id} : #{ex.message}")
      return Errors.error_template(500, ex)
    end

    if preferences.annotations_subscribed &&
       subscriptions.includes?(video.ucid) &&
       (env.params.query["iv_load_policy"]? || "1") == "1"
      params.annotations = true
    end
    env.params.query.delete_all("iv_load_policy")

    # Resume position for the player, synced server-side for logged-in users.
    # Looked up *before* mark_watched below, so a brand-new row (created by it with
    # position 0) doesn't shadow the browser-local position: nil here means "no
    # stored position, fall back to local", while a stored 0 is an explicit reset.
    save_player_pos_server = !user.nil? && preferences.watch_history && params.save_player_pos
    watched_position = save_player_pos_server ? Invidious::Database::Users.select_playback_position(user.not_nil!.email, id) : nil

    # An unplayable video (rendered with its error, or refused below because no
    # player can play it on this instance) hasn't actually been watched.
    playable = video.unplayable_reason.nil? && !(video.no_backend_streams? && CONFIG.disabled?("dash"))
    if watched && preferences.watch_history && playable
      Invidious::Database::Users.mark_watched(user.as(User), id)
    end

    # Keep the notification when the video can't be played (the error record is
    # rendered, but the user hasn't actually watched the video).
    if CONFIG.enable_user_notifications && notifications && notifications.includes?(id) && playable
      Invidious::Database::Users.remove_notification(user.as(User), id)
      env.get("user").as(User).notifications.delete(id)
      notifications.delete(id)
    end

    if nojs
      begin
        if preferences
          source = preferences.comments[0]
          # 2026-10-18 TODO: Make a mechanism to remove unused
          # preferences from PREFS cookie of the clients
          # when some preferences are changed, like this one
          # which is a Reedit comments deprecation that appears
          # on preferences.
          #
          # Fallback for people that have reddit in their prefs
          source = preferences.comments[1] if source == "reddit"

          if source.empty?
            source = preferences.comments[1]
          end

          if source == "youtube"
            comment_html = JSON.parse(Comments.fetch_youtube(id, nil, "html", locale, preferences.thin_mode, region))["contentHtml"]
          end
        else
          comment_html = JSON.parse(Comments.fetch_youtube(id, nil, "html", locale, preferences.thin_mode, region))["contentHtml"]
        end
      rescue ex
        # An unplayable video renders its error page (or the "can't be played on
        # this instance" one below): comments that can't be loaded (often the
        # case then) must not replace it
        raise ex if playable
        LOGGER.debug("watch: couldn't load the comments of unplayable video #{id}: #{ex.message}")
      end

      comment_html ||= ""
    end

    fmt_stream = video.fmt_stream
    adaptive_fmts = video.adaptive_fmts

    if params.local
      fmt_stream.each { |fmt| fmt["url"] = JSON::Any.new(HttpServer::Utils.proxy_video_url(fmt["url"].as_s)) }
    end

    # Always proxy DASH streams, otherwise youtube CORS headers will prevent playback
    adaptive_fmts.each { |fmt| fmt["url"] = JSON::Any.new(HttpServer::Utils.proxy_video_url(fmt["url"].as_s)) }

    video_streams = video.video_streams
    audio_streams = video.audio_streams

    # No backend stream and SABR is disabled with DASH: nothing can play the video.
    if video.no_backend_streams? && CONFIG.disabled?("dash") && !params.raw
      return Errors.error_template(404, InfoException.new("This video can't be played on this instance: no video stream is available."))
    end

    # Without any stream from the backend (e.g. no Invidious companion), only
    # the SABR player can play the video, as it fetches the streams itself.
    # Raw requests need a backend stream, they are handled below.
    if video.no_backend_streams? && params.quality != "sabr" && !params.raw && !CONFIG.disabled?("dash")
      # With Invidious companion, a missing stream is a failed companion request
      # (e.g. a timeout): render the SABR player without changing the URL, so a
      # reload tries companion and the chosen player again.
      if CONFIG.invidious_companion.present?
        params.quality = "sabr"
      else
        env.params.query.delete_all("quality")
        env.params.query["quality"] = "sabr"
        # `listen` was removed from the query above: keep the resolved choice, so an
        # explicit listen=0 still overrides an audio-only preference
        env.params.query["listen"] = params.listen ? "1" : "0"
        return env.redirect "/watch?#{env.params.query}"
      end
    end

    # Videos that are a premiere do not have audio streams.
    if video.premiere_timestamp.nil? && video.reason.nil?
      # Older videos may not have audio sources available.
      # We redirect here so they're not unplayable
      if audio_streams.empty? && !video.live_now
        if params.quality == "dash"
          env.params.query.delete_all("quality")
          # Without any stream from the backend (no Invidious companion), the
          # "medium" player can't play either, SABR fetches its own streams.
          env.params.query["quality"] = fmt_stream.empty? ? "sabr" : "medium"
          return env.redirect "/watch?#{env.params.query}"
        elsif params.listen && params.quality != "sabr"
          # The SABR player fetches its own audio streams
          env.params.query.delete_all("listen")
          env.params.query["listen"] = "0"
          return env.redirect "/watch?#{env.params.query}"
        end
      end
    end

    captions = video.captions

    preferred_captions = captions.select do |caption|
      params.preferred_captions.includes?(caption.name) ||
        params.preferred_captions.includes?(caption.language_code.split("-")[0])
    end
    preferred_captions.sort_by! do |caption|
      (params.preferred_captions.index(caption.name) ||
        params.preferred_captions.index(caption.language_code.split("-")[0])).not_nil!
    end
    captions = captions - preferred_captions

    aspect_ratio = "16:9"

    thumbnail = "/vi/#{video.id}/maxres.jpg"

    if params.raw
      if reason = video.reason
        return Errors.error_template(500, InfoException.new(video.subreason || reason))
      elsif (params.listen ? audio_streams : fmt_stream).empty?
        return Errors.error_template(404, InfoException.new("No stream is available for this video on this instance."))
      end

      if params.listen
        url = audio_streams[0]["url"].as_s

        if params.quality.ends_with? "k"
          audio_streams.each do |fmt|
            if fmt["bitrate"].as_i == params.quality.rchop("k").to_i
              url = fmt["url"].as_s
            end
          end
        end
      else
        url = fmt_stream[0]["url"].as_s

        fmt_stream.each do |fmt|
          if fmt["quality"].as_s == params.quality
            url = fmt["url"].as_s
          end
        end
      end

      return env.redirect url
    end

    # Structure used for the download widget
    video_assets = Invidious::Frontend::WatchPage::VideoAssets.new(
      full_videos: fmt_stream,
      video_streams: video_streams,
      audio_streams: audio_streams,
      captions: video.captions
    )

    if CONFIG.invidious_companion.present?
      invidious_companion = CONFIG.invidious_companion.sample
    end

    # The SABR player is only rendered for playable videos (and upcoming premieres)
    if params.quality == "sabr" && video.unplayable_reason.nil?
      Invidious::Routes::BeforeAll.allow_eval_for_sabr_player(env)
    end

    templated "watch"
  end

  def self.redirect(env)
    url = "/watch?v=#{env.params.url["id"]}"
    if env.params.query.size > 0
      url += "&#{env.params.query}"
    end

    return env.redirect url
  end

  def self.mark_watched(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env, "/feed/subscriptions")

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

    id = env.params.query["id"]?
    unless id && validate_video_id(id)
      env.response.status_code = 400
      return
    end

    begin
      Invidious::Helpers::Tokens.validate_request(token, sid, env.request, HMAC_KEY, locale)
    rescue ex
      if redirect
        return Errors.error_template(400, ex)
      else
        return Errors.error_json(400, ex)
      end
    end

    case action = env.params.query["action"]?
    when "mark_watched"
      Invidious::Database::Users.mark_watched(user, id)
    when "mark_unwatched"
      Invidious::Database::Users.mark_unwatched(user, id)
    when "save_playback_position"
      if user.preferences.watch_history && user.preferences.save_player_pos
        time = env.params.query["time"]?.try &.to_i?
        if time && time >= 0
          Invidious::Database::Users.update_playback_position(user, id, time)
        else
          return Errors.error_json(400, "Invalid or missing time parameter")
        end
      end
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

  def self.clip(env)
    clip_id = env.params.url["clip"]?

    return Errors.error_template(400, "A clip ID is required") if !clip_id

    response = YoutubeAPI.resolve_url("https://www.youtube.com/clip/#{clip_id}")
    return Errors.error_template(400, "Invalid clip ID") if response["error"]?

    if video_id = response.dig?("endpoint", "watchEndpoint", "videoId")
      if params = response.dig?("endpoint", "watchEndpoint", "params").try &.as_s
        start_time, end_time, _ = Invidious::Videos::Clip.parse_clip_parameters(params)
        env.params.query["start"] = start_time.to_s if start_time != nil
        env.params.query["end"] = end_time.to_s if end_time != nil
      end

      return env.redirect "/watch?v=#{video_id}&#{env.params.query}"
    else
      return Errors.error_template(404, "The requested clip doesn't exist")
    end
  end

  def self.download(env)
    if CONFIG.disabled?("downloads")
      return Errors.error_template(403, "Administrator has disabled this endpoint.")
    end
    if CONFIG.invidious_companion.present?
      return Errors.error_template(403, "Downloads should be routed through Companion when present")
    end
    # Without companion there is nothing to download (no stream nor caption)
    return Errors.error_template(403, Config::NO_PLAYER_BACKEND_MESSAGE)
  end
end
