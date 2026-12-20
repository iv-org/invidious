# TODO: Refactor into either SearchChannel or InvidiousChannel
record AboutChannel,
  ucid : String,
  author : String,
  auto_generated : Bool,
  author_url : String,
  author_thumbnail : String,
  banner : String?,
  description : String,
  description_html : String,
  total_views : Int64,
  sub_count : Int32,
  joined : Time,
  is_family_friendly : Bool,
  pronouns : String?,
  allowed_regions : Array(String),
  tabs : Array(String),
  tags : Array(String),
  verified : Bool,
  is_age_gated : Bool,
  topic_videos : Array(SearchVideo)? = nil

module Invidious::Channels::About
  extend self

  def get_about_info(ucid) : AboutChannel
    begin
      # Fetch channel information from channel home page
      initdata = YoutubeAPI.browse(browse_id: ucid, params: "")
    rescue
      raise InfoException.new("Could not get channel info.")
    end

    parse_about_info(ucid, initdata)
  end

  def parse_about_info(ucid : String, initdata : Hash(String, JSON::Any)) : AboutChannel
    if initdata.dig?("alerts", 0, "alertRenderer", "type") == "ERROR"
      error_message = initdata["alerts"][0]["alertRenderer"]["text"]["simpleText"].as_s
      if error_message == "This channel does not exist."
        raise NotFoundException.new(error_message)
      else
        raise InfoException.new(error_message)
      end
    end

    if browse_endpoint = initdata["onResponseReceivedActions"]?.try &.[0]?.try &.["navigateAction"]?.try &.["endpoint"]?.try &.["browseEndpoint"]?
      raise ChannelRedirect.new(channel_id: browse_endpoint["browseId"].to_s)
    end

    auto_generated = !initdata.has_key?("metadata")
    sub_count = 0

    tags = [] of String
    tab_names = [] of String
    total_views = 0_i64
    joined = Time.unix(0)

    if age_gate_renderer = initdata.dig?("contents", "twoColumnBrowseResultsRenderer", "tabs", 0, "tabRenderer", "content", "sectionListRenderer", "contents", 0, "channelAgeGateRenderer")
      description_node = nil
      author = age_gate_renderer["channelTitle"].as_s
      ucid = initdata.dig("responseContext", "serviceTrackingParams", 0, "params", 0, "value").as_s
      author_url = "https://www.youtube.com/channel/#{ucid}"
      author_thumbnail = age_gate_renderer.dig("avatar", "thumbnails", 0, "url").as_s
      banner = nil
      is_family_friendly = false
      is_age_gated = true
      tab_names = ["videos", "shorts", "streams"]
      auto_generated = false
    else
      topic = initdata.dig?("header", "carouselHeaderRenderer", "contents")
        .try &.as_a?.try &.each.find_value(&.["topicChannelDetailsRenderer"]?)
      if auto_generated && !initdata.dig?("header", "interactiveTabbedHeaderRenderer")
        # YouTube topic pages have no channel metadata or dedicated uploads tab.
        page = initdata.dig?("header", "pageHeaderRenderer")
        model = page.try &.dig?("content", "pageHeaderViewModel")

        author = page.try(&.["pageTitle"]?.try &.as_s?) ||
                 model.try(&.dig?("title", "dynamicTextViewModel", "text", "content").try &.as_s?) ||
                 extract_text(topic.try &.["title"]?) ||
                 raise InfoException.new("Could not get channel info.")
        author_url = initdata.dig?("microformat", "microformatDataRenderer", "urlCanonical").try(&.as_s?) || "https://www.youtube.com/channel/#{ucid}"
        author_thumbnail = model.try(&.dig?("animatedImage", "contentPreviewImageViewModel", "image", "sources", 0, "url").try &.as_s?) ||
                           topic.try(&.dig?("avatar", "thumbnails", 0, "url").try &.as_s?) || ""
        banner = model.try &.dig?("banner", "imageBannerViewModel", "image", "sources", -1, "url").try &.as_s?
        description_node = nil
        if subtitle = extract_text(topic.try &.["subtitle"]?)
          sub_count = short_text_to_number(subtitle).to_i32 if subtitle.ends_with?(" subscribers")
        end
        topic_page = true
      elsif auto_generated
        author = initdata["header"]["interactiveTabbedHeaderRenderer"]["title"]["simpleText"].as_s
        author_url = initdata["microformat"]["microformatDataRenderer"]["urlCanonical"].as_s
        author_thumbnail = initdata["header"]["interactiveTabbedHeaderRenderer"]["boxArt"]["thumbnails"][0]["url"].as_s

        # Raises a KeyError on failure.
        banners = initdata["header"]["interactiveTabbedHeaderRenderer"]?.try &.["banner"]?.try &.["thumbnails"]?
        banner = banners.try &.[-1]?.try &.["url"].as_s?

        description_base_node = initdata["header"]["interactiveTabbedHeaderRenderer"]["description"]
        # some channels have the description in a simpleText
        # ex: https://www.youtube.com/channel/UCQvWX73GQygcwXOTSf_VDVg/
        description_node = description_base_node.dig?("simpleText") || description_base_node

        tags = initdata.dig?("header", "interactiveTabbedHeaderRenderer", "badges")
          .try &.as_a.map(&.["metadataBadgeRenderer"]["label"].as_s) || [] of String
      else
        metadata = initdata.dig?("metadata", "channelMetadataRenderer")
        author = metadata.try(&.["title"]?.try &.as_s?) ||
                 extract_text(topic.try &.["title"]?) ||
                 raise InfoException.new("Missing channel title.")
        ucid = metadata.try(&.["externalId"]?.try &.as_s?) || ucid
        author_url = metadata.try(&.["channelUrl"]?.try &.as_s?) || "https://www.youtube.com/channel/#{ucid}"
        author_thumbnail = metadata.try(&.dig?("avatar", "thumbnails", 0, "url").try &.as_s?) || ""
        author_badge = initdata.dig?("header", "pageHeaderRenderer", "content", "pageHeaderViewModel", "title", "dynamicTextViewModel", "text", "attachmentRuns", 0, "element", "type", "imageType", "image", "sources", 0, "clientResource", "imageName")
          .try &.as_s
        # CHECK_CIRCLE_FILLED is used for normal channels and AUDIO_BADGE if used For
        # music/artist channels
        # TODO: Maybe separate verified author from verified artist?
        author_verified = author_badge.try { |badge| badge == "CHECK_CIRCLE_FILLED" || badge == "AUDIO_BADGE" } || false

        # TODO: Check if `c4TabbedHeaderRenderer` still exists on some channels.
        banners = initdata.dig?("header", "c4TabbedHeaderRenderer", "banner", "thumbnails")
        banners ||= initdata.dig?("header", "pageHeaderRenderer", "content", "pageHeaderViewModel", "banner", "imageBannerViewModel", "image", "sources")
        banner = banners.try &.[-1]?.try &.["url"].as_s?

        # if banner.includes? "channels/c4/default_banner"
        #  banner = nil
        # end

        description_node = metadata.try &.["description"]?
        tags = initdata.dig?("microformat", "microformatDataRenderer", "tags").try &.as_a.map(&.as_s) || [] of String
      end

      is_family_friendly = initdata.dig?("microformat", "microformatDataRenderer", "familySafe").try(&.as_bool?) || false
      tabs = initdata.dig?("contents", "twoColumnBrowseResultsRenderer", "tabs").try &.as_a?
      raise InfoException.new("Missing topic tabs.") if (topic_page || topic) && !tabs
      if tabs
        # Get the name of the tabs available on this channel
        tab_names = tabs.compact_map do |entry|
          # Movies & TV links to the storefront's Live page, not a channel tab.
          next if entry.dig?("tabRenderer", "endpoint", "browseEndpoint", "browseId") == "FEstorefront"
          name = entry.dig?("tabRenderer", "title").try &.as_s?.try &.downcase

          # This is a small fix to not add extra code on the HTML side
          # I.e, the URL for the "live" tab is .../streams, so use "streams"
          # everywhere for the sake of simplicity
          (name == "live") ? "streams" : name
        end

        # Get the currently active tab ("About")
        about_tab = tabs.find(&.dig?("tabRenderer", "selected").try &.as_bool?).try &.["tabRenderer"]
        # Music has normal metadata. Its carousel can be missing even when
        # the Home tab still contains its video shelves.
        if !about_tab
          populated = tabs.compact_map(&.["tabRenderer"]?).select(&.["content"]?)
          about_tab = populated.first if populated.size == 1
        end
        content = about_tab.try &.["content"]?
        grid = content.try &.dig?("richGridRenderer", "contents").try &.as_a?
        has_shelves = grid.try &.any?(&.dig?("richSectionRenderer", "content", "richShelfRenderer"))
        if (topic_page || topic || (!initdata["header"]? && has_shelves)) && !tab_names.includes?("videos")
          raise InfoException.new("Missing topic content.") unless content
          topic_videos = extract_topic_videos(content, author, ucid)
        end

        # Try to find the about metadata section
        channel_about_meta = about_tab.try &.dig?(
          "content",
          "sectionListRenderer", "contents", 0,
          "itemSectionRenderer", "contents", 0,
          "channelAboutFullMetadataRenderer"
        )

        if !channel_about_meta.nil?
          total_views = channel_about_meta.dig?("viewCountText", "simpleText").try &.as_s.gsub(/\D/, "").to_i64? || 0_i64

          # The joined text is split to several sub strings. The reduce joins those strings before parsing the date.
          joined = extract_text(channel_about_meta["joinedDateText"]?)
            .try { |text| Time.parse(text, "Joined %b %-d, %Y", Time::Location.local) } || Time.unix(0)

          # Normal Auto-generated channels
          # https://support.google.com/youtube/answer/2579942
          # For auto-generated channels, channel_about_meta only has
          # ["description"]["simpleText"] and ["primaryLinks"][0]["title"]["simpleText"]
          auto_generated = (
            (channel_about_meta["primaryLinks"]?.try &.size) == 1 && \
               extract_text(channel_about_meta.dig?("primaryLinks", 0, "title")) == "Auto-generated by YouTube" ||
            channel_about_meta.dig?("links", 0, "channelExternalLinkViewModel", "title", "content").try &.as_s == "Auto-generated by YouTube"
          )
        end
      end
    end

    allowed_regions = initdata
      .dig?("microformat", "microformatDataRenderer", "availableCountries")
      .try &.as_a.map(&.as_s) || [] of String

    description = description_node.try(&.as_s?) || extract_text(description_node) || ""
    description_html = HTML.escape(description)

    if !description_node.nil?
      if description_node.as_h?.nil?
        description_node = text_to_parsed_content(description_node.as_s)
      end
      description_html = parse_content(description_node)
      if description_html == "" && description != ""
        description_html = HTML.escape(description)
      end
    end

    pronouns = nil

    if (metadata_rows = initdata.dig?("header", "pageHeaderRenderer", "content", "pageHeaderViewModel", "metadata", "contentMetadataViewModel", "metadataRows").try &.as_a)
      metadata_rows.each do |row|
        subscribe_metadata_part = row.dig?("metadataParts").try &.as_a.find { |i| i.dig?("text", "content").try &.as_s.includes?("subscribers") }
        if !subscribe_metadata_part.nil?
          sub_count = short_text_to_number(subscribe_metadata_part.dig("text", "content").as_s.split(" ")[0]).to_i32
        end

        pronoun_metadata_part = row.dig?("metadataParts").try &.as_a.find { |i| i.dig?("tooltip").try &.as_s.includes?("Pronouns") }
        if !pronoun_metadata_part.nil?
          pronouns = pronoun_metadata_part.dig("text", "content").as_s
        end

        break if sub_count != 0 && !pronouns.nil?
      end
    end

    AboutChannel.new(
      ucid: ucid,
      author: author,
      auto_generated: auto_generated,
      author_url: author_url,
      author_thumbnail: author_thumbnail,
      banner: banner,
      description: description,
      description_html: description_html,
      total_views: total_views,
      sub_count: sub_count,
      joined: joined,
      is_family_friendly: is_family_friendly,
      pronouns: pronouns,
      allowed_regions: allowed_regions,
      tabs: tab_names,
      tags: tags,
      verified: author_verified || false,
      is_age_gated: is_age_gated || false,
      topic_videos: topic_videos,
    )
  end

  private def extract_topic_videos(content, author, ucid)
    videos = [] of SearchVideo
    sections = content.dig?("sectionListRenderer", "contents") || content.dig?("richGridRenderer", "contents")
    return videos if sections.try(&.as_a?).try(&.empty?)
    raise InfoException.new("Unsupported topic layout.") unless sections.try(&.as_a?)

    shelves = extract_tab_items(content)
    only_empty_shelves = !shelves.empty?
    skipped = 0
    shelves.each do |section|
      cards = section.dig?("horizontalCardListRenderer", "cards") ||
              section.dig?("shelfRenderer", "content", "horizontalMovieListRenderer", "items") ||
              section.dig?("richSectionRenderer", "content", "richShelfRenderer", "contents")
      unless entries = cards.try &.as_a?
        only_empty_shelves = false
        next
      end
      only_empty_shelves = false unless entries.empty?
      entries.each do |card|
        if entry = card.dig?("richItemRenderer", "content")
          # Lockups normally inherit the channel author, but a Music shelf
          # contains uploads from different artists.
          if lockup = entry["lockupViewModel"]?
            next unless lockup["contentType"]? == "LOCKUP_CONTENT_TYPE_VIDEO"
            byline = lockup.dig?("metadata", "lockupMetadataViewModel", "metadata",
              "contentMetadataViewModel", "metadataRows", 0, "metadataParts", 0, "text")
            artist_id = byline.try &.dig?("commandRuns", 0, "onTap", "innertubeCommand", "browseEndpoint", "browseId").try &.as_s?
            artist = byline.try &.["content"]?.try &.as_s?
            item = parse_item(entry, artist, artist_id)
          else
            item = parse_item(entry, author, ucid)
          end
          if item.is_a?(SearchVideo)
            videos << item
          elsif entry["videoRenderer"]? || entry["lockupViewModel"]?
            skipped += 1
          end
          next
        end

        video = card["videoCardRenderer"]? || card["gridMovieRenderer"]?
        next unless fields = video.try &.as_h?
        fields = fields.dup
        if byline = fields["bylineText"]?
          fields["shortBylineText"] = byline
        end
        item = parse_item(JSON::Any.new({"videoRenderer" => JSON::Any.new(fields)}), author, ucid)
        unless item.is_a?(SearchVideo)
          skipped += 1
          next
        end

        # Gaming cards combine the compact view count and upload date.
        if metadata = extract_text(fields["metadataText"]?)
          views, _, date = metadata.partition(" · ")
          if views.ends_with?(" views") || views.ends_with?(" view")
            item.views = short_text_to_number(views)
            item.views_known = true
          end
          if date.matches?(/\d+ (second|minute|hour|day|week|month|year)s? ago$/)
            item.published = decode_date(date)
          end
        end
        videos << item
      end
    end
    LOGGER.debug("Skipped #{skipped} unreadable video cards on topic #{ucid}") if skipped > 0
    if videos.empty? && !only_empty_shelves
      raise InfoException.new("Could not read videos from this topic page.")
    end
    videos.uniq!(&.id)
  end

  def fetch_related_channels(about_channel : AboutChannel, continuation : String? = nil) : {Array(SearchChannel), String?}
    if continuation.nil?
      # params is {"2:string":"channels"} encoded
      initial_data = YoutubeAPI.browse(browse_id: about_channel.ucid, params: "EghjaGFubmVscw%3D%3D")
    else
      initial_data = YoutubeAPI.browse(continuation)
    end

    items, continuation = extract_items(initial_data)

    return items.select(SearchChannel), continuation
  end
end
