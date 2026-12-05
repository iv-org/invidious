require "./base.cr"

#
# This module contains functions related to the "playlists" table.
#
module Invidious::Database::Playlists
  extend self

  # -------------------
  #  Insert / delete
  # -------------------

  def insert(playlist : InvidiousPlaylist)
    playlist_array = playlist.to_a

    request = <<-SQL
      INSERT INTO playlists
      VALUES (#{arg_array(playlist_array)})
      SQL

    PG_DB.exec(request, args: playlist_array)
  end

  # Deletes the playlist *id* of *author* and its videos, in one transaction
  # that holds the row lock of the playlist (see `lock`): no video can be
  # added in between, and the owner is the one read under the lock.
  def delete(id : String, author : String) : DeleteStatus
    status = PG_DB.transaction do |tx|
      conn = tx.connection

      locked = lock(conn, id)
      next DeleteStatus::NotFound if locked.nil?
      next DeleteStatus::NotOwner if locked.author != author

      PlaylistVideos.delete_by_playlist(id, conn)
      conn.exec("DELETE FROM playlists WHERE id = $1", id)

      DeleteStatus::Deleted
    end

    return status || raise "Playlist transaction rolled back"
  end

  # -------------------
  #  Videos (locked)
  # -------------------
  #
  # A playlist is a `playlists` row (ordered `index` array, `video_count`)
  # and one `playlist_videos` row per video. Every writer of those (web and
  # API adds and removals, imports, whole deletes) goes through the methods
  # below, which run in a transaction that first takes the row lock of the
  # playlist: the owner, the duplicate check, the length limit and the
  # `index`/`video_count` update all see the same state, whatever was read
  # before the lock (e.g. by the route, while the video was fetched from
  # YouTube) is checked again, and a refused request writes nothing.
  #
  # Nothing here is enforced by the schema: rows written before this (the
  # same video twice in a playlist, a `video_count` that differs from the
  # size of `index`) are kept as they are.

  # Result of `add_video`
  enum AddVideoStatus
    Added
    # No such playlist (e.g. deleted in the meantime)
    NotFound
    # The playlist isn't owned by the requester
    NotOwner
    # The video is already in the playlist
    Duplicate
    # The playlist already has the maximum number of videos
    Full
  end

  # *position* is the position of the added video in the playlist (only
  # when *status* is `AddVideoStatus::Added`)
  record AddVideoResult, status : AddVideoStatus, position : Int32 = 0

  # Result of `remove_video`
  enum RemoveVideoStatus
    Removed
    # No such playlist (e.g. deleted in the meantime)
    NotFound
    # The playlist isn't owned by the requester
    NotOwner
    # The playlist doesn't contain that index (anymore)
    Missing
  end

  # Result of `delete`
  enum DeleteStatus
    Deleted
    # No such playlist (e.g. already deleted)
    NotFound
    # The playlist isn't owned by the requester
    NotOwner
  end

  # Owner and ordered video indices of a playlist, read under its row lock
  private record Locked, author : String, index : Array(Int64)

  # Takes the row lock of the playlist *id* until the end of the
  # transaction of *conn*, and returns its current state. `FOR UPDATE` also
  # blocks the foreign key check of `playlist_videos` inserts, so that
  # writers that don't use these methods are serialized as well.
  private def lock(conn : DB::Connection, id : String) : Locked?
    request = <<-SQL
      SELECT author, index FROM playlists
      WHERE id = $1
      FOR UPDATE
      SQL

    row = conn.query_one?(request, id, as: {String?, Array(Int64)?})
    return nil if row.nil?
    return Locked.new(row[0] || "", row[1] || [] of Int64)
  end

  # Adds *video* at the end of the playlist `video.plid`, if (in that
  # order) the playlist is owned by *author*, doesn't contain the video yet
  # and has less than *limit* videos.
  #
  # The metadata of *video* must be fetched by the caller beforehand: no
  # external request is made while the lock is held.
  def add_video(video : PlaylistVideo, author : String, limit : Int32) : AddVideoResult
    result = PG_DB.transaction do |tx|
      conn = tx.connection

      locked = lock(conn, video.plid)
      next AddVideoResult.new(AddVideoStatus::NotFound) if locked.nil?
      next AddVideoResult.new(AddVideoStatus::NotOwner) if locked.author != author

      # The authoritative checks (the routes only make an early duplicate
      # check): a video that is already there is a duplicate, even when the
      # playlist is full
      check = Invidious::Playlists::Playlists.add_video_check(locked.index.size, limit) do
        !PlaylistVideos.select_index(video.plid, video.id, conn).nil?
      end

      case check
      in .duplicate? then next AddVideoResult.new(AddVideoStatus::Duplicate)
      in .full?      then next AddVideoResult.new(AddVideoStatus::Full)
      in .ok?
      end

      PlaylistVideos.insert(video, conn)
      update_video_added(video.plid, video.index, conn)

      AddVideoResult.new(AddVideoStatus::Added, locked.index.size)
    end

    return result || raise "Playlist transaction rolled back"
  end

  # Adds *video* at the end of the playlist `video.plid`, without the
  # duplicate and length checks of `add_video`: used by the imports, which
  # fill a playlist they just created and apply their own rules. Returns
  # false (nothing written) when the playlist doesn't exist anymore.
  def append_video(video : PlaylistVideo) : Bool
    appended = PG_DB.transaction do |tx|
      conn = tx.connection

      next false if lock(conn, video.plid).nil?

      PlaylistVideos.insert(video, conn)
      update_video_added(video.plid, video.index, conn)

      true
    end

    return appended || false
  end

  # Removes the video *index* from the playlist *id*, if the playlist is
  # owned by *author* and currently contains that index.
  def remove_video(id : String, author : String, index : Int64) : RemoveVideoStatus
    status = PG_DB.transaction do |tx|
      conn = tx.connection

      locked = lock(conn, id)
      next RemoveVideoStatus::NotFound if locked.nil?
      next RemoveVideoStatus::NotOwner if locked.author != author
      next RemoveVideoStatus::Missing if !locked.index.includes?(index)

      PlaylistVideos.delete(index, id, conn)
      update_video_removed(id, index, conn)

      RemoveVideoStatus::Removed
    end

    return status || raise "Playlist transaction rolled back"
  end

  # -------------------
  #  Update
  # -------------------

  def update(id : String, title : String, privacy, description, updated)
    request = <<-SQL
      UPDATE playlists
      SET title = $1, privacy = $2, description = $3, updated = $4
      WHERE id = $5
      SQL

    PG_DB.exec(request, title, privacy, description, updated, id)
  end

  def update_description(id : String, description)
    request = <<-SQL
      UPDATE playlists
      SET description = $1
      WHERE id = $2
      SQL

    PG_DB.exec(request, description, id)
  end

  def update_subscription_time(id : String)
    request = <<-SQL
      UPDATE playlists
      SET subscribed = now()
      WHERE id = $1
      SQL

    PG_DB.exec(request, id)
  end

  # Appends *index* to the ordered indices of the playlist. Only called
  # with the playlist locked (see `lock`), once the `playlist_videos` row
  # was inserted: `video_count` is the size of the resulting `index`, i.e.
  # it only moves by the entries that were really added.
  private def update_video_added(id : String, index : Int64, conn : DB::Connection)
    request = <<-SQL
      UPDATE playlists
      SET index = array_append(index, $1),
          video_count = cardinality(array_append(index, $1)),
          updated = now()
      WHERE id = $2
      SQL

    conn.exec(request, index, id)
  end

  # Removes *index* from the ordered indices of the playlist. Only called
  # with the playlist locked (see `lock`), once *index* was found in it:
  # `video_count` is the size of the resulting `index`, i.e. it only moves
  # by the entries that were really removed.
  private def update_video_removed(id : String, index : Int64, conn : DB::Connection)
    request = <<-SQL
      UPDATE playlists
      SET index = array_remove(index, $1),
          video_count = cardinality(array_remove(index, $1)),
          updated = now()
      WHERE id = $2
      SQL

    conn.exec(request, index, id)
  end

  # -------------------
  #  Select
  # -------------------

  def select(*, id : String) : InvidiousPlaylist?
    request = <<-SQL
      SELECT * FROM playlists
      WHERE id = $1
      SQL

    return PG_DB.query_one?(request, id, as: InvidiousPlaylist)
  end

  def select_all(*, author : String) : Array(InvidiousPlaylist)
    request = <<-SQL
      SELECT * FROM playlists
      WHERE author = $1
      SQL

    return PG_DB.query_all(request, author, as: InvidiousPlaylist)
  end

  # -------------------
  #  Select (filtered)
  # -------------------

  def select_like_iv(email : String) : Array(InvidiousPlaylist)
    request = <<-SQL
      SELECT * FROM playlists
      WHERE author = $1 AND id LIKE 'IV%'
      ORDER BY created
      SQL

    PG_DB.query_all(request, email, as: InvidiousPlaylist)
  end

  def select_not_like_iv(email : String) : Array(InvidiousPlaylist)
    request = <<-SQL
      SELECT * FROM playlists
      WHERE author = $1 AND id NOT LIKE 'IV%'
      ORDER BY created
      SQL

    PG_DB.query_all(request, email, as: InvidiousPlaylist)
  end

  def select_user_created_playlists(email : String) : Array({String, String})
    request = <<-SQL
      SELECT id,title FROM playlists
      WHERE author = $1 AND id LIKE 'IV%'
      ORDER BY title
      SQL

    PG_DB.query_all(request, email, as: {String, String})
  end

  # -------------------
  #  Misc checks
  # -------------------

  # Check if given playlist ID exists
  def exists?(id : String) : Bool
    request = <<-SQL
      SELECT id FROM playlists
      WHERE id = $1
      SQL

    return PG_DB.query_one?(request, id, as: String).nil?
  end

  # Count how many playlist a user has created.
  def count_owned_by(author : String) : Int64
    request = <<-SQL
      SELECT count(*) FROM playlists
      WHERE author = $1
      SQL

    return PG_DB.query_one?(request, author, as: Int64) || 0_i64
  end
end

#
# This module contains functions related to the "playlist_videos" table.
#
module Invidious::Database::PlaylistVideos
  extend self

  private alias VideoIndex = Int64 | Array(Int64)

  # -------------------
  #  Insert / Delete
  # -------------------

  # The writes below take the connection of the transaction that holds the
  # row lock of the playlist, see `Playlists.add_video`, `.append_video`,
  # `.remove_video` and `.delete`.

  def insert(video : PlaylistVideo, conn : DB::Connection)
    video_array = video.to_a

    request = <<-SQL
      INSERT INTO playlist_videos
      VALUES (#{arg_array(video_array)})
      SQL

    conn.exec(request, args: video_array)
  end

  def delete(index, plid : String, conn : DB::Connection)
    request = <<-SQL
      DELETE FROM playlist_videos *
      WHERE index = $1 AND plid = $2
      SQL

    conn.exec(request, index, plid)
  end

  def delete_by_playlist(plid : String, conn : DB::Connection)
    request = <<-SQL
      DELETE FROM playlist_videos *
      WHERE plid = $1
      SQL

    conn.exec(request, plid)
  end

  # -------------------
  #  Select
  # -------------------

  def select(plid : String, index : VideoIndex, offset, limit = 100, ucids : Array(String)? = nil) : Array(PlaylistVideo)
    if ucids
      # Only the videos of the given channels (restricted mode)
      request = <<-SQL
        SELECT * FROM playlist_videos
        WHERE plid = $1 AND ucid = ANY($5)
        ORDER BY array_position($2, index)
        LIMIT $3
        OFFSET $4
        SQL

      return PG_DB.query_all(request, plid, index, limit, offset, ucids, as: PlaylistVideo)
    end

    request = <<-SQL
      SELECT * FROM playlist_videos
      WHERE plid = $1
      ORDER BY array_position($2, index)
      LIMIT $3
      OFFSET $4
      SQL

    return PG_DB.query_all(request, plid, index, limit, offset, as: PlaylistVideo)
  end

  # `index` values of the videos of the given channels, in the order of
  # `.select` (restricted mode)
  def select_index_values(plid : String, index : VideoIndex, ucids : Array(String)) : Array(Int64)
    request = <<-SQL
      SELECT index FROM playlist_videos
      WHERE plid = $1 AND ucid = ANY($3)
      ORDER BY array_position($2, index)
      SQL

    return PG_DB.query_all(request, plid, index, ucids, as: Int64)
  end

  # *conn* is the connection of the transaction that holds the row lock of
  # the playlist, when the result decides a write (see
  # `Playlists.add_video`)
  def select_index(plid : String, vid : String, conn : DB::Connection | DB::Database = PG_DB) : Int64?
    request = <<-SQL
      SELECT index FROM playlist_videos
      WHERE plid = $1 AND id = $2
      LIMIT 1
      SQL

    return conn.query_one?(request, plid, vid, as: Int64)
  end

  def select_one_id(plid : String, index : VideoIndex) : String?
    request = <<-SQL
      SELECT id FROM playlist_videos
      WHERE plid = $1
      ORDER BY array_position($2, index)
      LIMIT 1
      SQL

    return PG_DB.query_one?(request, plid, index, as: String)
  end

  # :ditto:
  #
  # Only the videos of the given channels (restricted mode)
  def select_one_id(plid : String, index : VideoIndex, ucids : Array(String)) : String?
    request = <<-SQL
      SELECT id FROM playlist_videos
      WHERE plid = $1 AND ucid = ANY($3)
      ORDER BY array_position($2, index)
      LIMIT 1
      SQL

    return PG_DB.query_one?(request, plid, index, ucids, as: String)
  end

  def select_ids(plid : String, index : VideoIndex, limit = 500) : Array(String)
    request = <<-SQL
      SELECT id FROM playlist_videos
      WHERE plid = $1
      ORDER BY array_position($2, index)
      LIMIT $3
      SQL

    return PG_DB.query_all(request, plid, index, limit, as: String)
  end
end
