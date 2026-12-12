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
  end

  # -------------------
  #  Update (history)
  # -------------------

  # Adds the *videos* (imported) to the watch history of *user*, as it is
  # in the database when it is written (row lock), never from the copy of
  # the request: nothing recorded in the meantime is dropped and no video is
  # removed (see `Invidious::WatchHistory`). A video already there is kept
  # once: at its first position, or at its last one with *move_to_end* (the
  # order of each import). Returns the history written.
  def add_to_watch_history(user : User, videos : Array(String), *, move_to_end : Bool = false) : Array(String)
    merged = [] of String
    PG_DB.transaction do |transaction|
      conn = transaction.connection
      current = conn.query_one?(<<-SQL, user.email, as: Array(String))
        SELECT coalesce(watched, '{}') FROM users WHERE email = $1 FOR UPDATE
        SQL
      if current
        merged = current + videos
        merged = move_to_end ? merged.reverse.uniq!.reverse! : merged.uniq
        # Only adds: every video of the history is still there
        raise "watch history import would remove videos" if !(current - merged).empty?
        conn.exec("UPDATE users SET watched = $1 WHERE email = $2", merged, user.email)
      end
    end
    return merged
  end

  def mark_watched(user : User, vid : String)
    request = <<-SQL
      UPDATE users
      SET watched = array_append(array_remove(watched, $1), $1)
      WHERE email = $2
      SQL

    PG_DB.exec(request, vid, user.email)
  end

  def mark_unwatched(user : User, vid : String)
    request = <<-SQL
      UPDATE users
      SET watched = array_remove(watched, $1)
      WHERE email = $2
      SQL

    PG_DB.exec(request, vid, user.email)
  end

  def clear_watch_history(user : User)
    request = <<-SQL
      UPDATE users
      SET watched = '{}'
      WHERE email = $1
      SQL

    PG_DB.exec(request, user.email)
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

    return PG_DB.query_one?(request, email, as: User)
  end

  # Same as select, but can raise an exception
  def select!(*, email : String) : User
    request = <<-SQL
      SELECT * FROM users
      WHERE email = $1
      SQL

    return PG_DB.query_one(request, email, as: User)
  end

  def select(*, token : String) : User?
    request = <<-SQL
      SELECT * FROM users
      WHERE token = $1
      SQL

    return PG_DB.query_one?(request, token, as: User)
  end

  def select_notifications(user : User) : Array(String)
    request = <<-SQL
      SELECT notifications
      FROM users
      WHERE email = $1
      SQL

    return PG_DB.query_one(request, user.email, as: Array(String))
  end

  # Union of the subscriptions of the given accounts (used by the
  # restricted mode to compute the channels approved by administrators).
  # *emails* must be lowercase: emails are matched case-insensitively.
  def select_subscriptions_union(emails : Array(String)) : Array(String)
    return [] of String if emails.empty?

    request = <<-SQL
      SELECT DISTINCT UNNEST(subscriptions)
      FROM users
      WHERE lower(email) = ANY($1)
      SQL

    return PG_DB.query_all(request, emails, as: String)
  end
end
