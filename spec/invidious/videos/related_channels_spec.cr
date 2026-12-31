require "../../parsers_helper.cr"

private def related_video(runs, long_runs = [] of JSON::Any)
  input = {
    "videoId"         => "abc",
    "title"           => {"simpleText" => "Clip"},
    "shortBylineText" => {"runs" => runs},
    "longBylineText"  => {"runs" => long_runs},
  }
  Invidious::Videos::Parser.parse_related_video(JSON.parse(input.to_json)).not_nil!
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

Spectator.describe "related video author links" do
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
