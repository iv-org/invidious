struct PlaylistVideo
  include DB::Serializable

  property title : String
  property id : String
  property author : String
  property ucid : String
  property length_seconds : Int32
  property published : Time
  property plid : String
  property index : Int64
  property live_now : Bool

  def to_xml(xml : XML::Builder)
    xml.element("entry") do
      xml.element("id") { xml.text "yt:video:#{self.id}" }
      xml.element("yt:videoId") { xml.text self.id }
      xml.element("yt:channelId") { xml.text self.ucid }
      xml.element("title") { xml.text self.title }
      xml.element("link", rel: "alternate", href: "#{HOST_URL}/watch?v=#{self.id}")

      xml.element("author") do
        xml.element("name") { xml.text self.author }
        xml.element("uri") { xml.text "#{HOST_URL}/channel/#{self.ucid}" }
      end

      xml.element("content", type: "xhtml") do
        xml.element("div", xmlns: "http://www.w3.org/1999/xhtml") do
          xml.element("a", href: "#{HOST_URL}/watch?v=#{self.id}") do
            xml.element("img", src: "#{HOST_URL}/vi/#{self.id}/mqdefault.jpg")
          end
        end
      end

      xml.element("published") { xml.text self.published.to_s("%Y-%m-%dT%H:%M:%S%:z") }

      xml.element("media:group") do
        xml.element("media:title") { xml.text self.title }
        xml.element("media:thumbnail", url: "#{HOST_URL}/vi/#{self.id}/mqdefault.jpg",
          width: "320", height: "180")
      end
    end
  end

  def to_xml(_xml : Nil = nil)
    XML.build { |xml| to_xml(xml) }
  end

  def to_json(locale : String?, json : JSON::Builder)
    to_json(json)
  end

  def to_json(json : JSON::Builder, index : Int32? = nil)
    json.object do
      json.field "type", "video"

      json.field "title", self.title
      json.field "videoId", self.id

      json.field "author", self.author
      json.field "authorId", self.ucid
      json.field "authorUrl", "/channel/#{self.ucid}"

      json.field "videoThumbnails" do
        Invidious::JSONify::APIv1.thumbnails(json, self.id)
      end

      if index
        json.field "index", index
        json.field "indexId", self.index.to_u64.to_s(16).upcase
      else
        json.field "index", self.index
      end

      json.field "lengthSeconds", self.length_seconds
      json.field "liveNow", self.live_now
    end
  end

  def to_json(_json : Nil, index : Int32? = nil)
    JSON.build { |json| to_json(json, index: index) }
  end
end

struct Playlist
  include DB::Serializable

  property title : String
  property id : String
  property author : String
  property author_thumbnail : String
  property ucid : String
  property description : String
  property description_html : String
  property video_count : Int32
  property views : Int64
  property updated : Time
  property thumbnail : String?
  property subtitle : String?

  def to_json(offset, json : JSON::Builder, video_id : String? = nil)
    json.object do
      json.field "type", "playlist"
      json.field "title", self.title
      json.field "playlistId", self.id
      json.field "playlistThumbnail", self.thumbnail

      json.field "author", self.author
      json.field "authorId", self.ucid
      if !self.ucid.empty?
        json.field "authorUrl", "/channel/#{self.ucid}"
      else
        json.field "authorUrl", ""
      end
      json.field "subtitle", self.subtitle

      json.field "authorThumbnails" do
        json.array do
          qualities = {32, 48, 76, 100, 176, 512}

          qualities.each do |quality|
            json.object do
              json.field "url", self.author_thumbnail.not_nil!.gsub(/=\d+/, "=s#{quality}")
              json.field "width", quality
              json.field "height", quality
            end
          end
        end
      end

      json.field "description", Invidious::Descriptions.filter(self.description)
      json.field "descriptionHtml", Invidious::Descriptions.filter(self.description_html)
      json.field "videoCount", self.video_count

      json.field "viewCount", self.views
      json.field "updated", self.updated.to_unix
      json.field "isListed", self.privacy.public?

      json.field "videos" do
        json.array do
          videos = Invidious::Playlists::Playlists.get_playlist_videos(self, offset: offset, video_id: video_id)
          videos.each do |video|
            video.to_json(json)
          end
        end
      end
    end
  end

  def to_json(offset, _json : Nil = nil, video_id : String? = nil)
    JSON.build do |json|
      to_json(offset, json, video_id: video_id)
    end
  end

  def privacy
    PlaylistPrivacy::Public
  end
end

enum PlaylistPrivacy
  Public   = 0
  Unlisted = 1
  Private  = 2
