require "../spec_helper"
require "../../src/invidious/jobs.cr"
require "../../src/invidious/jobs/*"
require "../../src/invidious/config.cr"
require "../../src/invidious/user/preferences.cr"
require "../../src/invidious/user/user.cr"
require "../../src/invidious/restricted_mode.cr"
require "../../src/invidious/comments/youtube.cr"

# Allow this file to be executed independently of other specs
{% if !@type.has_constant?("CONFIG") %}
  CONFIG = Config.from_yaml("")
{% end %}

{% if !@type.has_constant?("MAX_ITEMS_PER_PAGE") %}
  MAX_ITEMS_PER_PAGE = 1500
{% end %}

private alias RM = Invidious::RestrictedMode

private APPROVED_UCID   = "UCapprovedapprovedapprov"
private UNAPPROVED_UCID = "UCunapprovedunapprovedun"
private APPROVED_VIDEO  = "approved001"
private OTHER_VIDEO     = "unapproved1"
private UNKNOWN_VIDEO   = "unknownvid1"

private record FilterItem, ucid : String, id : String

private def restricted_config(yaml)
  config = Config.from_yaml(yaml)
  File.open(File::NULL, "w") { |io| config.process_deprecation(io) }
  return config
end

# Routes registered in src/invidious/routing.cr, matched the same way Kemal
# does (radix tree keyed by "/<method><path>"), so the specs exercise the
# real route patterns and URL parameters.
private ROUTING_SOURCE = File.read(File.join(__DIR__, "../../src/invidious/routing.cr"))

private REGISTERED_ROUTES = ROUTING_SOURCE.scan(/^\s*(get|post|put|delete|patch|options)\s+"([^"]+)"/m).map do |match|
  {match[1].upcase, match[2]}
end

private ROUTE_TREE = begin
  tree = Radix::Tree(String).new
  REGISTERED_ROUTES.each { |method, path| tree.add("/#{method.downcase}#{path}", path) }
  tree
end

private def request(path, query = "", method = "GET", body = "", json_video_id = nil,
                    content_type = (method == "POST" ? "application/x-www-form-urlencoded" : nil))
  lookup = ROUTE_TREE.find("/#{method.downcase}#{path}")
  raise "No route registered for #{method} #{path}" if !lookup.found?

  RM::RequestView.new(
    method: method,
    route: lookup.payload,
    path: path,
    params: lookup.params,
    query: URI::Params.parse(query),
    body: URI::Params.parse(body),
    json_video_id: json_video_id,
    raw_query: query,
    raw_body: body,
    content_type: content_type,
  )
end

private def approval
  RM::Approval.new(Set{APPROVED_UCID})
end

# Synthetic resolver: video ID => channel ID (nil when unknown)
private def resolve(id : String) : String?
  case id
  when APPROVED_VIDEO then APPROVED_UCID
  when OTHER_VIDEO    then UNAPPROVED_UCID
  else                     nil
  end
end

private def allowed?(req)
  RM.allowed?(RM.classify(req), approval) { |id| resolve(id) }
end

private def make_user(email)
  Invidious::User.new({
    updated:           Time.utc,
    notifications:     [] of String,
    subscriptions:     [] of String,
    email:             email,
    preferences:       Preferences.from_json("{}"),
    password:          nil,
    token:             "",
    watched:           [] of String,
    feed_needs_update: false,
  })
end

# Shape returned by Channels::Community.fetch_channel_community_post: the
# top level authorId is the requested channel, the post authorId comes from
# YouTube.
private def community_post(requested : String, authors : Array(String)) : String
  JSON.build do |json|
    json.object do
      json.field "authorId", requested
      json.field "singlePost", true
      json.field "comments" do
        json.array do
          authors.each do |author|
            json.object do
              json.field "authorId", author
              json.field "postId", "Ugkx"
            end
          end
        end
      end
    end
  end
end

# Continuation tokens are built the way Invidious builds them
# (Protodec, URL safe base64, percent encoded padding).
private def encode_token(object, percent = true) : String
  token = Protodec::Any.cast_json(object)
    .try { |i| Protodec::Any.from_json(i) }
    .try { |i| Base64.urlsafe_encode(i) }
  return percent ? URI.encode_www_form(token) : token
end

# `params` of the first page of the videos tab (see
# Channel::Tabs.make_initial_videos_ctoken)
private def videos_tab_params(cursor_channel : String? = nil) : String
  tab = {"2:embedded" => {"1:string" => "00000000-0000-0000-0000-000000000000"}, "4:varint" => 4_i64}
  if cursor_channel
    return encode_token({"110:embedded" => {"3:embedded" => {"15:embedded" => tab, "16:string" => cursor_channel}}})
  end
  return encode_token({"110:embedded" => {"3:embedded" => {"15:embedded" => tab}}})
end

# Continuation of a channel tab (videos, shorts, streams): a browse request
# of the channel (see Channel::Tabs.channel_ctoken_wrap)
private def channel_tab_token(ucid : String, params : String = videos_tab_params, percent = true) : String
  return encode_token({"80226972:embedded" => {"2:string" => ucid, "3:string" => params}}, percent)
end

# Routes that send the client token to YouTube as a channel browse request,
# and the field of the tab message (`110.3.<field>` in the `params`) that
# the code's own builder produces for them (see Channel::Tabs)
private CHANNEL_TAB_FIELDS = {
  "/channel/#{APPROVED_UCID}"                 => 15,
  "/channel/#{APPROVED_UCID}/home"            => 15,
  "/channel/#{APPROVED_UCID}/videos"          => 15,
  "/channel/#{APPROVED_UCID}/shorts"          => 10,
  "/channel/#{APPROVED_UCID}/streams"         => 14,
  "/api/v1/channels/#{APPROVED_UCID}/videos"  => 15,
  "/api/v1/channels/#{APPROVED_UCID}/shorts"  => 10,
  "/api/v1/channels/#{APPROVED_UCID}/streams" => 14,
}

private CHANNEL_TAB_PATHS = CHANNEL_TAB_FIELDS.keys

# `params` of a channel tab: `{110: {3: {<field>: tab}}}`
private def tab_params(field : Int32, tab, percent = true) : String
  return encode_token({"110:embedded" => {"3:embedded" => {"#{field}:embedded" => tab}}}, percent)
end

