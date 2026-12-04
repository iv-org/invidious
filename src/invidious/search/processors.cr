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

  LOCAL_PAGE_SIZE = 20

  # Search subscriptions AND the playlists created by the user (used when
  # YouTube search is disabled). Playlists saved from YouTube are only
  # stored as a reference (no videos), so their content isn't searched.
  def subscriptions_and_playlists(query : Query, user : Invidious::User) : Array(ChannelVideo)
    return [] of ChannelVideo if !local_page?(query.page)
    view_name = "subscriptions_#{sha256(user.email)}"
    offset = local_offset(query)
    fetch = local_fetch_limit(offset)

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
      ORDER BY published DESC, id
      LIMIT $2;
      SQL
      query.text, fetch,
      as: ChannelVideo
    )

    # Search videos of the user's playlists. A video can be in several
    # playlists (or several times in one): keep one row per video before
    # the limit, or duplicates would take the place of other results.
    playlist_results = PG_DB.query_all(<<-SQL,
      SELECT id, title, published, updated, ucid, author, length_seconds
      FROM (
        SELECT DISTINCT ON (pv.id)
               pv.id, pv.title, pv.published, pv.published AS updated,
               pv.ucid, pv.author, pv.length_seconds
        FROM playlist_videos pv
        INNER JOIN playlists p ON p.id = pv.plid
        WHERE p.author = $1
          AND (to_tsvector(pv.title) || to_tsvector(pv.author)) @@ plainto_tsquery($2)
        ORDER BY pv.id, pv.published DESC
      ) v_playlists
      ORDER BY published DESC, id
      LIMIT $3;
      SQL
      user.email, query.text, fetch,
      as: ChannelVideo
    )

    return merge_local_results(sub_results + playlist_results, offset)
  end

  # Search the videos of the channels approved by an administrator, plus the
  # videos of the user's playlists that belong to those channels
  # (used in restricted mode).
  def approved_channels(query : Query, channels : Array(String), user : Invidious::User?) : Array(ChannelVideo)
    return [] of ChannelVideo if channels.empty? || !local_page?(query.page)
    offset = local_offset(query)
    fetch = local_fetch_limit(offset)

    results = PG_DB.query_all(<<-SQL,
      SELECT id, title, published, updated, ucid, author, length_seconds
      FROM channel_videos
      WHERE ucid = ANY($1)
        AND (to_tsvector(title) || to_tsvector(author)) @@ plainto_tsquery($2)
      ORDER BY published DESC, id
      LIMIT $3;
      SQL
      channels, query.text, fetch,
      as: ChannelVideo
    )

    if user
      # One row per video before the limit (see `subscriptions_and_playlists`)
      results += PG_DB.query_all(<<-SQL,
        SELECT id, title, published, updated, ucid, author, length_seconds
        FROM (
          SELECT DISTINCT ON (pv.id)
                 pv.id, pv.title, pv.published, pv.published AS updated,
                 pv.ucid, pv.author, pv.length_seconds
          FROM playlist_videos pv
          INNER JOIN playlists p ON p.id = pv.plid
          WHERE p.author = $1
            AND pv.ucid = ANY($2)
            AND (to_tsvector(pv.title) || to_tsvector(pv.author)) @@ plainto_tsquery($3)
          ORDER BY pv.id, pv.published DESC
        ) v_playlists
        ORDER BY published DESC, id
        LIMIT $4;
        SQL
        user.email, channels, query.text, fetch,
        as: ChannelVideo
      )
    end

    return merge_local_results(results, offset)
  end

  # Deepest page of the local search (bounds the rows read per source).
  # Pages beyond it are empty: they must not repeat an earlier page.
  LOCAL_MAX_PAGE = 500

  # Whether *page* can be served by the local search
  def local_page?(page : Int32) : Bool
    return 1 <= page <= LOCAL_MAX_PAGE
  end

  # Whether a page of the local search with *count* results is followed
  # by another one
  def local_next_page?(page : Int32, count : Int32) : Bool
    return count >= LOCAL_PAGE_SIZE && page < LOCAL_MAX_PAGE
  end

  # Offset of the first result of the requested page (see `local_page?`)
  def local_offset(query : Query) : Int32
    return (query.page.clamp(1, LOCAL_MAX_PAGE) - 1) * LOCAL_PAGE_SIZE
  end

  # Every source is read from its first row: the page can only be cut once
  # the sources are merged and deduplicated, otherwise results are skipped
  # or repeated across pages.
  def local_fetch_limit(offset : Int32) : Int32
    return offset + LOCAL_PAGE_SIZE
  end

  # Merge, deduplicate by video ID, sort by published date (newest first,
  # then by ID so that ties are stable across pages) and return the page
  # starting at *offset*.
  def merge_local_results(videos : Array(ChannelVideo), offset : Int32) : Array(ChannelVideo)
    seen = Set(String).new

    unique = videos
      .sort { |a, b| {b.published, a.id} <=> {a.published, b.id} }
      .select { |video| seen.add?(video.id) }

    return unique[offset, LOCAL_PAGE_SIZE]? || [] of ChannelVideo
  end
end
