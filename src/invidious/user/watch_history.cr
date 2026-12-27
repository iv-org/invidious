require "db"

# A single row of the `watch_history` table. Field order must match the column
# order in config/sql/watch_history.sql.
struct Invidious::User::WatchHistoryItem
  include DB::Serializable

  property email : String
  property id : String
  property last_played : Time
  property playback_position : Int32
end
