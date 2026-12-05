require "../spec_helper"
require "../parsers_helper"
require "../../src/invidious/jobs.cr"
require "../../src/invidious/jobs/*"
require "../../src/invidious/config.cr"
require "../../src/invidious/user/preferences.cr"
require "../../src/invidious/user/user.cr"
require "../../src/invidious/restricted_mode.cr"
require "../../src/invidious/descriptions.cr"
require "../../src/invidious/http_server/utils.cr"
require "../../src/invidious/jsonify/**"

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

{% if !HTTP::Server::Context::STORE_MAPPINGS.includes?(Invidious::User) %}
  add_context_storage_type(Invidious::User)
{% end %}

private alias Descriptions = Invidious::Descriptions

# No administrator saved a value (database): the configuration applies
private class NothingSaved < Invidious::Descriptions::Store::Backend
  def read : Bool?
    nil
  end

  def write(value : Bool) : Nil
    raise "not saved in these examples"
  end
end

private ADMIN_EMAIL = "parent@spec.invalid"
private CHILD_EMAIL = "child@spec.invalid"

private SECRET_TEXT = "SECRETDESC visit"
private SECRET_LINK = "https://example.invalid/secretlink"
private SECRET_HTML = %(SECRETDESC visit <a href="#{SECRET_LINK}">#{SECRET_LINK}</a>)

private def desc_user(email) : Invidious::User
  Invidious::User.new({
    updated:       Time.utc,
    notifications: [] of String,
    subscriptions: [] of String,
    email:         email,
    # A non-administrator can't turn the descriptions back on with its own
    # preferences: unknown keys are ignored, `extend_desc` only expands
    preferences:       Preferences.from_json(%({"extend_desc": true, "descriptions_enabled": true})),
    password:          nil,
    token:             "",
    watched:           [] of String,
    feed_needs_update: false,
  })
end

private def desc_context(user : Invidious::User?, query = "") : HTTP::Server::Context
  request = HTTP::Request.new("GET", "/watch?v=descvideo01#{query}")
  context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
  context.set("user", user) if user
  return context
end

# Runs the block as `Descriptions::RequestHandler` runs a request of *user*
private def as_request_of(user : Invidious::User?, &)
  Descriptions.within_request(desc_context(user)) { yield }
end

private def search_video : SearchVideo
  SearchVideo.new({
    title:              "Visible title",
    id:                 "descvideo01",
    author:             "Visible author",
    ucid:               "UCdescdescdescdescdescde",
    published:          Time.utc(2026, 1, 1),
    views:              10_i64,
    description_html:   SECRET_HTML,
    length_seconds:     60,
    premiere_timestamp: nil,
    author_verified:    false,
    author_thumbnail:   nil,
    badges:             VideoBadges::None,
  })
end

private def search_channel : SearchChannel
  SearchChannel.new({
    author:           "Visible channel",
    ucid:             "UCdescdescdescdescdescde",
    author_thumbnail: "https://yt3.ggpht.com/a/b=s88",
    subscriber_count: 5,
    video_count:      7,
    channel_handle:   "@visible",
    description_html: SECRET_HTML,
    auto_generated:   false,
    author_verified:  false,
  })
end

private def mock_video : Video
  player = load_mock("video/regular_mrbeast.player")
  info = Invidious::Videos::Parser.parse_video_info("2isYuQZMbdU", player.merge!(load_mock("video/regular_mrbeast.next")))
  info["description"] = JSON::Any.new(SECRET_TEXT + " " + SECRET_LINK)
  info["descriptionHtml"] = JSON::Any.new(SECRET_HTML)
  info["shortDescription"] = JSON::Any.new(SECRET_TEXT)
  # Not in the mock (and its fallback, a string, can't be read)
  info["storyboards"] = JSON.parse("{}") if !info["storyboards"]?.try &.as_h?
  return Video.new({id: "2isYuQZMbdU", info: info, updated: Time.utc})
end

private YOUTUBE_PLAYLIST_FEED = <<-XML
  <?xml version="1.0" encoding="UTF-8"?>
  <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom">
    <title>Visible playlist</title>
    <entry>
      <yt:videoId>descvideo01</yt:videoId>
      <title>Visible title</title>
      <link rel="alternate" href="https://www.youtube.com/watch?v=descvideo01"/>
      <media:group>
        <media:title>Visible title</media:title>
        <media:description>#{SECRET_TEXT} #{SECRET_LINK}</media:description>
      </media:group>
    </entry>
  </feed>
  XML

Spectator.describe Invidious::Descriptions do
  # The examples change the (global) configuration: restore it
  around_each do |example|
    enabled, admins, restricted = CONFIG.descriptions_enabled, CONFIG.admins, CONFIG.restricted_mode.enabled
    Descriptions::Store.backend = NothingSaved.new
    begin
      example.call
    ensure
      Descriptions::Store.backend = nil
      CONFIG.descriptions_enabled = enabled
      CONFIG.admins = admins
      set_restricted(restricted)
    end
  end

  # `restricted_mode` is a struct: replace it
  private def set_restricted(enabled : Bool)
    restricted_mode = CONFIG.restricted_mode
    restricted_mode.enabled = enabled
    CONFIG.restricted_mode = restricted_mode
  end

  private def hide_descriptions
    CONFIG.admins = ["Parent@Spec.Invalid"] # matched without regard to case
    CONFIG.descriptions_enabled = false
  end

  let(admin) { desc_user(ADMIN_EMAIL) }
  let(child) { desc_user(CHILD_EMAIL) }

  context "configuration" do
    it "shows the descriptions by default (backwards compatible)" do
      config = Config.from_yaml("")
      expect(config.descriptions_enabled).to eq(true)
      expect(Descriptions.visible_to?(nil, config)).to eq(true)
      expect(Descriptions.visible_to?(desc_user(CHILD_EMAIL), config)).to eq(true)
    end

    it "can hide them in the configuration file, and keeps the setting when written back (startup)" do
      config = Config.from_yaml("descriptions_enabled: false\nadmins: [\"parent@spec.invalid\"]")
      expect(config.descriptions_enabled).to eq(false)

      # What the admin preferences write to config/config.yml, read again on startup
      reloaded = Config.from_yaml(config.to_yaml)
      expect(reloaded.descriptions_enabled).to eq(false)
      expect(Descriptions.visible_to?(desc_user(CHILD_EMAIL), reloaded)).to eq(false)
      expect(Descriptions.visible_to?(desc_user(ADMIN_EMAIL), reloaded)).to eq(true)

      config.descriptions_enabled = true
      expect(Config.from_yaml(config.to_yaml).descriptions_enabled).to eq(true)
    end
  end

  context "when hidden" do
    before_each { hide_descriptions }

    it "only shows them to the administrators" do
      expect(Descriptions.visible_to?(nil)).to eq(false)
      expect(Descriptions.visible_to?(child)).to eq(false)
      expect(Descriptions.visible_to?(admin)).to eq(true)
      expect(Descriptions.visible_to?(desc_user("PARENT@spec.invalid"))).to eq(true)
    end

    it "is independent of restricted mode" do
      set_restricted(false)
      expect(Descriptions.visible_to?(child)).to eq(false)
      set_restricted(true)
      expect(Descriptions.visible_to?(child)).to eq(false)
      expect(Descriptions.visible_to?(admin)).to eq(true)
    end

    it "decides from the authenticated user of the request, not from what it sends" do
      expect(Descriptions.visible?(desc_context(nil, "&extend_desc=true&descriptions_enabled=true"))).to eq(false)
      expect(Descriptions.visible?(desc_context(child))).to eq(false)
      expect(Descriptions.visible?(desc_context(admin))).to eq(true)
    end

    it "fails closed outside of a request" do
      expect(Descriptions.visible?).to eq(false)
      expect(Descriptions.filter(SECRET_HTML)).to eq("")
    end

    it "is scoped to the request being handled" do
      expect(as_request_of(admin) { Descriptions.visible? }).to eq(true)
      expect(as_request_of(child) { Descriptions.visible? }).to eq(false)
      expect(as_request_of(nil) { Descriptions.visible? }).to eq(false)
      # Nothing is left once the request of the administrator is done
      as_request_of(admin) { nil }
      expect(Descriptions.visible?).to eq(false)
      expect(Fiber.current.invidious_request).to be_nil
    end

    it "is not inherited by fibers spawned during a request (fails closed)" do
      seen = Channel(Bool).new(1)
      as_request_of(admin) { spawn { seen.send(Descriptions.visible?) }; nil }
      expect(seen.receive).to eq(false)
    end
  end

  context "when shown (default)" do
    it "shows them to everyone, in and out of requests" do
      CONFIG.descriptions_enabled = true
      expect(Descriptions.visible?).to eq(true)
      expect(as_request_of(nil) { Descriptions.visible? }).to eq(true)
      expect(as_request_of(child) { Descriptions.filter(SECRET_HTML) }).to eq(SECRET_HTML)
    end
  end

  context "serialized search results (API, RSS)" do
    before_each { hide_descriptions }

    it "keeps the description fields of a video, empty, and the rest of the result" do
      json = as_request_of(child) { JSON.parse(search_video.to_json("en-US", nil)) }
      expect(json["description"]).to eq("")
      expect(json["descriptionHtml"]).to eq("")
      expect(json["title"]).to eq("Visible title")
      expect(json["videoId"]).to eq("descvideo01")
      expect(json["authorUrl"]).to eq("/channel/UCdescdescdescdescdescde")
      expect(json.to_json).not_to contain("SECRETDESC")
      expect(json.to_json).not_to contain("secretlink")
    end

    it "keeps the description of a video for the administrators" do
      json = as_request_of(admin) { JSON.parse(search_video.to_json("en-US", nil)) }
      expect(json["descriptionHtml"]).to eq(SECRET_HTML)
      expect(json["description"].as_s).to contain("SECRETDESC")
    end

    it "keeps the description fields of a channel, empty" do
      json = as_request_of(nil) { JSON.parse(search_channel.to_json("en-US", nil)) }
      expect(json["description"]).to eq("")
      expect(json["descriptionHtml"]).to eq("")
      expect(json["author"]).to eq("Visible channel")
      expect(json["channelHandle"]).to eq("@visible")

      admin_json = as_request_of(admin) { JSON.parse(search_channel.to_json("en-US", nil)) }
      expect(admin_json["descriptionHtml"]).to eq(SECRET_HTML)
    end

    it "empties the description of the RSS entries, not their links" do
      xml = as_request_of(child) { search_video.to_xml(false, HTTP::Params.new, nil) }
      expect(xml).not_to contain("SECRETDESC")
      expect(xml).not_to contain("secretlink")
      expect(xml).to contain("<media:description></media:description>")
      expect(xml).to contain("#{HOST_URL}/watch?v=descvideo01")
      expect(xml).to contain("<title>Visible title</title>")

      admin_xml = as_request_of(admin) { search_video.to_xml(false, HTTP::Params.new, nil) }
      expect(admin_xml).to contain("SECRETDESC")
    end

    it "empties the descriptions of a passed through YouTube feed" do
      feed = as_request_of(child) { Descriptions.filter_feed!(XML.parse(YOUTUBE_PLAYLIST_FEED)).to_xml }
      expect(feed).not_to contain("SECRETDESC")
      expect(feed).not_to contain("secretlink")
      expect(feed).to contain("Visible title")
      expect(feed).to contain("https://www.youtube.com/watch?v=descvideo01")

      admin_feed = as_request_of(admin) { Descriptions.filter_feed!(XML.parse(YOUTUBE_PLAYLIST_FEED)).to_xml }
      expect(admin_feed).to contain("#{SECRET_TEXT} #{SECRET_LINK}")
    end
  end

  context "video API (/api/v1/videos, clips)" do
    before_each { hide_descriptions }

    it "keeps the fields, empty, without changing the shared (cached) video" do
      video = mock_video
      json = as_request_of(child) { JSON.parse(JSON.build { |builder| Invidious::JSONify::APIv1.video(video, builder, locale: "en-US") }) }
      expect(json["description"]).to eq("")
      expect(json["descriptionHtml"]).to eq("")
      expect(json["title"]).to eq("I Gave My 100,000,000th Subscriber An Island")
      expect(json["videoId"]).to eq("2isYuQZMbdU")
      expect(json.to_json).not_to contain("SECRETDESC")

      # Request scoped: the video itself still has its description
      expect(video.description_html).to eq(SECRET_HTML)
      admin_json = as_request_of(admin) { JSON.parse(JSON.build { |builder| Invidious::JSONify::APIv1.video(video, builder, locale: "en-US") }) }
      expect(admin_json["descriptionHtml"]).to eq(SECRET_HTML)
    end

    it "shows them to everyone by default" do
      CONFIG.descriptions_enabled = true
      json = as_request_of(nil) { JSON.parse(JSON.build { |builder| Invidious::JSONify::APIv1.video(mock_video, builder, locale: "en-US") }) }
      expect(json["descriptionHtml"]).to eq(SECRET_HTML)
    end
  end
end

# Inventory of the places that send a description (see the docs of
# `Invidious::Descriptions`): each one asks it. (Runs without a server.)
Spectator.describe "description outputs" do
  private SRC = File.join(__DIR__, "../../src/invidious")

  private def source(file) : String
    File.read(File.join(SRC, file))
  end

  it "are all gated" do
    gated = {
      "views/watch.ecr"                   => /show_description = Invidious::Descriptions\.visible\?\(env\)/,
      "views/components/player.ecr"       => /"description" => Invidious::Descriptions\.visible\?\(env\) \?/,
      "views/channel.ecr"                 => /channel_description = Invidious::Descriptions\.visible\?\(env\) \?/,
      "views/components/channel_info.ecr" => /if Invidious::Descriptions\.visible\?\(env\)/,
      "views/components/item.ecr"         => /if Invidious::Descriptions\.visible\?\(env\) %><h5><%= item\.description_html/,
      "views/playlist.ecr"                => /!playlist\.is_a\?\(Playlist\) \|\| Invidious::Descriptions\.visible\?\(env\)/,
      "routes/api/v1/channels.cr"         => /description_html = Invidious::Descriptions\.visible\?\(env\) \? channel\.description_html : ""/,
      "routes/feeds.cr"                   => /Invidious::Descriptions\.filter_feed!\(document\)/,
      "jsonify/api_v1/video_json.cr"      => /"descriptionHtml", Invidious::Descriptions\.filter\(video\.description_html\)/,
      "playlists/playlists.cr"            => /"descriptionHtml", Invidious::Descriptions\.filter\(self\.description_html\)/,
      "helpers/serialized_yt_data.cr"     => /media:description"\) \{ xml\.text Invidious::Helpers\.html_to_content\(Invidious::Descriptions\.filter/,
    }
    gated.each do |file, pattern|
      expect(source(file)).to match(pattern), file
    end
  end

  it "have no ungated description in the templates" do
    ungated = [] of String
    Dir.glob(File.join(SRC, "views/**/*.ecr")).each do |path|
      File.read_lines(path).each_with_index do |line, i|
        next if !line.matches?(/<%=[^%]*(description_html|short_description|channel\.description)\b/)
        # Allowed: the playlists created on this instance (edit form)
        next if path.ends_with?("edit_playlist.ecr")
        ungated << "#{File.basename(path)}:#{i + 1}"
      end
    end
    # Each of these lines is inside a block gated by
    # `Invidious::Descriptions.visible?(env)`, or (watch.ecr meta tags)
    # outputs the gated `short_description` (see the example above)
    expect(ungated.sort).to eq([
      "channel_info.ecr:38", "item.ecr:32", "playlist.ecr:107",
      "watch.ecr:10", "watch.ecr:16", "watch.ecr:26", "watch.ecr:276", "watch.ecr:279",
    ])
  end
end
