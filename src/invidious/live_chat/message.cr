require "digest/sha256"

module Invidious::LiveChat
  extend self

  private alias Part = NamedTuple(text: String, image: String?)
  private alias Message = NamedTuple(id: String, author: String, authorId: String?, text: String, timestampUsec: Int64?,
    kind: String, purchaseAmountText: String, color: Int64?, parts: Array(Part), badges: Array(String))

  private def badge_labels(renderer : JSON::Any) : Array(String)
    badges = renderer["authorBadges"]?.try(&.as_a?)
    return [] of String unless badges

    badges.compact_map do |entry|
      badge = entry["liveChatAuthorBadgeRenderer"]?
      next unless badge
      badge["tooltip"]?.try(&.as_s?).presence ||
        badge.dig?("accessibility", "accessibilityData", "label").try(&.as_s?).presence ||
        badge.dig?("icon", "iconType").try(&.as_s?).presence
    end.uniq!
  end

  # Both chat rows and pinned messages use this representation.
  private def parse_item(item : JSON::Any, target_id : String? = nil) : Message?
    kind, renderer = if paid = item["liveChatPaidMessageRenderer"]?
                       {"paid", paid}
                     elsif sticker = item["liveChatPaidStickerRenderer"]?
                       {"sticker", sticker}
                     elsif membership = item["liveChatMembershipItemRenderer"]? ||
                                        item["liveChatSponsorshipsGiftPurchaseAnnouncementRenderer"]? ||
                                        item["liveChatSponsorshipsGiftRedemptionAnnouncementRenderer"]?
                       {"membership", membership}
                     elsif plain = item["liveChatTextMessageRenderer"]?
                       {"text", plain}
                     elsif notice = item["liveChatViewerEngagementMessageRenderer"]? ||
                                    item["liveChatModeChangeMessageRenderer"]?
                       {"notice", notice}
                     else
                       return
                     end

    id = target_id || renderer["id"]?.try(&.as_s?) || ""
    return if kind != "notice" && id.blank?
    header = renderer.dig?("header", "liveChatSponsorshipsHeaderRenderer")
    author = (header || renderer).dig?("authorName", "simpleText").try(&.as_s?) || ""
    author_id = renderer["authorExternalChannelId"]?.try(&.as_s?)
    amount = renderer.dig?("purchaseAmountText", "simpleText").try(&.as_s?) || ""
    timestamp = renderer["timestampUsec"]?.try(&.to_s.to_i64?)
    color = (renderer["bodyBackgroundColor"]? || renderer["backgroundColor"]?).try(&.as_i64?)
    parts = message_parts(kind, renderer, header)
    text = parts.join { |part| part[:text] }
    return if text.blank? && amount.blank?
    # Some notices recur without an ID. Give the viewer a stable deduplication key.
    id = "notice:" + Digest::SHA256.hexdigest("#{timestamp}:#{text}") if id.blank?
    parts.clear unless parts.any? { |part| part[:image] }
    {id: id, author: author, authorId: author_id, text: text, timestampUsec: timestamp, kind: kind,
     purchaseAmountText: amount, color: color, parts: parts, badges: badge_labels(header || renderer)}
  end

  private def message_parts(kind : String, renderer : JSON::Any, header : JSON::Any?) : Array(Part)
    parts = [] of Part
    if kind == "sticker"
      image = renderer["sticker"]?
      label = image.try(&.dig?("accessibility", "accessibilityData", "label")).try(&.as_s?)
      parts << {text: label || "Super Sticker", image: thumbnail(image)}
    else
      if kind == "membership"
        append_text(parts, header["primaryText"]?) if header
        append_text(parts, renderer["headerPrimaryText"]?)
        append_text(parts, renderer["headerSubtext"]?)
      end
      if kind == "notice" && renderer["text"]?
        append_text(parts, renderer["text"]?)
        append_text(parts, renderer["subtext"]?)
      else
        append_text(parts, renderer["message"]?)
      end
    end
    parts
  end

  # Keep the original image host, passing only an identifier to its proxy.
  private def thumbnail(image : JSON::Any?) : String?
    url = image.try(&.["thumbnails"]?).try(&.as_a?).try(&.last?).try(&.["url"]?).try(&.as_s?)
    return unless url
    if match = url.match(%r{\A(?:https:)?//(yt3\.ggpht\.com|lh3\.googleusercontent\.com)/([A-Za-z0-9_=-]+)\z})
      match[1] == "lh3.googleusercontent.com" ? "/live_chat_image/#{match[2]}" : "/ggpht/#{match[2]}"
    end
  end

  private def append_text(parts : Array(Part), message : JSON::Any?)
    return unless message
    unless parts.empty?
      parts << {text: " · ", image: nil}
    end
    if runs = message["runs"]?.try(&.as_a?)
      runs.each do |run|
        if text = run["text"]?.try(&.as_s?)
          parts << {text: text, image: nil}
        elsif emoji = run["emoji"]?
          shortcut = emoji.dig?("shortcuts", 0).try(&.as_s?)
          if emoji["isCustomEmoji"]?.try(&.as_bool?)
            image = emoji["image"]?
            label = shortcut || image.try(&.dig?("accessibility", "accessibilityData", "label")).try(&.as_s?) || "[emoji]"
            parts << {text: label, image: thumbnail(image)}
          else
            parts << {text: emoji["emojiId"]?.try(&.as_s?) || shortcut || "", image: nil}
          end
        end
      end
    elsif text = message["simpleText"]?.try(&.as_s?)
      parts << {text: text, image: nil}
    end
  end
end
