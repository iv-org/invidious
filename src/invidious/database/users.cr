require "./base.cr"

module Invidious::Database::Users
  extend self

  # -------------------
  #  Insert / delete
  # -------------------

  def insert(user : User, update_on_conflict : Bool = false)
    user_array = user.to_a
    user_array[4] = user_array[4].to_json # User preferences

    request = <<-SQL
      INSERT INTO users
      VALUES (#{arg_array(user_array)})
      SQL

    if update_on_conflict
      request += <<-SQL
        ON CONFLICT (email) DO UPDATE
        SET updated = $1, subscriptions = $3
        SQL
    end

    PG_DB.exec(request, args: user_array)
  end

  def delete(user : User)
    request = <<-SQL
      DELETE FROM users *
      WHERE email = $1
      SQL

    PG_DB.exec(request, user.email)
    # watch_history rows are removed by the ON DELETE CASCADE foreign key.
  end

  # -------------------
  #  Update (history)
  # -------------------

  # Insert the IDs held in user.watched (oldest first), keeping any existing
  # entries untouched. Used when importing a watch history.
  def update_watch_history(user : User)
    return if user.watched.empty?

    request = <<-SQL
      INSERT INTO watch_history (email, id, last_played, playback_position)
      SELECT $1, w.id, now() - make_interval(secs => ($2 - w.ord)::double precision), 0
      FROM unnest($3::text[]) WITH ORDINALITY AS w(id, ord)
      ON CONFLICT (email, id) DO NOTHING
      SQL

    PG_DB.exec(request, user.email, user.watched.size, user.watched)
  end

  def mark_watched(user : User, vid : String)
    request = <<-SQL
      INSERT INTO watch_history (email, id, last_played)
      VALUES ($2, $1, now())
      ON CONFLICT (email, id) DO UPDATE SET last_played = now()
      SQL

    PG_DB.exec(request, vid, user.email)
  end

  def update_playback_position(user : User, vid : String, position : Int)
    request = <<-SQL
      INSERT INTO watch_history (email, id, last_played, playback_position)
      VALUES ($1, $2, now(), $3)
      ON CONFLICT (email, id) DO UPDATE
        SET playback_position = $3, last_played = now()
      SQL

    PG_DB.exec(request, user.email, vid, position.to_i)
  end

  def mark_unwatched(user : User, vid : String)
    request = <<-SQL
      DELETE FROM watch_history
      WHERE email = $2 AND id = $1
      SQL

    PG_DB.exec(request, vid, user.email)
  end

  def clear_watch_history(user : User)
    request = <<-SQL
      DELETE FROM watch_history
      WHERE email = $1
      SQL

    PG_DB.exec(request, user.email)
  end

  # -------------------
  #  Select (history)
  # -------------------

  # Watched video IDs, oldest first (so callers can `.reverse` for newest first).
  def select_watched_ids(email : String) : Array(String)
    request = <<-SQL
      SELECT id FROM watch_history
      WHERE email = $1
      ORDER BY last_played ASC
      SQL

    PG_DB.query_all(request, email, as: String)
  end

  # Full history, oldest first, for exporting.
  def select_watch_history(email : String) : Array(User::WatchHistoryItem)
    request = <<-SQL
      SELECT email, id, last_played, playback_position FROM watch_history
      WHERE email = $1
      ORDER BY last_played ASC
      SQL

    PG_DB.query_all(request, email, as: User::WatchHistoryItem)
  end

  # Restore an exported entry, keeping its timestamp and resume position.
  def import_watch_history(user : User, vid : String, last_played : Time, position : Int)
    request = <<-SQL
      INSERT INTO watch_history (email, id, last_played, playback_position)
      VALUES ($1, $2, $3, $4)
      ON CONFLICT (email, id) DO UPDATE
        SET last_played = GREATEST(watch_history.last_played, $3), playback_position = $4
      SQL

    PG_DB.exec(request, user.email, vid, last_played, position.to_i)
  end

  def select_history(email : String, limit : Int32, offset : Int32) : Array(User::WatchHistoryItem)
    request = <<-SQL
      SELECT email, id, last_played, playback_position FROM watch_history
      WHERE email = $1
      ORDER BY last_played DESC
      LIMIT $2 OFFSET $3
      SQL

    PG_DB.query_all(request, email, limit, offset, as: User::WatchHistoryItem)
  end

  def select_playback_position(email : String, vid : String) : Int32?
    request = <<-SQL
      SELECT playback_position FROM watch_history
      WHERE email = $1 AND id = $2
      SQL

    PG_DB.query_one?(request, email, vid, as: Int32)
  end

  # -------------------
  #  Update (channels)
  # -------------------

  def update_subscriptions(user : User)
    request = <<-SQL
      UPDATE users
      SET feed_needs_update = true, subscriptions = $1
      WHERE email = $2
      SQL

    PG_DB.exec(request, user.subscriptions, user.email)
  end

  def subscribe_channel(user : User, ucid : String)
    request = <<-SQL
      UPDATE users
      SET feed_needs_update = true,
          subscriptions = array_append(subscriptions,$1)
      WHERE email = $2
      SQL

    PG_DB.exec(request, ucid, user.email)
  end

  def unsubscribe_channel(user : User, ucid : String)
    request = <<-SQL
      UPDATE users
      SET feed_needs_update = true,
          subscriptions = array_remove(subscriptions, $1)
      WHERE email = $2
      SQL

    PG_DB.exec(request, ucid, user.email)
  end

  # -------------------
  #  Update (notifs)
  # -------------------

  def add_multiple_notifications(channel_id : String, video_ids : Array(String))
    request = <<-SQL
      UPDATE users
      SET notifications = array_cat(notifications, $1),
          feed_needs_update = true
      WHERE $2 = ANY(subscriptions)
      SQL

    PG_DB.exec(request, video_ids, channel_id)
  end

  def remove_notification(user : User, vid : String)
    request = <<-SQL
      UPDATE users
      SET notifications = array_remove(notifications, $1)
      WHERE email = $2
      SQL

    PG_DB.exec(request, vid, user.email)
  end

  def clear_notifications(user : User)
    request = <<-SQL
      UPDATE users
      SET notifications = '{}', updated = now()
      WHERE email = $1
      SQL

    PG_DB.exec(request, user.email)
  end

  # -------------------
  #  Update (misc)
  # -------------------

  def feed_needs_update(channel_id : String)
    request = <<-SQL
      UPDATE users
      SET feed_needs_update = true
      WHERE $1 = ANY(subscriptions)
      SQL

    PG_DB.exec(request, channel_id)
  end

  def update_preferences(user : User)
    request = <<-SQL
      UPDATE users
      SET preferences = $1
      WHERE email = $2
      SQL

    PG_DB.exec(request, user.preferences.to_json, user.email)
  end

  def update_password(user : User, pass : String)
    request = <<-SQL
      UPDATE users
      SET password = $1
      WHERE email = $2
      SQL

    PG_DB.exec(request, pass, user.email)
  end

  # -------------------
  #  Select
  # -------------------

  def select(*, email : String) : User?
    request = <<-SQL
      SELECT * FROM users
      WHERE email = $1
      SQL

    user = PG_DB.query_one?(request, email, as: User)
    user.watched = select_watched_ids(user.email) if user
    return user
  end

  # Same as select, but can raise an exception
  def select!(*, email : String) : User
    request = <<-SQL
      SELECT * FROM users
      WHERE email = $1
      SQL

    user = PG_DB.query_one(request, email, as: User)
    user.watched = select_watched_ids(user.email)
    return user
  end

  def select(*, token : String) : User?
    request = <<-SQL
      SELECT * FROM users
      WHERE token = $1
      SQL

    user = PG_DB.query_one?(request, token, as: User)
    user.watched = select_watched_ids(user.email) if user
    return user
  end

  def select_notifications(user : User) : Array(String)
    request = <<-SQL
      SELECT notifications
      FROM users
      WHERE email = $1
      SQL

    return PG_DB.query_one(request, user.email, as: Array(String))
  end
end
