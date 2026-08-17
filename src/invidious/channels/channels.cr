struct InvidiousChannel
  include DB::Serializable

  property id : String
  property author : String
  property updated : Time
  property deleted : Bool
  property subscribed : Time?
end

struct ChannelVideo
  include DB::Serializable

  property id : String
  property title : String
  property published : Time
  property updated : Time
  property ucid : String
  property author : String
  property length_seconds : Int32 = 0
  property live_now : Bool = false
  property premiere_timestamp : Time? = nil
  property views : Int64? = nil

  def to_json(locale, json : JSON::Builder)
    json.object do
      json.field "type", "shortVideo"

      json.field "title", self.title
      json.field "videoId", self.id
      json.field "videoThumbnails" do
        Invidious::JSONify::APIv1.thumbnails(json, self.id)
      end

      json.field "lengthSeconds", self.length_seconds

      json.field "author", self.author
      json.field "authorId", self.ucid
      json.field "authorUrl", "/channel/#{self.ucid}"
      json.field "published", self.published.to_unix
      json.field "publishedText", I18n.translate(locale, "`x` ago", recode_date(self.published, locale))

      json.field "viewCount", self.views
    end
  end

  def to_json(locale, _json : Nil = nil)
    JSON.build do |json|
      to_json(locale, json)
    end
  end

  def to_xml(locale, query_params, xml : XML::Builder)
    query_params["v"] = self.id

    xml.element("entry") do
      xml.element("id") { xml.text "yt:video:#{self.id}" }
      xml.element("yt:videoId") { xml.text self.id }
      xml.element("yt:channelId") { xml.text self.ucid }
      xml.element("title") { xml.text self.title }
      xml.element("link", rel: "alternate", href: "#{HOST_URL}/watch?#{query_params}")

      xml.element("author") do
        xml.element("name") { xml.text self.author }
        xml.element("uri") { xml.text "#{HOST_URL}/channel/#{self.ucid}" }
      end

      xml.element("content", type: "xhtml") do
        xml.element("div", xmlns: "http://www.w3.org/1999/xhtml") do
          xml.element("a", href: "#{HOST_URL}/watch?#{query_params}") do
            xml.element("img", src: "#{HOST_URL}/vi/#{self.id}/mqdefault.jpg")
          end
        end
      end

      xml.element("published") { xml.text self.published.to_s("%Y-%m-%dT%H:%M:%S%:z") }
      xml.element("updated") { xml.text self.updated.to_s("%Y-%m-%dT%H:%M:%S%:z") }

      xml.element("media:group") do
        xml.element("media:title") { xml.text self.title }
        xml.element("media:thumbnail", url: "#{HOST_URL}/vi/#{self.id}/mqdefault.jpg",
          width: "320", height: "180")
      end
    end
  end

  def to_xml(locale, _xml : Nil = nil)
    XML.build do |xml|
      to_xml(locale, xml)
    end
  end

  def to_tuple
    {% begin %}
      {
        {{ @type.instance_vars.map(&.name).splat }}
      }
    {% end %}
  end
end

class ChannelRedirect < Exception
  property channel_id : String

  def initialize(@channel_id)
  end
end

def get_batch_channels(channels)
  finished_channel = Channel(String?).new
  max_threads = 10

  spawn do
    active_threads = 0
    active_channel = Channel(Nil).new

    channels.each do |ucid|
      if active_threads >= max_threads
        active_channel.receive
        active_threads -= 1
      end

      active_threads += 1
      spawn do
        begin
          Invidious::Channels::Channels.get_channel(ucid)
          finished_channel.send(ucid)
        rescue
          finished_channel.send(nil)
        ensure
          active_channel.send(nil)
        end
      end
    end
  end

  final = [] of String
  channels.size.times do
    if ucid = finished_channel.receive
      final << ucid
    end
  end

  return final
end

module Invidious::Channels::Channels
  extend self

  def get_channel(id) : InvidiousChannel
    channel = Invidious::Database::Channels.select(id)

    if channel.nil? || (Time.utc - channel.updated) > 2.days
      channel = self.fetch_channel(id, pull_all_videos: false)
      Invidious::Database::Channels.insert(channel, update_on_conflict: true)
    end

    return channel
  end

  def fetch_channel(ucid, pull_all_videos : Bool)
    LOGGER.debug("fetch_channel: #{ucid}")
    LOGGER.trace("fetch_channel: #{ucid} : pull_all_videos = #{pull_all_videos}")

    # Deleted channels raise a `InfoException` exception.
    begin
      channel = Invidious::Channels::About.get_about_info(ucid)
    rescue ex
      raise ex
    end

<<<<<<< HEAD
    author = channel.author
=======
  # Deleted channels raise a `InfoException` exception.
  begin
    channel = get_about_info(ucid)
  rescue ex
    raise ex
  end
>>>>>>> e2083c1ed (Add new error message to use NotFoundException instead)

    LOGGER.trace("fetch_channel: #{ucid} : author = #{author}, auto_generated = #{channel.auto_generated}")

    channel = InvidiousChannel.new({
      id:         ucid,
      author:     author,
      updated:    Time.utc,
      deleted:    false,
      subscribed: nil,
    })

    LOGGER.trace("fetch_channel: #{ucid} : Downloading channel videos page")
    videos, continuation = IV::Channel::Tabs.get_videos(channel)

    LOGGER.trace("fetch_channel: #{ucid} : Extracting videos from channel")
    videos.select(SearchVideo).each do |video|
      video = ChannelVideo.new({
        id:                 video.id,
        title:              video.title,
        published:          video.published,
        updated:            Time.utc,
        ucid:               video.ucid,
        author:             video.author,
        length_seconds:     video.length_seconds,
        live_now:           video.badges.live_now?,
        premiere_timestamp: video.premiere_timestamp,
        views:              video.views,
      })

      LOGGER.trace("fetch_channel: #{ucid} : video #{new_video.id} : Updating or inserting video")

      # We don't include the 'premiere_timestamp' here because channel pages don't include them,
      # meaning the above timestamp is always null
      was_insert = Invidious::Database::ChannelVideos.insert(new_video)

      if was_insert
        LOGGER.trace("fetch_channel: #{ucid} : video #{new_video.id} : Inserted, updating subscriptions")
        NOTIFICATION_CHANNEL.send(VideoNotification.from_video(new_video))
      else
        LOGGER.trace("fetch_channel: #{ucid} : video #{new_video.id} : Updated")
      end
    end

    if pull_all_videos
      loop do
        # Keep fetching videos using the continuation token retrieved earlier
        videos, continuation = IV::Channel::Tabs.get_videos(channel, continuation: continuation)

        count = 0
        videos.select(SearchVideo).each do |video|
          count += 1
          video = ChannelVideo.new({
            id:                 video.id,
            title:              video.title,
            published:          video.published,
            updated:            Time.utc,
            ucid:               video.ucid,
            author:             video.author,
            length_seconds:     video.length_seconds,
            live_now:           video.badges.live_now?,
            premiere_timestamp: video.premiere_timestamp,
            views:              video.views,
          })

          # We are notified of Red videos elsewhere (PubSub), which includes a correct published date,
          # so since they don't provide a published date here we can safely ignore them.
          if Time.utc - video.published > 1.minute
            was_insert = Invidious::Database::ChannelVideos.insert(video)
            if was_insert
              NOTIFICATION_CHANNEL.send(VideoNotification.from_video(video))
            end
          end
        end

        break if count < 25
        sleep 500.milliseconds
      end
    end

    channel.updated = Time.utc
    return channel
  end
end
