require "../../parsers_helper"

Spectator.describe "strip_url_trailing_punctuation" do
  it "strips trailing punctuation from URLs" do
    expect(strip_url_trailing_punctuation("https://example.com.")).to eq("https://example.com")
    expect(strip_url_trailing_punctuation("https://example.com,")).to eq("https://example.com")
    expect(strip_url_trailing_punctuation("https://example.com...")).to eq("https://example.com")
    expect(strip_url_trailing_punctuation("https://example.com/page)!?")).to eq("https://example.com/page")
    expect(strip_url_trailing_punctuation("https://example.com/page\"")).to eq("https://example.com/page")
  end

  it "keeps URLs without trailing punctuation untouched" do
    expect(strip_url_trailing_punctuation("https://example.com")).to eq("https://example.com")
    expect(strip_url_trailing_punctuation("https://example.com/a.b?c=d,e#f")).to eq("https://example.com/a.b?c=d,e#f")
  end

  it "keeps balanced closing parentheses" do
    expect(strip_url_trailing_punctuation("https://en.wikipedia.org/wiki/Crystal_(programming_language)"))
      .to eq("https://en.wikipedia.org/wiki/Crystal_(programming_language)")

    expect(strip_url_trailing_punctuation("https://en.wikipedia.org/wiki/Crystal_(programming_language))"))
      .to eq("https://en.wikipedia.org/wiki/Crystal_(programming_language)")
  end

  it "keeps a matched trailing parenthesis after an unmatched one" do
    expect(strip_url_trailing_punctuation("https://example.com/)foo(bar)"))
      .to eq("https://example.com/)foo(bar)")
  end

  it "keeps trailing underscores in YouTube video IDs" do
    expect(strip_url_trailing_punctuation("https://youtu.be/abcdefghij_"))
      .to eq("https://youtu.be/abcdefghij_")
    expect(strip_url_trailing_punctuation("https://www.youtube.com/watch?v=abcdefghij_"))
      .to eq("https://www.youtube.com/watch?v=abcdefghij_")
    expect(strip_url_trailing_punctuation("https://example.com/a_b_c_"))
      .to eq("https://example.com/a_b_c_")
  end

  it "keeps non-entity terminal semicolons" do
    expect(strip_url_trailing_punctuation("https://example.com/resource;"))
      .to eq("https://example.com/resource;")
    expect(strip_url_trailing_punctuation("https://example.com/page;"))
      .to eq("https://example.com/page;")
    expect(strip_url_trailing_punctuation("https://example.com/&;"))
      .to eq("https://example.com/&;")
  end

  it "excludes a complete entity-like suffix" do
    expect(strip_url_trailing_punctuation("https://example.com/search?q=x&hl;"))
      .to eq("https://example.com/search?q=x")
    expect(strip_url_trailing_punctuation("https://example.com/search?q=x&hl;."))
      .to eq("https://example.com/search?q=x")
    expect(strip_url_trailing_punctuation("https://example.com/foo&bar;"))
      .to eq("https://example.com/foo")
    expect(strip_url_trailing_punctuation("https://example.com/foo;&amp;"))
      .to eq("https://example.com/foo;")
    expect(strip_url_trailing_punctuation("https://example.com/?a=1&b=2;"))
      .to eq("https://example.com/?a=1&b=2;")
  end

  it "strips a long run of unmatched closing parentheses" do
    expect(strip_url_trailing_punctuation("https://example.com/" + ")" * 100))
      .to eq("https://example.com/")
  end
end

