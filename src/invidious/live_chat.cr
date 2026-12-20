require "./live_chat/message"

# The API route wraps fetch in LiveChatCache. This module handles the YouTube
# session and batch actions. See live_chat/message.cr for individual renderers.
module Invidious::LiveChat
  extend self

  def fetch(video_id : String, continuation : String?, mode : String? = nil, region : String? = nil) : String
    client = YoutubeAPI::ClientConfig.new(region: region)
    return parse(YoutubeAPI.get_live_chat(continuation, client)).to_json if continuation

    token = initial_token(YoutubeAPI.next({"videoId" => video_id}, client_config: client))
    return parse(nil).to_json unless token

    data = YoutubeAPI.get_live_chat(token, client)
    selected, tokens = mode_options(data)
    if mode && mode != selected && (reload = tokens[mode]?)
      data = YoutubeAPI.get_live_chat(reload, client)
      selected = mode_options(data).first || mode
    end
    return parse(data).merge({mode: selected, modes: tokens.keys}).to_json
  end

  # The client requests English. Match names rather than assuming menu order.
  def mode_options(data : Hash(String, JSON::Any))
    items = data.dig?("continuationContents", "liveChatContinuation", "header", "liveChatHeaderRenderer",
      "viewSelector", "sortFilterSubMenuRenderer", "subMenuItems").try(&.as_a?)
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

  def initial_token(data : Hash(String, JSON::Any)) : String?
    raise "Missing watch results" unless data.dig?("contents", "twoColumnWatchNextResults").try(&.as_h?)
    renderer = data.dig?("contents", "twoColumnWatchNextResults", "conversationBar", "liveChatRenderer")
    return if !renderer || renderer["isReplay"]?.try(&.as_bool?)

    return poll_params(renderer)[:continuation]
  end

  # nil means chat was unavailable on the watch page. An incomplete poll must retry.
  def parse(data : Hash(String, JSON::Any)?)
    chat = data.try &.dig?("continuationContents", "liveChatContinuation")
    raise "Missing live chat response" if data && !chat.try(&.as_h?)
    pins = [] of NamedTuple(actionId: String, message: Message?)
    messages = [] of Message
    removed_ids = [] of String
    cleared_authors = [] of String

    actions = chat.try(&.["actions"]?).try(&.as_a?)
    actions.try &.each do |action|
      if item = action.dig?("addChatItemAction", "item")
        if message = parse_item(item)
          messages << message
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
    return {messages: messages, removedIds: removed_ids, clearedAuthors: cleared_authors, pins: pins}.merge(poll_params(chat))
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
