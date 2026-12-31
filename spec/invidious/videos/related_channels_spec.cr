require "../../parsers_helper.cr"
require "../../../src/invidious/frontend/watch_page"

private def related_video(runs, long_runs = [] of JSON::Any, badges = [] of JSON::Any)
  input = {
    "videoId"         => "abc",
    "title"           => {"simpleText" => "Clip"},
    "shortBylineText" => {"runs" => runs},
    "longBylineText"  => {"runs" => long_runs},
    "ownerBadges"     => badges,
  }
  Invidious::Videos::Parser.parse_related_video(JSON.parse(input.to_json)).not_nil!
end

private def render_related_author(video)
  html = Invidious::Frontend::WatchPage.related_video_author(video.transform_values(&.as_s))
  XML.parse_html(html)
end

private def channel_row(id, name)
  command = {"browseEndpoint" => {"browseId" => id}}
  {
    "listItemViewModel" => {
      "title"           => {"content" => name},
      "rendererContext" => {"commandContext" => {"onTap" => {"innertubeCommand" => command}}},
    },
  }
end

private def dialog_run(rows)
  dialog = {"customContent" => {"listViewModel" => {"listItems" => rows}}}
  command = {"panelLoadingStrategy" => {"inlineContent" => {"dialogViewModel" => dialog}}}
  {"navigationEndpoint" => {"showDialogCommand" => command}}
end

private def verified_dialog(rows)
  badges = [{"metadataBadgeRenderer" => {"style" => "BADGE_STYLE_TYPE_VERIFIED"}}]
  related_video([dialog_run(rows)], badges: badges)
end

