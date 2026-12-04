require "../../spec_helper"
require "../../../src/invidious/search/filters"
require "../../../src/invidious/search/query"
require "../../../src/invidious/search/processors"

private BASE_TIME = Time.utc(2026, 1, 1)

private def video(n : Int32, ucid = "UCchannelchannelchannel0")
  ChannelVideo.new({
    id:                 "vid%08d" % n,
    title:              "video #{n}",
    published:          BASE_TIME + n.minutes,
    updated:            BASE_TIME + n.minutes,
    ucid:               ucid,
    author:             "author",
    length_seconds:     60,
    live_now:           false,
    premiere_timestamp: nil,
    views:              nil,
  })
end

private alias P = Invidious::Search::Processors

Spectator.describe "Invidious::Search::Processors local results" do
  it "returns each matching video exactly once across pages" do
    # 30 subscription videos (1..30) and 25 playlist videos (16..40):
    # 40 distinct videos, 15 of them in both sources.
    subscriptions = (1..30).map { |n| video(n) }.reverse!
    playlists = (16..40).map { |n| video(n) }.reverse!

    pages = (0...3).map do |page|
      offset = page * P::LOCAL_PAGE_SIZE
      fetch = P.local_fetch_limit(offset)
      P.merge_local_results(subscriptions.first(fetch) + playlists.first(fetch), offset)
    end

    expect(pages[0].size).to eq(20)
    expect(pages[1].size).to eq(20)
    expect(pages[2].size).to eq(0)

    ids = pages.flatten.map(&.id)
    expect(ids.uniq.size).to eq(ids.size)
    expect(ids).to eq((1..40).to_a.reverse!.map { |n| "vid%08d" % n })
  end

  it "orders videos published at the same time deterministically" do
    a = video(1)
    b = video(2)
    b.published = a.published

    first = P.merge_local_results([a, b], 0).map(&.id)
    second = P.merge_local_results([b, a], 0).map(&.id)
    expect(first).to eq(second)
  end

  it "fetches enough rows from every source to fill the requested page" do
    expect(P.local_fetch_limit(0)).to eq(20)
    expect(P.local_fetch_limit(40)).to eq(60)
  end

  it "serves no page beyond the deepest one, so no page is repeated" do
    expect(P.local_page?(1)).to eq(true)
    expect(P.local_page?(P::LOCAL_MAX_PAGE)).to eq(true)
    expect(P.local_page?(P::LOCAL_MAX_PAGE + 1)).to eq(false)
    expect(P.local_page?(0)).to eq(false)
    expect(P.local_page?(-3)).to eq(false)
  end

  it "only links a next page that can be served" do
    expect(P.local_next_page?(1, 20)).to eq(true)
    expect(P.local_next_page?(1, 19)).to eq(false)
    expect(P.local_next_page?(P::LOCAL_MAX_PAGE - 1, 20)).to eq(true)
    expect(P.local_next_page?(P::LOCAL_MAX_PAGE, 20)).to eq(false)
  end
end
