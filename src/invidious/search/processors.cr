module Invidious::Search::Processors
  extend self

  # Regular search (`/search` endpoint)
  def regular(query : Query) : Array(SearchItem)
    search_params = query.filters.to_yt_params(page: query.page)

    client_config = YoutubeAPI::ClientConfig.new(region: query.region)
    initial_data = YoutubeAPI.search(query.text, search_params, client_config: client_config)

    items, _ = extract_items(initial_data)
    return items.reject!(Category)
  end

  # Search a youtube channel
  # TODO: clean code, and rely more on YoutubeAPI
  def channel(query : Query) : Array(SearchItem)
    response = YT_POOL.client &.get("/channel/#{query.channel}")

    if response.status_code == 404
      response = YT_POOL.client &.get("/user/#{query.channel}")
      response = YT_POOL.client &.get("/c/#{query.channel}") if response.status_code == 404
      initial_data = Invidious::Helpers.extract_initial_data(response.body)
      ucid = initial_data.dig?("header", "c4TabbedHeaderRenderer", "channelId").try(&.as_s?)
      raise ChannelSearchException.new(query.channel) if !ucid
    else
      ucid = query.channel
    end

    continuation = Invidious::Search::CToken.produce_channel_search_continuation(ucid, query.text, query.page)
    response_json = YoutubeAPI.browse(continuation)

    items, _ = extract_items(response_json, "", ucid)
    return items.reject!(Category)
  end

  # Search inside of user subscriptions
  def subscriptions(query : Query, user : Invidious::User) : Array(ChannelVideo)
    view_name = "subscriptions_#{sha256(user.email)}"

    return PG_DB.query_all(<<-SQL,
      SELECT id,title,published,updated,ucid,author,length_seconds
      FROM (
        SELECT *,
        to_tsvector(#{view_name}.title) ||
        to_tsvector(#{view_name}.author)
        as document
        FROM #{view_name}
      ) v_search WHERE v_search.document @@ plainto_tsquery($1) LIMIT 20 OFFSET $2;
      SQL
      query.text, (query.page - 1) * 20,
      as: ChannelVideo
    )
  end

  # Search subscriptions AND the user's playlists (used when YouTube search is disabled)
  def subscriptions_and_playlists(query : Query, user : Invidious::User) : Array(ChannelVideo)
    view_name = "subscriptions_#{sha256(user.email)}"
    offset = (query.page - 1) * 20

    # Search subscription videos via the materialized view
    sub_results = PG_DB.query_all(<<-SQL,
      SELECT id, title, published, updated, ucid, author, length_seconds
      FROM (
        SELECT *,
        to_tsvector(#{view_name}.title) ||
        to_tsvector(#{view_name}.author)
        as document
        FROM #{view_name}
      ) v_search WHERE v_search.document @@ plainto_tsquery($1)
      ORDER BY published DESC
      LIMIT 20 OFFSET $2;
      SQL
      query.text, offset,
      as: ChannelVideo
    )

    # Search videos of the user's playlists (both created and saved)
    playlist_results = PG_DB.query_all(<<-SQL,
      SELECT pv.id, pv.title, pv.published, pv.published AS updated,
             pv.ucid, pv.author, pv.length_seconds
      FROM playlist_videos pv
      INNER JOIN playlists p ON p.id = pv.plid
      WHERE p.author = $1
        AND (to_tsvector(pv.title) || to_tsvector(pv.author)) @@ plainto_tsquery($2)
      ORDER BY pv.published DESC
      LIMIT 20 OFFSET $3;
      SQL
      user.email, query.text, offset,
      as: ChannelVideo
    )

    return merge_local_results(sub_results + playlist_results)
  end

  # Search the videos of the channels approved by an administrator, plus the
  # videos of the user's playlists that belong to those channels
  # (used in restricted mode).
  def approved_channels(query : Query, channels : Array(String), user : Invidious::User?) : Array(ChannelVideo)
    return [] of ChannelVideo if channels.empty?
    offset = (query.page - 1) * 20

    results = PG_DB.query_all(<<-SQL,
      SELECT id, title, published, updated, ucid, author, length_seconds
      FROM channel_videos
      WHERE ucid = ANY($1)
        AND (to_tsvector(title) || to_tsvector(author)) @@ plainto_tsquery($2)
      ORDER BY published DESC
      LIMIT 20 OFFSET $3;
      SQL
      channels, query.text, offset,
      as: ChannelVideo
    )

    if user
      results += PG_DB.query_all(<<-SQL,
        SELECT pv.id, pv.title, pv.published, pv.published AS updated,
               pv.ucid, pv.author, pv.length_seconds
        FROM playlist_videos pv
        INNER JOIN playlists p ON p.id = pv.plid
        WHERE p.author = $1
          AND pv.ucid = ANY($2)
          AND (to_tsvector(pv.title) || to_tsvector(pv.author)) @@ plainto_tsquery($3)
        ORDER BY pv.published DESC
        LIMIT 20 OFFSET $4;
        SQL
        user.email, channels, query.text, offset,
        as: ChannelVideo
      )
    end

    return merge_local_results(results)
  end

  # Merge, deduplicate by video ID, sort by published date (newest first)
  # and limit to one page (20 items).
  def merge_local_results(videos : Array(ChannelVideo)) : Array(ChannelVideo)
    seen = Set(String).new
    combined = [] of ChannelVideo

    videos.sort_by(&.published).reverse!.each do |video|
      next if !seen.add?(video.id)
      combined << video
      break if combined.size >= 20
    end

    return combined
  end
end