end

struct InvidiousPlaylist
  include DB::Serializable

  property title : String
  property id : String
  property author : String
  property description : String = ""
  property video_count : Int32
  property created : Time
  property updated : Time

  @[DB::Field(converter: InvidiousPlaylist::PlaylistPrivacyConverter)]
  property privacy : PlaylistPrivacy = PlaylistPrivacy::Private
  property index : Array(Int64)

  @[DB::Field(ignore: true)]
  property thumbnail_id : String?

  # Restricted mode: when set, only videos from these channels are listed
  @[DB::Field(ignore: true)]
  property approved_channels : Array(String)? = nil

  # Restricted mode: the `index` values of the listed videos, in playlist
  # order (see `#restrict_to`)
  @[DB::Field(ignore: true)]
  property approved_index : Array(Int64)? = nil

  # Restricted mode: only list the videos of *channels*. *rows* are the
  # `index` values of their rows, in playlist order (the ordering of
  # `Database::PlaylistVideos.select` with the same channels). Offsets,
  # emitted indices and the video count are all in that filtered ordering.
  def restrict_to(channels : Array(String), rows : Array(Int64))
    @approved_channels = channels
    @approved_index = rows
    @video_count = rows.size
    # The thumbnail may have been picked among all the rows
    @thumbnail_id = nil
  end

  # Offset, in the listing, of the video whose `index` value is *index*
  def listing_offset(index : Int64?) : Int32?
    return nil if index.nil?
    return (@approved_index || self.index).index(index)
  end

  module PlaylistPrivacyConverter
    def self.from_rs(rs)
      return PlaylistPrivacy.parse(String.new(rs.read(Slice(UInt8))))
    end
  end

  def to_json(offset, json : JSON::Builder, video_id : String? = nil)
    json.object do
      json.field "type", "invidiousPlaylist"
      json.field "title", self.title
      json.field "playlistId", self.id

      json.field "author", self.author
      json.field "authorId", self.ucid
      json.field "authorUrl", nil
      json.field "authorThumbnails", [] of String

      json.field "description", Invidious::Helpers.html_to_content(self.description_html)
      json.field "descriptionHtml", self.description_html
      json.field "videoCount", self.video_count

      json.field "viewCount", self.views
      json.field "updated", self.updated.to_unix
      json.field "isListed", self.privacy.public?

      json.field "videos" do
        json.array do
          if (!offset || offset == 0) && !video_id.nil?
            index = Invidious::Database::PlaylistVideos.select_index(self.id, video_id)
            offset = self.listing_offset(index) || 0
          end

          videos = Invidious::Playlists::Playlists.get_playlist_videos(self, offset: offset, video_id: video_id)
          videos.each_with_index do |video, idx|
            video.to_json(json, offset + idx)
          end
        end
      end
    end
  end

  def to_json(offset, _json : Nil = nil, video_id : String? = nil)
    JSON.build do |json|
      to_json(offset, json, video_id: video_id)
    end
  end

  def thumbnail
    thumbnail do |channels|
      if channels
        Invidious::Database::PlaylistVideos.select_one_id(self.id, self.index, channels)
      else
        Invidious::Database::PlaylistVideos.select_one_id(self.id, self.index)
      end
    end
  end

  # :ditto:
  #
  # The block returns the ID of the first video of the playlist, only
  # among the videos of the given channels when they aren't `nil`
  # (restricted mode, see `#restrict_to`).
  def thumbnail(& : Array(String)? -> String?)
    # TODO: Get playlist thumbnail from playlist data rather than first video
    @thumbnail_id ||= begin
      # Restricted mode: no lookup when no video is approved
      (yield @approved_channels unless @approved_index.try &.empty?) || "-----------"
    end
    "/vi/#{@thumbnail_id}/mqdefault.jpg"
  end

  def author_thumbnail
    nil
  end

  def ucid
    nil
  end

  def views
    0_i64
  end

  def description_html
    HTML.escape(self.description)
  end
end

