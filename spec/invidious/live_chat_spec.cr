require "json"
require "spectator"
require "../../src/invidious/live_chat"

Spectator.describe Invidious::LiveChat do
  describe ".check_continuation_error" do
    it "distinguishes rejected continuations from transient or ambiguous errors" do
      [
        %({"error":{"code":400,"message":"Invalid continuation token"}}),
        %({"error":{"code":410,"message":"The continuation has expired."}}),
      ].each do |body|
        expect { Invidious::LiveChat.check_continuation_error(JSON.parse(body).as_h) }.to raise_error(Invidious::LiveChat::InvalidContinuation)
      end

      [
        %({"error":{"code":400,"message":"Invalid request"}}),
        %({"error":{"code":503,"message":"Invalid continuation"}}),
        %({"error":{"code":400,"message":"Continuation temporarily unavailable"}}),
        %({}),
      ].each do |body|
        expect(Invidious::LiveChat.check_continuation_error(JSON.parse(body).as_h)).to be_nil
      end
    end
  end

  describe ".mode_options" do
    it "selects chat filters by name and ignores malformed choices" do
      data = JSON.parse(<<-JSON).as_h
        {"continuationContents":{"liveChatContinuation":{"header":{"liveChatHeaderRenderer":{
          "viewSelector":{"sortFilterSubMenuRenderer":{"subMenuItems":[
            {"title":"Live chat","selected":true,"continuation":{"reloadContinuationData":{"continuation":"l"}}},
            {"title":"Other","continuation":{"reloadContinuationData":{"continuation":"x"}}},
            {"title":"Top Chat","continuation":{"reloadContinuationData":{"continuation":"t"}}},
            {"title":"Live chat","continuation":{"reloadContinuationData":{"continuation":""}}}
          ]}}
        }}}}}
        JSON
      selected, tokens = Invidious::LiveChat.mode_options(data)
      expect(selected).to eq("live")
      expect(tokens).to eq({"live" => "l", "top" => "t"})
      expect(Invidious::LiveChat.mode_options(JSON.parse("{}").as_h).last).to be_empty
    end
  end

  describe ".initial_session" do
    it "uses the requested watch-page filter even when the poll has no header" do
      data = JSON.parse(<<-JSON).as_h
        {"contents":{"twoColumnWatchNextResults":{"conversationBar":{"liveChatRenderer":{
          "header":{"liveChatHeaderRenderer":{"viewSelector":{"sortFilterSubMenuRenderer":{"subMenuItems":[
            {"title":"Top chat","selected":true,"continuation":{"reloadContinuationData":{"continuation":"t"}}},
            {"title":"Live chat","continuation":{"reloadContinuationData":{"continuation":"l"}}}
          ]}}}},
          "continuations":[{"reloadContinuationData":{"continuation":"first"}}]
        }}}}}
        JSON
      tokens = {"top" => "t", "live" => "l"}
      expect(Invidious::LiveChat.initial_session(data)).to eq({"first", "top", tokens})
      expect(Invidious::LiveChat.initial_session(data, "live")).to eq({"l", "live", tokens})
    end

    it "uses the live conversation bar and ignores replays" do
      data = JSON.parse(<<-JSON).as_h
        {"contents":{"twoColumnWatchNextResults":{"conversationBar":{"liveChatRenderer":{
          "continuations":[{"reloadContinuationData":{"continuation":"first"}}]
        }}}}}
        JSON

      expect(Invidious::LiveChat.initial_session(data).first).to eq("first")
      data.dig("contents", "twoColumnWatchNextResults", "conversationBar", "liveChatRenderer").as_h["isReplay"] = JSON::Any.new(true)
      expect(Invidious::LiveChat.initial_session(data).first).to be_nil
      expect { Invidious::LiveChat.initial_session(JSON.parse("{}").as_h) }.to raise_error(Exception)
    end
  end

  describe ".parse" do
    it "preserves metadata in replacements when only the banner contains the original post" do
      data = JSON.parse(<<-JSON).as_h
        {"continuationContents":{"liveChatContinuation":{"actions":[
          {"addBannerToLiveChatCommand":{"bannerRenderer":{"liveChatBannerRenderer":{"bannerType":"LIVE_CHAT_BANNER_TYPE_PINNED_MESSAGE","actionId":"p","contents":{"liveChatTextMessageRenderer":{"id":"a","authorName":{"simpleText":"Ann"},"authorExternalChannelId":"channel","timestampUsec":"123","message":{"simpleText":"old"}}}}}}},
          {"replaceChatItemAction":{"targetItemId":"a","replacementItem":{"liveChatTextMessageRenderer":{"message":{"simpleText":"updated"}}}}}
        ]}}}
        JSON
      result = Invidious::LiveChat.parse(data)
      edited = result[:replacements].first[:message]
      expect(edited[:text]).to eq("updated")
      expect(edited[:author]).to eq("Ann")
      expect(edited[:authorId]).to eq("channel")
      expect(edited[:timestampUsec]).to eq(123_i64)
      expect(result[:pins].first[:message]).to eq(edited)
    end

    it "keeps the original author and timestamp when clearing an edited pinned post" do
      data = JSON.parse(<<-JSON).as_h
        {"continuationContents":{"liveChatContinuation":{"actions":[
          {"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{"id":"a","authorName":{"simpleText":"Ann"},"authorExternalChannelId":"channel","timestampUsec":"123","message":{"simpleText":"old"}}}}},
          {"addBannerToLiveChatCommand":{"bannerRenderer":{"liveChatBannerRenderer":{"bannerType":"LIVE_CHAT_BANNER_TYPE_PINNED_MESSAGE","actionId":"p","contents":{"liveChatTextMessageRenderer":{"id":"a","message":{"simpleText":"old"}}}}}}},
          {"replaceChatItemAction":{"targetItemId":"a","replacementItem":{"liveChatTextMessageRenderer":{"message":{"simpleText":"updated"}}}}},
          {"markChatItemsByAuthorAsDeletedAction":{"externalChannelId":"channel"}},
          {"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{"id":"b","authorExternalChannelId":"channel","message":{"simpleText":"later"}}}}}
        ]}}}
        JSON
      result = Invidious::LiveChat.parse(data)
      edited = result[:messages].first
      expect(edited[:text]).to eq("updated")
      expect(edited[:author]).to eq("Ann")
      expect(edited[:authorId]).to eq("channel")
      expect(edited[:timestampUsec]).to eq(123_i64)
      expect(result[:pins].first[:message]).to eq(edited)
      expect(result[:replacements].first[:message]).to eq(edited)
      expect(result[:removedIds]).to eq(["a"])
    end

    it "replaces earlier rows and keeps the original target ID for moderation" do
      data = JSON.parse(<<-JSON).as_h
        {"continuationContents":{"liveChatContinuation":{"actions":[
          {"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{"id":"a","message":{"simpleText":"old"}}}}},
          {"replaceChatItemAction":{"targetItemId":"a","replacementItem":{"liveChatTextMessageRenderer":{"id":"b","message":{"simpleText":"new"}}}}},
          {"replaceChatItemAction":{"targetItemId":"previous","replacementItem":{"liveChatTextMessageRenderer":{"message":{"simpleText":"updated"}}}}},
          {"replaceChatItemAction":{"targetItemId":"unsupported","replacementItem":{}}},
          {"removeChatItemAction":{"targetItemId":"a"}}
        ]}}}
        JSON
      result = Invidious::LiveChat.parse(data)
      expect(result[:messages].map { |row| {row[:id], row[:text]} }).to eq([{"a", "new"}])
      expect(result[:replacements].map { |edit| {edit[:targetId], edit[:message][:id]} }).to eq([{"a", "a"}, {"previous", "previous"}])
      expect(result[:removedIds]).to eq(["a"])
    end

    it "includes the posting interval in slow mode notices" do
      notice = {id: "slow", text: {runs: [{text: "Slow mode is on"}]},
                subtext: {runs: [{text: "Send a message every "}, {text: "10 seconds"}]}}
      actions = [{addChatItemAction: {item: {liveChatModeChangeMessageRenderer: notice}}}]
      data = JSON.parse({continuationContents: {liveChatContinuation: {actions: actions}}}.to_json).as_h
      message = Invidious::LiveChat.parse(data)[:messages].first
      expect(message[:kind]).to eq("notice")
      expect(message[:text]).to eq("Slow mode is on · Send a message every 10 seconds")
    end

    it "gives repeated notices without IDs the same key until the text or timestamp changes" do
      actions = [{"Hello", nil}, {"Hello", nil}, {"Bye", nil}, {"Hello", "123"}].map do |text, timestamp|
        notice = {message: {simpleText: text}, timestampUsec: timestamp}
        {addChatItemAction: {item: {liveChatViewerEngagementMessageRenderer: notice}}}
      end
      data = JSON.parse({continuationContents: {liveChatContinuation: {actions: actions}}}.to_json).as_h
      ids = Invidious::LiveChat.parse(data)[:messages].map { |message| message[:id] }
      expect(ids[0]).to eq(ids[1])
      expect(ids.uniq.size).to eq(3)
    end

    it "keeps distinct author labels and plain engagement notices without navigation metadata" do
      data = JSON.parse(<<-JSON).as_h
        {"continuationContents":{"liveChatContinuation":{"actions":[
          {"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{
            "id":"one","authorName":{"simpleText":"A"},"message":{"simpleText":"Hi"},
            "authorBadges":[
              {"liveChatAuthorBadgeRenderer":{"tooltip":"Verified"}},
              {"liveChatAuthorBadgeRenderer":{"accessibility":{"accessibilityData":{"label":"Owner"}}}},
              {"liveChatAuthorBadgeRenderer":{"tooltip":"Verified"}},
              {"liveChatAuthorBadgeRenderer":{"icon":{"iconType":"MODERATOR"}}},
              {"unknown":{}}
            ]
          }}}},
          {"addChatItemAction":{"item":{"liveChatViewerEngagementMessageRenderer":{
            "id":"two","message":{"runs":[{"text":"Welcome. "},{"text":"Details","navigationEndpoint":{"tracking":"omit"}}]}
          }}}}
        ]}}}
        JSON

      messages = Invidious::LiveChat.parse(data)[:messages]
      expect(messages.first[:badges]).to eq(["Verified", "Owner", "MODERATOR"])
      expect(messages.last[:kind]).to eq("notice")
      expect(messages.last[:text]).to eq("Welcome. Details")
      expect(messages.last[:badges]).to be_empty
      expect(messages.last.to_json.includes?("omit")).to be_false
    end

    it "applies an author deletion only to earlier messages by that channel" do
      data = JSON.parse(<<-JSON).as_h
        {"continuationContents":{"liveChatContinuation":{"actions":[
          {"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{"id":"old","authorExternalChannelId":"a","message":{"simpleText":"a"}}}}},
          {"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{"id":"other","authorExternalChannelId":"b","message":{"simpleText":"b"}}}}},
          {"markChatItemsByAuthorAsDeletedAction":{"externalChannelId":"a"}},
          {"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{"id":"new","authorExternalChannelId":"a","message":{"simpleText":"c"}}}}}
        ]}}}
        JSON

      result = Invidious::LiveChat.parse(data)
      expect(result[:clearedAuthors]).to eq(["a"])
      expect(result[:removedIds]).to eq(["old"])
      expect(result[:messages].last[:authorId]).to eq("a")
    end

    it "preserves a large batch after reconnecting" do
      actions = Array.new(364) do |i|
        {addChatItemAction: {item: {liveChatTextMessageRenderer: {id: i.to_s, message: {simpleText: "hello"}}}}}
      end
      data = JSON.parse({continuationContents: {liveChatContinuation: {actions: actions}}}.to_json).as_h
      ids = Invidious::LiveChat.parse(data)[:messages].map { |message| message[:id] }
      expect(ids).to eq(Array.new(364, &.to_s))
    end

    it "extracts plain text, emoji and moderation actions without copying tracking data" do
      data = JSON.parse(<<-JSON).as_h
        {"continuationContents":{"liveChatContinuation":{
          "actions":[
            {"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{
              "id":"one", "authorName":{"simpleText":"@foo"}, "trackingParams":"private", "timestampUsec":"1700000000000001",
              "message":{"runs":[{"text":"<hi> "},{"emoji":{"emojiId":"😀","shortcuts":[":grinning:"]}},
                                 {"emoji":{"emojiId":"custom-id","isCustomEmoji":true,"shortcuts":[":cat:"]}},
                                 {"emoji":{"shortcuts":[":wave:"],"image":{"url":"example"}}}]}
            }}}},
            {"addChatItemAction":{"item":{"liveChatPaidMessageRenderer":{
              "id":"two", "authorName":{"simpleText":"@bar"}, "message":{"simpleText":"こんにちは"}
            }}}},
            {"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{"id":"incomplete"}}}},
            {"addChatItemAction":{"item":{"liveChatViewerEngagementMessageRenderer":{}}}},
            {"markChatItemAsDeletedAction":{"targetItemId":"previous"}},
            {"removeChatItemAction":{"targetItemId":"other"}}
          ],
          "continuations":[{"invalidationContinuationData":{"continuation":"next","timeoutMs":7500}}]
        }}}
        JSON

      result = Invidious::LiveChat.parse(data)
      expect(result[:messages].map { |m| {id: m[:id], author: m[:author], text: m[:text], timestampUsec: m[:timestampUsec]} }).to eq([
        {id: "one", author: "@foo", text: "<hi> 😀:cat::wave:", timestampUsec: 1700000000000001_i64},
        {id: "two", author: "@bar", text: "こんにちは", timestampUsec: nil},
      ])
      expect(result[:removedIds]).to eq(["previous", "other"])
      expect(result[:continuation]).to eq("next")
      expect(result[:timeoutMs]).to eq(7500)
    end

    it "keeps purchases without bodies, membership headers and proxied emoji" do
      data = JSON.parse(<<-JSON).as_h
        {"continuationContents":{"liveChatContinuation":{"actions":[
          {"addChatItemAction":{"item":{"liveChatPaidMessageRenderer":{
            "id":"p","purchaseAmountText":{"simpleText":"¥500"},"bodyBackgroundColor":4278248959
          }}}},
          {"addChatItemAction":{"item":{"liveChatPaidStickerRenderer":{
            "id":"s","purchaseAmountText":{"simpleText":"€2"},"sticker":{"thumbnails":[{"url":"//lh3.googleusercontent.com/icon=s80"}],"accessibility":{"accessibilityData":{"label":"OK"}}}
          }}}},
          {"addChatItemAction":{"item":{"liveChatMembershipItemRenderer":{
            "id":"m","headerSubtext":{"runs":[{"text":"Welcome!"}]}
          }}}},
          {"addChatItemAction":{"item":{"liveChatTextMessageRenderer":{
            "id":"e","message":{"runs":[{"emoji":{"isCustomEmoji":true,"shortcuts":[":a:"],"image":{"thumbnails":[{"url":"https://yt3.ggpht.com/a"}]}}},
            {"emoji":{"isCustomEmoji":true,"shortcuts":[":b:"],"image":{"thumbnails":[{"url":"https://example.org/b"}]}}}]}
          }}}}
        ]}}}
        JSON

      items = Invidious::LiveChat.parse(data)[:messages]
      expect(items.map { |m| m[:kind] }).to eq(["paid", "sticker", "membership", "text"])
      expect(items[0][:purchaseAmountText]).to eq("¥500")
      expect(items[0][:color]).to eq(4278248959_i64)
      expect(items[1][:parts].first).to eq({text: "OK", image: "/live_chat_image/icon=s80"})
      expect(items[2][:text]).to eq("Welcome!")
      expect(items[3][:text]).to eq(":a::b:")
      expect(items[3][:parts].map { |p| p[:image] }).to eq(["/ggpht/a", nil])
    end

    it "continues polling on an idle chat with a minimum delay" do
      data = JSON.parse(<<-JSON).as_h
        {"continuationContents":{"liveChatContinuation":{
          "continuations":[{"timedContinuationData":{"continuation":"idle","timeoutMs":10}}]
        }}}
        JSON

      result = Invidious::LiveChat.parse(data)
      expect(result[:messages]).to be_empty
      expect(result[:continuation]).to eq("idle")
      expect(result[:timeoutMs]).to eq(2000)
    end

    it "stops polling when chat is unavailable or a continuation is missing" do
      expect(Invidious::LiveChat.parse(nil)[:continuation]).to be_nil
      expect(Invidious::LiveChat.parse(JSON.parse(%({"continuationContents":{"liveChatContinuation":{"actions":[]}}})).as_h)[:continuation]).to be_nil
    end

    it "rejects incomplete upstream responses so the route returns a retryable error" do
      ["{}", %({"responseContext":{}}), %({"continuationContents":{"liveChatContinuation":null}})].each do |body|
        expect { Invidious::LiveChat.parse(JSON.parse(body).as_h) }.to raise_error(Exception)
      end
    end

    it "keeps gift notices in history and pin changes separate" do
      data = JSON.parse(<<-JSON).as_h
        {"continuationContents":{"liveChatContinuation":{"actions":[
          {"addChatItemAction":{"item":{"liveChatSponsorshipsGiftPurchaseAnnouncementRenderer":{"id":"a","header":{"liveChatSponsorshipsHeaderRenderer":{"authorName":{"simpleText":"A"},"primaryText":{"runs":[{"text":"Sent 5"}]}}}}}}},
          {"addChatItemAction":{"item":{"liveChatSponsorshipsGiftRedemptionAnnouncementRenderer":{"id":"b","message":{"simpleText":"Received"}}}}},
          {"addBannerToLiveChatCommand":{"bannerRenderer":{"liveChatBannerRenderer":{"bannerType":"LIVE_CHAT_BANNER_TYPE_PINNED_MESSAGE","actionId":"p","contents":{"liveChatTextMessageRenderer":{"id":"c","message":{"simpleText":"Pinned"}}}}}}},
          {"removeBannerForLiveChatCommand":{"targetActionId":"p"}}
        ]}}}
        JSON
      result = Invidious::LiveChat.parse(data)
      expect(result[:messages].map { |m| m[:text] }).to eq(["Sent 5", "Received"])
      expect(result[:messages].first[:author]).to eq("A")
      expect(result[:pins].first[:message].try(&.[:id])).to eq("c")
      expect(result[:pins].last[:message]).to be_nil
    end
  end
end
