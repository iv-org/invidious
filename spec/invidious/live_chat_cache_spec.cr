require "spectator"
require "../../src/invidious/live_chat_cache"

Spectator.describe Invidious::LiveChatCache do
  it "times out the owner before a stalled connection can expose its socket" do
    deadline = Invidious::LiveChatCache::Deadline.new(50.milliseconds)
    release = ::Channel(Nil).new
    stopped = ::Channel(Nil).new
    begin
      expect do
        deadline.run do
          release.receive?
          stopped.close
          "late response"
        end
      end.to raise_error(IO::TimeoutError)
      expect(stopped.closed?).to be_false
    ensure
      release.close
    end
    Fiber.yield
    expect(stopped.closed?).to be_true
  end

  it "closes a slow upstream without closing a client returned to the pool" do
    deadline = Invidious::LiveChatCache::Deadline.new(50.milliseconds)
    released = IO::Memory.new
    deadline.watch(released).call
    slow = IO::Memory.new
    stop = deadline.watch(slow)
    sleep 100.milliseconds
    stop.call
    expect(released.closed?).to be_false
    expect(slow.closed?).to be_true
    expect { deadline.watch(released) }.to raise_error(IO::TimeoutError)
  end

  it "queues one owner per new key when all upstream slots are busy" do
    started = ::Channel(Nil).new(128)
    release = ::Channel(Nil).new
    done = ::Channel(String).new(305)
    128.times do |i|
      spawn do
        done.send(Invidious::LiveChatCache.fetch("busy#{i}", nil, nil) do
          started.send(nil)
          release.receive?
          "active"
        end)
      end
    end
    128.times { started.receive }

    calls = 0
    177.times do |i|
      spawn do
        key = i < 50 ? "shared" : "queued#{i}"
        done.send(Invidious::LiveChatCache.fetch(key, nil, nil) do
          calls += 1
          "queued"
        end)
      end
    end
    Fiber.yield
    begin
      expect(calls).to eq(0)
      expect { Invidious::LiveChatCache.fetch("excess", nil, nil) { "unexpected" } }.to raise_error(Invidious::LiveChatCache::Busy)
    ensure
      release.close
    end
    results = Array.new(305) { done.receive }
    expect(results.count("queued")).to eq(177)
    expect(calls).to eq(128)
    expect(Invidious::LiveChatCache.fetch("excess", nil, nil) { "available" }).to eq("available")
  end

  it "shares concurrent misses even when the response cache is full" do
    128.times { |i| Invidious::LiveChatCache.fetch("fill#{i}", nil, nil) { "cached" } }
    calls = 0
    done = ::Channel(String).new(50)
    50.times do
      spawn do
        done.send(Invidious::LiveChatCache.fetch("overflow", nil, nil) do
          calls += 1
          Fiber.yield
          "shared"
        end)
      end
    end
    50.times { expect(done.receive).to eq("shared") }
    expect(calls).to eq(1)
  end

  it "shares a pending poll only with viewers of the same stream, cursor and mode" do
    started = ::Channel(Nil).new
    release = ::Channel(Nil).new
    result = ::Channel(String).new(2)
    spawn do
      result.send(Invidious::LiveChatCache.fetch("stream", "token", "top") do
        started.send(nil)
        release.receive
        "first"
      end)
    end
    started.receive
    spawn do
      result.send(Invidious::LiveChatCache.fetch("stream", "token", "top") { "duplicate" })
    end
    Fiber.yield
    release.send(nil)
    expect(result.receive).to eq("first")
    expect(result.receive).to eq("first")
    expect(Invidious::LiveChatCache.fetch("stream", "token", "top") { "duplicate" }).to eq("first")
    expect(Invidious::LiveChatCache.fetch("stream", "token", "live") { "live" }).to eq("live")
    expect(Invidious::LiveChatCache.fetch("stream", "token", "top", "JP") { "jp" }).to eq("jp")
    expect(Invidious::LiveChatCache.fetch("stream", "next", "top") { "next" }).to eq("next")
    expect(Invidious::LiveChatCache.fetch("other", "token", "top") { "other" }).to eq("other")
  end

  it "does not retain errors or oversized batches" do
    expect { Invidious::LiveChatCache.fetch("retry", nil, nil) { raise "offline" } }.to raise_error(Exception)
    large = "a" * 300_000
    expect(Invidious::LiveChatCache.fetch("retry", nil, nil) { large }.bytesize).to eq(large.bytesize)
    expect(Invidious::LiveChatCache.fetch("retry", nil, nil) { "fresh" }).to eq("fresh")
  end
end