# Shape of the following pages: the tab message carries an opaque cursor
private def next_page_token(ucid : String, field : Int32, cursor : String) : String
  tab = {
    "1:embedded" => {"1:string" => cursor},
    "2:embedded" => {"1:string" => "00000000-0000-0000-0000-000000000000"},
    "8:embedded" => {"1:string" => "00000000-0000-0000-0000-000000000000", "3:varint" => 4_i64},
  }
  return encode_token({"80226972:embedded" => {
    "2:string" => ucid, "3:string" => tab_params(field, tab), "35:string" => "browse-feed#{ucid}videos102",
  }})
end

# Token of the code's own builder for the tab of *field*
private def builder_token(ucid : String, field : Int32, sort_by = "newest") : String
  case field
  when 15 then Invidious::Channel::Tabs.make_initial_videos_ctoken(ucid, sort_by)
  when 10 then Invidious::Channel::Tabs.make_initial_shorts_ctoken(ucid, sort_by)
  else         Invidious::Channel::Tabs.make_initial_livestreams_ctoken(ucid, sort_by)
  end
end

# Channel tab token whose tab message is {1: {1: *hidden*}}
private def hidden_tab_token(field : Int32, hidden : String) : String
  return channel_tab_token(APPROVED_UCID, tab_params(field, {"1:embedded" => {"1:string" => hidden}}))
end

private def nested_base64(text : String, layers : Int32) : String
  layers.times { text = Base64.urlsafe_encode(text) }
  return text
end

# Every character percent encoded, twice
private def double_percent(text : String) : String
  return text.each_char.map { |char| "%%25%02X" % char.ord }.join
end

# Encodings of *text* that a lenient decoder could still read
private def evasive_encodings(text : String) : Array(String)
  b64 = Base64.strict_encode(text)
  unpadded = Base64.urlsafe_encode(text, padding: false)
  return [
    nested_base64(text, 3),
    nested_base64(text, 7),
    nested_base64(text, 20),
    double_percent(text),
    double_percent(Base64.urlsafe_encode(text)),
    b64[0, 8] + "\n" + b64[8..],
    b64[0, 8] + "\r\n " + b64[8..],
    unpadded + "=",
    unpadded + "===",
    b64.rstrip('=') + "=x",
  ]
end

# Query string carrying a continuation token
private def ctoken(token : String) : String
  return "continuation=#{URI.encode_www_form(token)}"
end

# Video comments continuation in which only the inner video ID differs
# (see Comments.produce_continuation)
private def mixed_comments_token(outer : String, inner : String) : String
  return encode_token({
    "2:embedded" => {"2:string" => outer},
    "3:varint"   => 6_i64,
    "6:embedded" => {"1:string" => "", "4:embedded" => {"4:string" => inner, "6:varint" => 0_i64}, "5:varint" => 20_i64},
  })
end

