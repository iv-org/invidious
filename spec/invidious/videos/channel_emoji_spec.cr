require "../../parsers_helper.cr"
require "../../../src/invidious/helpers/helpers"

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

private def link_at(start, length, video_id = "other")
  target = {"watchEndpoint" => {"videoId" => video_id}}
  {"startIndex" => start, "length" => length, "onTap" => {"innertubeCommand" => target}}
end

Spectator.describe "custom emoji in comments and descriptions" do
  it "links only the uncovered suffix of a crossing command" do
    commands = [link_at(0, 4, "first"), link_at(2, 4, "second")]
    html = render_runs("abcdef!", [] of JSON::Any, commands)
    expect(html).to eq(%(<a href="/watch?v=first">abcd</a><a href="/watch?v=second">ef</a>!))
  end

  it "skips covered commands and clips crossing ones using UTF-16 offsets" do
    commands = [link_at(0, 4, "first"), link_at(2, 1, "covered"), link_at(3, 3, "second")]
    html = render_runs("🌊ab🌟:x:", [attachment(6, 3)], commands)
    expect(html).to start_with(%(<a href="/watch?v=first">🌊ab</a><a href="/watch?v=second">🌟</a><img ))
    expect(Invidious::Helpers.html_to_content(html)).to eq("🌊ab🌟:x:")
  end

  it "preserves shortcodes separately from labels in legacy comments and community posts" do
    image = {
      "accessibility" => {"accessibilityData" => {"label" => "Wave"}},
      "thumbnails"    => [{"url" => "https://yt3.ggpht.com/wave", "width" => 24, "height" => 24}],
    }
    run = {"text" => ":wave:", "emoji" => {"isCustomEmoji" => true, "image" => image}}
    content = JSON.parse({"runs" => [{"text" => "Hi "}, run]}.to_json)
    html = parse_content(content)
    expect(html).to contain(%(alt="Wave"))
    expect(Invidious::Helpers.html_to_content(html)).to eq("Hi :wave:")

    emoji = content.dig("runs", 1)
    emoji.as_h["bold"] = JSON::Any.new(true)
    emoji.as_h["text"] = JSON::Any.new(%(:a&":))
    emoji.dig("emoji", "image", "accessibility", "accessibilityData").as_h["label"] = JSON::Any.new(%("A&B"))
    html = parse_content(content, "video")
    expect(html).to contain(%(alt="&quot;A&amp;B&quot;"))
    expect(Invidious::Helpers.html_to_content(html)).to eq(%(Hi :a&":))
  end

  it "keeps the original shortcode in plain text even when the image label differs" do
    html = render_runs(":wave:", [attachment(0, 6)])
    expect(html).to contain(%(alt="Wave"))
    expect(Invidious::Helpers.html_to_content(html)).to eq(":wave:")
  end

  it "keeps shortcodes in order with text, links and escaped characters" do
    html = render_runs("Hi :wave: there & :a:", [attachment(3, 6), attachment(18, 3)], [link_at(10, 5)])
    expect(Invidious::Helpers.html_to_content(html)).to eq("Hi :wave: there & :a:")
  end

  it "falls back to the alt text of older emoji images and ignores unrelated images" do
    html = %(Hi<img alt="unrelated"><br><img class="channel-emoji" alt=":wave:">)
    expect(Invidious::Helpers.html_to_content(html)).to eq("Hi\n:wave:")
  end

  it "escapes the shortcode in markup and decodes it once in plain text" do
    html = render_runs(%(:a&":), [attachment(0, 5)])
    expect(html).to contain(%(data-shortcode=":a&amp;&quot;:"))
    expect(Invidious::Helpers.html_to_content(html)).to eq(%(:a&":))
  end

  it "keeps a supported emoji inside an unsupported attachment" do
    html = render_runs("A :x:", [attachment(0, 5), attachment(2, 3)])
    expect(html).to eq(render_runs("A :x:", [attachment(2, 3)]))
    expect(html).to start_with("A <img ")
    expect(Invidious::Helpers.html_to_content(html)).to eq("A :x:")
  end

  it "keeps a later emoji after rejecting an overlapping image source" do
    html = render_runs("🌊 :a:x:", [attachment(3, 3, "https://example.org/a"), attachment(5, 3)])
    expect(html).to start_with("🌊 :a<img ")
    expect(Invidious::Helpers.html_to_content(html)).to eq("🌊 :a:x:")
  end

  it "keeps a link starting inside an unsupported attachment after a non-BMP character" do
    html = render_runs("🌊 Go!", [attachment(0, 4)], [link_at(3, 2)])
    expect(html).to eq(%(🌊 <a href="/watch?v=other">Go</a>!))
  end

  it "gives links precedence over crossing spans but preserves adjacent emoji" do
    html = render_runs(":a:Go:b:", [attachment(0, 5), attachment(0, 3), attachment(5, 3)], [link_at(3, 2)])
    expect(html.scan(/<img /).size).to eq(2)
    expect(html).to contain(%(<a href="/watch?v=other">Go</a>))
  end

  it "ignores commands without an endpoint and tracks later links in UTF-16 order" do
    commands = [link_at(8, 2), {"startIndex" => 0, "length" => 4}, link_at(3, 2)]
    html = render_runs(":a:Go 🌊Hi", [attachment(0, 3), attachment(6, 3)], commands)
    expect(html).to start_with("<img ")
    expect(html).to end_with(%(<a href="/watch?v=other">Go</a> 🌊<a href="/watch?v=other">Hi</a>))
  end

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
