# Restricted ("family") mode.
#
# Restricted mode is an explicit opt-in (`restricted_mode.enabled: true`,
# see `config/config.example.yml`). Disabling pages with `pages_enabled`
# never enables it.
#
# While it is active, every requester that is not an instance administrator
# (anonymous visitors, API clients and ordinary accounts such as a child's
# account) can only browse, search and watch channels that have been
# approved by an administrator. The approved set is the configured
# `restricted_mode.allowed_channels`, plus (only when
# `restricted_mode.admin_subscriptions` is explicitly set to true) the
# subscriptions of the accounts listed in `admins`. It is always computed server side: nothing a
# non-administrator sends can widen it.
#
# Every route has an explicit policy (see `.classify`), keyed on the route
# pattern Kemal matched. Routes without a policy are refused, so a route
# added later is closed until someone decides how it should be checked.
#
# Restricted mode is an application level control. It does not filter the
# network: it can't prevent access to YouTube or to other instances, and
# media proxies that are not tied to a video ID (already signed
# /videoplayback URLs, HLS manifests, avatars and other images) pass
# through. Video thumbnails and storyboards are checked.
module Invidious::RestrictedMode
  extend self

  # Channel tabs that only list content that can not be attributed to the
  # channel itself (third party playlists, featured channels, ...).
  BLOCKED_CHANNEL_TABS = {"playlists", "podcasts", "releases", "courses", "shows", "channels"}

  # Video related API endpoints (`/api/v1/<name>/:id`)
  VIDEO_API_ENDPOINTS = {"videos", "storyboards", "captions", "annotations", "comments", "clips", "transcripts"}

  DENIED_MESSAGE = "restricted_mode_denied"

  enum Kind
    Deny
    Video
    Channel
    Playlist
  end

  record Target, kind : Kind, id : String = ""

  # Minimal, framework independent view of an HTTP request, so the
  # classification logic can be unit tested.
  #
  # *method* and *route* are the HTTP method and the pattern of the route
  # matched by Kemal (e.g. `GET`, `/channel/:ucid/:tab`), *params* the URL
  # parameters extracted from the path.
  record RequestView,
    method : String,
    route : String,
    path : String,
    params : Hash(String, String) = {} of String => String,
    query : URI::Params = URI::Params.new,
    body : URI::Params = URI::Params.new,
    json_video_id : String? = nil,
    raw_query : String = "",
    raw_body : String = "",
    content_type : String? = nil

  # Approved channels, as seen by the current requester
  class Approval
    getter channels : Set(String)

    def initialize(@channels : Set(String))
    end

    def channel?(ucid : String?) : Bool
      return false if ucid.nil? || ucid.empty?
      return @channels.includes?(ucid)
    end
  end

  def active?(config : Config = CONFIG) : Bool
    return config.restricted_mode.enabled
  end

  def use_admin_subscriptions?(config : Config = CONFIG) : Bool
    return config.restricted_mode.admin_subscriptions
  end

  # Approved channels: the configured allowlist plus, when enabled, the
  # given subscriptions of the administrators.
  def approved_channels(config : Config, admin_subscriptions : Array(String)) : Set(String)
    channels = config.restricted_mode.allowed_channels.to_set
    channels.concat(admin_subscriptions) if use_admin_subscriptions?(config)
    return channels
  end

  # The local search only reads the videos stored for the channels that
  # RefreshChannelsJob refreshes, i.e. the channels of the `channels` table.
  # Allowed channels nobody is subscribed to aren't in it: add them, so
  # their videos are fetched and can be searched.
  def register_allowed_channels(config : Config = CONFIG) : Int64
    return 0_i64 if !active?(config)
    return Invidious::Database::Channels.insert_missing(config.restricted_mode.allowed_channels)
  end

  # Account emails are stored lowercase (see Routes::Login), `admins` is
  # matched without regard to case.
  def admin?(user : Invidious::User?, config : Config = CONFIG) : Bool
    return false if user.nil?
    return admin_email?(user.email, config)
  end

  def admin_email?(email : String, config : Config = CONFIG) : Bool
    return admin_emails(config).includes?(email.downcase)
  end

  # The `admins` emails, lowercase
  def admin_emails(config : Config = CONFIG) : Array(String)
    return config.admins.map(&.downcase).uniq!
  end

  # Routes that are allowed as-is: they don't return YouTube content, only
  # return the requester's own data, only redirect to a route that is
  # checked, or their output is filtered by the route handler.
  ALLOWED_ROUTES = Set{
    "GET /", "GET /privacy", "GET /licenses",
    "GET /login", "POST /login", "POST /signout",
    "GET /preferences", "POST /preferences", "GET /toggle_theme", "GET /data_control",
    "GET /change_password", "POST /change_password",
    "GET /delete_account", "POST /delete_account",
    "GET /clear_watch_history", "POST /clear_watch_history",
    "GET /authorize_token", "POST /authorize_token",
    "GET /token_manager", "POST /token_ajax",
    "GET /subscription_manager", "GET /modify_notifications",
    "GET /create_playlist", "POST /create_playlist",
    "GET /delete_playlist", "POST /delete_playlist",
    "GET /edit_playlist", "POST /edit_playlist",
    # Filtered: no YouTube search for restricted requesters
    "GET /add_playlist_items",
    "GET /view_all_playlists", "GET /feed/playlists",
    # Filtered by the route handlers
    "GET /feed/subscriptions", "GET /feed/private",
    "GET /feed/history", "POST /watch_ajax",
    # PubSubHubbub callbacks (signed, used to update subscriptions)
    "GET /feed/webhook/:token", "POST /feed/webhook/:token",
    # Redirect to /feed/channel/:ucid or /feed/playlist/:plid
    "GET /feeds/videos.xml",
    # Local search of the approved channels (see Routes::Search)
    "GET /opensearch.xml", "GET /search", "POST /search", "GET /results",
    # Resolve a name to a channel or video and redirect to the checked route
    "GET /channel/:ucid/live", "GET /user/:user/live", "GET /c/:user/live",
    "GET /channel/:ucid/*", "GET /clip/:clip",
    "GET /c/:user", "GET /c/:user/:tab", "GET /user/:user", "GET /user/:user/:tab",
    "GET /:user/:tab", "GET /@:user", "GET /@:user/:tab",
    "GET /attribution_link", "GET /attribution_link/:tab",
    "GET /profile", "GET /profile/*",
    # Media proxies of URLs that are already signed (see the module docs)
    "GET /videoplayback", "GET /videoplayback/*",
    "OPTIONS /videoplayback", "OPTIONS /videoplayback/*",
    "GET /api/manifest/dash/id/videoplayback", "GET /api/manifest/dash/id/videoplayback/*",
    "OPTIONS /api/manifest/dash/id/videoplayback", "OPTIONS /api/manifest/dash/id/videoplayback/*",
    "GET /api/manifest/hls_playlist/*", "GET /api/manifest/hls_variant/*",
    "GET /ggpht/:id", "GET /ggpht/ytc/:id",
    # CORS preflight only, no content
    "OPTIONS /sb/:authority/:id/:storyboard/:index",
    "GET /s_p/:id/:name", "GET /yts/img/:name",
    "GET /pl_c/:id/:name", "GET /tvfilm_banner/:id/:name",
    # API: the requester's own data, or filtered by the route handlers
    "GET /api/v1/stats",
    "GET /api/v1/auth/preferences", "POST /api/v1/auth/preferences",
    "GET /api/v1/auth/export/invidious",
    "GET /api/v1/auth/history", "POST /api/v1/auth/history/:id",
    "DELETE /api/v1/auth/history/:id", "DELETE /api/v1/auth/history",
    "GET /api/v1/auth/feed",
    "GET /api/v1/auth/subscriptions", "DELETE /api/v1/auth/subscriptions/:ucid",
    "GET /api/v1/auth/playlists", "POST /api/v1/auth/playlists",
    "PATCH /api/v1/auth/playlists/:plid", "DELETE /api/v1/auth/playlists/:plid",
    "DELETE /api/v1/auth/playlists/:plid/videos/:index",
    "GET /api/v1/auth/tokens", "POST /api/v1/auth/tokens/register", "POST /api/v1/auth/tokens/unregister",
  }

  # Routes that are always refused: their content can't be tied to an
  # approved channel, they search or list YouTube's catalog, they import
  # data, or they lead to another instance.
  DENIED_ROUTES = Set{
    "GET /feed/popular", "GET /feed/trending",
    "GET /api/v1/popular", "GET /api/v1/trending",
    "GET /api/v1/search", "GET /api/v1/search/suggestions",
    "GET /api/v1/hashtag/:hashtag", "GET /hashtag/:hashtag",
    "GET /api/v1/resolveurl", "GET /redirect",
    "GET /show/:id", "GET /mix", "GET /api/v1/mixes/:rdid", "GET /watch_videos",
    "GET /subscribe_playlist",
    "GET /api/v1/auth/notifications", "POST /api/v1/auth/notifications",
    "POST /api/v1/auth/import/invidious", "POST /data_control",
  }

  # Returns the list of things that must be approved for the request to be
  # served. An empty list means that the request is allowed as-is, and nil
  # that the route has no policy (the request must be refused).
  def classify(req : RequestView) : Array(Target)?
    method = req.method == "HEAD" ? "GET" : req.method
    key = "#{method} #{req.route}"
    params = req.params
    query = req.query

    return [] of Target if ALLOWED_ROUTES.includes?(key)
    return [Target.new(Kind::Deny)] if DENIED_ROUTES.includes?(key)

    targets = [] of Target

    case key
    when "GET /watch"
      if id = query["v"]?
        targets << Target.new(Kind::Video, id)
      end
      add_playlist(targets, query["list"]?)
    when "GET /watch/:id", "GET /live/:id", "GET /shorts/:id",
         "GET /w/:id", "GET /v/:id", "GET /e/:id"
      targets << Target.new(Kind::Video, params["id"]? || "")
    when "GET /embed/"
      if id = query["v"]?
        targets << Target.new(Kind::Video, id)
      end
      add_playlist(targets, query["list"]?)
    when "GET /embed/:id"
      id = params["id"]? || ""
      targets << Target.new(Kind::Video, id) if id != "videoseries"
      add_playlist(targets, query["list"]?)
      query["playlist"]?.try &.split(',').each do |video_id|
        targets << Target.new(Kind::Video, video_id)
      end
    when "GET /latest_version"
      targets << Target.new(Kind::Video, query["id"]? || "")
    when "POST /download"
      targets << Target.new(Kind::Video, req.body["id"]? || "")
    when "GET /api/manifest/dash/id/:id", "GET /vi/:id/:name", "GET /sb/:authority/:id/:storyboard/:index"
      targets << Target.new(Kind::Video, params["id"]? || "")
    when "GET /api/v1/videos/:id", "GET /api/v1/storyboards/:id", "GET /api/v1/captions/:id",
         "GET /api/v1/annotations/:id", "GET /api/v1/comments/:id", "GET /api/v1/clips/:id",
         "GET /api/v1/transcripts/:id"
      targets << Target.new(Kind::Video, params["id"]? || "")
    when "GET /companion/*", "POST /companion/*", "OPTIONS /companion/*"
      classify_companion(targets, method, req)
    when "GET /channel/:ucid", "GET /channel/:ucid/home", "GET /channel/:ucid/videos",
         "GET /channel/:ucid/shorts", "GET /channel/:ucid/streams", "GET /channel/:ucid/community",
         "GET /channel/:ucid/posts", "GET /channel/:ucid/about",
         "GET /channel/:ucid/podcasts", "GET /channel/:ucid/releases", "GET /channel/:ucid/courses",
         "GET /channel/:ucid/shows", "GET /channel/:ucid/playlists", "GET /channel/:ucid/channels"
      classify_channel(targets, params["ucid"]?, req.route.split('/')[3]?)
    when .starts_with?("GET /api/v1/channels/:ucid")
      if req.route == "/api/v1/channels/:ucid/comments" || req.route == "/api/v1/channels/:ucid"
        classify_channel(targets, params["ucid"]?, nil)
      else
        classify_channel(targets, params["ucid"]?, req.route.split('/')[5]?)
      end
    when "GET /api/v1/channels/comments/:ucid", "GET /feed/channel/:ucid"
      targets << Target.new(Kind::Channel, params["ucid"]? || "")
    when "GET /post/:id", "GET /api/v1/post/:id", "GET /api/v1/post/:id/comments"
      targets << Target.new(Kind::Channel, query["ucid"]? || "")
    when "GET /playlist"
      add_playlist(targets, query["list"]? || "")
    when "GET /feed/playlist/:plid", "GET /api/v1/playlists/:plid", "GET /api/v1/auth/playlists/:plid"
      add_playlist(targets, params["plid"]? || "")
    when "POST /api/v1/auth/playlists/:plid/videos"
      targets << Target.new(Kind::Video, req.json_video_id || "")
    when "POST /playlist_ajax"
      if query["action"]? == "add_video"
        targets << Target.new(Kind::Video, query["video_id"]? || "")
      end
    when "POST /subscription_ajax"
      if query["action"]? == "create_subscription_to_channel"
        targets << Target.new(Kind::Channel, query["c"]? || "")
      end
    when "POST /api/v1/auth/subscriptions/:ucid"
      targets << Target.new(Kind::Channel, params["ucid"]? || "")
    else
      return nil
    end

    check_continuation(targets, key, req)
    return targets
  end

  # -------------------
  #  Continuation tokens
  # -------------------

  # Routes that send the `continuation` parameter to YouTube as a browse
  # request (`Channel::Tabs`): the token must be a browse request of the
  # channel of the path, for the tab the route lists. The value is the field
  # of the tab message in the `params` of the request, as built by
  # `Channel::Tabs.make_initial_*_ctoken` (videos: 15, shorts: 10, live
  # streams: 14).
  #
  # The home and videos pages of auto-generated channels send it to
  # `Channels::Playlists.fetch_channel_playlists` instead: those tokens come
  # from YouTube and their shape can't be derived from the code, so they
  # are refused (no "load more" there for restricted requesters).
  CHANNEL_BROWSE_CONTINUATION_TABS = {
    "GET /channel/:ucid"                 => 15_i64,
    "GET /channel/:ucid/home"            => 15_i64,
    "GET /channel/:ucid/videos"          => 15_i64,
    "GET /channel/:ucid/shorts"          => 10_i64,
    "GET /channel/:ucid/streams"         => 14_i64,
    "GET /api/v1/channels/:ucid/videos"  => 15_i64,
    "GET /api/v1/channels/:ucid/shorts"  => 10_i64,
    "GET /api/v1/channels/:ucid/streams" => 14_i64,
  }

  # Routes that send the `continuation` parameter as the `params` of a
  # browse request of the channel of the path
  # (`Channels::Community.fetch_channel_community`). The cursor is opaque
  # YouTube data (see `Channels::Community.extract_channel_community_cursor`)
  # that can name any post: it is refused for restricted requesters, like
  # the continuations of post comments.
  CHANNEL_CURSOR_CONTINUATION_ROUTES = Set{
    "GET /channel/:ucid/community", "GET /channel/:ucid/posts",
    "GET /api/v1/channels/:ucid/community", "GET /api/v1/channels/:ucid/posts",
  }

  # Routes that send the `continuation` parameter to YouTube's `next`
  # endpoint (`Comments.fetch_youtube`): the token must be bound to the
  # video of the path.
  VIDEO_COMMENTS_CONTINUATION_ROUTES = Set{"GET /api/v1/comments/:id"}

  # Routes with a channel target whose handler doesn't read the
  # `continuation` parameter, or only redirects (with it) to a route that
  # checks it.
  CONTINUATION_UNUSED_ROUTES = Set{
    "GET /api/v1/channels/:ucid", "GET /api/v1/channels/:ucid/latest",
    "GET /api/v1/channels/:ucid/search", "GET /channel/:ucid/about",
    "GET /api/v1/channels/comments/:ucid", "GET /api/v1/channels/:ucid/comments",
    "GET /feed/channel/:ucid", "GET /post/:id", "GET /api/v1/post/:id",
    "POST /subscription_ajax", "POST /api/v1/auth/subscriptions/:ucid",
  }

  # Longest continuation token checked (YouTube's are a few hundred bytes)
  MAX_CONTINUATION_SIZE = 8192

  # The `continuation` parameter is an opaque YouTube token that is sent as
  # is to YouTube: it could lead to the content of any channel or video.
  # For a restricted requester it is only accepted when it is bound to the
  # approved channel or video of the path, see the `*_continuation_bound?`
  # methods. Any other route with a channel target that isn't known to
  # ignore it refuses it (fail closed).
  private def check_continuation(targets : Array(Target), key : String, req : RequestView)
    return if !req.query.has_key?("continuation")

    values = req.query.fetch_all("continuation")
    token = values.size == 1 ? values[0] : nil

    bound =
      if tab = CHANNEL_BROWSE_CONTINUATION_TABS[key]?
        token && channel_continuation_bound?(token, req.params["ucid"]? || "", tab)
      elsif CHANNEL_CURSOR_CONTINUATION_ROUTES.includes?(key)
        false
      elsif VIDEO_COMMENTS_CONTINUATION_ROUTES.includes?(key)
        token && comments_continuation_bound?(token, req.params["id"]? || "")
      elsif key == "GET /api/v1/post/:id/comments"
        # Opaque browse token, see Routes::API::V1::Channels.post_comments
        false
      elsif CONTINUATION_UNUSED_ROUTES.includes?(key)
        true
      else
        !targets.any?(&.kind.channel?)
      end

    targets << Target.new(Kind::Deny) if !bound
  end

  # Field of the continuation of a browse request (`BrowseEndpoint`): the
  # browse ID (2), params (3) and a client side identifier (35).
  BROWSE_CONTINUATION_FIELD  = 80226972_i64
  BROWSE_CONTINUATION_FIELDS = {2_i64, 3_i64, 35_i64}

  CHANNEL_ID_REGEX = /UC[A-Za-z0-9_-]{22}/

  # A channel ID that isn't part of a longer word (e.g. of base64 text)
  STANDALONE_CHANNEL_ID_REGEX = /(?<![A-Za-z0-9_-])UC[A-Za-z0-9_-]{22}(?![A-Za-z0-9_-])/

  VIDEO_ID_REGEX = /\A[A-Za-z0-9_-]{11}\z/

  # Tab part of the client side identifier of a browse request (`videos102`)
  BROWSE_FEED_SUFFIX_REGEX = /\A[a-z0-9]{0,16}\z/

  # Whether *token* is the continuation of the tab *tab* (see
  # `CHANNEL_BROWSE_CONTINUATION_TABS`) of the channel *ucid*: a single
  # browse request, whose browse ID (given once) is *ucid*, whose params
  # (given once) are exactly `{110: {3: {<tab>: message}}}` like the ones
  # built by `Channel::Tabs`, without unknown fields, and that doesn't
  # mention any other channel.
  def channel_continuation_bound?(token : String, ucid : String, tab : Int64) : Bool
    return false if !CHANNEL_ID_REGEX.matches?(ucid)
    return false if (bytes = decode_token(token)).nil?
    return false if (top = parse_protobuf(bytes)).nil?
    return false if top.size != 1 || top[0].number != BROWSE_CONTINUATION_FIELD || !top[0].wire_type.length_delimited?
    return false if (browse = parse_protobuf(top[0].data)).nil?
    return false if !browse.all? { |field| field.wire_type.length_delimited? && BROWSE_CONTINUATION_FIELDS.includes?(field.number) }

    browse_ids = browse.select { |field| field.number == 2 }
    return false if browse_ids.size != 1 || String.new(browse_ids[0].data) != ucid

    # Client side identifier ("browse-feed<channel ID><tab>"): same channel,
    # and a suffix too short to hide anything
    identifiers = browse.select { |field| field.number == 35 }
    return false if identifiers.size > 1
    identifiers.each do |field|
      text = String.new(field.data)
      return false if !text.valid_encoding? || !text.starts_with?("browse-feed#{ucid}")
      return false if !BROWSE_FEED_SUFFIX_REGEX.matches?(text[("browse-feed#{ucid}".size)..])
    end

    # Params: the tab of the route, nothing else
    params = browse.select { |field| field.number == 3 }
    return false if params.size != 1
    return false if (message = tab_message(params[0].data, tab)).nil?

    return only_channel?(message, ucid)
  end

  # The tab message of channel tab *params* (`{110: {3: {<tab>: message}}}`,
  # base64 text, see `Channel::Tabs.channel_ctoken_wrap`), or nil when the
  # params are anything else.
  private def tab_message(params : Bytes, tab : Int64) : Bytes?
    text = String.new(params)
    return nil if !text.valid_encoding? || (data = decode_token(text)).nil?

    {110_i64, 3_i64, tab}.each do |number|
      fields = parse_protobuf(data)
      return nil if fields.nil? || fields.size != 1
      return nil if fields[0].number != number || !fields[0].wire_type.length_delimited?
      data = fields[0].data
    end

    return parse_protobuf(data).nil? ? nil : data
  end

  # Whether *token* is a continuation of the comments of the video *id*
  # (see `Comments.produce_continuation`): the video (given once) is *id*,
  # there is no unknown field, and no other video is mentioned.
  def comments_continuation_bound?(token : String, id : String) : Bool
    return false if !validate_video_id(id)

    # Wrapped with the video of the path by `Comments.fetch_youtube`
    return !decode_token(token).nil? if token.starts_with?("ADSJ")

    return false if (bytes = decode_token(token)).nil?
    return false if (top = parse_protobuf(bytes)).nil?
    return false if !top.all? { |field| {2_i64, 3_i64, 6_i64}.includes?(field.number) }

    videos = top.select { |field| field.number == 2 }
    return false if videos.size != 1 || !videos[0].wire_type.length_delimited?
    return false if (video = parse_protobuf(videos[0].data)).nil?

    ids = video.select { |field| field.number == 2 }
    return false if ids.size != 1 || !ids[0].wire_type.length_delimited? || String.new(ids[0].data) != id

    texts = [] of String
    return false if !collect_texts(bytes, texts, VIDEO_ID_SIZE)
    return texts.none? { |text| VIDEO_ID_REGEX.matches?(text) && text != id }
  end

  # No other channel ID is mentioned in the token (in its fields, nested
  # messages, or base64 or percent encoded nested data), and nothing in it
  # that could hide one is unreadable.
  private def only_channel?(bytes : Bytes, ucid : String) : Bool
    texts = [] of String
    return false if !collect_texts(bytes, texts, CHANNEL_ID_SIZE)
    return texts.all? do |text|
      text.scan(STANDALONE_CHANNEL_ID_REGEX).all? { |match| match[0] == ucid }
    end
  end

  private CHANNEL_ID_SIZE = 24
  private VIDEO_ID_SIZE   = 11

  # Nesting levels (messages, base64 or percent encoded data) and texts
  # read in a token before giving up (and refusing it)
  private MAX_TOKEN_DEPTH =   16
  private MAX_TOKEN_TEXTS = 4096

  # Text that could be base64 (either alphabet) and/or percent encoded data,
  # possibly malformed (padding, line breaks, ...)
  private ENCODED_LOOKING_REGEX = /\A[A-Za-z0-9+\/_=%\s-]+\z/

  # Collects the text of *bytes* and of every length delimited field of the
  # messages it contains, recursively, including base64 encoded data and
  # percent decoded text.
  #
  # Returns false (fail closed) when something long enough to hide an ID of
  # *min_size* characters can't be fully read: the nesting is too deep, or
  # it looks encoded (base64 or percent encoding) but can't be decoded and
  # isn't a protobuf message either (e.g. percent encoded twice, or base64
  # with stray characters).
  private def collect_texts(bytes : Bytes, texts : Array(String), min_size : Int32, depth = 0) : Bool
    # Too short to contain an ID, in any encoding
    return true if bytes.size < min_size
    return false if depth >= MAX_TOKEN_DEPTH || texts.size >= MAX_TOKEN_TEXTS

    text = String.new(bytes)
    texts << text.scrub

    fields = parse_protobuf(bytes)
    fields.try &.each do |field|
      next if !field.wire_type.length_delimited?
      return false if !collect_texts(field.data, texts, min_size, depth + 1)
    end

    return true if !text.valid_encoding? || !ENCODED_LOOKING_REGEX.matches?(text)

    # Percent decoded text (e.g. a percent encoded ID)
    if text.includes?('%')
      begin
        unescaped = URI.decode(text)
      rescue
        return false
      end
      return false if unescaped.includes?('%') && fields.nil?
      return false if !collect_texts(unescaped.to_slice, texts, min_size, depth + 1)
    end

    # Base64, strictly, or the way a lenient decoder would read it (line
    # breaks, bad padding, ...)
    if decoded = decode_token(text) || lenient_base64(text)
      return collect_texts(decoded, texts, min_size, depth + 1)
    end

    # Looks encoded but can't be read: only fine when it is a message, whose
    # fields were read above
    return !fields.nil?
  end

  # Base64 decoding ignoring white space and padding errors, or nil
  private def lenient_base64(text : String) : Bytes?
    data = text.gsub(/\s/, "").rstrip('=')
    return nil if data.empty? || data.size % 4 == 1 || !/\A[A-Za-z0-9+\/_-]+\z/.matches?(data)
    return Base64.decode(data)
  rescue
    return nil
  end

  TOKEN_REGEX = /\A(?:[A-Za-z0-9_-]+|[A-Za-z0-9+\/]+)={0,2}\z/

  # Decodes a token: base64 (URL safe or standard alphabet, optionally
  # percent encoded once). Returns nil when it is not exactly that.
  def decode_token(token : String) : Bytes?
    return nil if token.empty? || token.bytesize > MAX_CONTINUATION_SIZE
    text = token.includes?('%') ? URI.decode(token) : token
    return nil if !TOKEN_REGEX.matches?(text)

    data = text.rstrip('=')
    return nil if data.size % 4 == 1
    return nil if data.size != text.size && text.size % 4 != 0

    bytes = Base64.decode(text)
    return bytes.empty? ? nil : bytes
  rescue
    return nil
  end

  enum WireType
    Varint          = 0
    Fixed64         = 1
    LengthDelimited = 2
    Fixed32         = 5
  end

  record ProtobufField, number : Int64, wire_type : WireType, data : Bytes

  # Strictly parses a protobuf message. Returns nil when *bytes* isn't a
  # well formed, non empty message (truncated, groups, invalid field
  # numbers or wire types, ...).
  def parse_protobuf(bytes : Bytes) : Array(ProtobufField)?
    fields = [] of ProtobufField
    pos = 0

    while pos < bytes.size
      return nil if (key = read_varint(bytes, pos)).nil?
      tag, pos = key
      number = (tag >> 3).to_i64
      return nil if number < 1 || number > 536_870_911

      case tag & 7
      when 0
        return nil if (value = read_varint(bytes, pos)).nil?
        fields << ProtobufField.new(number, WireType::Varint, bytes[pos, value[1] - pos])
        pos = value[1]
      when 1, 5
        size = (tag & 7) == 1 ? 8 : 4
        return nil if pos + size > bytes.size
        fields << ProtobufField.new(number, WireType.new((tag & 7).to_i), bytes[pos, size])
        pos += size
      when 2
        return nil if (length = read_varint(bytes, pos)).nil?
        size, pos = length
        return nil if size > (bytes.size - pos).to_u64
        fields << ProtobufField.new(number, WireType::LengthDelimited, bytes[pos, size.to_i])
        pos += size.to_i
      else
        return nil
      end
    end

    return fields.empty? ? nil : fields
  end

  private def read_varint(bytes : Bytes, pos : Int32) : {UInt64, Int32}?
    value = 0_u64
    shift = 0

    while pos < bytes.size && shift < 64
      byte = bytes[pos]
      pos += 1
      value |= (byte & 0x7f).to_u64 << shift
      return {value, pos} if byte & 0x80 == 0
      shift += 7
    end

    return nil
  end

  private def add_playlist(targets : Array(Target), plid : String?)
    return if plid.nil?
    targets << Target.new(Kind::Playlist, plid)
  end

  private def classify_channel(targets : Array(Target), ucid : String?, tab : String?)
    if tab && BLOCKED_CHANNEL_TABS.includes?(tab.downcase)
      targets << Target.new(Kind::Deny)
    else
      targets << Target.new(Kind::Channel, ucid || "")
    end
  end

  # Path segments of the companion endpoints. Anything else (percent
  # encoding, dot segments, empty segments, ...) could be normalized
  # differently by companion than by this check, and is refused.
  COMPANION_SEGMENT_REGEX = /\A[A-Za-z0-9_-]+\z/

  # Parameter names accepted on checked companion endpoints. Encoded names
  # (`%69d`) are refused: companion may look the raw name up.
  COMPANION_PARAM_NAME_REGEX = /\A[A-Za-z0-9_.-]*\z/

  # Invidious companion endpoints (built-in proxy). The ones that mint
  # stream URLs or serve captions for a video ID are checked, its
  # /videoplayback and CORS preflights are passed through, and any other
  # endpoint is refused.
  #
  # The request is forwarded as-is (raw path, query and body), so it is
  # checked on its raw form and only accepted when it has a single,
  # unambiguous reading.
  private def classify_companion(targets : Array(Target), method : String, req : RequestView)
    return if method == "OPTIONS"

    segments = req.path.split('/')[2..]? || [] of String
    if segments.empty? || !segments.all? { |segment| COMPANION_SEGMENT_REGEX.matches?(segment) }
      targets << Target.new(Kind::Deny)
      return
    end

    case {method, segments.join('/')}
    when {"GET", "latest_version"}
      targets << video_target(single_param(req.raw_query, "id"))
    when {"POST", "download"}
      if urlencoded?(req.content_type)
        targets << video_target(single_param(req.raw_body, "id"))
      else
        targets << Target.new(Kind::Deny)
      end
    when {"GET", "videoplayback"}
      # Signed stream URL, see the module docs
    else
      if method == "GET" && segments.size == 5 && segments[0..3] == ["api", "manifest", "dash", "id"]
        targets << Target.new(Kind::Video, segments[4])
      elsif method == "GET" && segments.size == 4 && segments[0..2] == ["api", "v1", "captions"]
        targets << Target.new(Kind::Video, segments[3])
      else
        targets << Target.new(Kind::Deny)
      end
    end
  end

  private def video_target(id : String?) : Target
    return id ? Target.new(Kind::Video, id) : Target.new(Kind::Deny)
  end

  # Returns the value of *name* in the raw `application/x-www-form-urlencoded`
  # string, or nil when it is missing, repeated, or when any parameter name
  # is encoded (then the parameter could be read differently by companion).
  def single_param(raw : String, name : String) : String?
    values = [] of String

    raw.split('&') do |part|
      next if part.empty?
      key, _, value = part.partition('=')
      return nil if !COMPANION_PARAM_NAME_REGEX.matches?(key)
      values << value if key == name
    end

    return nil if values.size != 1
    return URI.decode_www_form(values[0])
  rescue
    return nil
  end

  private def urlencoded?(content_type : String?) : Bool
    return false if content_type.nil?
    media_type = content_type.split(';', 2)[0].strip.downcase
    return media_type == "application/x-www-form-urlencoded"
  end

  # Decides whether the targets are all approved. The block resolves the
  # channel ID of a video, and must return nil when it can't be resolved.
  def allowed?(targets : Array(Target)?, approval : Approval, & : String -> String?) : Bool
    # No policy for the route: fail closed
    return false if targets.nil?

    targets.all? do |target|
      case target.kind
      in .deny?
        false
      in .channel?
        approval.channel?(target.id)
      in .playlist?
        # Only playlists created on this instance are allowed. Their
        # content is filtered by the route handlers.
        target.id.starts_with?("IV")
      in .video?
        validate_video_id(target.id) && approval.channel?(yield target.id)
      end
    end
  end

  # -------------------
  #  Filtering helpers
  # -------------------

  def filter_related(related : Array(Hash(String, String)), approval : Approval) : Array(Hash(String, String))
    return related.select { |rv| approval.channel?(rv["ucid"]?) }
  end

  # Removes the recommendations that do not belong to an approved channel
  def prune_video!(video : Video, approval : Approval?) : Video
    return video if approval.nil?
    related = video.info["relatedVideos"]?.try &.as_a?
    return video if related.nil?

    kept = related.select do |rv|
      approval.channel?(rv["ucid"]?.try &.as_s?)
    end

    video.info["relatedVideos"] = JSON::Any.new(kept)
    return video
  end

  # Makes the listing of a playlist created on this instance only return
  # the videos of approved channels (playlists can't widen the approved set)
  def restrict_playlist(playlist : InvidiousPlaylist, approval : Approval?) : InvidiousPlaylist
    return playlist if approval.nil?
    playlist.approved_channels = approval.channels.to_a
    return playlist
  end

  # :ditto:
  def restrict_playlist(playlist : Playlist, approval : Approval?) : Playlist
    # YouTube playlists are refused by `check` in restricted mode
    return playlist
  end

  # Community posts are fetched with the channel ID sent by the client
  # (`ucid` parameter, checked by `check`), and nothing shows that YouTube
  # verifies that the post belongs to that channel. For a restricted
  # requester, a post is only served when YouTube attributes it (and
  # everything returned with it) to that channel. *post* is the JSON
  # returned by `Channels::Community.fetch_channel_community_post`.
  def post_attributed?(post : JSON::Any, ucid : String) : Bool
    return false if ucid.empty? || post["authorId"]?.try(&.as_s?) != ucid
    items = post["comments"]?.try &.as_a?
    return false if items.nil? || items.empty?
    return items.all? { |item| item["authorId"]?.try(&.as_s?) == ucid }
  rescue
    return false
  end

  # :ditto:
  def post_attributed?(post : String, ucid : String) : Bool
    return post_attributed?(JSON.parse(post), ucid)
  rescue
    return false
  end

  def filter_ucid(items : Array(T), approval : Approval?) : Array(T) forall T
    return items if approval.nil?
    return items.select { |item| approval.channel?(item.ucid) }
  end

  # -------------------
  #  Request handling
  # -------------------

  # Whether a catalog page (popular, trending, search) is offered to the
  # current requester: enabled by the administrator, and the requester
  # isn't restricted.
  def page_available?(env : HTTP::Server::Context, page : String) : Bool
    return CONFIG.page_enabled?(page) && approval(env).nil?
  end

  # Returns the approval of the current requester, or nil when the
  # requester is not restricted (restricted mode inactive, or admin).
  def approval(env : HTTP::Server::Context) : Approval?
    return approval(env, env.get?("user").try &.as(Invidious::User))
  end

  # :ditto:
  def approval(env : HTTP::Server::Context, user : Invidious::User?) : Approval?
    return nil if !active?
    return nil if admin?(user)

    if cached = env.get?("restricted_mode_approval")
      return cached.as(Approval)
    end

    admin_subscriptions = [] of String
    if use_admin_subscriptions?
      admin_subscriptions = Invidious::Database::Users.select_subscriptions_union(admin_emails)
    end

    approval = Approval.new(approved_channels(CONFIG, admin_subscriptions))
    env.set "restricted_mode_approval", approval
    return approval
  end

  # Resolve the channel of a video without trusting the client: first from
  # the local database, then from the video metadata (which is cached).
  def video_channel(id : String) : String?
    if ucid = Invidious::Database::ChannelVideos.select_ucid(id)
      return ucid
    end

    # Cached metadata (even if outdated, the channel of a video doesn't change)
    if video = Invidious::Database::Videos.select(id)
      return video.ucid
    end

    return get_video(id).ucid
  rescue ex
    LOGGER.debug("RestrictedMode: unable to resolve the channel of #{id}: #{ex.message}")
    return nil
  end

  # Checks the request. Returns false (and halts the request with a 403)
  # when the request is refused. The block returns the current user; it is
  # only called for requests that need to be checked.
  def check(env : HTTP::Server::Context, & : -> Invidious::User?) : Bool
    return true if !active?

    route = env.route
    req = RequestView.new(
      method: route.method,
      route: route.path,
      path: env.request.path,
      params: env.params.url,
      query: env.params.query,
      body: form_body(env),
      json_video_id: json_video_id(env),
      raw_query: env.request.query || "",
      raw_body: companion_raw_body(env),
      content_type: env.request.headers["Content-Type"]?,
    )

    targets = classify(req)
    return true if targets && targets.empty?

    user = yield
    return true if admin?(user)

    approval = self.approval(env, user).not_nil!
    return true if allowed?(targets, approval) { |id| video_channel(id) }

    deny(env)
    return false
  end

  private def form_body(env : HTTP::Server::Context) : URI::Params
    return URI::Params.new if env.request.method != "POST" || env.request.path.starts_with?("/companion/")
    return env.params.body
  end

  # Companion requests bodies are forwarded as-is to Invidious companion:
  # read the body without consuming it.
  private def companion_raw_body(env : HTTP::Server::Context) : String
    return "" if env.request.method != "POST" || !env.request.path.starts_with?("/companion/")
    raw = env.request.body.try &.gets_to_end || ""
    env.request.body = IO::Memory.new(raw)
    return raw
  end

  private def json_video_id(env : HTTP::Server::Context) : String?
    return nil if env.request.method != "POST" || !env.request.path.starts_with?("/api/v1/auth/playlists/")
    return env.params.json["videoId"]?.try &.as?(String)
  rescue
    return nil
  end

  # Refuses the request from `before_all` (see `check`)
  def deny(env : HTTP::Server::Context)
    body = denied_body(env)
    env.set "halted_status", 403
    env.set "halted_body", body
  end

  # Refuses the request from a route handler: sets the status and the
  # content type, and returns the body.
  def denied_body(env : HTTP::Server::Context) : String
    path = env.request.path
    locale = env.get?("preferences").try &.as(Preferences).locale

    if path.starts_with?("/api/") || path.starts_with?("/companion/") ||
       {"/latest_version", "/download", "/playlist_ajax", "/subscription_ajax"}.includes?(path)
      env.response.content_type = "application/json"
      body = {error: I18n.translate(locale, DENIED_MESSAGE)}.to_json
    elsif path.starts_with?("/feed/")
      env.response.content_type = "application/atom+xml"
      body = "<error>#{HTML.escape(I18n.translate(locale, DENIED_MESSAGE))}</error>"
    else
      body = Errors.error_template_helper(env, 403, DENIED_MESSAGE)
      env.response.content_type = "text/html"
    end

    env.response.status_code = 403
    return body
  end
end
