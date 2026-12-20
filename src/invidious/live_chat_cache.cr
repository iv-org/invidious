module Invidious::LiveChatCache
  extend self

  private MAX_ENTRIES = 128
  private MAX_ACTIVE  = 128
  private MAX_QUEUED  = 128
  private MAX_BYTES   = 256 * 1024
  private TTL         = 2.seconds

  class Busy < Exception
  end

  private class Entry
    getter ready = ::Channel(Nil).new
    property result : (String | Exception)?
    property expires : ClockTime?

    def wait : String
      @ready.receive?
      value = @result
      raise value if value.is_a?(Exception)
      value.as(String)
    end
  end

  # Time.instant supersedes Time.monotonic on newer Crystal versions.
  {% if Time.has_constant?(:Instant) %}
    private alias ClockTime = Time::Instant

    private def now
      Time.instant
    end
  {% else %}
    private alias ClockTime = Time::Span

    private def now
      Time.monotonic
    end
  {% end %}

  @@lock = Mutex.new
  private alias Key = Tuple(String, String?, String?, String?)
  @@entries = {} of Key => Entry
  # A full response cache must not prevent sharing new in-flight requests.
  @@pending = {} of Key => Entry
  @@slots = ::Channel(Nil).new(MAX_ACTIVE)

  # Only the owner queues for a slot. Duplicate requests share its outcome.
  private def with_slot(& : -> String) : String
    select
    when @@slots.send(nil)
      begin
        yield
      ensure
        @@slots.receive
      end
    when timeout(2.seconds)
      raise Busy.new
    end
  end

  def fetch(video_id : String, continuation : String?, mode : String?, region : String? = nil, & : -> String) : String
    key = {video_id, continuation, mode, region}
    entry, owner = reserve(key)
    return entry.wait unless owner

    begin
      body = with_slot { yield }
      entry.result = body
      body
    rescue ex
      entry.result = ex
      raise ex
    ensure
      finish(key, entry, body)
    end
  end

  # Only the owner contacts YouTube. Other viewers wait outside the lock.
  private def reserve(key : Key)
    owner = false
    entry = @@lock.synchronize do
      current = now
      @@entries.reject! { |_, item| item.expires.try { |deadline| deadline <= current } || false }
      if existing = @@entries[key]? || @@pending[key]?
        existing
      elsif @@pending.size < MAX_ACTIVE + MAX_QUEUED
        owner = true
        @@pending[key] = Entry.new
      else
        raise Busy.new
      end
    end
    {entry, owner}
  end

  # Share failures and oversized responses with current waiters only.
  private def finish(key : Key, entry : Entry, body : String?)
    @@lock.synchronize do
      @@pending.delete(key)
      if body && body.bytesize <= MAX_BYTES
        @@entries.shift if @@entries.size >= MAX_ENTRIES
        entry.expires = now + TTL
        @@entries[key] = entry
      end
    end
    entry.ready.close
  end
end
