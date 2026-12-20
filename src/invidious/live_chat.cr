require "./live_chat/message"

# The API route wraps fetch in LiveChatCache. This module handles the YouTube
# session and batch actions. See live_chat/message.cr for individual renderers.
module Invidious::LiveChat
  extend self

  class InvalidContinuation < Exception
  end

  # A generic bad request or incomplete response is not evidence that the
  # cursor expired. Only discard it when the error names the continuation.
  def check_continuation_error(data : Hash(String, JSON::Any))
    error = data["error"]?.try(&.as_h?)
    return unless error && {400, 410}.includes?(error["code"]?.try(&.as_i?))

    message = error["message"]?.try(&.as_s?)
    if message && message.matches?(/\b(?:(?:invalid|expired) continuation|continuation(?: token)? (?:is |has )?(?:invalid|expired))\b/i)
      raise InvalidContinuation.new
    end
  end

  def fetch(video_id : String, continuation : String?, mode : String? = nil, region : String? = nil, deadline = nil) : String
    client = YoutubeAPI::ClientConfig.new(region: region)
    return parse(YoutubeAPI.get_live_chat(continuation, client, deadline)).to_json if continuation

    watch = YoutubeAPI.next({"videoId" => video_id}, client_config: client, deadline: deadline)
    token, selected, tokens = initial_session(watch, mode)
    return parse(nil).to_json unless token

    data = YoutubeAPI.get_live_chat(token, client, deadline)
    current, options = mode_options(data)
    selected = current || selected
    tokens.merge!(options)
    if mode && mode != selected && (reload = options[mode]?)
      data = YoutubeAPI.get_live_chat(reload, client, deadline)
      current, options = mode_options(data)
      selected = current || mode
      tokens.merge!(options)
    end
    return parse(data).merge({mode: selected, modes: tokens.keys}).to_json
  end

  # The client requests English. Match names rather than assuming menu order.
  def mode_options(data : Hash(String, JSON::Any))
    renderer = data.dig?("continuationContents", "liveChatContinuation") ||
               data.dig?("contents", "twoColumnWatchNextResults", "conversationBar", "liveChatRenderer")
    items = renderer.try(&.dig?("header", "liveChatHeaderRenderer",
      "viewSelector", "sortFilterSubMenuRenderer", "subMenuItems")).try(&.as_a?)
    tokens = {} of String => String
    selected = nil
    items.try &.each do |item|
      mode = case item["title"]?.try(&.as_s?).try(&.downcase)
             when "top chat"  then "top"
             when "live chat" then "live"
             else                  next
             end
      token = item.dig?("continuation", "reloadContinuationData", "continuation").try(&.as_s?)
      next if !token || token.empty?
      tokens[mode] = token
      selected = mode if item["selected"]?.try(&.as_bool?)
    end
    return selected, tokens
  end

  # Some streams only advertise filters on the watch page, never in polls.
  def initial_session(data : Hash(String, JSON::Any), mode : String? = nil)
    raise "Missing watch results" unless data.dig?("contents", "twoColumnWatchNextResults").try(&.as_h?)
    renderer = data.dig?("contents", "twoColumnWatchNextResults", "conversationBar", "liveChatRenderer")
    return {nil, nil, {} of String => String} if !renderer || renderer["isReplay"]?.try(&.as_bool?)

    selected, tokens = mode_options(data)
    return {tokens[mode], mode, tokens} if mode && tokens.has_key?(mode)
    token = poll_params(renderer)[:continuation] || (selected && tokens[selected]?)
    return {token, selected, tokens}
  end

  # Edits can omit fields used for moderation and chronological ordering.
  private def edited_message(original : Message, updated : Message) : Message
    updated.merge({
      author:        updated[:author].presence || original[:author],
      authorId:      updated[:authorId].presence || original[:authorId],
      timestampUsec: updated[:timestampUsec] || original[:timestampUsec],
    })
  end

  # nil means chat was unavailable on the watch page. An incomplete poll must retry.
  def parse(data : Hash(String, JSON::Any)?)
    chat = data.try &.dig?("continuationContents", "liveChatContinuation")
    raise "Missing live chat response" if data && !chat.try(&.as_h?)
    pins = [] of NamedTuple(actionId: String, message: Message?)
    messages = [] of Message
    replacements = [] of NamedTuple(targetId: String, message: Message)
    removed_ids = [] of String
    cleared_authors = [] of String

    actions = chat.try(&.["actions"]?).try(&.as_a?)
    actions.try &.each do |action|
      if item = action.dig?("addChatItemAction", "item")
        if message = parse_item(item)
          messages << message
        end
      elsif replacement = action["replaceChatItemAction"]?
        target = replacement["targetItemId"]?.try(&.as_s?)
        next if !target || target.blank?
        # Preserve the original row identity for later moderation actions.
        if updated = replacement["replacementItem"]?.try { |contents| parse_item(contents, target) }
          if index = messages.index { |post| post[:id] == target }
            updated = edited_message(messages[index], updated)
            messages[index] = updated
          end
          pins.each_with_index do |pin, i|
            original = pin[:message]
            next unless original && original[:id] == target
            updated = edited_message(original, updated)
            pins[i] = pin.merge({message: updated})
          end
          replacements << {targetId: target, message: updated}
        end
      elsif banner = action.dig?("addBannerToLiveChatCommand", "bannerRenderer", "liveChatBannerRenderer")
        next unless banner["bannerType"]? == "LIVE_CHAT_BANNER_TYPE_PINNED_MESSAGE"
        action_id = banner["actionId"]?.try(&.as_s?)
        pinned = banner["contents"]?.try { |contents| parse_item(contents) }
        pins << {actionId: action_id, message: pinned} if action_id && pinned
      elsif unpin = action["removeBannerForLiveChatCommand"]?
        if action_id = unpin["targetActionId"]?.try(&.as_s?)
          pins << {actionId: action_id, message: nil}
        end
      elsif clear = action["markChatItemsByAuthorAsDeletedAction"]?
        if author = clear["externalChannelId"]?.try(&.as_s?)
          next if author.blank?
          cleared_authors << author
          pins.each do |pin|
            if message = pin[:message]
              removed_ids << message[:id] if message[:authorId] == author
            end
          end
          # Only remove posts preceding this action. Later posts are valid.
          messages.each { |message| removed_ids << message[:id] if message[:authorId] == author }
        end
      elsif deletion = action["markChatItemAsDeletedAction"]? || action["removeChatItemAction"]?
        if target = deletion["targetItemId"]?.try(&.as_s?)
          removed_ids << target
        end
      end
    end

    # Return the entire upstream batch. The viewer applies its own limit after
    # merging overlapping messages and processing deletions.
    return {messages: messages, replacements: replacements, removedIds: removed_ids.uniq!, clearedAuthors: cleared_authors, pins: pins}.merge(poll_params(chat))
  end

  private def poll_params(chat : JSON::Any?)
    continuations = chat.try(&.["continuations"]?).try(&.as_a?)
    continuations.try &.each do |entry|
      params = entry["invalidationContinuationData"]? || entry["timedContinuationData"]? ||
               entry["reloadContinuationData"]?
      next unless params
      token = params["continuation"]?.try(&.as_s?)
      next if !token || token.empty?

      delay = params["timeoutMs"]?.try(&.as_i64?) || 5000
      return {continuation: token, timeoutMs: delay.clamp(2000, 30000)}
    end

    return {continuation: nil, timeoutMs: 5000}
  end
end
