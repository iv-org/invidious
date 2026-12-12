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
  VIDEO_API_ENDPOINTS = {"videos", "storyboards", "captions", "annotations", "comments", "transcripts"}

  DENIED_MESSAGE = "restricted_mode_denied"

  enum Kind
    Deny
    Video
    Channel
    Playlist
    # A YouTube clip ID: checked as its source video, once resolved (see
    # `.resolve_clips`). An unresolved clip is refused.
    Clip
  end

  record Target, kind : Kind, id : String = ""

  # Source video of a clip, as resolved for the check of
  # `GET /api/v1/clips/:id` (see `.clip_source`). The route handler serves
  # this source, not a second resolution of the clip.
  record ClipSource, clip_id : String, video_id : String, params : String?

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
    raw_body : String? = "",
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
    "GET /preferences", "POST /preferences",
    "GET /toggle_theme", "GET /data_control",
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
      case id
      when "videoseries"
      when "live_stream"
        # The current live stream of a channel (`Routes::Embed.show`): the
        # channel is checked here, the video it redirects to
        # (/embed/VIDEO_ID) is checked on that request
        targets << Target.new(Kind::Channel, query["channel"]? || "")
      else
        targets << Target.new(Kind::Video, id)
      end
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
         "GET /api/v1/annotations/:id", "GET /api/v1/comments/:id",
         "GET /api/v1/transcripts/:id"
      targets << Target.new(Kind::Video, params["id"]? || "")
    when "GET /api/v1/clips/:id"
      # The ID is a clip ID, not a video ID: checked as its source video
      targets << Target.new(Kind::Clip, params["id"]? || "")
    when "GET /companion/*", "POST /companion/*", "OPTIONS /companion/*"
      classify_companion(targets, method, req)
    when "GET /channel/:ucid", "GET /channel/:ucid/home", "GET /channel/:ucid/videos",
         "GET /channel/:ucid/shorts", "GET /channel/:ucid/streams", "GET /channel/:ucid/community",
         "GET /channel/:ucid/posts", "GET /channel/:ucid/about",
         "GET /channel/:ucid/podcasts", "GET /channel/:ucid/releases", "GET /channel/:ucid/courses",
         "GET /channel/:ucid/shows", "GET /channel/:ucid/playlists", "GET /channel/:ucid/channels"
      classify_channel(targets, params["ucid"]?, req.route.split('/')[3]?)
    when "GET /api/v1/channels/:ucid", "GET /api/v1/channels/:ucid/comments"
      classify_channel(targets, params["ucid"]?, nil)
    when "GET /api/v1/channels/:ucid/latest", "GET /api/v1/channels/:ucid/videos",
         "GET /api/v1/channels/:ucid/shorts", "GET /api/v1/channels/:ucid/streams",
         "GET /api/v1/channels/:ucid/community", "GET /api/v1/channels/:ucid/posts",
         "GET /api/v1/channels/:ucid/search",
         "GET /api/v1/channels/:ucid/podcasts", "GET /api/v1/channels/:ucid/releases",
         "GET /api/v1/channels/:ucid/courses", "GET /api/v1/channels/:ucid/shows",
         "GET /api/v1/channels/:ucid/playlists", "GET /api/v1/channels/:ucid/channels"
      # Each channel API route is listed: one added later has no policy
      classify_channel(targets, params["ucid"]?, req.route.split('/')[5]?)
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
      return
    end

    check_continuation(targets, key, req)
    return targets
  end

  # -------------------
  #  Continuation tokens
  # -------------------

  # Channel routes that send the `continuation` parameter to YouTube as a
  # browse request: the tabs (`Channel::Tabs`, or
  # `Channels::Playlists.fetch_channel_playlists` for auto-generated
  # channels) and the community (`Channels::Community`).
  #
  # The tokens of the following pages are returned by YouTube, and their
  # payload (cursors, nested messages) is opaque: nothing in the token
  # proves that the page it leads to belongs to the channel of the path (a
  # channel can be referred to by other means than its `UC` ID, e.g. binary
  # or internal identifiers). They are refused for restricted requesters,
  # who only get the first page of these tabs (whose request is built by
  # this instance), until the tokens can be bound to the channel (e.g. by
  # signing the ones the instance hands out). See
  # `RestrictedMode.hide_continuation`.
  CHANNEL_CONTINUATION_ROUTES = Set{
    "GET /channel/:ucid", "GET /channel/:ucid/home", "GET /channel/:ucid/videos",
    "GET /channel/:ucid/shorts", "GET /channel/:ucid/streams",
    "GET /channel/:ucid/community", "GET /channel/:ucid/posts",
    "GET /api/v1/channels/:ucid/videos", "GET /api/v1/channels/:ucid/shorts",
    "GET /api/v1/channels/:ucid/streams",
    "GET /api/v1/channels/:ucid/community", "GET /api/v1/channels/:ucid/posts",
  }

  # Routes that send the `continuation` parameter to YouTube's `next`
  # endpoint (`Comments.fetch_youtube`). The tokens returned by YouTube
  # (following pages, replies) are as opaque as the channel ones: they are
  # refused for restricted requesters, who only get the first page of the
  # comments of an approved video (whose request is built by this
  # instance), without "load more" or reply links (see
  # `RestrictedMode.strip_continuations`).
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
  # For a restricted requester it is refused on channel routes (see
  # `CHANNEL_CONTINUATION_ROUTES`) and video comments (see
  # `VIDEO_COMMENTS_CONTINUATION_ROUTES`), and by any other route with a
  # channel target that isn't known to ignore it (fail closed).
  private def check_continuation(targets : Array(Target), key : String, req : RequestView)
    return if !req.query.has_key?("continuation")

    bound =
      if CHANNEL_CONTINUATION_ROUTES.includes?(key) || VIDEO_COMMENTS_CONTINUATION_ROUTES.includes?(key)
        false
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
      raw_body = req.raw_body
      if urlencoded?(req.content_type) && raw_body
        targets << video_target(single_param(raw_body, "id"))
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
      return if !COMPANION_PARAM_NAME_REGEX.matches?(key)
      values << value if key == name
    end

    return if values.size != 1
    return URI.decode_www_form(values[0])
  rescue
    return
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
      in .clip?
        # Not resolved to its source video (see `.resolve_clips`)
        false
      end
    end
  end

  # Clip IDs sent to YouTube to be resolved (YouTube's are 36 characters)
  CLIP_ID_REGEX = /\A[A-Za-z0-9_-]{1,64}\z/

  # Replaces the clip targets by their source video, resolved server side
  # by the block (nil when the clip can't be resolved). A clip whose ID is
  # malformed, or whose source can't be resolved, is refused.
  def resolve_clips(targets : Array(Target)?, & : String -> String?) : Array(Target)?
    return if targets.nil?

    return targets.map do |target|
      next target if !target.kind.clip?
      next Target.new(Kind::Deny) if !CLIP_ID_REGEX.matches?(target.id)
      video_id = yield target.id
      video_id ? Target.new(Kind::Video, video_id) : Target.new(Kind::Deny)
    end
  end

  # Resolves *clip_id* to its source video (see `Videos::Clip.resolve`) for
  # the check of a restricted requester, and keeps the result for the
  # route handler (`.checked_clip_source`), so that the source checked is
  # the source served. Nil when it can't be resolved.
  def clip_source(env : HTTP::Server::Context, clip_id : String) : ClipSource?
    source = Invidious::Videos::Clip.resolve(clip_id).try do |video_id, params|
      ClipSource.new(clip_id, video_id, params)
    end
    env.set "restricted_mode_clip_source", source if source
    return source
  rescue ex
    LOGGER.debug("RestrictedMode: unable to resolve the clip #{clip_id}: #{ex.message}")
    return
  end

  # Source video of *clip_id* that `check` approved for this request, or
  # nil (the request must then be refused).
  def checked_clip_source(env : HTTP::Server::Context, clip_id : String) : ClipSource?
    return checked_clip_source(env.get?("restricted_mode_clip_source").as?(ClipSource), clip_id)
  end

  # :ditto:
  def checked_clip_source(source : ClipSource?, clip_id : String) : ClipSource?
    return if source.nil? || source.clip_id != clip_id || !validate_video_id(source.video_id)
    return source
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
  #
  # The video count, the offsets (`page`, `index`, `continuation`) and the
  # indices of the listing are those of the approved videos, so that
  # pagination and continuations match the filtered rows.
  def restrict_playlist(playlist : InvidiousPlaylist, approval : Approval?) : InvidiousPlaylist
    return restrict_playlist(playlist, approval) do |channels|
      Invidious::Database::PlaylistVideos.select_index_values(playlist.id, playlist.index, channels)
    end
  end

  # :ditto:
  #
  # The block returns the `index` values of the rows of the given channels,
  # in playlist order.
  def restrict_playlist(playlist : InvidiousPlaylist, approval : Approval?, & : Array(String) -> Array(Int64)) : InvidiousPlaylist
    return playlist if approval.nil?
    channels = approval.channels.to_a
    playlist.restrict_to(channels, yield channels)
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
  # requester, a post is only served when the page YouTube returns
  # (*items*, see `Channels::Community.fetch_channel_community_post_items`)
  # holds exactly one post, that this post is the requested one (*post_id*)
  # and that YouTube attributes it to that channel (*ucid*).
  #
  # The comment threads YouTube may send with the post (comments of other
  # accounts on that post) don't make it another channel's post: they are
  # accepted whatever their author. Any other post (or post shape) on the
  # page is refused (fail closed).
  def post_attributed?(items : Array(JSON::Any), ucid : String, post_id : String) : Bool
    return false if ucid.empty? || post_id.empty?

    posts = items.select { |item| item.as_h?.try &.has_key?("backstagePostThreadRenderer") }
    return false if posts.size != 1

    post = posts[0].dig?("backstagePostThreadRenderer", "post", "backstagePostRenderer")
    return false if post.nil?
    return false if post["postId"]?.try(&.as_s?) != post_id
    return post.dig?("authorEndpoint", "browseEndpoint", "browseId").try(&.as_s?) == ucid
  rescue
    return false
  end

  # Attachments of a community post that are part of the post itself, not
  # catalog items (see `Channels::Community.extract_channel_community`)
  POST_INLINE_ATTACHMENTS = {"image", "multiImage", "poll", "quiz"}

  # Applies the catalog policy to the attachments of community posts (JSON
  # of `Channels::Community.extract_channel_community`, a listing or a
  # single post). Being attributed to an approved channel doesn't make what
  # a post links to approved: a video attachment is only kept when its
  # channel, resolved server side by *owner* (`RestrictedMode.video_channel`
  # by default, not the `authorId` sent with it), is approved. Playlists,
  # unknown and unparsable attachments are removed. The posts are kept.
  def filter_post_attachments(post : JSON::Any, approval : Approval, &owner : String -> String?) : JSON::Any
    items = post["comments"]?.try &.as_a?
    hash = post.as_h?
    return post if items.nil? || hash.nil?

    filtered = items.map do |item|
      item_hash = item.as_h?
      next item if item_hash.nil? || !item_hash.has_key?("attachment")
      next item if post_attachment_allowed?(item_hash["attachment"], approval, owner)
      item_hash = item_hash.dup
      item_hash.delete("attachment")
      JSON::Any.new(item_hash)
    end

    hash = hash.dup
    hash["comments"] = JSON::Any.new(filtered)
    return JSON::Any.new(hash)
  end

  private def post_attachment_allowed?(attachment : JSON::Any, approval : Approval, owner : String -> String?) : Bool
    type = attachment["type"]?.try &.as_s?
    return true if POST_INLINE_ATTACHMENTS.includes?(type)
    return false if type != "video"

    id = attachment["videoId"]?.try &.as_s?
    return false if id.nil? || !validate_video_id(id)
    ucid = owner.call(id)
    return false if !approval.channel?(ucid)
    # The channel sent with the attachment must agree with the resolved one
    author = attachment["authorId"]?
    return author.nil? || author.as_s? == ucid
  rescue
    return false
  end

  # Continuation token handed out with a channel listing: none for a
  # restricted requester, who can't follow it (see
  # `CHANNEL_CONTINUATION_ROUTES`).
  def hide_continuation(continuation : String?, approval : Approval?) : String?
    return approval.nil? ? continuation : nil
  end

  # Removes every continuation token (following pages, replies) from the
  # comments or community posts JSON (see `Comments.parse_youtube` and
  # `Channels::Community.extract_channel_community`), as restricted
  # requesters can't follow them: no dead "Load more" or replies links.
  def strip_continuations(node : JSON::Any) : JSON::Any
    if hash = node.as_h?
      stripped = {} of String => JSON::Any
      hash.each do |key, value|
        next if key == "continuation"
        stripped[key] = strip_continuations(value)
      end
      return JSON::Any.new(stripped)
    elsif array = node.as_a?
      return JSON::Any.new(array.map { |value| strip_continuations(value) })
    else
      return node
    end
  end

  # :ditto:
  def strip_continuations(json : String) : String
    return strip_continuations(JSON.parse(json)).to_json
  end

  # Results of the search inside a channel (`/api/v1/channels/:ucid/search`)
  # for a restricted requester: only the videos of the (approved) channel
  # searched. Channels, playlists and hashtags, and videos of any other
  # channel (e.g. featured or collaborations), are removed.
  #
  # The channel of a search result can't be trusted: when YouTube doesn't
  # send it, the extractors default it to the channel searched (see
  # `AuthorFallback`). The channel of each video is resolved server side
  # (*owner*, `RestrictedMode.video_channel` by default) and the videos
  # whose channel is unknown are removed (fail closed).
  def filter_channel_search(items : Array(SearchItem) | Array(ChannelVideo), ucid : String, approval : Approval?) : Array(SearchItem) | Array(ChannelVideo)
    return filter_channel_search(items, ucid, approval) { |id| video_channel(id) }
  end

  # :ditto:
  def filter_channel_search(items : Array(SearchItem) | Array(ChannelVideo), ucid : String, approval : Approval?, &owner : String -> String?) : Array(SearchItem) | Array(ChannelVideo)
    return items if approval.nil?
    kept = [] of SearchItem
    return kept if !approval.channel?(ucid) || !items.is_a?(Array(SearchItem))
    items.each do |item|
      next if !item.is_a?(SearchVideo) || item.ucid != ucid
      kept << item if owner.call(item.id) == ucid
    end
    return kept
  end

  # Channels searched by the local search of a restricted requester (see
  # `Routes::Search`). A `channel:` search is limited to that channel when
  # it is approved (by its channel ID). It is never widened: a channel that
  # isn't resolved to an approved one searches nothing.
  def search_channels(approval : Approval, channel : String) : Array(String)
    return approval.channels.to_a if channel.empty?
    return approval.channel?(channel) ? [channel] : [] of String
  end

  # Listing of an auto-generated channel (the YouTube playlists of the
  # channel, see `Routes::Channels.videos`): YouTube playlists are refused
  # in restricted mode (only playlists created on this instance are
  # allowed, see `.allowed?`), so their cards are removed for a restricted
  # requester instead of linking to a refusal. Unchanged otherwise.
  def hide_youtube_playlists(items : Array(T), approval : Approval?) : Array(T) forall T
    return items if approval.nil?
    # (A block, not `reject(SearchPlaylist)`: that one narrows the element
    # type, to `Array(NoReturn)` for a listing of playlists only)
    return items.select { |item| !item.is_a?(SearchPlaylist) }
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
    return if !active?
    return if admin?(user)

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
    return
  end

  # Checks the request. Returns false (and halts the request with a 403)
  # when the request is refused. The block returns the current user; it is
  # only called for requests that need to be checked.
  def check(env : HTTP::Server::Context, & : -> Invidious::User?) : Bool
    return true if !active?

    early = early_requester(env.request) { yield }
    return true if early.try &.admin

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
      raw_body: companion_raw_body(env.request),
      content_type: env.request.headers["Content-Type"]?,
    )

    targets = classify(req)
    return true if targets && targets.empty?

    user = early ? early.user : yield
    return true if admin?(user)

    approval = self.approval(env, user).not_nil!
    targets = resolve_clips(targets) { |clip_id| clip_source(env, clip_id).try &.video_id }
    return true if allowed?(targets, approval) { |id| video_channel(id) }

    deny(env)
    return false
  end

  # The requester of a request, looked up before its body is read
  record EarlyRequester, user : Invidious::User?, admin : Bool

  # For a request whose check reads its body (`.companion_body_checked?`),
  # the requester is looked up (by the block) first: an administrator's
  # request isn't checked, so its body is forwarded untouched, as it came.
  # Nil for the other requests (their requester is only looked up when they
  # are checked).
  def early_requester(request : HTTP::Request, config : Config = CONFIG, & : -> Invidious::User?) : EarlyRequester?
    return if !companion_body_checked?(request)
    user = yield
    return EarlyRequester.new(user, admin?(user, config))
  end

  # Request bodies are only read for the routes whose check needs them
  # (see `.classify`).
  private def form_body(env : HTTP::Server::Context) : URI::Params
    return URI::Params.new if env.request.method != "POST" || env.route.path != "/download"
    return env.params.body
  end

  # Largest body of a checked companion request (a form with a video ID)
  MAX_COMPANION_BODY_SIZE = 16 * 1024

  # Whether the check of *request* reads its body: the form of a companion
  # download (the other bodies of companion requests aren't read)
  def companion_body_checked?(request : HTTP::Request) : Bool
    return request.method == "POST" && request.path == "/companion/download" &&
      urlencoded?(request.headers["Content-Type"]?)
  end

  # Companion requests bodies are forwarded as-is to Invidious companion:
  # read the body without consuming it. Only the bodies of the companion
  # endpoints that are checked are read (`.companion_body_checked?`), up to
  # `MAX_COMPANION_BODY_SIZE` bytes; nil (refused) when it is larger.
  #
  # A larger body is left as it is (the original IO, partially read, not
  # wrapped): the request is refused, and the HTTP server sees that the
  # body wasn't read to the end, so it doesn't reuse the connection. An
  # administrator's body is never read (see `.check`).
  def companion_raw_body(request : HTTP::Request) : String?
    return "" if !companion_body_checked?(request)
    return if (request.content_length || 0) > MAX_COMPANION_BODY_SIZE

    body = request.body
    return "" if body.nil?
    raw = IO::Sized.new(body, MAX_COMPANION_BODY_SIZE + 1).gets_to_end
    return if raw.bytesize > MAX_COMPANION_BODY_SIZE

    # Read to the end: replayed from memory
    request.body = IO::Memory.new(raw)
    return raw
  end

  private def json_video_id(env : HTTP::Server::Context) : String?
    return if env.request.method != "POST" || env.route.path != "/api/v1/auth/playlists/:plid/videos"
    return env.params.json["videoId"]?.try &.as?(String)
  rescue
    return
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

    case denied_format(path)
    in .json?
      env.response.content_type = "application/json"
      body = {error: I18n.translate(locale, DENIED_MESSAGE)}.to_json
    in .atom?
      env.response.content_type = "application/atom+xml"
      body = "<error>#{HTML.escape(I18n.translate(locale, DENIED_MESSAGE))}</error>"
    in .html?
      body = Errors.error_template_helper(env, 403, DENIED_MESSAGE)
      env.response.content_type = "text/html"
    end

    env.response.status_code = 403
    return body
  end

  enum DeniedFormat
    Json
    Atom
    Html
  end

  # RSS/Atom feeds (see Routes::Feeds). The other `/feed/` routes
  # (popular, trending, subscriptions, ...) are browser pages.
  ATOM_FEED_PREFIXES = {"/feed/channel/", "/feed/private", "/feed/playlist/", "/feed/webhook/"}

  # Format of the refusal of a request for *path*: JSON for the API and
  # AJAX endpoints, Atom for the RSS feeds, an HTML page otherwise.
  def denied_format(path : String) : DeniedFormat
    if path.starts_with?("/api/") || path.starts_with?("/companion/") ||
       {"/latest_version", "/download", "/playlist_ajax", "/subscription_ajax"}.includes?(path)
      return DeniedFormat::Json
    elsif ATOM_FEED_PREFIXES.any? { |prefix| path.starts_with?(prefix) }
      return DeniedFormat::Atom
    else
      return DeniedFormat::Html
    end
  end
end
