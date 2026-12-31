require "../../parsers_helper.cr"

private def attachment(start, length, url = "https://lh3.googleusercontent.com/icon=w24", label = "Wave")
  source = {"url" => url, "width" => 24, "height" => 24}
  {
    "startIndex" => start,
    "length"     => length,
    "element"    => {
      "type"       => {"imageType" => {"image" => {"sources" => [source]}}},
      "properties" => {"accessibilityProperties" => {"label" => label}},
    },
  }
end

private def render_runs(text, images, commands = [] of JSON::Any)
  data = {"content" => text, "attachmentRuns" => images, "commandRuns" => commands}
  parse_description(JSON.parse(data.to_json), "current").not_nil!
end

private def link_at(start, length)
  target = {"watchEndpoint" => {"videoId" => "other"}}
  {"startIndex" => start, "length" => length, "onTap" => {"innertubeCommand" => target}}
end

Spectator.describe "custom emoji in comments and descriptions" do
  it "walks links and images together in UTF-16 order" do
    html = render_runs("🌊 :wave: Go &", [attachment(3, 6)], [link_at(10, 2)])
    expect(html).to start_with("🌊 <img ")
    expect(html).to contain(%(src="/ggpht/icon=w24"))
    expect(html).to end_with(%( <a href="/watch?v=other">Go</a> &amp;))
  end

  it "falls through to a later source when the first URL is blank" do
    run = attachment(0, 3, "https://yt3.ggpht.com/wave")
    image = JSON.parse(run.to_json)
    sources = image.dig("element", "type", "imageType", "image", "sources").as_a
    sources.unshift(JSON.parse(%({"url":""})))
    expect(render_runs(":x:", [image])).to contain(%(src="/ggpht/wave"))
  end

  it "keeps decoration-only images, ordinary Unicode and unsupported sources as text" do
    html = render_runs("❤️ :x: &", [attachment(0, 2), attachment(3, 3, "https://example.org/x")])
    expect(html).to eq("❤️ :x: &amp;")
  end

  it "escapes labels, handles adjacent emoji and does not eat trailing text" do
    html = render_runs(":a::b:!", [attachment(3, 3), attachment(0, 3, "https://yt3.ggpht.com/a", %("A&B"))])
    expect(html.scan(/<img /).size).to eq(2)
    expect(html).to contain(%(alt="&quot;A&amp;B&quot;"))
    expect(html).to end_with("!")
  end

  it "does not consume text twice or allocate from an invalid length" do
    html = render_runs("Go!", [attachment(0, 0), attachment(0, 2), attachment(2, 99999999)], [link_at(0, 2)])
    expect(html).to eq(%(<a href="/watch?v=other">Go</a>!))
  end

  it "falls back for a missing image, a malformed span and plain text" do
    data = JSON.parse(%({"content":":x: <","attachmentRuns":[{"startIndex":0,"length":3},{}]}))
    expect(parse_description(data, "")).to eq(":x: &lt;")
    expect(parse_description(JSON.parse(%({"content":"a & b"})), "")).to eq("a &amp; b")
  end
end
