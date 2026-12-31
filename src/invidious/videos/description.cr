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

private def copy_string(str : String::Builder, iter : Iterator, count : Int) : Int
  copied = 0
  while copied < count
    cp = iter.next
    break if cp.is_a?(Iterator::Stop)

    if cp == 0x26 # Ampersand (&)
      str << "&amp;"
    elsif cp == 0x27 # Single quote (')
      str << "&#39;"
    elsif cp == 0x22 # Double quote (")
      str << "&quot;"
    elsif cp == 0x3C # Less-than (<)
      str << "&lt;"
    elsif cp == 0x3E # Greater than (>)
      str << "&gt;"
    else
      str << cp.chr
    end

    # A codepoint from the SMP counts twice
    copied += 1 if cp > 0xFFFF
    copied += 1
  end

  return copied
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
  size = content.ascii_only? ? content.bytesize : utf16_length(content)
  iter = content.each_codepoint
  if (commands.nil? || commands.empty?) && (attachments.nil? || attachments.empty?)
    return String.build { |output| copy_string(output, iter, size) }
  end

  # Both arrays use UTF-16 offsets into the same text.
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
      index += copy_string(output, iter, start - index)
      next unless index == start

      text = String.build(length) do |part|
        index += copy_string(part, iter, length)
      end
      if attachment
        output << (channel_emoji(data, text) || text)
      else
        output << parse_link_endpoint(data, text, video_id)
      end
    end
    copy_string(output, iter, size - index) if index < size
  end
end
