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
  region : String? = nil,
  video_count : Int32 = 0

module Invidious::Channels::About
  extend self

  def get_about_info(ucid) : AboutChannel
    begin
      # Fetch channel information from channel home page
      initdata = YoutubeAPI.browse(browse_id: ucid, params: "")
    rescue
      raise InfoException.new("Could not get channel info.")
    end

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

    auto_generated = false
    # Check for special auto generated gaming channels
    if !initdata.has_key?("metadata")
      auto_generated = true
    end

    tags = [] of String
    tab_names = [] of String
    total_views = 0_i64
    joined = Time.unix(0)
    region : String? = nil
    video_count = 0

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
      if auto_generated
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
        author = initdata["metadata"]["channelMetadataRenderer"]["title"].as_s
        author_url = initdata["metadata"]["channelMetadataRenderer"]["channelUrl"].as_s
        author_thumbnail = initdata["metadata"]["channelMetadataRenderer"]["avatar"]["thumbnails"][0]["url"].as_s
        author_badge = initdata.dig?("header", "pageHeaderRenderer", "content", "pageHeaderViewModel", "title", "dynamicTextViewModel", "text", "attachmentRuns", 0, "element", "type", "imageType", "image", "sources", 0, "clientResource", "imageName")
          .try &.as_s
        # CHECK_CIRCLE_FILLED is used for normal channels and AUDIO_BADGE if used For
        # music/artist channels
        # TODO: Maybe separate verified author from verified artist?
        author_verified = author_badge.try { |badge| badge == "CHECK_CIRCLE_FILLED" || badge == "AUDIO_BADGE" } || false
        ucid = initdata["metadata"]["channelMetadataRenderer"]["externalId"].as_s

        # Raises a KeyError on failure.
        # TODO: Check if `c4TabbedHeaderRenderer` still exists on some channels.
        banners = initdata["header"]["c4TabbedHeaderRenderer"]?.try &.["banner"]?.try &.["thumbnails"]?
        banners ||= initdata.dig?("header", "pageHeaderRenderer", "content", "pageHeaderViewModel", "banner", "imageBannerViewModel", "image", "sources")
        banner = banners.try &.[-1]?.try &.["url"].as_s?

        # if banner.includes? "channels/c4/default_banner"
        #  banner = nil
        # end

        description_node = initdata["metadata"]["channelMetadataRenderer"]?.try &.["description"]?
        tags = initdata.dig?("microformat", "microformatDataRenderer", "tags").try &.as_a.map(&.as_s) || [] of String
      end

      is_family_friendly = initdata["microformat"]["microformatDataRenderer"]["familySafe"].as_bool
      channel_about_meta = nil

      if tabs_json = initdata["contents"]["twoColumnBrowseResultsRenderer"]["tabs"]?
        # Get the name of the tabs available on this channel
        tab_names = tabs_json.as_a.compact_map do |entry|
          name = entry.dig?("tabRenderer", "title").try &.as_s.downcase

          # This is a small fix to not add extra code on the HTML side
          # I.e, the URL for the "live" tab is .../streams, so use "streams"
          # everywhere for the sake of simplicity
          (name == "live") ? "streams" : name
        end

        # Get the currently active tab ("About")
        about_tab = extract_selected_tab(tabs_json)

        # Try to find the about metadata section
        channel_about_meta = about_tab.dig?(
          "content",
          "sectionListRenderer", "contents", 0,
          "itemSectionRenderer", "contents", 0,
          "channelAboutFullMetadataRenderer"
        )
      end

      if !channel_about_meta.nil?
        total_views = channel_about_meta.dig?("viewCountText", "simpleText").try &.as_s.gsub(/\D/, "").to_i64? || 0_i64
        region = channel_about_meta.dig?("country", "simpleText").try(&.as_s?)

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
      elsif about_vm = fetch_about_view_model(initdata)
        # YouTube removed the channel About tab (`channelAboutFullMetadataRenderer`)
        # and moved total views, join date, country, and exact video count into a
        # lazy-loaded About popup (`aboutChannelRenderer.metadata.aboutChannelViewModel`).
        view_count_text = about_vm["viewCountText"]?.try do |v|
          v.as_s? || v.dig?("simpleText").try(&.as_s?) || v.dig?("content").try(&.as_s?)
        end
        total_views = view_count_text.try(&.gsub(/\D/, "").to_i64?) || 0_i64

        video_count_text = about_vm["videoCountText"]?.try do |v|
          v.as_s? || v.dig?("simpleText").try(&.as_s?) || v.dig?("content").try(&.as_s?)
        end
        video_count = video_count_text.try(&.gsub(/\D/, "").to_i32?) || 0

        region = about_vm["country"]?.try(&.as_s?)

        joined_text = about_vm.dig?("joinedDateText", "content").try(&.as_s?) || extract_text(about_vm["joinedDateText"]?)
        if joined_text
          begin
            joined = Time.parse(joined_text, "Joined %b %-d, %Y", Time::Location.local)
          rescue Time::Format::Error
            joined = Time.unix(0)
          end
        end

        auto_generated ||= (
          about_vm.dig?("links", 0, "channelExternalLinkViewModel", "title", "content").try(&.as_s?) == "Auto-generated by YouTube"
        )
      end
    end

    allowed_regions = initdata
      .dig?("microformat", "microformatDataRenderer", "availableCountries")
      .try &.as_a.map(&.as_s) || [] of String

    description = !description_node.nil? ? description_node.as_s : ""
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

    sub_count = 0
    pronouns = nil

    if (metadata_rows = initdata.dig?("header", "pageHeaderRenderer", "content", "pageHeaderViewModel", "metadata", "contentMetadataViewModel", "metadataRows").try &.as_a?)
      metadata_rows.each do |row|
        parts = row.dig?("metadataParts").try &.as_a?
        next unless parts

        if sub_count == 0
          if subscribe_metadata_part = parts.find { |i| i.dig?("text", "content").try(&.as_s?).try(&.includes?("subscriber")) }
            sub_count = short_text_to_number(subscribe_metadata_part.dig("text", "content").as_s.split(" ")[0]).to_i32
          end
        end

        if video_count == 0
          if video_metadata_part = parts.find { |i| i.dig?("text", "content").try(&.as_s?).try(&.includes?("video")) }
            video_count = short_text_to_number(video_metadata_part.dig("text", "content").as_s.split(" ")[0].delete(',')).to_i32
          end
        end

        if pronouns.nil?
          if pronoun_metadata_part = parts.find { |i| i.dig?("tooltip").try(&.as_s?).try(&.includes?("Pronouns")) }
            pronouns = pronoun_metadata_part.dig("text", "content").as_s
          end
        end

        break if sub_count != 0 && video_count != 0 && !pronouns.nil?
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
      region: region,
      video_count: video_count,
    )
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

  private def extract_about_continuation(initdata) : String?
    page_header = initdata.dig?("header", "pageHeaderRenderer", "content", "pageHeaderViewModel")
    return unless page_header

    panel = page_header.dig?(
      "description", "descriptionPreviewViewModel",
      "rendererContext", "commandContext", "onTap", "innertubeCommand",
      "showEngagementPanelEndpoint", "engagementPanel", "engagementPanelSectionListRenderer"
    ) || page_header.dig?(
      "attribution", "attributionViewModel", "suffix", "commandRuns", 0,
      "onTap", "innertubeCommand",
      "showEngagementPanelEndpoint", "engagementPanel", "engagementPanelSectionListRenderer"
    )

    panel.try &.dig?(
      "content", "sectionListRenderer", "contents", 0,
      "itemSectionRenderer", "contents", 0,
      "continuationItemRenderer", "continuationEndpoint", "continuationCommand", "token"
    ).try(&.as_s?)
  end

  private def fetch_about_view_model(initdata) : JSON::Any?
    continuation = extract_about_continuation(initdata)
    return unless continuation

    about_data = begin
      YoutubeAPI.browse(continuation)
    rescue
      return
    end

    about_data["onResponseReceivedEndpoints"]?.try(&.as_a?).try do |endpoints|
      endpoints.each do |endpoint|
        items = endpoint.dig?("appendContinuationItemsAction", "continuationItems").try(&.as_a?)
        next unless items

        items.each do |item|
          if about_vm = item.dig?("aboutChannelRenderer", "metadata", "aboutChannelViewModel")
            return about_vm
          end
        end
      end
    end

    nil
  end
end