module Invidious::Playlists::Playlists
  extend self

  enum AddVideoCheck
    Ok
    # The video is already in the playlist: adding it again is a no-op
    Duplicate
    # The playlist has `CONFIG.playlist_length_limit` videos
    Full
  end

  # Checks whether a video can be added to a playlist of *size* videos,
  # once the requester is known to own the playlist. The block tells
  # whether the video is already in the playlist: that is checked first, so
  # that adding a video that is already there is reported as a duplicate
  # even when the playlist is full.
  def add_video_check(size : Int, limit : Int, & : -> Bool) : AddVideoCheck
    return AddVideoCheck::Duplicate if yield
    return AddVideoCheck::Full if size >= limit
    return AddVideoCheck::Ok
  end

  def create_playlist(title, privacy, user)
    plid = "IVPL#{Random::Secure.urlsafe_base64(24)[0, 31]}"

    playlist = InvidiousPlaylist.new({
      title:       title.byte_slice(0, 150),
      id:          plid,
      author:      user.email,
      description: "", # Max 5000 characters
      video_count: 0,
      created:     Time.utc,
      updated:     Time.utc,
      privacy:     privacy,
      index:       [] of Int64,
    })

    Invidious::Database::Playlists.insert(playlist)

    return playlist
  end

  def subscribe_playlist(user, playlist)
    playlist = InvidiousPlaylist.new({
      title:       playlist.title[..150],
      id:          playlist.id,
      author:      user.email,
      description: "", # Max 5000 characters
      video_count: playlist.video_count,
      created:     Time.utc,
      updated:     playlist.updated,
      privacy:     PlaylistPrivacy::Private,
      index:       [] of Int64,
    })

    Invidious::Database::Playlists.insert(playlist)

    return playlist
  end

  def produce_playlist_continuation(id, index)
    if id.starts_with? "UC"
      id = "UU" + id.lchop("UC")
    end
    plid = "VL" + id

    # Emulate a "request counter" increment, to make perfectly valid
    # ctokens, even if at the time of writing, it's ignored by youtube.
    request_count = (index / 100).to_i64 || 1_i64

    data = {"1:varint" => index.to_i64}
      .try { |i| Protodec::Any.cast_json(i) }
      .try { |i| Protodec::Any.from_json(i) }
      .try { |i| Base64.urlsafe_encode(i, padding: false) }

    object = {
      "80226972:embedded" => {
        "2:string" => plid,
        "3:base64" => {
          "1:varint"     => request_count,
          "15:string"    => "PT:#{data}",
          "104:embedded" => {"1:0:varint" => 0_i64},
        },
        "35:string" => id,
      },
    }

    continuation = object.try { |i| Protodec::Any.cast_json(i) }
      .try { |i| Protodec::Any.from_json(i) }
      .try { |i| Base64.urlsafe_encode(i) }
      .try { |i| URI.encode_www_form(i) }

    return continuation
  end

  def get_playlist(plid : String)
    if plid.starts_with? "IV"
      if playlist = Invidious::Database::Playlists.select(id: plid)
        return playlist
      else
        raise NotFoundException.new("Playlist does not exist.")
      end
    else
      return fetch_playlist(plid)
    end
  end

  def fetch_playlist(plid : String)
    if plid.starts_with? "UC"
      plid = "UU#{plid.lchop("UC")}"
    end

    initial_data = YoutubeAPI.browse("VL" + plid, params: "")

    playlist_sidebar_renderer = initial_data.dig?("sidebar", "playlistSidebarRenderer", "items")
    header_renderer = initial_data.dig?("header", "playlistHeaderRenderer")

    if playlist_sidebar_renderer.nil? && header_renderer.nil?
      raise InfoException.new("Could not extract playlist data.")
    end

    views = 0_i64
    updated = Time.utc
    video_count = 0

    subtitle = extract_text(header_renderer.try &.["subtitle"]?)

    # Stats use the same format in both the sidebar and the header renderers
    stats_source = playlist_sidebar_renderer.try(&.dig?(0, "playlistSidebarPrimaryInfoRenderer", "stats")) ||
                   header_renderer.try(&.["stats"]?)

    stats_source.try &.as_a.each do |stat|
      text = stat["runs"]?.try &.as_a.map(&.["text"].as_s).join("") || stat["simpleText"]?.try &.as_s
      next if !text

      if text.includes? "video"
        video_count = text.gsub(/\D/, "").to_i? || 0
      elsif text.includes? "episode"
        video_count = text.gsub(/\D/, "").to_i? || 0
      elsif text.includes? "view"
        views = text.gsub(/\D/, "").to_i64? || 0_i64
      elsif !text.includes? "Pay to watch"
        updated = decode_date(text.lchop("Last updated on ").lchop("Updated "))
      end
    end

    if playlist_sidebar_renderer
      playlist_info = playlist_sidebar_renderer.dig?(0, "playlistSidebarPrimaryInfoRenderer")
      raise InfoException.new("Could not extract playlist info") if !playlist_info

      title = playlist_info.dig?("title", "runs", 0, "text").try &.as_s || ""

      desc_item = playlist_info["description"]?

      description_txt = desc_item.try &.["runs"]?.try &.as_a
        .map(&.["text"].as_s).join("") || desc_item.try &.["simpleText"]?.try &.as_s || ""

      description_html = desc_item.try &.["runs"]?.try &.as_a
        .try { |run| content_to_comment_html(run).try &.to_s } || "<p></p>"

      thumbnail = playlist_info.dig?(
        "thumbnailRenderer", "playlistVideoThumbnailRenderer",
        "thumbnail", "thumbnails", 0, "url"
      ).try &.as_s || playlist_info.dig?(
        "thumbnailRenderer", "playlistCustomThumbnailRenderer",
        "thumbnail", "thumbnails", 0, "url"
      ).try &.as_s

      if playlist_sidebar_renderer.size < 2
        author = ""
        author_thumbnail = ""
        ucid = ""
      else
        author_info = playlist_sidebar_renderer[1].dig?(
          "playlistSidebarSecondaryInfoRenderer", "videoOwner", "videoOwnerRenderer"
        )

        raise InfoException.new("Could not extract author info") if !author_info

        author = author_info.dig?("title", "runs", 0, "text").try &.as_s || ""
        author_thumbnail = author_info.dig?("thumbnail", "thumbnails", 0, "url").try &.as_s || ""
        ucid = author_info.dig?("title", "runs", 0, "navigationEndpoint", "browseEndpoint", "browseId").try &.as_s || ""
      end
    else
      # The sidebar is absent: fall back to playlistHeaderRenderer
      hr = header_renderer.not_nil!

      title = extract_text(hr["title"]?) || ""

      desc_item = hr["descriptionText"]? || hr["description"]?
      description_txt = desc_item.try &.["runs"]?.try &.as_a
        .map(&.["text"].as_s).join("") || desc_item.try &.["simpleText"]?.try &.as_s || ""
      description_html = desc_item.try &.["runs"]?.try &.as_a
        .try { |run| content_to_comment_html(run).try &.to_s } || "<p></p>"

      thumbnail = hr.dig?("thumbnail", "thumbnails", 0, "url").try &.as_s

      owner_run = hr.dig?("ownerText", "runs", 0)
      author = owner_run.try &.["text"]?.try &.as_s || ""
      ucid = owner_run.try &.dig?("navigationEndpoint", "browseEndpoint", "browseId").try &.as_s || ""
      author_thumbnail = hr.dig?("channelAvatar", "decoratedAvatarViewModel", "avatar",
        "avatarViewModel", "image", "sources", 0, "url").try &.as_s ||
                         hr.dig?("avatar", "thumbnails", 0, "url").try &.as_s || ""
    end

    return Playlist.new({
      title:            title,
      id:               plid,
      author:           author,
      author_thumbnail: author_thumbnail,
      ucid:             ucid,
      description:      description_txt,
      description_html: description_html,
      video_count:      video_count,
      views:            views,
      updated:          updated,
      thumbnail:        thumbnail,
      subtitle:         subtitle,
    })
  end

  def get_playlist_videos(playlist : InvidiousPlaylist | Playlist, offset : Int32, video_id = nil)
    # Show empty playlist if requested page is out of range
    # (e.g, when a new playlist has been created, offset will be negative)
    if offset >= playlist.video_count || offset < 0
      return [] of PlaylistVideo
    end

    if playlist.is_a? InvidiousPlaylist
      Invidious::Database::PlaylistVideos.select(playlist.id, playlist.index, offset, limit: 100, ucids: playlist.approved_channels)
    else
      if video_id
        initial_data = YoutubeAPI.next({
          "videoId"    => video_id,
          "playlistId" => playlist.id,
        })
        offset = initial_data.dig?("contents", "twoColumnWatchNextResults", "playlist", "playlist", "currentIndex").try &.as_i || offset
      end

      videos = [] of PlaylistVideo | ProblematicTimelineItem

      until videos.size >= 200 || videos.size == playlist.video_count || offset >= playlist.video_count
        # 100 videos per request
        ctoken = produce_playlist_continuation(playlist.id, offset)
        initial_data = YoutubeAPI.browse(ctoken)
        videos += extract_playlist_videos(playlist.id, initial_data)

        offset += 100
      end

      return videos
    end
  end

  # TODO (2026-06-24): Migrate this function to use parsers instead, as it uses,
  # the same LockupViewModel used in Channel videos and Youtube playlists that
  # appears on searches (Invidious /search endpoint).
  # Related to https://github.com/iv-org/invidious/pull/5736
  def extract_playlist_videos(playlist_id : String, initial_data : Hash(String, JSON::Any))
    videos = [] of PlaylistVideo | ProblematicTimelineItem

    if initial_data["contents"]?
      tabs = initial_data["contents"]["twoColumnBrowseResultsRenderer"]["tabs"]
      tabs_renderer = tabs.as_a.select(&.["tabRenderer"]["selected"]?.try &.as_bool)[0]["tabRenderer"]

      # Watch out the two versions, with and without "s"
      if tabs_renderer["contents"]? || tabs_renderer["content"]?
        # Initial playlist data
        tabs_contents = tabs_renderer.["contents"]? || tabs_renderer.["content"]

        list_renderer = tabs_contents.["sectionListRenderer"]["contents"][0]
        contents = list_renderer.["itemSectionRenderer"]["contents"].as_a
      else
        # Continuation data
        contents = initial_data["onResponseReceivedActions"][0]?
          .try &.["appendContinuationItemsAction"]["continuationItems"].as_a
      end
    else
      contents = initial_data["response"]?.try &.["continuationContents"]["playlistVideoListContinuation"]["contents"].as_a
    end

    contents.try &.each do |item|
      if i = item["lockupViewModel"]?
        thumbnail_view_model = i.dig?(
          "contentImage", "thumbnailViewModel"
        )

        watch_endpoint = i.dig?("rendererContext", "commandContext", "onTap", "innertubeCommand", "watchEndpoint")
        video_id = watch_endpoint.try &.["videoId"]?.try &.as_s
        plid = watch_endpoint.try &.["playlistId"]?.try &.as_s || playlist_id
        index = watch_endpoint.try &.["index"]?.try &.as_i64

        metadata = i["metadata"]?
        lockup_metadata_view_model = metadata.try &.dig?("lockupMetadataViewModel")
        title = lockup_metadata_view_model.try &.dig?("title", "content").try &.as_s
        lockup_metadata = lockup_metadata_view_model.try &.dig?("metadata")
        metadata_rows = lockup_metadata.try &.dig?("contentMetadataViewModel", "metadataRows").try &.as_a

        # Find the metadataParts with commandRuns inside, which contains author
        # information.
        metadata_parts = metadata_rows.try &.find do |row|
          parts = row["metadataParts"]?.try &.as_a
          parts && parts.any? { |item2| item2.dig?("text", "commandRuns").try &.as_a }
        end.try &.["metadataParts"].as_a

        if author_info = metadata_parts.try &.find(&.dig?("text", "commandRuns"))
             .try &.["text"]
          author = author_info["content"].as_s
          ucid = author_info.dig?("commandRuns", 0, "onTap", "innertubeCommand", "browseEndpoint", "browseId")
            .try &.as_s
        end

        length = thumbnail_view_model.try &.dig?("overlays", 0, "thumbnailBottomOverlayViewModel", "badges", 0, "thumbnailBadgeViewModel", "text").try &.as_s
        length_seconds = decode_length_seconds(length) if length

        live = false

        if !length_seconds
          live = true
          length_seconds = 0
        end

        videos << PlaylistVideo.new({
          title:          title || "",
          id:             video_id || "",
          author:         author || "",
          ucid:           ucid || "",
          length_seconds: length_seconds,
          published:      Time.utc,
          plid:           plid,
          live_now:       live,
          index:          index || -1_i64,
        })
      end
    rescue ex
      videos << ProblematicTimelineItem.new(parse_exception: ex)
    end

    return videos
  end

  def template_playlist(playlist, listen)
    html = <<-END_HTML
      <h3>
        <a href="/playlist?list=#{playlist["playlistId"]}">
          #{playlist["title"]}
        </a>
      </h3>
      <div class="pure-menu pure-menu-scrollable playlist-restricted">
        <ol class="pure-menu-list">
      END_HTML

    playlist["videos"].as_a.each do |video|
      html += <<-END_HTML
        <li class="pure-menu-item" id="#{video["videoId"]}">
          <a href="/watch?v=#{video["videoId"]}&list=#{playlist["playlistId"]}&index=#{video["index"]}#{listen ? "&listen=1" : ""}">
            <div class="thumbnail">
                <img loading="lazy" class="thumbnail" src="/vi/#{video["videoId"]}/mqdefault.jpg" alt="" />
                <p class="length">#{recode_length_seconds(video["lengthSeconds"].as_i)}</p>
            </div>
            <p style="width:100%">#{video["title"]}</p>
            <p>
              <b style="width:100%">#{video["author"]}</b>
            </p>
          </a>
        </li>
        END_HTML
    end

    html += <<-END_HTML
        </ol>
      </div>
      <hr>
      END_HTML

    html
  end
end