Spectator.describe "related video author links" do
  it "keeps the verified uploader's name and badge without an empty channel link" do
    badges = [{"metadataBadgeRenderer" => {"style" => "BADGE_STYLE_TYPE_VERIFIED"}}]
    [{"browseId" => ""}, {} of String => String].each do |endpoint|
      run = {"text" => "Owner", "navigationEndpoint" => {"browseEndpoint" => endpoint}}
      video = related_video([run], badges: badges)
      expect(video["author"]).to eq("Owner")
      expect(video["ucid"]).to eq("")
      expect(video["author_verified"]).to eq("true")
      byline = render_related_author(video)
      expect(byline.xpath_nodes("//a").size).to eq(0)
      expect(byline.xpath_nodes("//i").size).to eq(1)
    end
  end

  it "restores the uploader ahead of a guest when the long dialog supplies the name" do
    badges = [{"metadataBadgeRenderer" => {"style" => "BADGE_STYLE_TYPE_VERIFIED"}}]
    guest = channel_row("UC_guest", "Guest")
    short = dialog_run([channel_row("UC_owner", ""), guest])
    long = dialog_run([channel_row("UC_owner", "Owner"), guest])
    video = related_video([short], [long], badges)
    expect(video["ucid"]).to eq("UC_owner")
    expect(video["author"]).to eq("Owner")
    expect(video["author_verified"]).to eq("true")
    byline = render_related_author(video)
    expect(byline.xpath_nodes("//a").map(&.["href"])).to eq(["/channel/UC_owner", "/channel/UC_guest"])
    expect(byline.xpath_nodes("//i").size).to eq(1)
    expect(byline.xpath_nodes(%(//a[@href="/channel/UC_owner"]/i)).size).to eq(1)
  end

  it "does not put an uploader badge on a group name when all channel IDs are missing" do
    badges = [{"metadataBadgeRenderer" => {"style" => "BADGE_STYLE_TYPE_VERIFIED"}}]
    run = dialog_run([channel_row("", "Owner"), channel_row("", "Guest")]).merge({"text" => "Owner and Guest"})
    video = related_video([run], badges: badges)
    expect(video["author"]).to eq("Owner and Guest")
    expect(video["author_verified"]).to eq("false")
  end

  it "does not verify a plain short byline when the long byline identifies a collaboration" do
    badges = [{"metadataBadgeRenderer" => {"style" => "BADGE_STYLE_TYPE_VERIFIED"}}]
    dialog = dialog_run([channel_row("", "Owner"), channel_row("", "Guest")])
    video = related_video([{"text" => "Owner and Guest"}], [dialog], badges)
    expect(video["author"]).to eq("Owner and Guest")
    expect(video["ucid"]).to eq("")
    expect(video["author_verified"]).to eq("false")
    expect(render_related_author(video).xpath_nodes("//i").size).to eq(0)
  end

  it "recognizes a collaboration in a later run without guessing from the byline language" do
    badges = [{"metadataBadgeRenderer" => {"style" => "BADGE_STYLE_TYPE_VERIFIED"}}]
    dialog = dialog_run([channel_row("", "甲"), channel_row("", "乙")])
    video = related_video([{"text" => "甲和乙"}, dialog], badges: badges)
    expect(video["author"]).to eq("甲和乙")
    expect(video["author_verified"]).to eq("false")
  end

  it "keeps both guest links without transferring a skipped uploader's badge" do
    video = verified_dialog([channel_row("", "Uploader"), channel_row("UC_a", "A"), channel_row("UC_b", "B")])
    byline = render_related_author(video)
    expect(byline.xpath_nodes("//a").map(&.["href"])).to eq(["/channel/UC_a", "/channel/UC_b"])
    expect(byline.xpath_nodes("//i").size).to eq(0)
    expect(video["author_verified"]).to eq("false")
  end

  it "does not verify the sole remaining guest when the uploader's name is missing" do
    video = verified_dialog([channel_row("UC_owner", " "), channel_row("UC_guest", "Guest")])
    expect(video["ucid"]).to eq("UC_guest")
    expect(video["author_verified"]).to eq("false")
    expect(render_related_author(video).xpath_nodes("//i").size).to eq(0)
  end

  it "keeps the uploader's badge when only a later collaborator is skipped" do
    video = verified_dialog([channel_row("UC_owner", "Owner"), channel_row("", "Unknown"), channel_row("UC_b", "B")])
    byline = render_related_author(video)
    expect(video["author_verified"]).to eq("true")
    expect(byline.xpath_nodes("//i").size).to eq(1)
    expect(byline.xpath_nodes(%(//a[@href="/channel/UC_owner"]/i)).size).to eq(1)
  end

  it "matches the original uploader ID when the long byline supplies the name" do
    badges = [{"metadataBadgeRenderer" => {"style" => "BADGE_STYLE_TYPE_VERIFIED"}}]
    owner = {"navigationEndpoint" => {"browseEndpoint" => {"browseId" => "UC_owner"}}}
    same = {"text" => "Owner", "navigationEndpoint" => {"browseEndpoint" => {"browseId" => "UC_owner"}}}
    guest = {"text" => "Guest", "navigationEndpoint" => {"browseEndpoint" => {"browseId" => "UC_guest"}}}
    expect(related_video([owner], [same], badges)["author_verified"]).to eq("true")
    expect(related_video([owner], [guest], badges)["author_verified"]).to eq("false")
  end

  it "renders the owner badge only on the primary channel in a collaboration" do
    runs = [
      {"text" => "A & B", "navigationEndpoint" => {"browseEndpoint" => {"browseId" => "UC_a"}}},
      {"text" => "乙", "navigationEndpoint" => {"browseEndpoint" => {"browseId" => "UC_b"}}},
    ]
    badges = [{"metadataBadgeRenderer" => {"style" => "BADGE_STYLE_TYPE_VERIFIED"}}]
    video = related_video(runs, badges: badges)
    byline = render_related_author(video)
    expect(byline.xpath_nodes("//a").size).to eq(2)
    expect(byline.xpath_nodes("//i").size).to eq(1)
    expect(byline.xpath_nodes(%(//a[@href="/channel/UC_a"]/i[contains(@class, "ion-md-checkmark-circle")])).size).to eq(1)

    unverified = render_related_author(related_video(runs))
    expect(unverified.xpath_nodes("//i").size).to eq(0)
    expect(unverified.content.strip).to eq("A & B, 乙")
    expect(unverified.xpath_nodes(%(//a[@href="/channel/UC_b"])).first.content).to eq("乙")
  end

  it "retains verified bylines with and without a single channel link" do
    badges = [{"metadataBadgeRenderer" => {"style" => "BADGE_STYLE_TYPE_VERIFIED_ARTIST"}}]
    run = {"text" => "A", "navigationEndpoint" => {"browseEndpoint" => {"browseId" => "UC_a"}}}
    linked = related_video([run], badges: badges)
    unlinked = related_video([{"text" => "A"}], badges: badges)
    expect(render_related_author(linked).xpath_nodes("//a/i").size).to eq(1)
    expect(render_related_author(unlinked).xpath_nodes("//i").size).to eq(1)
  end

  it "keeps each collaborator reachable regardless of dialog language" do
    rows = [channel_row("", "Unknown"), channel_row("UC_a", "A & B"),
            channel_row("UC_b", "乙"), channel_row("UC_a", "Duplicate")]
    dialog = {
      "header"        => {"dialogHeaderViewModel" => {"headline" => {"content" => "合作创作者"}}},
      "customContent" => {"listViewModel" => {"listItems" => rows}},
    }
    command = {"panelLoadingStrategy" => {"inlineContent" => {"dialogViewModel" => dialog}}}
    run = {"text" => "A & B 和乙", "navigationEndpoint" => {"showDialogCommand" => command}}
    video = related_video([run])

    expect(video["author"]).to eq("A & B")
    expect(video["ucid"]).to eq("UC_a")
    expect(Hash(String, String).from_json(video["channels"].as_s)).to eq({"UC_a" => "A & B", "UC_b" => "乙"})
    expect(video.values.all? { |v| v.raw.is_a?(String) }).to be_true
  end

  it "uses later runs and the long byline when the first run is plain text" do
    run = {"text" => "Author", "navigationEndpoint" => {"browseEndpoint" => {"browseId" => "UC_link"}}}
    video = related_video([{"text" => "By "}, run], [run])
    expect(video["ucid"]).to eq("UC_link")
    expect(video.has_key?("channels")).to be_false
    expect(related_video([] of JSON::Any, [run])["ucid"]).to eq("UC_link")
  end

  it "keeps a localized recommendation even if its date cannot be decoded" do
    dialog = {"customContent" => {"listViewModel" => {"listItems" => [channel_row("UC_a", "A"), channel_row("UC_b", "乙")]}}}
    command = {"panelLoadingStrategy" => {"inlineContent" => {"dialogViewModel" => dialog}}}
    input = {
      "videoId"           => "abc",
      "title"             => {"simpleText" => "Clip"},
      "publishedTimeText" => {"simpleText" => "直播时间：2周前"},
      "shortBylineText"   => {"runs" => [{"navigationEndpoint" => {"showDialogCommand" => command}}]},
    }
    video = Invidious::Videos::Parser.parse_related_video(JSON.parse(input.to_json)).not_nil!
    expect(video["published"]).to eq("")
    expect(Hash(String, String).from_json(video["channels"].as_s).keys).to eq(["UC_a", "UC_b"])
  end

  it "keeps unlinked text instead of creating a bogus destination" do
    video = related_video([{"text" => "Anonymous"}])
    expect(video["author"]).to eq("Anonymous")
    expect(video["ucid"]).to eq("")
  end
end
