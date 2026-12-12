require "../spec_helper"
require "../parsers_helper"
require "../../src/invidious/jobs.cr"
require "../../src/invidious/jobs/*"
require "../../src/invidious/config.cr"
require "../../src/invidious/user/preferences.cr"
require "../../src/invidious/user/user.cr"
require "../../src/invidious/restricted_mode.cr"
require "../../src/invidious/descriptions.cr"
require "../../src/invidious/comments/youtube.cr"
require "../../src/invidious/comments/content.cr"
require "../../src/invidious/jsonify/**"
require "../../src/invidious/frontend/comments_youtube.cr"
require "../../src/invidious/frontend/feed_options.cr"
require "../../src/invidious/user/users.cr"

# Allow this file to be executed independently of other specs
{% if !@type.has_constant?("CONFIG") %}
  CONFIG = Config.from_yaml("")
{% end %}

{% if !@type.has_constant?("IV") %}
  alias IV = Invidious
{% end %}

{% if !@type.has_constant?("HOST_URL") %}
  HOST_URL = "http://localhost:3000"
{% end %}

{% if !@type.has_constant?("MAX_ITEMS_PER_PAGE") %}
  MAX_ITEMS_PER_PAGE = 1500
{% end %}

# `Invidious::Descriptions` reads the user of the request
{% if !HTTP::Server::Context::STORE_MAPPINGS.includes?(Invidious::User) %}
  add_context_storage_type(Invidious::User)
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

# Renderer of a post or a comment, with the fields read by
# Channels::Community.extract_channel_community
private def post_renderer(author : String?, id_field : String, id : String) : JSON::Any
  endpoint = author ? %(, "authorEndpoint": {"browseEndpoint": {"browseId": "#{author}"}, "commandMetadata": {"webCommandMetadata": {"url": "/channel/#{author}"}}}) : ""
  JSON.parse(<<-JSON)
    {
      "#{id_field}": "#{id}",
      "authorText": {"runs": [{"text": "Author"}]},
      "authorThumbnail": {"thumbnails": [{"url": "https://yt3.ggpht.com/a/s48-c-k"}]},
      "contentText": {"runs": [{"text": "Hello"}]},
      "publishedTimeText": {"runs": [{"text": "1 day ago"}]},
      "actionButtons": {"commentActionButtonsRenderer": {"likeButton": {"toggleButtonRenderer":
        {"accessibilityData": {"accessibilityData": {"label": "5 likes"}}}}}}
      #{endpoint}
    }
    JSON
end

# Reply continuation of a post, the way YouTube sends it (parsed by
# Channels::Community.extract_channel_community_cursor)
private def post_replies_token(ucid : String) : String
  encode_token({"80226972:embedded" => {"2:string" => ucid, "3:base64" => {"2:string" => "replies"}}})
end

# Item of the `FEpost_detail` page: a post (backstagePostThreadRenderer)
private def raw_post(author : String?, post_id : String = "Ugkx123", replies : Bool = false) : JSON::Any
  thread = {"post" => JSON.parse({"backstagePostRenderer" => post_renderer(author, "postId", post_id)}.to_json)}
  if replies
    thread["comments"] = JSON.parse(<<-JSON)
      {"backstageCommentsRenderer": {"moreText": {"simpleText": "3 comments"},
      "continuations": [{"nextContinuationData": {"continuation": "#{post_replies_token(author || "")}"}}]}}
      JSON
  end
  JSON.parse({"backstagePostThreadRenderer" => thread}.to_json)
end

# Item of the `FEpost_detail` page: a comment thread (of any account)
private def raw_comment_thread(author : String?) : JSON::Any
  JSON.parse({"commentThreadRenderer" => {"comment" => {"commentRenderer" => post_renderer(author, "commentId", "Ugcomment")}}}.to_json)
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

# Synthetic token with the shape of the first page of the tab of *field*
# (the private builders of Channel::Tabs: videos 15, shorts 10, streams 14).
# The classifier only looks at the presence of the parameter, so the exact
# production format doesn't matter.
private def builder_token(ucid : String, field : Int32) : String
  sort = field == 14 ? 12_i64 : 4_i64
  zero = "00000000-0000-0000-0000-000000000000"
  tab = {
    "2:embedded"                                => {"1:string" => zero},
    (field == 14 ? "5:varint" : "4:varint")     => sort,
    (field == 10 ? "7:embedded" : "8:embedded") => {"1:string" => zero, "3:varint" => sort},
  }
  return channel_tab_token(ucid, tab_params(field, tab))
end

# Channel tab token whose tab message is {1: {1: *hidden*}}
private def hidden_tab_token(field : Int32, hidden : String) : String
  return channel_tab_token(APPROVED_UCID, tab_params(field, {"1:embedded" => {"1:string" => hidden}}))
end

private def nested_base64(text : String, layers : Int32) : String
  layers.times { text = Base64.urlsafe_encode(text) }
  return text
end

