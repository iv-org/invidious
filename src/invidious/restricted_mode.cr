# Restricted ("family") mode.
#
# Restricted mode is active when the administrator disables every catalog
# page, i.e. `pages_enabled` has `popular`, `trending` and `search` all set
# to `false` (see `config/config.example.yml`).
#
# While it is active, every requester that is not an instance administrator
# (anonymous visitors, API clients and ordinary accounts such as a child's
# account) can only browse, search and watch channels that have been
# approved by an administrator. The approved set is the union of the
# subscriptions of the accounts listed in `admins`, and is always computed
# server side: nothing a non-administrator sends can widen it.
#
# Surfaces whose content can not be tied to an approved channel (YouTube
# playlists, mixes, channel playlist/related-channel listings, notification
# streams, imports, ...) are refused instead.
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
  record RequestView,
    method : String,
    path : String,
    query : URI::Params = URI::Params.new,
    body : URI::Params = URI::Params.new,
    json_video_id : String? = nil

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
    return !config.page_enabled?("popular") &&
      !config.page_enabled?("trending") &&
      !config.page_enabled?("search")
  end

  def admin?(user : Invidious::User?, config : Config = CONFIG) : Bool
    return false if user.nil?
    return config.admins.includes?(user.email)
  end

  # Returns the list of things that must be approved for the request to be
  # served. An empty list means that the request is not restricted (it is
  # either harmless or its output is filtered by the route handler).
  def classify(req : RequestView) : Array(Target)
    targets = [] of Target
    path = req.path
    query = req.query
    segments = path.split('/', remove_empty: true)

    case path
    when "/watch"
      if id = query["v"]?
        targets << Target.new(Kind::Video, id)
      end
      add_playlist(targets, query["list"]?)
    when "/embed", "/embed/"
      add_playlist(targets, query["list"]?)
    when .starts_with?("/embed/")
      id = segments[1]? || ""
      targets << Target.new(Kind::Video, id) if id != "videoseries"
      add_playlist(targets, query["list"]?)
      query["playlist"]?.try &.split(',').each do |video_id|
        targets << Target.new(Kind::Video, video_id)
      end
    when "/latest_version"
      targets << Target.new(Kind::Video, query["id"]? || "")
    when "/download"
      targets << Target.new(Kind::Video, req.body["id"]? || "")
    when .starts_with?("/companion/")
      classify_companion(targets, segments[1..], query, req.body)
    when .starts_with?("/api/manifest/dash/id/")
      id = segments[4]? || ""
      targets << Target.new(Kind::Video, id) if id != "videoplayback"
    when .starts_with?("/channel/")
      classify_channel(targets, segments[1]?, segments[2]?)
    when .starts_with?("/api/v1/channels/")
      if segments[3]? == "comments" && segments.size == 5
        # /api/v1/channels/comments/:ucid
        targets << Target.new(Kind::Channel, segments[4])
      else
        classify_channel(targets, segments[3]?, segments[4]?)
      end
    when .starts_with?("/feed/channel/")
      targets << Target.new(Kind::Channel, segments[2]? || "")
    when .starts_with?("/post/"), .starts_with?("/api/v1/post/")
      targets << Target.new(Kind::Channel, query["ucid"]? || "")
    when "/playlist"
      add_playlist(targets, query["list"]? || "")
    when .starts_with?("/feed/playlist/")
      add_playlist(targets, segments[2]? || "")
    when .starts_with?("/api/v1/playlists/")
      add_playlist(targets, segments[3]? || "")
    when .starts_with?("/api/v1/auth/playlists/")
      # /api/v1/auth/playlists/:plid[/videos]
      if req.method == "GET" && segments.size == 5
        add_playlist(targets, segments[4])
      elsif req.method == "POST" && segments[5]? == "videos"
        targets << Target.new(Kind::Video, req.json_video_id || "")
      end
    when "/playlist_ajax"
      if query["action"]? == "add_video"
        targets << Target.new(Kind::Video, query["video_id"]? || "")
      end
    when "/subscription_ajax"
      if query["action"]? == "create_subscription_to_channel"
        targets << Target.new(Kind::Channel, query["c"]? || "")
      end
    when .starts_with?("/api/v1/auth/subscriptions/")
      if req.method == "POST"
        targets << Target.new(Kind::Channel, segments[4]? || "")
      end
    when .starts_with?("/show/"), "/mix", .starts_with?("/api/v1/mixes/"),
         "/watch_videos", "/subscribe_playlist", "/api/v1/auth/notifications",
         "/api/v1/auth/import/invidious"
      targets << Target.new(Kind::Deny)
    when "/data_control"
      # Imports (subscriptions, playlists, watch history)
      targets << Target.new(Kind::Deny) if req.method == "POST"
    else
      if segments[0]? == "api" && segments[1]? == "v1" && VIDEO_API_ENDPOINTS.includes?(segments[2]?)
        targets << Target.new(Kind::Video, segments[3]? || "")
      end
    end

    return targets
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

  # Invidious companion endpoints that mint stream URLs or serve captions
  # for a given video ID. Its `/videoplayback` only accepts URLs minted by
  # those endpoints.
  private def classify_companion(targets : Array(Target), segments : Array(String), query : URI::Params, body : URI::Params)
    case segments.join('/')
    when "latest_version"
      targets << Target.new(Kind::Video, query["id"]? || "")
    when "download"
      targets << Target.new(Kind::Video, body["id"]? || "")
    when .starts_with?("api/manifest/dash/id/")
      targets << Target.new(Kind::Video, segments[4]? || "")
    when .starts_with?("api/v1/captions/")
      targets << Target.new(Kind::Video, segments[3]? || "")
    end
  end

  # Decides whether the targets are all approved. The block resolves the
  # channel ID of a video, and must return nil when it can't be resolved.
  def allowed?(targets : Array(Target), approval : Approval, & : String -> String?) : Bool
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

  def filter_ucid(items : Array(T), approval : Approval?) : Array(T) forall T
    return items if approval.nil?
    return items.select { |item| approval.channel?(item.ucid) }
  end

  # -------------------
  #  Request handling
  # -------------------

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

    approval = Approval.new(Invidious::Database::Users.select_subscriptions_union(CONFIG.admins).to_set)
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

    req = RequestView.new(
      method: env.request.method,
      path: env.request.path,
      query: env.params.query,
      body: form_body(env),
      json_video_id: json_video_id(env),
    )

    targets = classify(req)
    return true if targets.empty?

    user = yield
    return true if admin?(user)

    approval = self.approval(env, user).not_nil!
    return true if allowed?(targets, approval) { |id| video_channel(id) }

    deny(env)
    return false
  end

  private def form_body(env : HTTP::Server::Context) : URI::Params
    return URI::Params.new if env.request.method != "POST"

    if env.request.path.starts_with?("/companion/")
      # The body is forwarded as-is to Invidious companion: read it
      # without consuming it.
      raw = env.request.body.try &.gets_to_end || ""
      env.request.body = IO::Memory.new(raw)
      return URI::Params.parse(raw)
    end

    return env.params.body
  end

  private def json_video_id(env : HTTP::Server::Context) : String?
    return nil if env.request.method != "POST" || !env.request.path.starts_with?("/api/v1/auth/playlists/")
    return env.params.json["videoId"]?.try &.as?(String)
  rescue
    return nil
  end

  def deny(env : HTTP::Server::Context)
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

    env.set "halted_status", 403
    env.set "halted_body", body
  end
end
