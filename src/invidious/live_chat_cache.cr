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
    getter deadline : Deadline

    def initialize(@deadline)
    end

    getter ready = ::Channel(Nil).new
    property result : (String | Exception)?
    property expires : ClockTime?

    def wait : String
      unless @ready.closed?
        select
        when @ready.receive?
        when timeout(@deadline.remaining)
          raise IO::TimeoutError.new("Live chat fetch timed out")
        end
      end
      value = @result
      raise value if value.is_a?(Exception)
      value.as(String)
    end
  end

  # Time.instant supersedes Time.monotonic on newer Crystal versions.
  {% if Time.has_constant?(:Instant) %}
    private alias ClockTime = Time::Instant

    def now
      Time.instant
    end
  {% else %}
    private alias ClockTime = Time::Span

    def now
      Time.monotonic
    end
  {% end %}

  # All requests in a chat load, including pool retries, share one budget.
  class Deadline
    @limit : ClockTime
    @@workers = ::Channel(Nil).new(MAX_ACTIVE)

    def initialize(budget : Time::Span)
      @limit = Invidious::LiveChatCache.now + budget
    end

    def remaining
      left = @limit - Invidious::LiveChatCache.now
      raise IO::TimeoutError.new("Live chat fetch timed out") if left <= Time::Span.zero
      left
    end

    # Checkout, proxy and TLS setup can block before there is a socket to
    # close. Release the owner on time, but count late workers until they exit.
    def run(&block : Deadline -> String) : String
      remaining
      select
      when @@workers.send(nil)
      else
        raise Busy.new
      end

      result = ::Channel(String | Exception).new(1)
      spawn do
        begin
          remaining
          value = block.call(self)
        rescue ex
          value = ex
        ensure
          @@workers.receive
        end
        result.send(value)
      end

      select
      when outcome = result.receive
        remaining
        raise outcome if outcome.is_a?(Exception)
        outcome
      when timeout(remaining)
        raise IO::TimeoutError.new("Live chat fetch timed out")
      end
    end

    # A slow response can keep the per-read timeout from ever expiring.
    # Join the watchdog before the client is released back into the pool.
    def watch(client)
      remaining
      stop = ::Channel(Nil).new
      done = ::Channel(Nil).new
      spawn do
        begin
          select
          when stop.receive?
          when timeout(remaining)
            client.close
          end
        rescue IO::TimeoutError
          client.close
        ensure
          done.close
        end
      end
      -> {
        stop.close
        done.receive?
      }
    end
  end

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

  def fetch(video_id : String, continuation : String?, mode : String?, region : String? = nil, &block : Deadline -> String) : String
    key = {video_id, continuation, mode, region}
    entry, owner = reserve(key)
    return entry.wait unless owner

    begin
      body = with_slot { entry.deadline.run(&block) }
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
        calls = key[1] ? 1 : key[2] ? 3 : 2
        @@pending[key] = Entry.new(Deadline.new((45 * calls + 2).seconds))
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