Spectator.describe "text_to_parsed_content" do
  it "parses text without URLs" do
    runs = text_to_parsed_content("Hello world").dig("runs").as_a

    expect(runs.size).to eq(1)
    expect(runs[0].dig("text").as_s).to eq("Hello world\n")
  end

  it "auto-links a bare URL" do
    runs = text_to_parsed_content("https://example.com").dig("runs").as_a

    expect(runs.size).to eq(3)
    expect(runs[0].dig("text").as_s).to eq("")
    expect(runs[1].dig("text").as_s).to eq("https://example.com")
    expect(runs[1].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://example.com")
    expect(runs[2].dig("text").as_s).to eq("\n")
  end

  it "excludes sentence punctuation from auto-linked URLs" do
    runs = text_to_parsed_content("Check out https://example.com. Thanks!").dig("runs").as_a

    expect(runs.size).to eq(3)
    expect(runs[0].dig("text").as_s).to eq("Check out ")
    expect(runs[1].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://example.com")
    expect(runs[2].dig("text").as_s).to eq(". Thanks!\n")
  end

  it "excludes the closing parenthesis of enclosing text" do
    runs = text_to_parsed_content("(visit my website at https://example.com)").dig("runs").as_a

    expect(runs.size).to eq(3)
    expect(runs[0].dig("text").as_s).to eq("(visit my website at ")
    expect(runs[1].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://example.com")
    expect(runs[2].dig("text").as_s).to eq(")\n")
  end

  it "keeps a youtu.be link ending in an underscore whole" do
    runs = text_to_parsed_content("Watch https://youtu.be/abcdefghij_ now").dig("runs").as_a

    expect(runs.size).to eq(3)
    expect(runs[1].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://youtu.be/abcdefghij_")
    expect(runs[2].dig("text").as_s).to eq(" now\n")
  end

  it "keeps a non-entity semicolon and excludes an entity-like suffix in links" do
    runs = text_to_parsed_content("See https://example.com/resource; and https://example.com/search?q=x&hl; done").dig("runs").as_a

    expect(runs.size).to eq(5)
    expect(runs[1].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://example.com/resource;")
    expect(runs[3].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://example.com/search?q=x")
    expect(runs[4].dig("text").as_s).to eq("&hl; done\n")
  end

  it "keeps URLs containing balanced parentheses intact" do
    runs = text_to_parsed_content("(see https://en.wikipedia.org/wiki/Crystal_(programming_language))").dig("runs").as_a

    expect(runs.size).to eq(3)
    expect(runs[1].dig("navigationEndpoint", "urlEndpoint", "url").as_s)
      .to eq("https://en.wikipedia.org/wiki/Crystal_(programming_language)")
    expect(runs[2].dig("text").as_s).to eq(")\n")
  end

  it "keeps punctuation inside URLs" do
    runs = text_to_parsed_content("Docs: https://example.com/a.b?c=d,e#f! Read").dig("runs").as_a

    expect(runs.size).to eq(3)
    expect(runs[1].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://example.com/a.b?c=d,e#f")
    expect(runs[2].dig("text").as_s).to eq("! Read\n")
  end

  it "does not include angle brackets in auto-linked URLs" do
    runs = text_to_parsed_content("<https://example.com>").dig("runs").as_a

    expect(runs.size).to eq(3)
    expect(runs[0].dig("text").as_s).to eq("<")
    expect(runs[1].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://example.com")
    expect(runs[2].dig("text").as_s).to eq(">\n")
  end

  it "does not link a bare scheme" do
    runs = text_to_parsed_content("visit https://. today").dig("runs").as_a

    expect(runs.size).to eq(1)
    expect(runs[0].dig("text").as_s).to eq("visit https://. today\n")
  end

  it "auto-links multiple URLs on the same line" do
    runs = text_to_parsed_content("See https://a.example, then https://b.example.").dig("runs").as_a

    expect(runs.size).to eq(5)
    expect(runs[0].dig("text").as_s).to eq("See ")
    expect(runs[1].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://a.example")
    expect(runs[2].dig("text").as_s).to eq(", then ")
    expect(runs[3].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://b.example")
    expect(runs[4].dig("text").as_s).to eq(".\n")
  end

  it "keeps the text surrounding a repeated URL" do
    runs = text_to_parsed_content("https://example.com and https://example.com.").dig("runs").as_a

    expect(runs.size).to eq(5)
    expect(runs[1].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://example.com")
    expect(runs[2].dig("text").as_s).to eq(" and ")
    expect(runs[3].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://example.com")
    expect(runs[4].dig("text").as_s).to eq(".\n")
  end

  it "handles URLs on multiple lines" do
    runs = text_to_parsed_content("Line one https://example.com,\nLine two").dig("runs").as_a

    expect(runs.size).to eq(4)
    expect(runs[0].dig("text").as_s).to eq("Line one ")
    expect(runs[1].dig("navigationEndpoint", "urlEndpoint", "url").as_s).to eq("https://example.com")
    expect(runs[2].dig("text").as_s).to eq(",\n")
    expect(runs[3].dig("text").as_s).to eq("Line two\n")
  end
end
