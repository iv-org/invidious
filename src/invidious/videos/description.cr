require "json"
require "uri"
require "html"

# size < bytesize, so we need to count the number of characters that are
# two UInt16 wide.
# Taken from: https://github.com/crystal-lang/crystal/blob/8fa7f90c091aa3757821c04ee243c7ab5f67ac20/src/string/utf16.cr#L18-L20
private def utf16_length(content : String) : Int32
  u16_size = 0
  content.each_char do |char|
    u16_size += char.ord < 0x1_0000 ? 1 : 2
  end
  u16_size
end

# Char::Reader is passed by value. A rejected attachment can be inspected
# without advancing past another span that starts inside it.
private def advance_utf16(reader : Char::Reader, index : Int32, target : Int32)
  while index < target && reader.has_next?
    index += reader.current_char.ord > 0xFFFF ? 2 : 1
    reader.next_char
  end
  {reader, index}
end

# Only proxy channel images. Unicode emoji and other decorations keep their text.
private def channel_emoji(run : JSON::Any, text : String) : String?
  return unless text.matches?(/\A:[^:\s]+:\z/)
  image = run.dig?("element", "type", "imageType", "image")
  sources = image.try &.dig?("sources").try(&.as_a?)
  return unless sources

  sources.each do |source|
    url = source["url"]?.try &.as_s?
    next unless url
    begin
      uri = URI.parse(url)
    rescue URI::Error
      next
    end
    next unless uri.scheme == "https" && uri.host.in?({"yt3.ggpht.com", "lh3.googleusercontent.com", "yt3.googleusercontent.com"})
    next unless uri.path.starts_with?('/') && uri.path.size > 1
    next if uri.path.starts_with?("//")

    label = run.dig?("element", "properties", "accessibilityProperties", "label").try &.as_s?
    alt = label && !label.blank? ? HTML.escape(label) : text
    path = HTML.escape(uri.path)
    width = (source["width"]?.try(&.as_i?) || 24).clamp(1, 96)
    height = (source["height"]?.try(&.as_i?) || 24).clamp(1, 96)
    return %(<img class="channel-emoji" width="#{width}" height="#{height}" src="/ggpht#{path}" alt="#{alt}" title="#{alt}" data-shortcode="#{text}" />)
  end
  nil
end

def parse_description(desc, video_id : String) : String?
  return "" if desc.nil?

  content = desc["content"].as_s
  return "" if content.empty?

  commands = desc["commandRuns"]?.try &.as_a?
  attachments = desc["attachmentRuns"]?.try &.as_a?
  if (commands.nil? || commands.empty?) && (attachments.nil? || attachments.empty?)
    return HTML.escape(content)
  end

  # Both arrays use UTF-16 offsets into the same text.
  size = content.ascii_only? ? content.bytesize : utf16_length(content)
  spans = [] of Tuple(Int32, Int32, Bool, JSON::Any)
  {commands, attachments}.each_with_index do |runs, kind|
    next unless runs
    runs.each do |run|
      start = run["startIndex"]?.try &.as_i64?
      length = run["length"]?.try &.as_i64?
      next unless start && length && start >= 0 && length > 0 && length <= size - start
      attachment = kind == 1
      data = attachment ? run : run.dig?("onTap", "innertubeCommand")
      spans << {start.to_i, length.to_i, attachment, data} if data
    end
  end
  spans.sort_by! { |span| {span[0], span[2] ? 1 : 0} }
  link_starts = spans.compact_map { |start, _, attachment, _| start unless attachment }

  String.build do |output|
    reader = Char::Reader.new(content)
    index = 0
    link_index = 0
    spans.each do |start, length, attachment, data|
      # Do not advance the text iterator across the start of the next link.
      if attachment
        next if start + length > (link_starts[link_index]? || size)
      else
        link_index += 1
      end
      # Only links can be clipped. An emoji must cover its whole shortcode.
      if start < index
        next if attachment || start + length <= index
        length -= index - start
        start = index
      end
      from = reader.pos
      reader, index = advance_utf16(reader, index, start)
      HTML.escape(content.to_slice[from...reader.pos], output)
      next unless index == start
      next if attachment && reader.current_char != ':'

      after, finish = advance_utf16(reader, index, start + length)
      text = HTML.escape(content.byte_slice(reader.pos, after.pos - reader.pos))
      if attachment
        emoji = channel_emoji(data, text)
        next unless emoji
        output << emoji
      else
        output << parse_link_endpoint(data, text, video_id)
      end
      reader, index = after, finish
    end
    HTML.escape(content.to_slice[reader.pos..], output)
  end
end
