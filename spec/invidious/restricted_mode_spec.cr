require "../spec_helper"
require "../../src/invidious/jobs.cr"
require "../../src/invidious/jobs/*"
require "../../src/invidious/config.cr"
require "../../src/invidious/user/preferences.cr"
require "../../src/invidious/user/user.cr"
require "../../src/invidious/restricted_mode.cr"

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

private def request(path, query = "", method = "GET", body = "", json_video_id = nil)
  RM::RequestView.new(
    method: method,
    path: path,
    query: URI::Params.parse(query),
    body: URI::Params.parse(body),
    json_video_id: json_video_id,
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

Spectator.describe Invidious::RestrictedMode do
  context "activation" do
    it "is inactive with the default configuration" do
      expect(RM.active?(restricted_config(""))).to eq(false)
    end

    it "is active when popular, trending and search are all disabled" do
      config = restricted_config <<-YAML
        pages_enabled:
          popular: false
          trending: false
          search: false
        YAML

      expect(RM.active?(config)).to eq(true)
    end

    it "is inactive when only some pages are disabled" do
      config = restricted_config <<-YAML
        pages_enabled:
          popular: false
          trending: false
          search: true
        YAML
      expect(RM.active?(config)).to eq(false)

      config = restricted_config <<-YAML
        pages_enabled:
          popular: true
          search: false
        YAML
      expect(RM.active?(config)).to eq(false)
    end

    it "is not enabled by the legacy popular_enabled alone" do
      expect(RM.active?(restricted_config("popular_enabled: false"))).to eq(false)
    end

    it "honors the legacy popular_enabled when pages_enabled is absent" do
      # pages_enabled absent: trending defaults to false, search to true
      config = restricted_config("popular_enabled: false")
      expect(config.page_enabled?("popular")).to eq(false)
      expect(config.page_enabled?("search")).to eq(true)
    end

    it "only exempts configured administrators" do
      config = restricted_config("admins: [\"parent\"]")

      expect(RM.admin?(make_user("parent"), config)).to eq(true)
      expect(RM.admin?(make_user("child"), config)).to eq(false)
      expect(RM.admin?(nil, config)).to eq(false)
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
       "/search", "/watch/#{OTHER_VIDEO}", "/c/SomeBrand", "/vi/#{OTHER_VIDEO}/hqdefault.jpg"}.each do |path|
        expect(RM.classify(request(path))).to be_empty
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
end
