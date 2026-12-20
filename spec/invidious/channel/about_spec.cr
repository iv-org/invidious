require "../../parsers_helper"
require "../../../src/invidious/channels/channels"
require "../../../src/invidious/channels/about"

Spectator.describe Invidious::Channels::About do
  describe ".parse_about_info" do
    it "reads Gaming cards without metadata or microformat and keeps the uploader" do
      card = {videoCardRenderer: {
        videoId:      "abcdefghijk",
        title:        {simpleText: "Trailer"},
        metadataText: {simpleText: "1.2M views · Streamed 3 months ago"},
        bylineText:   {runs: [{text: "Studio", navigationEndpoint: {browseEndpoint: {browseId: "UCstudio"}}}]},
      }}
      section = {horizontalCardListRenderer: {cards: [card, card]}}
      content = {sectionListRenderer: {contents: [{itemSectionRenderer: {contents: [section]}}]}}
      data = {
        header:   {pageHeaderRenderer: {pageTitle: "Gaming"}},
        contents: {twoColumnBrowseResultsRenderer: {tabs: [{tabRenderer: {selected: true, content: content}}]}},
      }

      channel = Invidious::Channels::About.parse_about_info("UCgaming", JSON.parse(data.to_json).as_h)
      expect(channel.author).to eq("Gaming")
      expect(channel.author_url).to eq("https://www.youtube.com/channel/UCgaming")
      expect(channel.auto_generated).to be_true
      expect(channel.author_thumbnail).to eq("")
      videos = channel.topic_videos.not_nil!
      expect(videos.map(&.id)).to eq(["abcdefghijk"])
      expect(videos.first.author).to eq("Studio")
      expect(videos.first.ucid).to eq("UCstudio")
      expect(videos.first.views).to eq(1_200_000)
      expect(videos.first.published < Time.utc - 2.months).to be_true
    end

    it "finds topic details after carousel promotions and reads rich shelves" do
      topic = {title: {simpleText: "Sports"}, subtitle: {simpleText: "74.2M subscribers"},
               avatar: {thumbnails: [{url: "//example.org/avatar"}]}}
      video = {videoRenderer: {videoId: "abcdefghijk", title: {simpleText: "Match"}}}
      shelf = {richShelfRenderer: {contents: [{richItemRenderer: {content: video}}]}}
      content = {richGridRenderer: {contents: [{richSectionRenderer: {content: shelf}}]}}
      data = {
        header:   {carouselHeaderRenderer: {contents: [{carouselItemRenderer: {} of String => String}, {topicChannelDetailsRenderer: topic}]}},
        contents: {twoColumnBrowseResultsRenderer: {tabs: [{tabRenderer: {selected: true, content: content}}]}},
      }

      channel = Invidious::Channels::About.parse_about_info("UCsports", JSON.parse(data.to_json).as_h)
      expect(channel.author).to eq("Sports")
      expect(channel.author_thumbnail).to eq("//example.org/avatar")
      expect(channel.sub_count).to eq(74_200_000)
      expect(channel.topic_videos.not_nil!.first.title).to eq("Match")
    end

    it "does not treat the storefront Live link as a channel streams tab" do
      content = {richGridRenderer: {contents: [] of String}}
      home = {tabRenderer: {selected: true, title: "Home", content: content}}
      live = {tabRenderer: {title: "Live", endpoint: {browseEndpoint: {browseId: "FEstorefront"}}}}
      data = {
        header:   {pageHeaderRenderer: {pageTitle: "Movies & TV"}},
        contents: {twoColumnBrowseResultsRenderer: {tabs: [home, live]}},
      }
      channel = Invidious::Channels::About.parse_about_info("UCmovies", JSON.parse(data.to_json).as_h)
      expect(channel.tabs).to eq(["home"])
    end

    it "distinguishes an empty topic grid from an unsupported response" do
      data = JSON.parse(%({"header":{"pageHeaderRenderer":{"pageTitle":"News"}},"contents":{"twoColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"selected":true,"content":{"richGridRenderer":{"contents":[]}}}}]}}})).as_h
      channel = Invidious::Channels::About.parse_about_info("UCnews", data)
      expect(channel.topic_videos).to eq([] of SearchVideo)
      tab = data["contents"]["twoColumnBrowseResultsRenderer"]["tabs"][0]["tabRenderer"].as_h
      [%({"richGridRenderer":{"contents":[{"unknownShelf":{}}]}}), "{}"].each do |content|
        tab["content"] = JSON.parse(content)
        expect { Invidious::Channels::About.parse_about_info("UCnews", data) }.to raise_error(InfoException)
      end
    end

    it "retains the legacy auto-generated playlist path" do
      data = {header: {interactiveTabbedHeaderRenderer: {
        title: {simpleText: "Topic"}, boxArt: {thumbnails: [{url: "image"}]},
        description: {runs: [{text: "Example"}]},
      }}, microformat: {microformatDataRenderer: {urlCanonical: "url", familySafe: true}}}
      channel = Invidious::Channels::About.parse_about_info("UCtopic", JSON.parse(data.to_json).as_h)
      expect(channel.description).to eq("Example")
      expect(channel.topic_videos).to be_nil
      expect(channel.auto_generated).to be_true
    end

    it "reads Music video lockups when there is no uploads tab" do
      thumbnail = {
        image:    {sources: [{url: "image"}]},
        overlays: [{thumbnailBottomOverlayViewModel: {badges: [{thumbnailBadgeViewModel: {text: "3:10"}}]}}],
      }
      command = {onTap: {innertubeCommand: {browseEndpoint: {browseId: "UCartist"}}}}
      row = {metadataParts: [{text: {content: "ImagineDragons", commandRuns: [command]}}]}
      lockup = {
        contentId: "abcdefghijk", contentType: "LOCKUP_CONTENT_TYPE_VIDEO",
        contentImage: {thumbnailViewModel: thumbnail},
        metadata: {lockupMetadataViewModel: {title: {content: "Song"},
                                             metadata: {contentMetadataViewModel: {metadataRows: [row]}}}},
      }
      shelf = {richShelfRenderer: {contents: [{richItemRenderer: {content: {lockupViewModel: lockup}}}]}}
      content = {richGridRenderer: {contents: [{richSectionRenderer: {content: shelf}}]}}
      data = {
        header:   {carouselHeaderRenderer: {contents: [{topicChannelDetailsRenderer: {title: {simpleText: "Topic"}}}]}},
        metadata: {channelMetadataRenderer: {title: "Music", channelUrl: "url", externalId: "UCmusic", avatar: {thumbnails: [{url: "image"}]}}},
        contents: {twoColumnBrowseResultsRenderer: {tabs: [{tabRenderer: {selected: true, title: "Home", content: content}}]}},
      }
      channel = Invidious::Channels::About.parse_about_info("UCmusic", JSON.parse(data.to_json).as_h)
      expect(channel.author).to eq("Music")
      video = channel.topic_videos.not_nil!.first
      expect(video.title).to eq("Song")
      expect(video.author).to eq("ImagineDragons")
      expect(video.ucid).to eq("UCartist")

      partial = JSON.parse(data.to_json).as_h
      partial.delete("header")
      partial["contents"]["twoColumnBrowseResultsRenderer"]["tabs"][0]["tabRenderer"].as_h.delete("selected")
      recovered = Invidious::Channels::About.parse_about_info("UCmusic", partial)
      expect(recovered.topic_videos.not_nil!.first.id).to eq("abcdefghijk")
      partial["metadata"]["channelMetadataRenderer"].as_h.delete("title")
      expect { Invidious::Channels::About.parse_about_info("UCmusic", partial) }.to raise_error(InfoException)
    end

    it "keeps waiting and watching audiences out of video views" do
      waiting = {videoRenderer: {videoId: "aaaaaaaaaaa", viewCountText: {runs: [{text: "13"}, {text: " waiting"}]}}}
      video = parse_item(JSON.parse(waiting.to_json), "Live", "UClive").as(SearchVideo)
      expect(video.waiting_viewers).to eq(13)
      expect(video.concurrent_viewers).to be_nil
      expect(video.views_known).to be_false
      expect(video.views).to eq(0)

      [
        {"1 waiting", 1, nil, nil},
        {"1.2K watching", nil, 1200, nil},
        {"1 view", nil, nil, 1},
        {"No views", nil, nil, 0},
        {"12 likes", nil, nil, nil},
      ].each do |text, waiting_count, watching_count, views|
        card = {videoRenderer: {videoId: "bbbbbbbbbbb", viewCountText: {simpleText: text}}}
        item = parse_item(JSON.parse(card.to_json), "Live", "UClive").as(SearchVideo)
        expect(item.waiting_viewers).to eq(waiting_count)
        expect(item.concurrent_viewers).to eq(watching_count)
        expect(item.views_known).to eq(!views.nil?)
        expect(item.views).to eq(views || 0)
      end
    end

    it "distinguishes zero views from a live audience and unavailable counts" do
      live = {videoRenderer: {videoId: "aaaaaaaaaaa", viewCountText: {runs: [{text: "4,264"}, {text: " watching"}]}}}
      zero = {videoRenderer: {videoId: "bbbbbbbbbbb", viewCountText: {simpleText: "0 views"}}}
      hidden = {videoRenderer: {videoId: "ccccccccccc"}}
      cards = [live, zero, hidden].map { |video| {richItemRenderer: {content: video}} }
      shelf = {richShelfRenderer: {contents: cards}}
      content = {richGridRenderer: {contents: [{richSectionRenderer: {content: shelf}}]}}
      data = {
        header:   {pageHeaderRenderer: {pageTitle: "Live"}},
        contents: {twoColumnBrowseResultsRenderer: {tabs: [{tabRenderer: {selected: true, content: content}}]}},
      }
      channel = Invidious::Channels::About.parse_about_info("UClive", JSON.parse(data.to_json).as_h)
      videos = channel.topic_videos.not_nil!
      expect(videos.map(&.views_known)).to eq([false, true, false])
      expect(videos.map(&.concurrent_viewers)).to eq([4264_i64, nil, nil])
      expect(videos[1].views).to eq(0)
    end

    it "reads movies from horizontal movie shelves" do
      movie = {gridMovieRenderer: {videoId: "abcdefghijk", title: {simpleText: "Movie"}}}
      shelf = {shelfRenderer: {content: {horizontalMovieListRenderer: {items: [movie]}}}}
      content = {sectionListRenderer: {contents: [{itemSectionRenderer: {contents: [shelf]}}]}}
      data = {
        header:   {pageHeaderRenderer: {pageTitle: "Movies & TV"}},
        contents: {twoColumnBrowseResultsRenderer: {tabs: [{tabRenderer: {selected: true, content: content}}]}},
      }
      channel = Invidious::Channels::About.parse_about_info("UCmovies", JSON.parse(data.to_json).as_h)
      expect(channel.topic_videos.not_nil!.first.title).to eq("Movie")
    end

    it "keeps regular channels with a carousel on the usual uploads path" do
      data = {header:   {carouselHeaderRenderer: {contents: [] of String}},
              metadata: {channelMetadataRenderer: {title: "Music", channelUrl: "url", externalId: "UCmusic", avatar: {thumbnails: [{url: "image"}]}}}}
      channel = Invidious::Channels::About.parse_about_info("UCmusic", JSON.parse(data.to_json).as_h)
      expect(channel.author).to eq("Music")
      expect(channel.auto_generated).to be_false
      expect(channel.topic_videos).to be_nil
    end
  end
end