# Length delimited protobuf field *number* holding *data*
private def raw_field(number : Int32, data : Bytes) : Bytes
  io = IO::Memory.new
  {(number << 3) | 2, data.size}.each do |value|
    value = value.to_u64
    loop do
      byte = (value & 0x7f).to_u8
      value >>= 7
      io.write_byte(value == 0 ? byte : byte | 0x80)
      break if value == 0
    end
  end
  io.write(data)
  return io.to_slice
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

    it "has no prefix policy for channel API routes (a new one is refused)" do
      # Regression: any "GET /api/v1/channels/:ucid..." route used to be
      # classified as approved channel content
      {"/api/v1/channels/:ucid/new_tab", "/api/v1/channels/:ucid/videos/:extra", "/api/v1/channels/:ucidx"}.each do |route|
        req = RM::RequestView.new(method: "GET", route: route, path: route.sub(":ucid", APPROVED_UCID),
          params: {"ucid" => APPROVED_UCID})
        expect(RM.classify(req)).to be_nil, route
        expect(RM.allowed?(RM.classify(req), approval) { |id| resolve(id) }).to eq(false), route
      end

      # The registered ones keep their policy
      {"", "/latest", "/videos", "/shorts", "/streams", "/community", "/posts", "/search", "/comments"}.each do |suffix|
        expect(allowed?(request("/api/v1/channels/#{APPROVED_UCID}#{suffix}"))).to eq(true), suffix
        expect(allowed?(request("/api/v1/channels/#{UNAPPROVED_UCID}#{suffix}"))).to eq(false), suffix
      end
      {"/podcasts", "/releases", "/courses", "/shows", "/playlists", "/channels"}.each do |suffix|
        expect(allowed?(request("/api/v1/channels/#{APPROVED_UCID}#{suffix}"))).to eq(false), suffix
      end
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

    it "refuses companion bodies that couldn't be read" do
      req = request("/companion/download", method: "POST", body: "id=#{APPROVED_VIDEO}")
      expect(allowed?(req)).to eq(true)
      expect(allowed?(req.copy_with(raw_body: nil))).to eq(false)
    end

    it "only reads the bodies of checked companion requests, up to a limit" do
      form = HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded"}
      body = "id=#{APPROVED_VIDEO}"

      req = HTTP::Request.new("POST", "/companion/download", form, body)
      expect(RM.companion_raw_body(req)).to eq(body)
      # Still forwarded as-is
      expect(req.body.try &.gets_to_end).to eq(body)

      # Other routes and companion endpoints: the body isn't read
      {HTTP::Request.new("POST", "/login", form, body),
       HTTP::Request.new("POST", "/companion/other", form, body),
       HTTP::Request.new("POST", "/companion/download", HTTP::Headers{"Content-Type" => "application/json"}, body),
       HTTP::Request.new("GET", "/companion/download", form, body)}.each do |other|
        expect(RM.companion_raw_body(other)).to eq(""), other.path
        expect(other.body.try &.gets_to_end).to eq(body), other.path
      end

      # Too large: refused, whether announced or not
      large = "id=#{APPROVED_VIDEO}&x=#{"a" * RM::MAX_COMPANION_BODY_SIZE}"
      expect(RM.companion_raw_body(HTTP::Request.new("POST", "/companion/download", form, large))).to be_nil
      original = IO::Memory.new(large)
      chunked = HTTP::Request.new("POST", "/companion/download", form, original)
      chunked.headers.delete("Content-Length")
      expect(RM.companion_raw_body(chunked)).to be_nil
      # The original body is left in place, not wrapped or replaced (the
      # HTTP server checks that body for unread bytes after the request)
      expect(chunked.body.same?(original)).to eq(true)
      expect(original.pos).to eq(RM::MAX_COMPANION_BODY_SIZE + 1)
      limit = "id=#{APPROVED_VIDEO}&x=".ljust(RM::MAX_COMPANION_BODY_SIZE, 'a')
      expect(RM.companion_raw_body(HTTP::Request.new("POST", "/companion/download", form, limit))).to eq(limit)
    end

    it "only reads companion download forms" do
      form = HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded"}
      expect(RM.companion_body_checked?(HTTP::Request.new("POST", "/companion/download", form, "id=x"))).to eq(true)
      expect(RM.companion_body_checked?(HTTP::Request.new("POST", "/companion/other", form, "id=x"))).to eq(false)
      expect(RM.companion_body_checked?(HTTP::Request.new("GET", "/companion/download", form))).to eq(false)
      expect(RM.companion_body_checked?(HTTP::Request.new("POST", "/login", form, "id=x"))).to eq(false)
      expect(RM.companion_body_checked?(HTTP::Request.new("POST", "/companion/download", HTTP::Headers{"Content-Type" => "application/json"}, "{}"))).to eq(false)
    end

    it "looks an administrator up before reading a companion body, which is left untouched" do
      config = restricted_config(<<-YAML)
        admins: ["parent"]
        restricted_mode:
          enabled: true
          allowed_channels: ["#{APPROVED_UCID}"]
        YAML
      form = HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded"}

      {"id=#{APPROVED_VIDEO}", "id=#{OTHER_VIDEO}&x=#{"a" * (RM::MAX_COMPANION_BODY_SIZE * 2)}"}.each do |payload|
        original = IO::Memory.new(payload)
        request = HTTP::Request.new("POST", "/companion/download", form, original)
        request.headers.delete("Content-Length")
        lookups = 0

        early = RM.early_requester(request, config) { lookups += 1; make_user("parent") }
        expect(early.try &.admin).to eq(true)
        expect(lookups).to eq(1)
        # Same IO, nothing read from it: forwarded whole
        expect(request.body.same?(original)).to eq(true)
        expect(original.pos).to eq(0)
        expect(original.gets_to_end).to eq(payload)
      end

      # Not an administrator: the body is then checked (bounded)
      original = IO::Memory.new("id=#{APPROVED_VIDEO}")
      request = HTTP::Request.new("POST", "/companion/download", form, original)
      early = RM.early_requester(request, config) { make_user("child") }
      expect(early.try &.admin).to eq(false)
      expect(early.try &.user.try &.email).to eq("child")
      expect(original.pos).to eq(0)
      expect(RM.companion_raw_body(request)).to eq("id=#{APPROVED_VIDEO}")
      large = IO::Memory.new("id=#{APPROVED_VIDEO}&x=#{"a" * RM::MAX_COMPANION_BODY_SIZE}")
      request = HTTP::Request.new("POST", "/companion/download", form, large)
      request.headers.delete("Content-Length")
      expect(RM.early_requester(request, config) { make_user("child") }.try &.admin).to eq(false)
      expect(RM.companion_raw_body(request)).to be_nil
      expect(request.body.same?(large)).to eq(true)

      # Other requests: nobody is looked up yet
      {HTTP::Request.new("GET", "/watch?v=#{APPROVED_VIDEO}"),
       HTTP::Request.new("POST", "/companion/other", form, "id=#{APPROVED_VIDEO}"),
       HTTP::Request.new("POST", "/login", form, "email=parent")}.each do |other|
        called = false
        expect(RM.early_requester(other, config) { called = true; make_user("parent") }).to be_nil
        expect(called).to eq(false), other.path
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

    it "checks the live stream embed of a channel as that channel" do
      expect(RM.classify(request("/embed/live_stream", "channel=#{APPROVED_UCID}"))).to eq([RM::Target.new(RM::Kind::Channel, APPROVED_UCID)])
      expect(allowed?(request("/embed/live_stream", "channel=#{APPROVED_UCID}"))).to eq(true)
      expect(allowed?(request("/embed/live_stream", "channel=#{APPROVED_UCID}&autoplay=1"))).to eq(true)
      expect(allowed?(request("/embed/live_stream", "channel=#{UNAPPROVED_UCID}"))).to eq(false)
      expect(allowed?(request("/embed/live_stream", "channel=@handle"))).to eq(false)
      expect(allowed?(request("/embed/live_stream"))).to eq(false)
      # Its playlist and video list are still checked
      expect(allowed?(request("/embed/live_stream", "channel=#{APPROVED_UCID}&playlist=#{OTHER_VIDEO}"))).to eq(false)
      expect(allowed?(request("/embed/live_stream", "channel=#{APPROVED_UCID}&list=PLyoutube"))).to eq(false)
      # The video it redirects to is checked as a video
      expect(allowed?(request("/embed/#{APPROVED_VIDEO}"))).to eq(true)
      expect(allowed?(request("/embed/#{OTHER_VIDEO}"))).to eq(false)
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
      raw = <<-JSON
        {"relatedVideos": [
          {"id": "#{APPROVED_VIDEO}", "ucid": "#{APPROVED_UCID}"},
          {"id": "#{OTHER_VIDEO}", "ucid": "#{UNAPPROVED_UCID}"},
          {"id": "#{UNKNOWN_VIDEO}"}
        ]}
        JSON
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

  context "channel search" do
    private def search_video(ucid : String, id : String) : SearchItem
      SearchVideo.new({
        title: id, id: id, author: "", ucid: ucid, published: Time.utc, views: 0_i64,
        description_html: "", length_seconds: 0, premiere_timestamp: nil,
        author_verified: false, author_thumbnail: nil, badges: VideoBadges::None,
      })
    end

    private def search_channel(ucid : String) : SearchItem
      SearchChannel.new({
        author: "", ucid: ucid, author_thumbnail: "", subscriber_count: 0, video_count: 0,
        channel_handle: nil, description_html: "", auto_generated: false, author_verified: false,
      })
    end

    it "only returns the videos of the approved channel searched" do
      items = [
        search_video(APPROVED_UCID, APPROVED_VIDEO), search_video(UNAPPROVED_UCID, OTHER_VIDEO),
        search_video("", "c"), search_channel(APPROVED_UCID), search_channel(UNAPPROVED_UCID),
      ] of SearchItem

      kept = RM.filter_channel_search(items, APPROVED_UCID, approval) { |id| resolve(id) }
      expect(kept.map { |item| item.as(SearchVideo).id }).to eq([APPROVED_VIDEO])
      # The searched channel must itself be approved
      expect(RM.filter_channel_search(items, UNAPPROVED_UCID, approval) { |id| resolve(id) }).to be_empty
      expect(RM.filter_channel_search(items, "", approval) { |id| resolve(id) }).to be_empty
      # Not restricted: unchanged, nothing resolved
      unrestricted = RM.filter_channel_search(items, APPROVED_UCID, nil) { |id| raise "resolved #{id}" }
      expect(unrestricted.size).to eq(5)

      # Type returned by `Search::Query#process` (see Routes::API::V1::Channels.search)
      results = items.as(Array(SearchItem) | Array(ChannelVideo))
      results = RM.filter_channel_search(results, APPROVED_UCID, approval) { |id| resolve(id) }
      expect(results.size).to eq(1)
    end

    it "doesn't trust the channel the extractors default to the channel searched" do
      # YouTube sent no channel: the extractors labeled every video with the
      # channel searched (`AuthorFallback`)
      items = [
        search_video(APPROVED_UCID, APPROVED_VIDEO), # verified owner: the channel searched
        search_video(APPROVED_UCID, OTHER_VIDEO),    # owned by another channel
        search_video(APPROVED_UCID, UNKNOWN_VIDEO),  # owner can't be resolved
      ] of SearchItem

      kept = RM.filter_channel_search(items, APPROVED_UCID, approval) { |id| resolve(id) }
      expect(kept.map { |item| item.as(SearchVideo).id }).to eq([APPROVED_VIDEO])

      # Resolution failure (`RestrictedMode.video_channel` returns nil when
      # the lookup fails): fail closed
      expect(RM.filter_channel_search(items, APPROVED_UCID, approval) { |_| nil }).to be_empty

      # Only the videos labeled with the channel searched are resolved
      resolved = [] of String
      mixed = [search_video(UNAPPROVED_UCID, OTHER_VIDEO), search_video(APPROVED_UCID, APPROVED_VIDEO)] of SearchItem
      RM.filter_channel_search(mixed, APPROVED_UCID, approval) { |id| resolved << id; resolve(id) }
      expect(resolved).to eq([APPROVED_VIDEO])
    end

    it "only searches approved channels" do
      expect(allowed?(request("/api/v1/channels/#{APPROVED_UCID}/search", "q=a"))).to eq(true)
      expect(allowed?(request("/api/v1/channels/#{UNAPPROVED_UCID}/search", "q=a"))).to eq(false)
    end

    it "hides the continuation of channel listings from restricted requesters" do
      expect(RM.hide_continuation("token", approval)).to be_nil
      expect(RM.hide_continuation("token", nil)).to eq("token")
    end

    it "strips every continuation from comments and community posts" do
      comments = JSON.parse(<<-JSON)
        {
          "videoId": "#{APPROVED_VIDEO}", "commentCount": 2, "continuation": "next",
          "comments": [
            {"commentId": "a", "content": "continuation", "replies": {"replyCount": 3, "continuation": "replies"}},
            {"commentId": "b", "replyCount": 0}
          ]
        }
        JSON

      stripped = RM.strip_continuations(comments)
      expect(stripped["continuation"]?).to be_nil
      expect(stripped["comments"][0]["replies"]["continuation"]?).to be_nil
      expect(stripped["comments"][0]["replies"]["replyCount"]).to eq(3)
      expect(stripped["comments"][0]["content"]).to eq("continuation")
      expect(stripped["comments"].size).to eq(2)
      expect(stripped["commentCount"]).to eq(2)
      expect(RM.strip_continuations(comments.to_json)).to eq(stripped.to_json)
      # The input is left as is
      expect(comments["continuation"]).to eq("next")
    end

    it "renders no next page or replies link without a continuation" do
      comments = JSON.parse(<<-JSON)
        {
          "videoId": "#{APPROVED_VIDEO}", "continuation": "next-page-token",
          "comments": [{
            "author": "a", "authorThumbnails": [], "authorId": "#{APPROVED_UCID}", "authorUrl": "/channel/#{APPROVED_UCID}",
            "isEdited": false, "isPinned": false, "content": "hi", "contentHtml": "hi", "published": 0, "publishedText": "",
            "likeCount": 0, "commentId": "c1", "authorIsChannelOwner": false,
            "replies": {"replyCount": 2, "continuation": "replies-token"}
          }]
        }
        JSON

      html = Invidious::Frontend::Comments.template_youtube(comments, "en-US", true)
      expect(html).to contain("next-page-token")
      expect(html).to contain("replies-token")

      html = Invidious::Frontend::Comments.template_youtube(RM.strip_continuations(comments), "en-US", true)
      expect(html).not_to contain("data-continuation")
      expect(html).not_to contain("token")
    end
  end

  context "community posts" do
    it "accepts the requested post when YouTube attributes it to the requested channel" do
      expect(RM.post_attributed?([raw_post(APPROVED_UCID)], APPROVED_UCID, "Ugkx123")).to eq(true)
    end

    it "accepts the comment threads of other accounts sent with the post" do
      items = [raw_post(APPROVED_UCID), raw_comment_thread(UNAPPROVED_UCID), raw_comment_thread(nil)]
      expect(RM.post_attributed?(items, APPROVED_UCID, "Ugkx123")).to eq(true)
    end

    it "refuses a post of another channel requested with an approved ucid" do
      expect(RM.post_attributed?([raw_post(UNAPPROVED_UCID)], APPROVED_UCID, "Ugkx123")).to eq(false)
      # Comment threads of the approved channel don't make it its post
      items = [raw_post(UNAPPROVED_UCID), raw_comment_thread(APPROVED_UCID)]
      expect(RM.post_attributed?(items, APPROVED_UCID, "Ugkx123")).to eq(false)
    end

    it "refuses a page that isn't the requested post" do
      # Another post of the approved channel
      expect(RM.post_attributed?([raw_post(APPROVED_UCID, "Ugkx999")], APPROVED_UCID, "Ugkx123")).to eq(false)
      # Other posts sent with it, of any channel
      expect(RM.post_attributed?([raw_post(APPROVED_UCID), raw_post(UNAPPROVED_UCID, "Ugkx999")], APPROVED_UCID, "Ugkx123")).to eq(false)
      expect(RM.post_attributed?([raw_post(APPROVED_UCID), raw_post(APPROVED_UCID)], APPROVED_UCID, "Ugkx123")).to eq(false)
      # Only comment threads
      expect(RM.post_attributed?([raw_comment_thread(APPROVED_UCID)], APPROVED_UCID, "Ugkx123")).to eq(false)
    end

    it "fails closed when the post can't be attributed" do
      expect(RM.post_attributed?(Array(JSON::Any).new, APPROVED_UCID, "Ugkx123")).to eq(false)
      expect(RM.post_attributed?([raw_post(nil)], APPROVED_UCID, "Ugkx123")).to eq(false)
      expect(RM.post_attributed?([raw_post("")], "", "Ugkx123")).to eq(false)
      expect(RM.post_attributed?([raw_post(APPROVED_UCID, "")], APPROVED_UCID, "")).to eq(false)
      shared = JSON.parse(%({"backstagePostThreadRenderer": {"post": {"sharedPostRenderer": {"postId": "Ugkx123"}}}}))
      expect(RM.post_attributed?([shared], APPROVED_UCID, "Ugkx123")).to eq(false)
      expect(RM.post_attributed?([JSON.parse(%({"backstagePostThreadRenderer": 1}))], APPROVED_UCID, "Ugkx123")).to eq(false)
      expect(RM.post_attributed?([JSON.parse(%({"messageRenderer": {}}))], APPROVED_UCID, "Ugkx123")).to eq(false)
    end

    it "serves a single post without reply continuations to restricted requesters" do
      items = [raw_post(APPROVED_UCID, replies: true), raw_comment_thread(UNAPPROVED_UCID)]

      restricted = JSON.parse(Invidious::Channels::Community.extract_channel_community_post(items,
        ucid: APPROVED_UCID, locale: "en-US", format: "json", thin_mode: true, approval: approval) { |id| resolve(id) })
      expect(restricted.to_json).not_to contain("continuation")
      expect(restricted["comments"].as_a.size).to eq(2)
      expect(restricted["comments"][0]["replies"]["replyCount"]).to eq(3)

      # Unrestricted: unchanged
      unrestricted = JSON.parse(Invidious::Channels::Community.extract_channel_community_post(items,
        ucid: APPROVED_UCID, locale: "en-US", format: "json", thin_mode: true) { |id| resolve(id) })
      expect(unrestricted["comments"][0]["replies"]["continuation"].as_s).not_to be_empty
    end
  end

  context "clips" do
    private CLIP_APPROVED = "UgkxApprovedClipApprovedClipApprov00"
    private CLIP_OTHER    = "UgkxOtherClipOtherClipOtherClipOthe0"

    # Source video of the clips, as YouTube would resolve them
    private def clip_video(clip_id : String) : String?
      case clip_id
      when CLIP_APPROVED then APPROVED_VIDEO
      when CLIP_OTHER    then OTHER_VIDEO
      when "UgkxBadSource"
        "not a video id"
      end
    end

    private def clip_allowed?(clip_id : String) : Bool
      targets = RM.resolve_clips(RM.classify(request("/api/v1/clips/#{clip_id}"))) { |id| clip_video(id) }
      RM.allowed?(targets, approval) { |id| resolve(id) }
    end

    it "checks a clip as its resolved source video" do
      expect(clip_allowed?(CLIP_APPROVED)).to eq(true)
      expect(clip_allowed?(CLIP_OTHER)).to eq(false)
    end

    it "refuses clips that can't be resolved, without trusting the ID as a video ID" do
      # Regression: the clip ID was checked as a video ID
      expect(clip_allowed?(APPROVED_VIDEO)).to eq(false)
      expect(clip_allowed?("UgkxUnknownClip")).to eq(false)
      expect(clip_allowed?("UgkxBadSource")).to eq(false)
      expect(clip_allowed?("a" * 65)).to eq(false)
      expect(allowed?(request("/api/v1/clips/#{CLIP_APPROVED}"))).to eq(false) # never resolved
    end

    it "doesn't resolve malformed clip IDs" do
      targets = RM.classify(RM::RequestView.new(method: "GET", route: "/api/v1/clips/:id", path: "/api/v1/clips/x",
        params: {"id" => "../x?y"}))
      resolved = RM.resolve_clips(targets) { |_| raise "resolved" }
      expect(RM.allowed?(resolved, approval) { |id| resolve(id) }).to eq(false)
    end

    it "serves the source that was checked" do
      source = RM::ClipSource.new(CLIP_APPROVED, APPROVED_VIDEO, "params")
      expect(RM.checked_clip_source(source, CLIP_APPROVED)).to eq(source)
      # Another clip, nothing checked, or an invalid source: refused
      expect(RM.checked_clip_source(source, CLIP_OTHER)).to be_nil
      expect(RM.checked_clip_source(nil, CLIP_APPROVED)).to be_nil
      expect(RM.checked_clip_source(RM::ClipSource.new(CLIP_APPROVED, "bad", nil), CLIP_APPROVED)).to be_nil
    end
  end

  context "continuation tokens" do
    it "only serves the first page of channel tabs (client sent continuations can't be bound to the channel)" do
      CHANNEL_TAB_FIELDS.each do |path, field|
        # First page: built by this instance
        expect(allowed?(request(path))).to eq(true), path
        expect(allowed?(request(path, "sort_by=popular"))).to eq(true), path

        tokens = [
          # Even the shapes of the first page, and of the following pages
          # (YouTube's opaque cursor), of the approved channel of the path
          builder_token(APPROVED_UCID, field), URI.decode_www_form(builder_token(APPROVED_UCID, field)),
          next_page_token(APPROVED_UCID, field, Base64.urlsafe_encode("\x08\x01\x12\x04page")),
          next_page_token(APPROVED_UCID, field, "CgYIAhAAGAA%3D"),
          channel_tab_token(APPROVED_UCID), channel_tab_token(APPROVED_UCID, percent: false),
          hidden_tab_token(field, nested_base64(" #{APPROVED_UCID}", 3)),
          # Other channels, other tabs, garbage
          builder_token(UNAPPROVED_UCID, field), channel_tab_token(UNAPPROVED_UCID),
          channel_tab_token(APPROVED_UCID, videos_tab_params(UNAPPROVED_UCID)),
          Invidious::Channels::Community.produce_channel_community_continuation(APPROVED_UCID, "cursor"),
          Invidious::Comments.produce_continuation(APPROVED_VIDEO),
          "", "garbage", "%",
        ]
        tokens.each do |token|
          expect(allowed?(request(path, ctoken(token)))).to eq(false), "#{path} #{token}"
        end

        expect(allowed?(request(path, "#{ctoken(builder_token(APPROVED_UCID, field))}&#{ctoken(builder_token(APPROVED_UCID, field))}"))).to eq(false), path
      end
    end

    it "refuses channel tab continuations naming another channel without its UC ID" do
      # Regression: the tab message of the following pages is opaque YouTube
      # data, which can refer to a channel by other means than its `UC` ID
      # (here the raw bytes of the ID, and an unrelated handle). Such
      # tokens were accepted when only `UC` IDs were looked for.
      binary_id = Base64.decode(UNAPPROVED_UCID[2..] + "==")
      [
        channel_tab_token(APPROVED_UCID, Base64.urlsafe_encode(
          raw_field(110, raw_field(3, raw_field(15, raw_field(1, raw_field(1, binary_id)))))
        )),
        hidden_tab_token(15, Base64.urlsafe_encode(binary_id)),
        hidden_tab_token(15, "@someotherchannel"),
      ].each do |token|
        CHANNEL_TAB_PATHS.each do |path|
          expect(allowed?(request(path, ctoken(token)))).to eq(false), "#{path} #{token}"
        end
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

    it "refuses every video comment continuation" do
      path = "/api/v1/comments/#{APPROVED_VIDEO}"
      # First page: no continuation
      expect(allowed?(request(path))).to eq(true)
      expect(allowed?(request("/api/v1/comments/#{OTHER_VIDEO}"))).to eq(false)

      # Even the tokens this instance builds for the video of the path, and
      # the cursors it wraps (see Comments.fetch_youtube): the tokens of the
      # following pages and replies are opaque YouTube tokens
      [Invidious::Comments.produce_continuation(APPROVED_VIDEO),
       Invidious::Comments.produce_continuation(APPROVED_VIDEO, sort_by: "new"),
       "ADSJ_i1Ct4AAAAAAAAAAAAAAAAAAAAAAAA",
       mixed_comments_token(APPROVED_VIDEO, APPROVED_VIDEO),
       mixed_comments_token(APPROVED_VIDEO, OTHER_VIDEO),
       Invidious::Comments.produce_continuation(OTHER_VIDEO),
       Invidious::Comments.produce_continuation(UNKNOWN_VIDEO),
       channel_tab_token(APPROVED_UCID), nested_base64(OTHER_VIDEO, 7),
       "", "garbage", "%", "ADSJ!!"].each do |token|
        expect(allowed?(request(path, ctoken(token)))).to eq(false), token
      end
      expect(allowed?(request(path, "continuation=a&continuation=b"))).to eq(false)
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

    it "refuses channel routes without a decision, with or without the parameter" do
      req = RM::RequestView.new(method: "GET", route: "/api/v1/channels/:ucid/newtab", path: "/api/v1/channels/#{APPROVED_UCID}/newtab",
        params: {"ucid" => APPROVED_UCID}, query: URI::Params.parse(ctoken(channel_tab_token(APPROVED_UCID))))
      expect(allowed?(req)).to eq(false)
      # No policy at all (no prefix match): refused even without a token
      req = RM::RequestView.new(method: "GET", route: "/api/v1/channels/:ucid/newtab", path: "/api/v1/channels/#{APPROVED_UCID}/newtab",
        params: {"ucid" => APPROVED_UCID})
      expect(RM.classify(req)).to be_nil
      expect(allowed?(req)).to eq(false)
    end
  end

  context "refusal format" do
    it "returns HTML for browser pages, Atom for RSS feeds and JSON for the API" do
      # Regression: every /feed/ route used to get an Atom error
      {"/feed/popular", "/feed/trending", "/feed/subscriptions", "/feed/history",
       "/feed/playlists", "/watch", "/channel/#{APPROVED_UCID}", "/"}.each do |path|
        expect(RM.denied_format(path)).to eq(RM::DeniedFormat::Html), path
      end
      {"/feed/channel/#{APPROVED_UCID}", "/feed/private", "/feed/playlist/IVabc",
       "/feed/webhook/token"}.each do |path|
        expect(RM.denied_format(path)).to eq(RM::DeniedFormat::Atom), path
      end
      {"/api/v1/videos/#{APPROVED_VIDEO}", "/companion/latest_version", "/latest_version",
       "/download", "/playlist_ajax", "/subscription_ajax"}.each do |path|
        expect(RM.denied_format(path)).to eq(RM::DeniedFormat::Json), path
      end
    end
  end

  context "community post attachments" do
    private def post_with(attachment : String?) : JSON::Any
      item = attachment ? %({"authorId": "#{APPROVED_UCID}", "postId": "Ugkx", "attachment": #{attachment}}) : %({"authorId": "#{APPROVED_UCID}", "postId": "Ugkx"})
      JSON.parse(%({"authorId": "#{APPROVED_UCID}", "comments": [#{item}], "continuation": "c"}))
    end

    private def video_attachment(id : String, author : String?) : String
      author_field = author ? %(, "authorId": "#{author}") : ""
      %({"type": "video", "videoId": "#{id}", "title": "t"#{author_field}})
    end

    private def filtered(attachment : String?) : JSON::Any
      RM.filter_post_attachments(post_with(attachment), approval) { |id| resolve(id) }
    end

    it "keeps the post but removes attachments outside the catalog policy" do
      # Regression: an approved author's post leaked another channel's video
      {
        video_attachment(OTHER_VIDEO, UNAPPROVED_UCID),
        video_attachment(OTHER_VIDEO, APPROVED_UCID),      # authorId is not trusted
        video_attachment(UNKNOWN_VIDEO, APPROVED_UCID),    # unresolved: fail closed
        video_attachment(APPROVED_VIDEO, UNAPPROVED_UCID), # disagrees with the resolved channel
        video_attachment("bad id", APPROVED_UCID),
        %({"type": "video"}),
        %({"type": "playlist", "playlistId": "PLx", "authorId": "#{APPROVED_UCID}"}),
        %({"type": "unknown", "error": "Unrecognized attachment type."}),
        %({"type": "parse-error"}), %("string"), %(null),
      }.each do |attachment|
        result = filtered(attachment)
        post = result["comments"][0]
        expect(post.as_h.has_key?("attachment")).to eq(false), attachment
        expect(post["postId"]).to eq("Ugkx")
        expect(result["authorId"]).to eq(APPROVED_UCID)
        expect(result["continuation"]).to eq("c")
      end
    end

    it "keeps verified video attachments and the post's own media" do
      {
        video_attachment(APPROVED_VIDEO, APPROVED_UCID), video_attachment(APPROVED_VIDEO, nil),
        %({"type": "image", "imageThumbnails": []}), %({"type": "multiImage", "images": []}),
        %({"type": "poll", "totalVotes": 1, "choices": []}), %({"type": "quiz", "totalVotes": 1, "choices": []}),
      }.each do |attachment|
        expect(filtered(attachment)["comments"][0]["attachment"]).to eq(JSON.parse(attachment)), attachment
      end
      expect(filtered(nil)).to eq(post_with(nil))
    end

    it "filters every post of a listing" do
      listing = JSON.parse(<<-JSON)
        {"authorId": "#{APPROVED_UCID}", "comments": [
          {"postId": "a", "attachment": #{video_attachment(APPROVED_VIDEO, APPROVED_UCID)}},
          {"postId": "b", "attachment": #{video_attachment(OTHER_VIDEO, UNAPPROVED_UCID)}},
          {"postId": "c"}
        ]}
        JSON
      result = RM.filter_post_attachments(listing, approval) { |id| resolve(id) }
      expect(result["comments"].as_a.map(&.["postId"].as_s)).to eq(["a", "b", "c"])
      expect(result["comments"].as_a.map(&.as_h.has_key?("attachment"))).to eq([true, false, false])
    end
  end

  context "auto-generated channel listing" do
    private def yt_playlist(plid : String) : SearchPlaylist
      SearchPlaylist.new({
        title: plid, id: plid, author: "", ucid: APPROVED_UCID, video_count: 1,
        videos: [] of SearchPlaylistVideo, thumbnail: nil, author_verified: false,
      })
    end

    it "hides the YouTube playlist cards from restricted requesters" do
      items = [yt_playlist("OLAKalbum1"), yt_playlist("PLother")]
      # Their links (/playlist?list=...) would be refused
      expect(RM.allowed?(RM.classify(request("/playlist", "list=OLAKalbum1")), approval) { |id| resolve(id) }).to eq(false)
      expect(RM.hide_youtube_playlists(items, approval)).to be_empty
    end

    it "keeps the listing of unrestricted requesters" do
      items = [yt_playlist("OLAKalbum1"), yt_playlist("PLother")]
      expect(RM.hide_youtube_playlists(items, nil).map(&.id)).to eq(["OLAKalbum1", "PLother"])
    end
  end

  context "adding a video to a playlist" do
    private alias Check = Invidious::Playlists::Playlists::AddVideoCheck

    private def add_check(size, limit, present) : Check
      Invidious::Playlists::Playlists.add_video_check(size, limit) { present }
    end

    it "reports a video already in a full playlist as a duplicate, not as the length limit" do
      # Regression: the length limit (400) was checked before duplicates (409)
      expect(add_check(5, 5, true)).to eq(Check::Duplicate)
      expect(add_check(6, 5, true)).to eq(Check::Duplicate)
    end

    it "keeps the length limit for videos that aren't in the playlist" do
      expect(add_check(5, 5, false)).to eq(Check::Full)
      expect(add_check(4, 5, false)).to eq(Check::Ok)
      expect(add_check(4, 5, true)).to eq(Check::Duplicate)
    end
  end

  context "playlist listings" do
    private def iv_playlist(index : Array(Int64)) : InvidiousPlaylist
      InvidiousPlaylist.new({
        title: "p", id: "IVPLsynthetic", author: "user@example.com", description: "",
        video_count: index.size, created: Time.utc, updated: Time.utc,
        privacy: PlaylistPrivacy::Public, index: index,
      })
    end

    it "resolves continuations and counts in the filtered ordering" do
      # Rows: [unapproved X (index 11), approved A (index 22)]
      playlist = iv_playlist([11_i64, 22_i64])
      requested = nil
      playlist = RM.restrict_playlist(playlist, approval) do |channels|
        requested = channels
        [22_i64]
      end

      expect(requested).to eq([APPROVED_UCID])
      expect(playlist.approved_channels).to eq([APPROVED_UCID])
      # Regression: A was at offset 1 of the unfiltered index, which skipped
      # it once X was filtered out
      expect(playlist.listing_offset(22_i64)).to eq(0)
      expect(playlist.listing_offset(11_i64)).to be_nil
      expect(playlist.listing_offset(nil)).to be_nil
      # Regression: the count (pagination) was the unfiltered one
      expect(playlist.video_count).to eq(1)
    end

    it "has an empty listing when nothing is approved" do
      playlist = iv_playlist([11_i64])
      playlist = RM.restrict_playlist(playlist, approval) { |_| [] of Int64 }
      expect(playlist.video_count).to eq(0)
    end

    it "is unchanged for unrestricted requesters" do
      playlist = iv_playlist([11_i64, 22_i64])
      playlist = RM.restrict_playlist(playlist, nil) { |_| raise "not called" }
      expect(playlist.approved_channels).to be_nil
      expect(playlist.video_count).to eq(2)
      expect(playlist.listing_offset(22_i64)).to eq(1)
    end

    it "picks the thumbnail among the approved videos" do
      # Regression: the card of /feed/playlists showed the first video of
      # the playlist, approved or not
      playlist = iv_playlist([11_i64, 22_i64])
      playlist.thumbnail_id = "unapproved1"
      playlist = RM.restrict_playlist(playlist, approval) { |_| [22_i64] }
      requested = [] of Array(String)?
      thumbnail = playlist.thumbnail do |channels|
        requested << channels
        "approved001"
      end
      expect(requested).to eq([[APPROVED_UCID]])
      expect(thumbnail).to eq("/vi/approved001/mqdefault.jpg")
    end

    it "has a placeholder thumbnail when nothing is approved" do
      playlist = iv_playlist([11_i64])
      playlist.thumbnail_id = "unapproved1"
      playlist = RM.restrict_playlist(playlist, approval) { |_| [] of Int64 }
      thumbnail = playlist.thumbnail { |_| raise "not called" }
      expect(thumbnail).to eq("/vi/-----------/mqdefault.jpg")
    end

    it "keeps the thumbnails of unrestricted requesters" do
      playlist = iv_playlist([11_i64, 22_i64])
      playlist = RM.restrict_playlist(playlist, nil) { |_| raise "not called" }
      requested = [] of Array(String)?
      thumbnail = playlist.thumbnail do |channels|
        requested << channels
        "unapproved1"
      end
      expect(requested).to eq([nil])
      expect(thumbnail).to eq("/vi/unapproved1/mqdefault.jpg")

      empty = iv_playlist([] of Int64)
      expect(empty.thumbnail { |_| nil }).to eq("/vi/-----------/mqdefault.jpg")
    end
  end

  context "subscription feed" do
    private def feed_query(latest_only = false, unseen_only = false, ucids = nil)
      Invidious::User::Users.subscription_feed_query("subscriptions_view", latest_only: latest_only,
        unseen_only: unseen_only, watched: ["w1"], limit: 40, offset: 80, ucids: ucids)
    end

    it "selects the approved channels before the pagination" do
      # Regression: filtering after LIMIT/OFFSET left short pages and hid
      # the following ones
      sql, args = feed_query(ucids: [APPROVED_UCID])
      expect(sql).to eq("SELECT * FROM subscriptions_view WHERE ucid = ANY ($1::text[]) ORDER BY published DESC LIMIT $2 OFFSET $3")
      expect(args).to eq([[APPROVED_UCID], 40, 80])

      sql, args = feed_query(unseen_only: true, ucids: [APPROVED_UCID])
      expect(sql).to eq("SELECT * FROM subscriptions_view WHERE NOT id = ANY ($1::text[]) AND ucid = ANY ($2::text[]) ORDER BY published DESC LIMIT $3 OFFSET $4")
      expect(args).to eq([["w1"], [APPROVED_UCID], 40, 80])

      sql, args = feed_query(latest_only: true, unseen_only: true, ucids: [] of String)
      expect(sql).to eq("SELECT DISTINCT ON (ucid) * FROM subscriptions_view WHERE NOT id = ANY ($1::text[]) AND ucid = ANY ($2::text[]) ORDER BY ucid, published DESC")
      expect(args).to eq([["w1"], [] of String])
    end

    it "keeps the unrestricted queries" do
      expect(feed_query).to eq({"SELECT * FROM subscriptions_view ORDER BY published DESC LIMIT $1 OFFSET $2", [40, 80]})
      expect(feed_query(unseen_only: true)[0]).to eq("SELECT * FROM subscriptions_view WHERE NOT id = ANY ($1::text[]) ORDER BY published DESC LIMIT $2 OFFSET $3")
      expect(feed_query(latest_only: true)[0]).to eq("SELECT DISTINCT ON (ucid) * FROM subscriptions_view ORDER BY ucid, published DESC")
      expect(feed_query(latest_only: true, unseen_only: true)[0]).to eq("SELECT DISTINCT ON (ucid) * FROM subscriptions_view WHERE NOT id = ANY ($1::text[]) ORDER BY ucid, published DESC")
    end
  end

  context "local search scope" do
    it "limits a channel: search to that approved channel and never widens it" do
      two = RM::Approval.new(Set{APPROVED_UCID, "UCsecondapprovedchannel1"})
      expect(RM.search_channels(two, "").sort).to eq([APPROVED_UCID, "UCsecondapprovedchannel1"].sort)
      expect(RM.search_channels(two, APPROVED_UCID)).to eq([APPROVED_UCID])
      # Unapproved or unresolved (name, handle, other case): nothing
      {UNAPPROVED_UCID, "SomeName", "@handle", APPROVED_UCID.downcase}.each do |channel|
        expect(RM.search_channels(two, channel)).to be_empty, channel
      end
    end
  end

  context "feed preferences" do
    it "keeps every feed menu slot whatever the available pages" do
      # Regression: the slot count followed the available options, so a
      # disabled page dropped the last saved slot on save
      expect(Invidious::Frontend::FeedOptions.slot_count(true)).to eq(4)
      expect(Invidious::Frontend::FeedOptions.slot_count(false)).to eq(2)
    end

    it "keeps an unavailable saved choice selectable (marked unavailable)" do
      available = ["", "Popular", "Subscriptions", "Playlists"] # Trending disabled
      choices = Invidious::Frontend::FeedOptions.choices(available, "Trending")
      expect(choices).to eq([{"", true}, {"Popular", true}, {"Subscriptions", true}, {"Playlists", true}, {"Trending", false}])

      expect(Invidious::Frontend::FeedOptions.choices(available, "Popular").map(&.[1]).all?).to eq(true)
      expect(Invidious::Frontend::FeedOptions.choices(available, "").size).to eq(4)
      expect(Invidious::Frontend::FeedOptions.choices(available, nil).size).to eq(4)
      # Only known values are echoed back
      expect(Invidious::Frontend::FeedOptions.choices(available, %("><script>)).size).to eq(4)
    end
  end
end
