require "json"

module Invidious::Videos::Clip
  extend self

  # Resolves a clip ID to the ID of its source video and the clip
  # parameters (see `.parse_clip_parameters`). Nil when YouTube doesn't
  # resolve it to a video.
  def resolve(clip_id : String) : {String, String?}?
    response = YoutubeAPI.resolve_url("https://www.youtube.com/clip/#{clip_id}")
    return nil if response["error"]?

    video_id = response.dig?("endpoint", "watchEndpoint", "videoId").try &.as_s?
    return nil if video_id.nil?

    return {video_id, response.dig?("endpoint", "watchEndpoint", "params").try &.as_s?}
  end

  # returns start_time, end_time and clip_title
  def parse_clip_parameters(params) : {Float64?, Float64?, String?}
    decoded_protobuf = params.try { |i| URI.decode_www_form(i) }
      .try { |i| Base64.decode(i) }
      .try { |i| IO::Memory.new(i) }
      .try { |i| Protodec::Any.parse(i) }

    start_time = decoded_protobuf
      .try(&.["50:0:embedded"]["2:1:varint"].as_i64)
      .try { |i| i/1000 }

    end_time = decoded_protobuf
      .try(&.["50:0:embedded"]["3:2:varint"].as_i64)
      .try { |i| i/1000 }

    clip_title = decoded_protobuf
      .try(&.["50:0:embedded"]["4:3:string"].as_s)

    return start_time, end_time, clip_title
  end
end