Spectator.describe Invidious::RestrictedMode do
  context "activation" do
    it "is inactive with the default configuration" do
      expect(RM.active?(restricted_config(""))).to eq(false)
    end

    it "requires an explicit opt-in" do
      config = restricted_config <<-YAML
        restricted_mode:
          enabled: true
        YAML

      expect(RM.active?(config)).to eq(true)
    end

    it "is not enabled by disabling pages" do
      config = restricted_config <<-YAML
        pages_enabled:
          popular: false
          trending: false
          search: false
        YAML
      expect(RM.active?(config)).to eq(false)

      expect(RM.active?(restricted_config("popular_enabled: false"))).to eq(false)
    end

    it "only exempts configured administrators" do
      config = restricted_config("admins: [\"parent\"]")

      expect(RM.admin?(make_user("parent"), config)).to eq(true)
      expect(RM.admin?(make_user("child"), config)).to eq(false)
      expect(RM.admin?(nil, config)).to eq(false)
    end

    it "matches administrators without regard to case" do
      # Account emails are stored lowercase
      config = restricted_config("admins: [\"Parent@Example.com\"]")

      expect(RM.admin?(make_user("parent@example.com"), config)).to eq(true)
      expect(RM.admin_email?("PARENT@example.COM", config)).to eq(true)
      expect(RM.admin_email?("child@example.com", config)).to eq(false)
      expect(RM.admin_emails(config)).to eq(["parent@example.com"])
    end
  end

  context "approved channels" do
    it "only uses the configured allowlist by default" do
      config = restricted_config <<-YAML
        restricted_mode:
          enabled: true
          allowed_channels: ["#{APPROVED_UCID}"]
        YAML

      expect(RM.use_admin_subscriptions?(config)).to eq(false)
      expect(RM.approved_channels(config, ["UCadminsubscriptionsubsc"])).to eq(Set{APPROVED_UCID})
    end

    it "combines the allowlist and the administrators' subscriptions when opted in" do
      config = restricted_config <<-YAML
        restricted_mode:
          enabled: true
          admin_subscriptions: true
          allowed_channels: ["#{APPROVED_UCID}"]
        YAML

      channels = RM.approved_channels(config, ["UCadminsubscriptionsubsc"])
      expect(channels).to eq(Set{APPROVED_UCID, "UCadminsubscriptionsubsc"})
    end

    it "can be limited to the configured allowlist" do
      config = restricted_config <<-YAML
        restricted_mode:
          enabled: true
          admin_subscriptions: false
          allowed_channels: ["#{APPROVED_UCID}"]
        YAML

      expect(RM.approved_channels(config, ["UCadminsubscriptionsubsc"])).to eq(Set{APPROVED_UCID})
      expect(RM.use_admin_subscriptions?(config)).to eq(false)
    end

    it "is empty (nothing can be watched) without any source" do
      config = restricted_config("restricted_mode:\n  enabled: true\n")
      expect(RM.approved_channels(config, [] of String)).to be_empty
    end
  end

  context "routing" do
    it "has an explicit decision for every registered route" do
      expect(REGISTERED_ROUTES.size).to be > 100

      REGISTERED_ROUTES.each do |method, route|
        req = RM::RequestView.new(method: method, route: route, path: route)
        expect(RM.classify(req)).not_to be_nil, "#{method} #{route} has no restricted mode policy"
      end
    end

    it "fails closed on routes without a policy" do
      req = RM::RequestView.new(method: "GET", route: "/api/v1/new_endpoint/:id", path: "/api/v1/new_endpoint/x")
      expect(RM.classify(req)).to be_nil
      expect(RM.allowed?(RM.classify(req), approval) { |id| resolve(id) }).to eq(false)
    end

    it "treats HEAD like GET" do
      req = RM::RequestView.new(method: "HEAD", route: "/watch", path: "/watch", query: URI::Params.parse("v=#{OTHER_VIDEO}"))
      expect(RM.allowed?(RM.classify(req), approval) { |id| resolve(id) }).to eq(false)
    end

    it "refuses YouTube catalog surfaces even when the pages are enabled" do
      {
        request("/feed/popular"), request("/feed/trending"),
        request("/api/v1/popular"), request("/api/v1/trending"),
        request("/api/v1/search", "q=a"), request("/api/v1/search/suggestions", "q=a"),
        request("/api/v1/hashtag/abc"), request("/hashtag/abc"),
        request("/api/v1/resolveurl", "url=https://youtube.com/@x"),
        request("/redirect", "referer=/watch"),
      }.each do |req|
        expect(allowed?(req)).to eq(false), "#{req.method} #{req.path}"
      end
    end

    it "only forwards known Invidious companion endpoints" do
      expect(allowed?(request("/companion/youtubei/v1/player", method: "POST", body: ""))).to eq(false)
      expect(allowed?(request("/companion/api/v1/videos/#{APPROVED_VIDEO}"))).to eq(false)
      expect(allowed?(request("/companion/something/else"))).to eq(false)

      expect(allowed?(request("/companion/videoplayback", "expire=1&id=o-abc"))).to eq(true)
      expect(allowed?(request("/companion/latest_version", method: "OPTIONS"))).to eq(true)
    end

    it "refuses encoded or non canonical companion paths" do
      {
        request("/companion/latest%5Fversion", "id=#{OTHER_VIDEO}"),
        request("/companion/%6Catest_version", "id=#{OTHER_VIDEO}"),
        request("/companion/latest_version%3Fid=#{OTHER_VIDEO}"),
        request("/companion/videoplayback%2F..%2Flatest_version", "id=#{OTHER_VIDEO}"),
        request("/companion/videoplayback/../latest_version", "id=#{OTHER_VIDEO}"),
        request("/companion/./latest_version", "id=#{APPROVED_VIDEO}"),
        request("/companion//latest_version", "id=#{APPROVED_VIDEO}"),
        request("/companion/latest_version/", "id=#{APPROVED_VIDEO}"),
        request("/companion/Latest_version", "id=#{APPROVED_VIDEO}"),
        request("/companion/VideoPlayback", "expire=1"),
        request("/companion/videoplayback%00", "expire=1"),
        request("/companion/api/manifest/dash/id/#{APPROVED_VIDEO}%2F..%2F#{OTHER_VIDEO}"),
        request("/companion/api/v1/captions/#{APPROVED_VIDEO}%2F..%2F#{OTHER_VIDEO}"),
        request("/companion/api/manifest/dash/id/%61pproved001"),
      }.each do |req|
        expect(allowed?(req)).to eq(false), "#{req.method} #{req.path}?#{req.raw_query}"
      end
    end

    it "refuses ambiguous companion parameters" do
      {
        # The first decoded `id` differs from the first raw `id=`
        request("/companion/latest_version", "%69d=#{APPROVED_VIDEO}&id=#{OTHER_VIDEO}"),
        request("/companion/latest_version", "i%64=#{APPROVED_VIDEO}&id=#{OTHER_VIDEO}"),
        request("/companion/latest_version", "id=#{APPROVED_VIDEO}&id=#{OTHER_VIDEO}"),
        request("/companion/latest_version", "id=#{APPROVED_VIDEO}&%69d=#{OTHER_VIDEO}"),
        request("/companion/download", method: "POST", body: "id=#{APPROVED_VIDEO}&id=#{OTHER_VIDEO}"),
        request("/companion/download", method: "POST", body: "%69d=#{APPROVED_VIDEO}&id=#{OTHER_VIDEO}"),
        # Only URL-encoded forms are parsed the same way on both sides
        request("/companion/download", method: "POST", content_type: "multipart/form-data; boundary=b",
          body: "--b\r\nContent-Disposition: form-data; name=\"id\"\r\n\r\n#{OTHER_VIDEO}\r\n--b--\r\n&id=#{APPROVED_VIDEO}&"),
        request("/companion/download", method: "POST", content_type: "application/json", body: "id=#{APPROVED_VIDEO}"),
        request("/companion/download", method: "POST", content_type: nil, body: "id=#{APPROVED_VIDEO}"),
      }.each do |req|
        expect(allowed?(req)).to eq(false), "#{req.method} #{req.path}?#{req.raw_query} #{req.raw_body}"
      end
    end

    it "allows the canonical companion endpoints of approved videos" do
      {
        request("/companion/latest_version", "id=#{APPROVED_VIDEO}&itag=18&local=true"),
        request("/companion/api/manifest/dash/id/#{APPROVED_VIDEO}", "local=true"),
        request("/companion/api/v1/captions/#{APPROVED_VIDEO}", "label=English+%28auto%29"),
        request("/companion/download", method: "POST", body: "id=#{APPROVED_VIDEO}&title=a+b&download_widget=%7B%22itag%22%3A18%7D"),
        request("/companion/download", method: "POST", content_type: "Application/X-WWW-Form-Urlencoded; charset=UTF-8", body: "id=#{APPROVED_VIDEO}"),
        request("/companion/videoplayback", "expire=1&id=o-abc&host=rr1.googlevideo.com"),
      }.each do |req|
        expect(allowed?(req)).to eq(true), "#{req.method} #{req.path}?#{req.raw_query} #{req.raw_body}"
      end
    end

    it "checks thumbnails and storyboards of videos" do
      expect(allowed?(request("/vi/#{APPROVED_VIDEO}/hqdefault.jpg"))).to eq(true)
      expect(allowed?(request("/vi/#{APPROVED_VIDEO}/maxres.jpg"))).to eq(true)
      expect(allowed?(request("/sb/i/#{APPROVED_VIDEO}/storyboard3_L1/M0.jpg", "sigh=x"))).to eq(true)
      expect(allowed?(request("/sb/i9/#{APPROVED_VIDEO}/storyboard3_L2/M1.jpg", "sigh=x", "OPTIONS"))).to eq(true)

      expect(allowed?(request("/vi/#{OTHER_VIDEO}/hqdefault.jpg"))).to eq(false)
      expect(allowed?(request("/vi/#{UNKNOWN_VIDEO}/mqdefault.jpg"))).to eq(false)
      expect(allowed?(request("/vi/..%2F#{OTHER_VIDEO}/hqdefault.jpg"))).to eq(false)
      expect(allowed?(request("/sb/i/#{OTHER_VIDEO}/storyboard3_L1/M0.jpg", "sigh=x"))).to eq(false)
    end

    it "passes media proxies not tied to a video ID through (documented limitation)" do
      {
        request("/videoplayback", "expire=1&id=o-abc"),
        request("/api/manifest/hls_variant/abc"),
        request("/api/manifest/dash/id/videoplayback", "expire=1"),
      }.each do |req|
        expect(RM.classify(req)).to eq([] of RM::Target), req.path
      end
    end
  end

  context "watching" do
    it "allows videos of approved channels" do
      expect(allowed?(request("/watch", "v=#{APPROVED_VIDEO}"))).to eq(true)
      expect(allowed?(request("/embed/#{APPROVED_VIDEO}"))).to eq(true)
      expect(allowed?(request("/api/v1/videos/#{APPROVED_VIDEO}"))).to eq(true)
      expect(allowed?(request("/latest_version", "id=#{APPROVED_VIDEO}&itag=18&local=true"))).to eq(true)
      expect(allowed?(request("/api/manifest/dash/id/#{APPROVED_VIDEO}", "local=true"))).to eq(true)
      expect(allowed?(request("/companion/latest_version", "id=#{APPROVED_VIDEO}&itag=18"))).to eq(true)
    end

    it "refuses videos of other channels on every playback surface" do
      {
        request("/watch", "v=#{OTHER_VIDEO}"),
        request("/embed/#{OTHER_VIDEO}"),
        request("/embed/#{APPROVED_VIDEO}", "playlist=#{APPROVED_VIDEO},#{OTHER_VIDEO}"),
        request("/latest_version", "id=#{OTHER_VIDEO}&itag=18&local=true"),
        request("/download", method: "POST", body: "id=#{OTHER_VIDEO}&title=x"),
        request("/api/manifest/dash/id/#{OTHER_VIDEO}", "local=true"),
        request("/companion/latest_version", "id=#{OTHER_VIDEO}&itag=18"),
        request("/companion/api/manifest/dash/id/#{OTHER_VIDEO}"),
        request("/companion/api/v1/captions/#{OTHER_VIDEO}", "label=English"),
        request("/companion/download", method: "POST", body: "id=#{OTHER_VIDEO}&title=x"),
      }.each do |req|
        expect(allowed?(req)).to eq(false), "#{req.path}?#{req.query}"
      end

      RM::VIDEO_API_ENDPOINTS.each do |endpoint|
        expect(allowed?(request("/api/v1/#{endpoint}/#{OTHER_VIDEO}"))).to eq(false)
        expect(allowed?(request("/api/v1/#{endpoint}/#{APPROVED_VIDEO}"))).to eq(true)
      end
    end

    it "fails closed for videos whose channel can't be resolved" do
      expect(allowed?(request("/watch", "v=#{UNKNOWN_VIDEO}"))).to eq(false)
      expect(allowed?(request("/watch", "v="))).to eq(false)
      expect(allowed?(request("/latest_version", "itag=18"))).to eq(false)
      expect(allowed?(request("/watch", "v=../../etc"))).to eq(false)
    end

    it "checks the video of the short URL redirects" do
      {"watch", "shorts", "live", "w", "v", "e"}.each do |prefix|
        expect(allowed?(request("/#{prefix}/#{OTHER_VIDEO}"))).to eq(false)
        expect(allowed?(request("/#{prefix}/#{APPROVED_VIDEO}"))).to eq(true)
      end
    end

    it "does not trust client supplied channel IDs" do
      req = request("/watch", "v=#{OTHER_VIDEO}&ucid=#{APPROVED_UCID}&channel_id=#{APPROVED_UCID}")
      expect(allowed?(req)).to eq(false)
    end
  end

  context "browsing" do
    it "allows approved channel pages" do
      expect(allowed?(request("/channel/#{APPROVED_UCID}"))).to eq(true)
      expect(allowed?(request("/channel/#{APPROVED_UCID}/videos"))).to eq(true)
      expect(allowed?(request("/channel/#{APPROVED_UCID}/shorts"))).to eq(true)
      expect(allowed?(request("/api/v1/channels/#{APPROVED_UCID}/videos"))).to eq(true)
      expect(allowed?(request("/feed/channel/#{APPROVED_UCID}"))).to eq(true)
      expect(allowed?(request("/post/Ugkx123", "ucid=#{APPROVED_UCID}"))).to eq(true)
    end

    it "refuses other channels" do
      expect(allowed?(request("/channel/#{UNAPPROVED_UCID}"))).to eq(false)
      expect(allowed?(request("/channel/#{UNAPPROVED_UCID}/videos"))).to eq(false)
      expect(allowed?(request("/api/v1/channels/#{UNAPPROVED_UCID}"))).to eq(false)
      expect(allowed?(request("/api/v1/channels/comments/#{UNAPPROVED_UCID}"))).to eq(false)
      expect(allowed?(request("/api/v1/channels/#{UNAPPROVED_UCID}/search", "q=a"))).to eq(false)
      expect(allowed?(request("/feed/channel/#{UNAPPROVED_UCID}"))).to eq(false)
      expect(allowed?(request("/post/Ugkx123", "ucid=#{UNAPPROVED_UCID}"))).to eq(false)
      expect(allowed?(request("/post/Ugkx123"))).to eq(false)
      expect(allowed?(request("/api/v1/post/Ugkx123/comments"))).to eq(false)
    end

    it "refuses channel tabs listing third party content, even on approved channels" do
      RM::BLOCKED_CHANNEL_TABS.each do |tab|
        expect(allowed?(request("/channel/#{APPROVED_UCID}/#{tab}"))).to eq(false)
        expect(allowed?(request("/api/v1/channels/#{APPROVED_UCID}/#{tab}"))).to eq(false)
      end
    end

    it "leaves unrelated pages alone" do
      {"/", "/preferences", "/login", "/feed/subscriptions", "/feed/history",
       "/search", "/c/SomeBrand", "/feeds/videos.xml"}.each do |path|
        expect(RM.classify(request(path))).to eq([] of RM::Target), path
      end
    end
  end

  context "playlists" do
    it "only allows playlists created on this instance" do
      expect(allowed?(request("/playlist", "list=IVabcdef"))).to eq(true)
      expect(allowed?(request("/api/v1/playlists/IVabcdef"))).to eq(true)
      expect(allowed?(request("/watch", "v=#{APPROVED_VIDEO}&list=IVabcdef"))).to eq(true)

      expect(allowed?(request("/playlist", "list=PLyoutube"))).to eq(false)
      expect(allowed?(request("/playlist"))).to eq(false)
      expect(allowed?(request("/api/v1/playlists/PLyoutube"))).to eq(false)
      expect(allowed?(request("/api/v1/auth/playlists/PLyoutube"))).to eq(false)
      expect(allowed?(request("/feed/playlist/PLyoutube"))).to eq(false)
      expect(allowed?(request("/watch", "v=#{APPROVED_VIDEO}&list=PLyoutube"))).to eq(false)
      expect(allowed?(request("/embed/", "list=PLyoutube"))).to eq(false)
      expect(allowed?(request("/embed/videoseries", "list=PLyoutube"))).to eq(false)
    end

    it "refuses mixes, shows and saving YouTube playlists" do
      expect(allowed?(request("/mix", "list=RD#{APPROVED_VIDEO}"))).to eq(false)
      expect(allowed?(request("/api/v1/mixes/RD#{APPROVED_VIDEO}"))).to eq(false)
      expect(allowed?(request("/watch_videos", "video_ids=#{APPROVED_VIDEO}"))).to eq(false)
      expect(allowed?(request("/show/PLyoutube"))).to eq(false)
      expect(allowed?(request("/subscribe_playlist", "list=PLyoutube"))).to eq(false)
    end

    it "only allows adding videos of approved channels to playlists" do
      expect(allowed?(request("/playlist_ajax", "action=add_video&video_id=#{APPROVED_VIDEO}&playlist_id=IVx", "POST"))).to eq(true)
      expect(allowed?(request("/playlist_ajax", "action=add_video&video_id=#{OTHER_VIDEO}&playlist_id=IVx", "POST"))).to eq(false)
      expect(allowed?(request("/playlist_ajax", "action=remove_video&set_video_id=x&playlist_id=IVx", "POST"))).to eq(true)

      expect(allowed?(request("/api/v1/auth/playlists/IVx/videos", method: "POST", json_video_id: APPROVED_VIDEO))).to eq(true)
      expect(allowed?(request("/api/v1/auth/playlists/IVx/videos", method: "POST", json_video_id: OTHER_VIDEO))).to eq(false)
      expect(allowed?(request("/api/v1/auth/playlists/IVx/videos", method: "POST"))).to eq(false)
    end
  end

  context "account changes" do
    it "only allows subscribing to approved channels" do
      expect(allowed?(request("/subscription_ajax", "action=create_subscription_to_channel&c=#{APPROVED_UCID}", "POST"))).to eq(true)
      expect(allowed?(request("/subscription_ajax", "action=create_subscription_to_channel&c=#{UNAPPROVED_UCID}", "POST"))).to eq(false)
      expect(allowed?(request("/subscription_ajax", "action=remove_subscriptions&c=#{UNAPPROVED_UCID}", "POST"))).to eq(true)

      expect(allowed?(request("/api/v1/auth/subscriptions/#{APPROVED_UCID}", method: "POST"))).to eq(true)
      expect(allowed?(request("/api/v1/auth/subscriptions/#{UNAPPROVED_UCID}", method: "POST"))).to eq(false)
      expect(allowed?(request("/api/v1/auth/subscriptions/#{UNAPPROVED_UCID}", method: "DELETE"))).to eq(true)
    end

    it "refuses imports and notification streams" do
      expect(allowed?(request("/data_control", method: "POST"))).to eq(false)
      expect(allowed?(request("/data_control"))).to eq(true)
      expect(allowed?(request("/api/v1/auth/import/invidious", method: "POST"))).to eq(false)
      expect(allowed?(request("/api/v1/auth/notifications"))).to eq(false)
      expect(allowed?(request("/api/v1/auth/notifications", method: "POST"))).to eq(false)
    end
  end

  context "filtering" do
    it "removes recommendations of other channels" do
      related = [
        {"id" => APPROVED_VIDEO, "ucid" => APPROVED_UCID},
        {"id" => OTHER_VIDEO, "ucid" => UNAPPROVED_UCID},
        {"id" => UNKNOWN_VIDEO},
      ]

      expect(RM.filter_related(related, approval).map(&.["id"])).to eq([APPROVED_VIDEO])
    end

    it "prunes the recommendations of a video" do
      raw = %({"relatedVideos": [
        {"id": "#{APPROVED_VIDEO}", "ucid": "#{APPROVED_UCID}"},
        {"id": "#{OTHER_VIDEO}", "ucid": "#{UNAPPROVED_UCID}"},
        {"id": "#{UNKNOWN_VIDEO}"}
      ]})
      video = Video.new({id: APPROVED_VIDEO, info: JSON.parse(raw).as_h, updated: Time.utc})

      RM.prune_video!(video, approval)
      expect(video.related_videos.map(&.["id"])).to eq([APPROVED_VIDEO])

      untouched = Video.new({id: APPROVED_VIDEO, info: JSON.parse(raw).as_h, updated: Time.utc})
      RM.prune_video!(untouched, nil)
      expect(untouched.related_videos.size).to eq(3)
    end

    it "filters items by channel" do
      items = [
        FilterItem.new(APPROVED_UCID, "a"),
        FilterItem.new(UNAPPROVED_UCID, "b"),
      ]

      expect(RM.filter_ucid(items, approval).map(&.id)).to eq(["a"])
      expect(RM.filter_ucid(items, nil).size).to eq(2)
    end
  end

  context "community posts" do
    it "accepts a post that YouTube attributes to the requested channel" do
      expect(RM.post_attributed?(community_post(APPROVED_UCID, [APPROVED_UCID]), APPROVED_UCID)).to eq(true)
    end

    it "refuses a post of another channel requested with an approved ucid" do
      expect(RM.post_attributed?(community_post(APPROVED_UCID, [UNAPPROVED_UCID]), APPROVED_UCID)).to eq(false)
      expect(RM.post_attributed?(community_post(APPROVED_UCID, [APPROVED_UCID, UNAPPROVED_UCID]), APPROVED_UCID)).to eq(false)
    end

    it "fails closed when the post can't be attributed" do
      expect(RM.post_attributed?(community_post(APPROVED_UCID, [] of String), APPROVED_UCID)).to eq(false)
      expect(RM.post_attributed?(community_post(APPROVED_UCID, [""]), APPROVED_UCID)).to eq(false)
      expect(RM.post_attributed?(community_post(UNAPPROVED_UCID, [APPROVED_UCID]), APPROVED_UCID)).to eq(false)
      expect(RM.post_attributed?(%({"authorId": "#{APPROVED_UCID}"}), APPROVED_UCID)).to eq(false)
      expect(RM.post_attributed?(%({"comments": [{"authorId": 1}]}), APPROVED_UCID)).to eq(false)
      expect(RM.post_attributed?("not json", APPROVED_UCID)).to eq(false)
      expect(RM.post_attributed?(community_post("", [""]), "")).to eq(false)
    end
  end

  context "continuation tokens" do
    it "accepts channel tab continuations of the approved channel of the path" do
      CHANNEL_TAB_FIELDS.each do |path, field|
        {"newest", "popular", "oldest"}.each do |sort_by|
          token = builder_token(APPROVED_UCID, field, sort_by)
          expect(allowed?(request(path, ctoken(token)))).to eq(true), "#{path} #{sort_by}"
          expect(allowed?(request(path, ctoken(URI.decode_www_form(token))))).to eq(true), "#{path} #{sort_by}"
        end
        expect(allowed?(request(path, ctoken(next_page_token(APPROVED_UCID, field, Base64.urlsafe_encode("\x08\x01\x12\x04page")))))).to eq(true), path
        expect(allowed?(request(path, ctoken(next_page_token(APPROVED_UCID, field, "CgYIAhAAGAA%3D"))))).to eq(true), path
      end

      expect(allowed?(request("/channel/#{APPROVED_UCID}/videos", ctoken(channel_tab_token(APPROVED_UCID))))).to eq(true)
      expect(allowed?(request("/channel/#{APPROVED_UCID}/videos", ctoken(channel_tab_token(APPROVED_UCID, percent: false))))).to eq(true)
      expect(allowed?(request("/channel/#{APPROVED_UCID}/videos", ctoken(encode_token({"80226972:embedded" => {"2:string" => APPROVED_UCID, "3:string" => videos_tab_params, "35:string" => "browse-feed#{APPROVED_UCID}videos102"}}))))).to eq(true)
    end

    it "refuses channel continuations whose params aren't the tab of the path" do
      other_params = {
        # Other tabs of the channel (see Channels::Playlists, Channels::Community)
        "EglwbGF5bGlzdHMYAyABMAHyBgQKAkIA", "EglwbGF5bGlzdHMYBCABMAHyBgQKAkIA",
        "EgVwb3N0c_IGBAoCSgA%3D",
        encode_token({"2:string" => "channels"}), encode_token({"2:string" => "featured"}),
        encode_token({"2:string" => "courses"}), encode_token({"2:string" => "podcasts"}),
        encode_token({"2:string" => "playlists", "110:embedded" => {"3:embedded" => {"15:embedded" => {"4:varint" => 4_i64}}}}),
        # Tab message with something next to it, or another message
        encode_token({"110:embedded" => {"3:embedded" => {"15:embedded" => {"4:varint" => 4_i64}}}, "2:string" => "playlists"}),
        encode_token({"110:embedded" => {"3:embedded" => {"15:embedded" => {"4:varint" => 4_i64}, "16:varint" => 1_i64}}}),
        encode_token({"110:embedded" => {"3:embedded" => {"15:embedded" => {"4:varint" => 4_i64}}, "4:varint" => 1_i64}}),
        encode_token({"110:embedded" => {"3:embedded" => {"15:0:embedded" => {"4:varint" => 4_i64}, "15:1:embedded" => {"4:varint" => 4_i64}}}}),
        encode_token({"110:embedded" => {"1:embedded" => {"8:string" => ""}}}),
        encode_token({"110:embedded" => {"3:embedded" => {"15:varint" => 4_i64}}}),
        tab_params(15, {} of String => String),
        "", "garbage", "cursor",
      }

      CHANNEL_TAB_FIELDS.each do |path, field|
        # Home of the channel (no params)
        expect(allowed?(request(path, ctoken(encode_token({"80226972:embedded" => {"2:string" => APPROVED_UCID}}))))).to eq(false), path
        expect(allowed?(request(path, ctoken(encode_token({"80226972:embedded" => {"2:string" => APPROVED_UCID, "35:string" => "browse-feed#{APPROVED_UCID}featured"}}))))).to eq(false), path
        # Client side identifier hiding data
        {"browse-feed#{APPROVED_UCID}#{Base64.urlsafe_encode(" #{UNAPPROVED_UCID}")}", "x-browse-feed#{APPROVED_UCID}videos",
         "browse-feed#{APPROVED_UCID}videos102videos102", "browse-feed#{APPROVED_UCID}%55C"}.each do |identifier|
          token = encode_token({"80226972:embedded" => {"2:string" => APPROVED_UCID, "3:string" => videos_tab_params, "35:string" => identifier}})
          expect(allowed?(request("/channel/#{APPROVED_UCID}/videos", ctoken(token)))).to eq(false), identifier
        end
        # Community continuation (see Channels::Community.produce_channel_community_continuation)
        expect(allowed?(request(path, ctoken(Invidious::Channels::Community.produce_channel_community_continuation(APPROVED_UCID, "cursor"))))).to eq(false), path

        other_params.each do |params|
          expect(allowed?(request(path, ctoken(channel_tab_token(APPROVED_UCID, params))))).to eq(false), "#{path} #{params}"
        end

        # The other tabs (videos, shorts, streams)
        {15, 10, 14}.each do |other|
          next if other == field
          expect(allowed?(request(path, ctoken(builder_token(APPROVED_UCID, other))))).to eq(false), "#{path} #{other}"
        end
      end
    end

    it "refuses channel continuations hiding another channel in nested encodings" do
      hidden = " #{UNAPPROVED_UCID}"
      CHANNEL_TAB_FIELDS.each do |path, field|
        expect(allowed?(request(path, ctoken(hidden_tab_token(field, Base64.urlsafe_encode(hidden)))))).to eq(false), path
        evasive_encodings(hidden).each do |encoded|
          expect(allowed?(request(path, ctoken(hidden_tab_token(field, encoded))))).to eq(false), "#{path} #{encoded.inspect}"
        end
        # A protobuf message naming the channel, nested
        message = String.new(Protodec::Any.from_json(Protodec::Any.cast_json({"2:string" => UNAPPROVED_UCID})))
        evasive_encodings(message).each do |encoded|
          expect(allowed?(request(path, ctoken(hidden_tab_token(field, encoded))))).to eq(false), "#{path} #{encoded.inspect}"
        end
        # The approved channel itself, nested, is fine
        expect(allowed?(request(path, ctoken(hidden_tab_token(field, nested_base64(" #{APPROVED_UCID}", 3)))))).to eq(true), path
      end
    end

    it "refuses channel tab continuations of another channel" do
      CHANNEL_TAB_PATHS.each do |path|
        expect(allowed?(request(path, ctoken(channel_tab_token(UNAPPROVED_UCID))))).to eq(false), path
        expect(allowed?(request(path, ctoken(channel_tab_token(UNAPPROVED_UCID, percent: false))))).to eq(false), path
        # Another channel hidden in the token
        expect(allowed?(request(path, ctoken(channel_tab_token(APPROVED_UCID, videos_tab_params(UNAPPROVED_UCID)))))).to eq(false), path
        expect(allowed?(request(path, ctoken(encode_token({"80226972:embedded" => {"2:string" => APPROVED_UCID, "3:string" => videos_tab_params, "35:string" => "browse-feed#{UNAPPROVED_UCID}videos102"}}))))).to eq(false), path
        # Browse ID given twice
        expect(allowed?(request(path, ctoken(encode_token({"80226972:embedded" => {"2:0:string" => APPROVED_UCID, "2:1:string" => UNAPPROVED_UCID, "3:string" => videos_tab_params}}))))).to eq(false), path
        expect(allowed?(request(path, ctoken(encode_token({"80226972:embedded" => {"2:0:string" => UNAPPROVED_UCID, "2:1:string" => APPROVED_UCID, "3:string" => videos_tab_params}}))))).to eq(false), path
      end
    end

    it "refuses channel tab continuations that can't be bound to the channel" do
      approved = channel_tab_token(APPROVED_UCID, percent: false)
      garbage = {
        "", "garbage", "!!!!", "%", "%%3D", "4qmFsgK", approved[0, approved.size // 2],
        Base64.urlsafe_encode("not a protobuf message"), URI.encode_www_form(URI.encode_www_form(approved)),
        # Another browse request, or unknown fields next to the browse ID
        encode_token({"80226972:embedded" => {"2:string" => "FEwhat_to_watch"}}),
        encode_token({"80226972:embedded" => {"3:string" => videos_tab_params}}),
        encode_token({"80226972:embedded" => {"2:string" => APPROVED_UCID, "4:string" => UNAPPROVED_UCID}}),
        encode_token({"80226972:embedded" => {"2:string" => APPROVED_UCID}, "2:string" => UNAPPROVED_UCID}),
        encode_token({"80226972:0:embedded" => {"2:string" => APPROVED_UCID}, "80226972:1:embedded" => {"2:string" => UNAPPROVED_UCID}}),
        encode_token({"80226972:string" => APPROVED_UCID}),
        # Video comments token
        Invidious::Comments.produce_continuation(APPROVED_VIDEO),
      }

      CHANNEL_TAB_PATHS.each do |path|
        garbage.each do |token|
          expect(allowed?(request(path, ctoken(token)))).to eq(false), "#{path} #{token}"
        end

        # Repeated parameter
        expect(allowed?(request(path, "#{ctoken(channel_tab_token(APPROVED_UCID))}&#{ctoken(channel_tab_token(UNAPPROVED_UCID))}"))).to eq(false), path
      end
    end

    it "refuses community cursors (opaque YouTube data, can't be bound to the channel)" do
      # Shape returned by Channels::Community.extract_channel_community_cursor
      cursor = encode_token({"53:embedded" => {"3:embedded" => {"2:string" => "Ugkx-cursor"}, "4:varint" => 2_i64}}, percent: false)
      # Same shape, naming a post of another channel
      foreign_post = encode_token({"53:embedded" => {"3:embedded" => {"2:string" => "UgkxFOREIGNfOREIGNfOREIGNfOREIGNfOR"}, "4:varint" => 2_i64}}, percent: false)
      foreign = encode_token({"53:embedded" => {"3:embedded" => {"2:string" => UNAPPROVED_UCID}}}, percent: false)

      {"/channel/#{APPROVED_UCID}/community", "/channel/#{APPROVED_UCID}/posts",
       "/api/v1/channels/#{APPROVED_UCID}/community", "/api/v1/channels/#{APPROVED_UCID}/posts"}.each do |path|
        # First page: no continuation
        expect(allowed?(request(path))).to eq(true), path
        expect(allowed?(request(path, ctoken(cursor)))).to eq(false), path
        expect(allowed?(request(path, ctoken(foreign_post)))).to eq(false), path
        expect(allowed?(request(path, ctoken(foreign)))).to eq(false), path
        expect(allowed?(request(path, ctoken("garbage!")))).to eq(false), path
        expect(allowed?(request(path, ctoken("")))).to eq(false), path
        expect(allowed?(request(path, ctoken(channel_tab_token(UNAPPROVED_UCID))))).to eq(false), path
      end
    end

    it "accepts video comment continuations of the video of the path" do
      path = "/api/v1/comments/#{APPROVED_VIDEO}"
      expect(allowed?(request(path, ctoken(Invidious::Comments.produce_continuation(APPROVED_VIDEO))))).to eq(true)
      expect(allowed?(request(path, ctoken(URI.decode_www_form(Invidious::Comments.produce_continuation(APPROVED_VIDEO, sort_by: "new")))))).to eq(true)
      # Cursor wrapped by Comments.fetch_youtube with the video of the path
      expect(allowed?(request(path, ctoken("ADSJ_i1Ct4AAAAAAAAAAAAAAAAAAAAAAAA")))).to eq(true)

      # Shape of the tokens returned by YouTube
      # ("Eg0SC2RRdzR3OVdnWGNRGAYyJSIRIgtkUXc0dzlXZ1hjUTAAeAJCEGNvbW1lbnRzLXNlY3Rpb24%3D")
      youtube_token = encode_token({
        "2:embedded" => {"2:string" => APPROVED_VIDEO},
        "3:varint"   => 6_i64,
        "6:embedded" => {"4:embedded" => {"4:string" => APPROVED_VIDEO, "6:varint" => 0_i64}, "15:varint" => 2_i64, "8:string" => "comments-section"},
      })
      expect(allowed?(request(path, ctoken(youtube_token)))).to eq(true)
      expect(allowed?(request(path, ctoken(URI.decode_www_form(youtube_token))))).to eq(true)
      expect(allowed?(request(path, ctoken("Eg0SC2RRdzR3OVdnWGNRGAYyJSIRIgtkUXc0dzlXZ1hjUTAAeAJCEGNvbW1lbnRzLXNlY3Rpb24%3D")))).to eq(false)
    end

    it "refuses video comment continuations of another video" do
      path = "/api/v1/comments/#{APPROVED_VIDEO}"
      expect(allowed?(request(path, ctoken(Invidious::Comments.produce_continuation(OTHER_VIDEO))))).to eq(false)
      expect(allowed?(request(path, ctoken(Invidious::Comments.produce_continuation(UNKNOWN_VIDEO))))).to eq(false)
      expect(allowed?(request(path, ctoken(mixed_comments_token(APPROVED_VIDEO, OTHER_VIDEO))))).to eq(false)
      expect(allowed?(request(path, ctoken(mixed_comments_token(OTHER_VIDEO, APPROVED_VIDEO))))).to eq(false)
      expect(allowed?(request(path, ctoken(encode_token({"2:0:embedded" => {"2:string" => APPROVED_VIDEO}, "2:1:embedded" => {"2:string" => OTHER_VIDEO}}))))).to eq(false)
      expect(allowed?(request(path, ctoken(encode_token({"2:embedded" => {"2:0:string" => APPROVED_VIDEO, "2:1:string" => OTHER_VIDEO}}))))).to eq(false)
    end

    it "refuses video comment continuations hiding another video in nested encodings" do
      path = "/api/v1/comments/#{APPROVED_VIDEO}"
      [nested_base64(OTHER_VIDEO, 7), nested_base64(OTHER_VIDEO, 20), double_percent(OTHER_VIDEO),
       double_percent(Base64.urlsafe_encode(OTHER_VIDEO)),
       Base64.strict_encode(OTHER_VIDEO).insert(6, "\n"), Base64.urlsafe_encode(OTHER_VIDEO, padding: false) + "===",
       "#{Base64.urlsafe_encode(OTHER_VIDEO)}=x"].each do |encoded|
        token = encode_token({
          "2:embedded" => {"2:string" => APPROVED_VIDEO},
          "3:varint"   => 6_i64,
          "6:embedded" => {"1:string" => encoded, "4:embedded" => {"4:string" => APPROVED_VIDEO, "6:varint" => 0_i64}, "5:varint" => 20_i64},
        })
        expect(allowed?(request(path, ctoken(token)))).to eq(false), encoded.inspect
      end
    end

    it "refuses video comment continuations that can't be bound to the video" do
      path = "/api/v1/comments/#{APPROVED_VIDEO}"
      {"", "garbage", "Eg0SC", "%", Base64.urlsafe_encode("not a protobuf message"),
       channel_tab_token(APPROVED_UCID),
       encode_token({"2:embedded" => {"2:string" => APPROVED_VIDEO}, "7:string" => "x"}),
       encode_token({"3:varint" => 6_i64}), "ADSJ!!"}.each do |token|
        expect(allowed?(request(path, ctoken(token)))).to eq(false), token
      end
    end

    it "refuses the continuations of community post comments" do
      expect(allowed?(request("/api/v1/post/Ugkx123/comments", "ucid=#{APPROVED_UCID}"))).to eq(true)
      expect(allowed?(request("/api/v1/post/Ugkx123/comments", "ucid=#{APPROVED_UCID}&#{ctoken(channel_tab_token(APPROVED_UCID))}"))).to eq(false)
    end

    it "ignores the parameter on routes that don't read it" do
      token = ctoken(channel_tab_token(UNAPPROVED_UCID))
      {"/api/v1/channels/#{APPROVED_UCID}", "/api/v1/channels/#{APPROVED_UCID}/latest",
       "/channel/#{APPROVED_UCID}/about", "/feed/channel/#{APPROVED_UCID}",
       # Redirects to the community route, which checks it
       "/api/v1/channels/#{APPROVED_UCID}/comments", "/api/v1/channels/comments/#{APPROVED_UCID}",
       "/watch?v=#{APPROVED_VIDEO}"}.each do |path|
        path, _, query = path.partition('?')
        query = query.empty? ? token : "#{query}&#{token}"
        expect(allowed?(request(path, query))).to eq(true), path
      end
      expect(allowed?(request("/api/v1/channels/#{APPROVED_UCID}/search", "q=a&#{token}"))).to eq(true)
      expect(allowed?(request("/post/Ugkx123", "ucid=#{APPROVED_UCID}&#{token}"))).to eq(true)
    end

    it "refuses the parameter on channel routes without a decision" do
      req = RM::RequestView.new(method: "GET", route: "/api/v1/channels/:ucid/newtab", path: "/api/v1/channels/#{APPROVED_UCID}/newtab",
        params: {"ucid" => APPROVED_UCID}, query: URI::Params.parse(ctoken(channel_tab_token(APPROVED_UCID))))
      expect(allowed?(req)).to eq(false)
      req = RM::RequestView.new(method: "GET", route: "/api/v1/channels/:ucid/newtab", path: "/api/v1/channels/#{APPROVED_UCID}/newtab",
        params: {"ucid" => APPROVED_UCID})
      expect(allowed?(req)).to eq(true)
    end
  end
end
