require "json"

module Invidious::Videos::Parser
  extend self

  # Dialog titles are translated. Identify collaborators by their channel
  # endpoints, and keep the first occurrence when both bylines repeat a channel.
  private def related_channels(related : JSON::Any) : Tuple(Hash(String, String), String?, Bool)
    channels = {} of String => String
    # Capture the uploader before filtering. An empty ID means the first
    # channel was unidentifiable, so a later guest cannot take its place.
    owner_id = nil
    has_dialog = false
    {"shortBylineText", "longBylineText"}.each do |key|
      runs = related.dig?(key, "runs").try &.as_a?
      next unless runs

      runs.each do |run|
        endpoint = run["navigationEndpoint"]?
        next unless endpoint

        if browse = endpoint["browseEndpoint"]?
          id = browse.dig?("browseId").try(&.as_s?) || ""
          owner_id ||= id
          name = run["text"]?.try &.as_s?
          channels[id] ||= name if name && !name.blank? && id.matches?(/\AUC[\w-]+\z/)
        end

        dialog = endpoint["showDialogCommand"]?.try &.as_h?
        next unless dialog
        has_dialog = true
        items = dialog.dig?("panelLoadingStrategy", "inlineContent",
          "dialogViewModel", "customContent", "listViewModel", "listItems").try &.as_a?
        next unless items

        items.each do |item|
          id = item.dig?("listItemViewModel", "rendererContext", "commandContext", "onTap",
            "innertubeCommand", "browseEndpoint", "browseId").try(&.as_s?) || ""
          owner_id ||= id
          name = item.dig?("listItemViewModel", "title", "content").try &.as_s?
          channels[id] ||= name if name && !name.blank? && id.matches?(/\AUC[\w-]+\z/)
        end
      end
    end
    {channels, owner_id, has_dialog}
  end

  # Use to parse both "compactVideoRenderer" and "endScreenVideoRenderer".
  # The former is preferred as it has more videos in it. The second has
  # the same 11 first entries as the compact rendered.
  #
  # TODO: "compactRadioRenderer" (Mix) and
  # TODO: Use a proper struct/class instead of a hacky JSON object
  def parse_related_video(related : JSON::Any) : Hash(String, JSON::Any)?
    return if !related["videoId"]?

    # The compact renderer has video length in seconds, where the end
    # screen rendered has a full text version ("42:40")
    length = related["lengthInSeconds"]?.try &.as_i.to_s
    length ||= related.dig?("lengthText", "simpleText").try do |box|
      decode_length_seconds(box.as_s).to_s
    end

    channels, owner_id, has_dialog = related_channels(related)
    if channels.empty?
      author = related.dig?("shortBylineText", "runs", 0, "text") ||
               related.dig?("longBylineText", "runs", 0, "text")
      ucid = ""
      # Either byline can identify a group even when the displayed text is plain.
      is_owner = !has_dialog && !author.to_s.blank?
    else
      # The long byline may supply the uploader's name after a guest was added.
      ucid = owner_id && channels.has_key?(owner_id) ? owner_id : channels.first_key
      author = JSON::Any.new(channels[ucid])
      is_owner = ucid == owner_id
    end
    author_verified = (is_owner && has_verified_badge?(related["ownerBadges"]?)).to_s

    short_view_count = related.try do |r|
      HelperExtractors.get_short_view_count(r).to_s
    end

    LOGGER.trace("parse_related_video: Found \"watchNextEndScreenRenderer\" container")

    # Localized relative dates are optional. Keep the recommendation and its channels.
    published = related.dig?("publishedTimeText", "simpleText").try(&.as_s?).try do |text|
      begin
        decode_date(text).to_rfc3339
      rescue
        nil
      end
    end

    # TODO: when refactoring video types, make a struct for related videos
    # or reuse an existing type, if that fits.
    video = {
      "id"               => related["videoId"],
      "title"            => related["title"]["simpleText"],
      "author"           => author || JSON::Any.new(""),
      "ucid"             => JSON::Any.new(ucid),
      "length_seconds"   => JSON::Any.new(length || "0"),
      "short_view_count" => JSON::Any.new(short_view_count || "0"),
      "author_verified"  => JSON::Any.new(author_verified),
      "published"        => JSON::Any.new(published || ""),
    }
    video["channels"] = JSON::Any.new(channels.to_json) if channels.size > 1
    video
  end

  # Builds the minimal "error" info hash returned when a video can't be
  # played but we still want to render the watch page. `subreason` is only
  # included when present, so it never gets stored as a JSON `null`.
  private def self.error_video_info(reason : String?, subreason : String?) : Hash(String, JSON::Any)
    params = {
      "version" => JSON::Any.new(Video::SCHEMA_VERSION.to_i64),
    } of String => JSON::Any
    params["reason"] = JSON::Any.new(reason) if reason
    params["subreason"] = JSON::Any.new(subreason) if subreason
    params
  end

  def extract_video_info(video_id : String)
    # Fetch data from the player endpoint
    player_response = nil
    player_failed = false
    begin
      player_response = YoutubeAPI.player(video_id: video_id)
    rescue ex
      player_failed = true
      LOGGER.debug("extract_video_info: player endpoint failed for #{video_id}: #{ex.message}")
    end

    # Invidious companion answers with its own "ERROR" response while it can't
    # serve requests yet (e.g. "Companion is starting", while its PO token minter
    # isn't ready). Unlike a YouTube response, it has no `responseContext`. Treat
    # it like a failed player request: the page is rendered from /next, so the
    # SABR player (which doesn't need companion) can still play the video.
    if player_response && !player_response["responseContext"]? &&
       player_response.dig?("playabilityStatus", "status").try(&.as_s?) == "ERROR"
      LOGGER.debug("extract_video_info: player backend not ready for #{video_id}: #{player_response.dig?("playabilityStatus", "reason")}")
      player_response = nil
      player_failed = true
    end

    if player_response.nil?
      # Player endpoint failed (e.g. no companion). Try to get data from /next only.
      begin
        player_response = YoutubeAPI.next({"videoId": video_id, "params": ""})
      rescue ex
        # Re-raise as is: a transient upstream failure must stay a server error
        # (HTTP 500), not be turned into a 404.
        LOGGER.debug("extract_video_info: /next also failed for #{video_id}: #{ex.message}")
        raise ex
      end
      begin
        params = self.parse_video_info(video_id, player_response)
        params["version"] = JSON::Any.new(Video::SCHEMA_VERSION.to_i64)
        # We have metadata from /next but no server-side streaming data (no
        # companion). Don't treat this as a hard error: the watch page still
        # renders, and for quality=sabr the browser SABR player fetches the
        # stream itself via Innertube + browser-side PoToken. An informational
        # subreason is surfaced for non-SABR playback (which needs companion or
        # the local streams proxy).
        # A failed player request (e.g. companion temporarily down) must not be
        # cached as a complete record: see `Video#transient?`.
        params["transientPlayerFailure"] = JSON::Any.new(true) if player_failed
        return params
      rescue ex : BrokenTubeException
        # /next has no video renderer: the video doesn't exist. Other parsing
        # errors stay server errors.
        LOGGER.debug("extract_video_info: parse from /next failed for #{video_id}: #{ex.message}")
        raise NotFoundException.new("Video unavailable")
      end
    end

    playability_status = player_response.dig?("playabilityStatus", "status").try &.as_s

    if playability_status != "OK"
      reason = player_response.dig?("playabilityStatus", "reason").try &.as_s
      reason ||= extract_text(player_response.dig?("playabilityStatus", "errorScreen", "playerErrorMessageRenderer", "reason"))

      subreason_main = player_response.dig?("playabilityStatus", "errorScreen", "playerErrorMessageRenderer", "subreason")
      subreason = subreason_main.try &.["simpleText"]?.try &.as_s
      subreason ||= subreason_main.try &.["runs"]?.try &.as_a.map(&.["text"]).join("")

      # These strings come straight from YouTube and are rendered as raw HTML
      # on the watch/embed pages, so escape them to avoid HTML injection.
      reason = HTML.escape(reason) if reason
      subreason = HTML.escape(subreason) if subreason

      # Stop here if the video is genuinely unavailable (deleted, removed or
      # nonexistent): YouTube returns status "ERROR" for these regardless of
      # the (localized) reason text, and there is nothing to extract from the
      # /next endpoint. For other statuses (UNPLAYABLE, LOGIN_REQUIRED,
      # LIVE_STREAM_OFFLINE, ...) we continue and extract as much as possible.
      if playability_status == "ERROR"
        raise NotFoundException.new(reason || "Video unavailable")
      end
    elsif video_id != player_response.dig?("videoDetails", "videoId")
      # YouTube may return a different video player response than expected.
      # See: https://github.com/TeamNewPipe/NewPipe/issues/8713
      # Line to be reverted if one day we solve the video not available issue.

      # Although technically not a call to /videoplayback the fact that YouTube is returning the
      # wrong video means that we should count it as a failure.
      Invidious::Helpers.get_playback_statistic["totalRequests"] += 1

      return error_video_info("Can't load the video on this Invidious instance. YouTube is currently trying to block Invidious instances. <a href=\"https://github.com/iv-org/invidious/issues/3822\">Click here for more info about the issue.</a>", nil)
    else
      reason = nil
    end

    # Fetch the /next endpoint for additional data.
    begin
      next_response = YoutubeAPI.next({"videoId": video_id, "params": ""})
      # Remove the microformat returned by the /next endpoint on some videos
      # to prevent player_response microformat from being overwritten.
      next_response.delete("microformat")
      player_response = player_response.merge(next_response)
    rescue ex
      # If we're in an error state and /next fails, return what we have
      if reason
        LOGGER.debug("extract_video_info: /next failed for #{video_id}: #{ex.message}")
        return error_video_info(reason, subreason)
      end
      raise ex
    end

    begin
      params = self.parse_video_info(video_id, player_response)
    rescue ex : BrokenTubeException
      if reason
        return error_video_info(reason, subreason)
      end
      raise ex
    end
    params["reason"] = JSON::Any.new(reason) if reason
    params["subreason"] = JSON::Any.new(subreason) if subreason

    {"captions", "playabilityStatus", "playerConfig", "storyboards"}.each do |f|
      params[f] = player_response[f] if player_response[f]?
    end

    # Convert URLs, if those are present
    if streaming_data = player_response["streamingData"]?
      %w[formats adaptiveFormats].each do |key|
        streaming_data.as_h[key]?.try &.as_a.each do |format|
          format = format.as_h
          if format["url"]?.nil?
            format["url"] = format["signatureCipher"]
          end
          format["url"] = JSON::Any.new(convert_url(format))
        end
      end

      params["streamingData"] = streaming_data
    end

    # Data structure version, for cache control
    params["version"] = JSON::Any.new(Video::SCHEMA_VERSION.to_i64)

    return params
  end

  def try_fetch_streaming_data(id : String, client_config : YoutubeAPI::ClientConfig) : Hash(String, JSON::Any)?
    LOGGER.debug("try_fetch_streaming_data: [#{id}] Using #{client_config.client_type} client.")
    response = YoutubeAPI.player(video_id: id)

    playability_status = response["playabilityStatus"]["status"]
    LOGGER.debug("try_fetch_streaming_data: [#{id}] Got playabilityStatus == #{playability_status}.")

    if id != response.dig?("videoDetails", "videoId")
      # YouTube may return a different video player response than expected.
      # See: https://github.com/TeamNewPipe/NewPipe/issues/8713
      raise InfoException.new(
        "The video returned by YouTube isn't the requested one. (#{client_config.client_type} client)"
      )
    elsif playability_status == "OK"
      return response
    else
      return
    end
  end

  def parse_video_info(video_id : String, player_response : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
    # Top level elements

    main_results = player_response.dig?("contents", "twoColumnWatchNextResults")

    raise BrokenTubeException.new("twoColumnWatchNextResults") if !main_results

    # Primary results are not available on Music videos
    # See: https://github.com/iv-org/invidious/pull/3238#issuecomment-1207193725
    if primary_results = main_results.dig?("results", "results", "contents")
      video_primary_renderer = primary_results
        .as_a.find(&.["videoPrimaryInfoRenderer"]?)
        .try &.["videoPrimaryInfoRenderer"]

      video_secondary_renderer = primary_results
        .as_a.find(&.["videoSecondaryInfoRenderer"]?)
        .try &.["videoSecondaryInfoRenderer"]

      raise BrokenTubeException.new("videoPrimaryInfoRenderer") if !video_primary_renderer
      raise BrokenTubeException.new("videoSecondaryInfoRenderer") if !video_secondary_renderer
    end

    video_details = player_response.dig?("videoDetails")
    video_details ||= {} of String => JSON::Any
    if !(microformat = player_response.dig?("microformat", "playerMicroformatRenderer"))
      microformat = {} of String => JSON::Any
    end

    # Basic video infos

    title = video_details["title"]?.try &.as_s

    title ||= extract_text(
      video_primary_renderer
        .try &.dig?("title")
    )

    # We have to try to extract viewCount from videoPrimaryInfoRenderer first,
    # then from videoDetails, as the latter is "0" for livestreams (we want
    # to get the amount of viewers watching).
    views_txt = extract_text(
      video_primary_renderer
        .try &.dig?("viewCount", "videoViewCountRenderer", "viewCount")
    )
    views_txt ||= video_details["viewCount"]?.try &.as_s || ""
    views = views_txt.gsub(/\D/, "").to_i64?

    length_txt = (microformat["lengthSeconds"]? || video_details["lengthSeconds"]?)
      .try &.as_s.to_i64

    published = microformat["publishDate"]?
      .try { |t| Time.parse(t.as_s, "%Y-%m-%d", Time::Location::UTC) }

    if published.nil?
      # Fall back to the human-readable date shown on the watch page (e.g.
      # "Started streaming 3 hours ago" or "Premiered Jan 1, 2024").
      published_txt = video_primary_renderer
        .try &.dig?("dateText", "simpleText").try &.as_s

      date_regex = /(\w{3} \d{1,2}, \d{4})$/

      published =
        if published_txt.nil?
          Time.utc
        elsif published_txt.includes?("ago")
          decode_date(published_txt.lchop("Started streaming "))
        elsif match = published_txt.match(date_regex)
          Time.parse(match[0], "%b %-d, %Y", Time::Location::UTC)
        else
          Time.utc
        end
    end

    premiere_timestamp = microformat.dig?("liveBroadcastDetails", "startTimestamp")
      .try { |t| Time.parse_rfc3339(t.as_s) }

    premiere_timestamp ||= player_response.dig?(
      "playabilityStatus", "liveStreamability",
      "liveStreamabilityRenderer", "offlineSlate",
      "liveStreamOfflineSlateRenderer", "scheduledStartTime"
    )
      .try &.as_s.to_i64
        .try { |t| Time.unix(t) }

    live_now = microformat.dig?("liveBroadcastDetails", "isLiveNow")
      .try &.as_bool
    live_now = video_details.dig?("isLive").try &.as_bool if live_now.nil?
    live_now = video_primary_renderer.try &.dig?("viewCount", "videoViewCountRenderer", "isLive").try &.as_bool if live_now.nil?
    live_now ||= false

    post_live_dvr = video_details.dig?("isPostLiveDvr")
      .try &.as_bool || false

    # Extra video infos

    allowed_regions = microformat["availableCountries"]?
      .try &.as_a.map &.as_s || [] of String

    allow_ratings = video_details["allowRatings"]?.try &.as_bool
    # When the microformat is missing (e.g. /next-only data) we can't know for
    # sure, so conservatively assume the video is not family safe.
    family_friendly = microformat["isFamilySafe"]?.try &.as_bool
    family_friendly = false if family_friendly.nil?
    is_listed = video_details["isCrawlable"]?.try &.as_bool
    if is_listed.nil?
      # Without videoDetails, infer from the "Unlisted" badge: /next shows it
      # on unlisted videos (and no badge at all on most public videos).
      # Defaulting to false would label every such video as "Unlisted" on the
      # watch page.
      video_badges = video_primary_renderer.try &.dig?("badges")
      is_listed = !has_unlisted_badge?(video_badges)
    end
    is_upcoming = video_details["isUpcoming"]?.try &.as_bool

    keywords = video_details["keywords"]?
      .try &.as_a.map &.as_s || [] of String

    ai_made = video_primary_renderer
      .try &.dig?("badges")
        .try { |badges| badges.as_a.any? { |badge| badge.dig?("metadataBadgeRenderer", "label").try(&.as_s) == "AI" } } || false

    # Related videos

    LOGGER.debug("extract_video_info: parsing related videos...")

    related = [] of JSON::Any

    # Parse "compactVideoRenderer" items (under secondary results)
    secondary_results = main_results
      .dig?("secondaryResults", "secondaryResults", "results")
    secondary_results.try &.as_a.each do |element|
      if item = element["compactVideoRenderer"]?
        related_video = self.parse_related_video(item)
        related << JSON::Any.new(related_video) if related_video
      end
    end

    # If nothing was found previously, fall back to end screen renderer
    if related.empty?
      # Container for "endScreenVideoRenderer" items
      player_overlays = player_response.dig?(
        "playerOverlays", "playerOverlayRenderer",
        "endScreen", "watchNextEndScreenRenderer", "results"
      )

      player_overlays.try &.as_a.each do |element|
        if item = element["endScreenVideoRenderer"]?
          related_video = self.parse_related_video(item)
          related << JSON::Any.new(related_video) if related_video
        end
      end
    end

    # Likes

    toplevel_buttons = video_primary_renderer
      .try &.dig?("videoActions", "menuRenderer", "topLevelButtons")

    if toplevel_buttons
      # New Format as of december 2023
      likes_button = toplevel_buttons.dig?(0,
        "segmentedLikeDislikeButtonViewModel",
        "likeButtonViewModel",
        "likeButtonViewModel",
        "toggleButtonViewModel",
        "toggleButtonViewModel",
        "defaultButtonViewModel",
        "buttonViewModel"
      )

      likes_button ||= toplevel_buttons.try &.as_a
        .find(&.dig?("toggleButtonRenderer", "defaultIcon", "iconType").=== "LIKE")
        .try &.["toggleButtonRenderer"]

      # New format as of september 2022
      likes_button ||= toplevel_buttons.try &.as_a
        .find(&.["segmentedLikeDislikeButtonRenderer"]?)
        .try &.dig?(
          "segmentedLikeDislikeButtonRenderer",
          "likeButton", "toggleButtonRenderer"
        )

      # Comments enabled?
      comments_enabled = false

      # When comments are enabled there should be a comments-section section in the primary results
      if primary_results
        section = primary_results.as_a.find(&.dig?("itemSectionRenderer", "targetId").== "comments-section")

        if section
          comments_enabled = true
        end
      end

      if likes_button
        likes_txt = likes_button.dig?("accessibilityText")
        # Note: The like count from `toggledText` is off by one, as it would
        # represent the new like count in the event where the user clicks on "like".
        likes_txt ||= (likes_button["defaultText"]? || likes_button["toggledText"]?)
          .try &.dig?("accessibility", "accessibilityData", "label")
        likes = likes_txt.as_s.gsub(/\D/, "").to_i64? if likes_txt

        LOGGER.trace("extract_video_info: Found \"likes\" button. Button text is \"#{likes_txt}\"")
        LOGGER.debug("extract_video_info: Likes count is #{likes}") if likes
      end
    end

    # Description

    description = microformat.dig?("description", "simpleText").try &.as_s || ""
    short_description = player_response.dig?("videoDetails", "shortDescription")

    # Without a player response (no Invidious companion), /next only has the
    # attributed description: use its text for the plain-text fields
    if description.empty? && short_description.nil?
      if text = video_secondary_renderer.try &.dig?("attributedDescription", "content").try &.as_s?
        description = text
        short_description = JSON::Any.new(text)
      end
    end

    # description_html = video_secondary_renderer.try &.dig?("description", "runs")
    #  .try &.as_a.try { |t| content_to_comment_html(t, video_id) }

    description_html = parse_description(video_secondary_renderer.try &.dig?("attributedDescription"), video_id)

    # Video metadata

    metadata = video_secondary_renderer
      .try &.dig?("metadataRowContainer", "metadataRowContainerRenderer", "rows")
        .try &.as_a

    genre = microformat["category"]?
    genre_ucid = nil
    license = nil

    metadata.try &.each do |row|
      metadata_title = extract_text(row.dig?("metadataRowRenderer", "title"))
      contents = row.dig?("metadataRowRenderer", "contents", 0)

      if metadata_title == "Category"
        contents = contents.try &.dig?("runs", 0)

        genre = contents.try &.["text"]?
        genre_ucid = contents.try &.dig?("navigationEndpoint", "browseEndpoint", "browseId")
      elsif metadata_title == "License"
        license = contents.try &.dig?("runs", 0, "text")
      elsif metadata_title == "Licensed to YouTube by"
        license = contents.try &.["simpleText"]?
      end
    end

    # Music section

    music_list = [] of VideoMusic
    music_desclist = player_response.dig?(
      "engagementPanels", 1, "engagementPanelSectionListRenderer",
      "content", "structuredDescriptionContentRenderer", "items", 2,
      "videoDescriptionMusicSectionRenderer", "carouselLockups"
    )

    music_desclist.try &.as_a.each do |music_desc|
      artist = nil
      album = nil
      music_license = nil

      # Used when the video has multiple songs
      if song_title = music_desc.dig?("carouselLockupRenderer", "videoLockup", "compactVideoRenderer", "title")
        # "simpleText" for plain text / "runs" when song has a link
        song = song_title["simpleText"]? || song_title.dig?("runs", 0, "text")

        # some videos can have empty tracks. See: https://www.youtube.com/watch?v=eBGIQ7ZuuiU
        next if !song
      end

      music_desc.dig?("carouselLockupRenderer", "infoRows").try &.as_a.each do |desc|
        desc_title = extract_text(desc.dig?("infoRowRenderer", "title"))
        if desc_title == "ARTIST"
          artist = extract_text(desc.dig?("infoRowRenderer", "defaultMetadata"))
        elsif desc_title == "SONG"
          song = extract_text(desc.dig?("infoRowRenderer", "defaultMetadata"))
        elsif desc_title == "ALBUM"
          album = extract_text(desc.dig?("infoRowRenderer", "defaultMetadata"))
        elsif desc_title == "LICENSES"
          music_license = extract_text(desc.dig?("infoRowRenderer", "expandedMetadata"))
        end
      end
      music_list << VideoMusic.new(song.to_s, album.to_s, artist.to_s, music_license.to_s)
    end

    # Author infos

    author = video_details["author"]?.try &.as_s
    ucid = video_details["channelId"]?.try &.as_s

    if author_info = video_secondary_renderer.try &.dig?("owner", "videoOwnerRenderer")
      author_thumbnail = author_info.dig?("thumbnail", "thumbnails", 0, "url")
      author_verified = has_verified_badge?(author_info["badges"]?)

      subs_text = author_info["subscriberCountText"]?
        .try { |t| t["simpleText"]? || t.dig?("runs", 0, "text") }
        .try &.as_s.split(" ", 2)[0]

      author ||= extract_text(author_info.dig?("title"))
      ucid ||= author_info.dig?("title", "runs", 0, "navigationEndpoint", "browseEndpoint", "browseId").try &.as_s
    end

    # Return data

    if live_now
      video_type = VideoType::Livestream
    elsif !premiere_timestamp.nil?
      video_type = VideoType::Scheduled
      published = premiere_timestamp || Time.utc
    else
      video_type = VideoType::Video
    end

    params = {
      "videoType" => JSON::Any.new(video_type.to_s),
      # Basic video infos
      "title"         => JSON::Any.new(title || ""),
      "views"         => JSON::Any.new(views || 0_i64),
      "likes"         => JSON::Any.new(likes || 0_i64),
      "lengthSeconds" => JSON::Any.new(length_txt || 0_i64),
      "published"     => JSON::Any.new(published.to_rfc3339),
      # Extra video infos
      "allowedRegions"   => JSON::Any.new(allowed_regions.map { |v| JSON::Any.new(v) }),
      "allowRatings"     => JSON::Any.new(allow_ratings || false),
      "isFamilyFriendly" => JSON::Any.new(family_friendly || false),
      "isListed"         => JSON::Any.new(is_listed || false),
      "isUpcoming"       => JSON::Any.new(is_upcoming || false),
      "commentsEnabled"  => JSON::Any.new(comments_enabled),
      "keywords"         => JSON::Any.new(keywords.map { |v| JSON::Any.new(v) }),
      "isPostLiveDvr"    => JSON::Any.new(post_live_dvr),
      # Related videos
      "relatedVideos" => JSON::Any.new(related),
      # Description
      "description"      => JSON::Any.new(description || ""),
      "descriptionHtml"  => JSON::Any.new(description_html || "<p></p>"),
      "shortDescription" => JSON::Any.new(short_description.try &.as_s || ""),
      # Video metadata
      "genre"     => JSON::Any.new(genre.try &.as_s || ""),
      "genreUcid" => JSON::Any.new(genre_ucid.try &.as_s?),
      "license"   => JSON::Any.new(license.try &.as_s || ""),
      # Music section
      "music" => JSON.parse(music_list.to_json),
      # Author infos
      "author"          => JSON::Any.new(author || ""),
      "ucid"            => JSON::Any.new(ucid || ""),
      "authorThumbnail" => JSON::Any.new(author_thumbnail.try &.as_s || ""),
      "authorVerified"  => JSON::Any.new(author_verified || false),
      "subCountText"    => JSON::Any.new(subs_text || "-"),
      "aiMade"          => JSON::Any.new(ai_made),
    }

    return params
  end

  private def convert_url(fmt)
    if cfr = fmt["signatureCipher"]?.try { |json| HTTP::Params.parse(json.as_s) }
      url = URI.parse(cfr["url"])
      params = url.query_params

      LOGGER.debug("convert_url: Decoding '#{cfr}'")
    else
      url = URI.parse(fmt["url"].as_s)
      params = url.query_params
    end

    url.query_params = params
    LOGGER.trace("convert_url: new url is '#{url}'")

    return url.to_s
  rescue ex
    LOGGER.debug("convert_url: Error when parsing video URL")
    LOGGER.trace(ex.inspect_with_backtrace)
    return ""
  end
end
