require "pg"
require "./descriptions"

# Who can remove videos from their watch history (`allow_clear_watch_history`).
#
# While it is true (the default), every account can clear its history or
# remove a video from it, as before. While it is false, only the `admins`
# (matched without regard to case) can: for every other account, the server
# refuses (403) each route that removes videos from the history:
# - `GET` and `POST /clear_watch_history` (confirmation page and form);
# - `POST /watch_ajax?action=mark_unwatched` (history page buttons);
# - `DELETE /api/v1/auth/history/:id` and `DELETE /api/v1/auth/history`.
# The buttons and links of these routes aren't shown either.
#
# Unchanged, whatever the setting:
# - recording (`watch_history` preference, `/watch_ajax?action=mark_watched`,
#   `POST /api/v1/auth/history/:id`): turning the preference off stops the
#   recording, it doesn't remove anything;
# - imports (`/data_control`, `POST /api/v1/auth/import/invidious`) only
#   add videos: they are merged with the history as it is in the database
#   when they are written (`Database::Users.add_to_watch_history`), so
#   nothing recorded in the meantime is dropped;
# - deleting the account (`/delete_account`, own CSRF token): it deletes the
#   account row, its watch history with it, and its sessions. It is not a
#   way to edit the history, and is left to the account holder.
#
# Administrators are exempt: they keep every route for their own history,
# whatever the setting, and even when it can't be read (it isn't read for
# them).
#
# The setting is instance-wide: its current value is read for each request
# (`Store`, the same sources and precedence as `descriptions_enabled`), so
# every process and container that uses the same database applies an
# administrator's change on its next request, and keeps it across restarts.
# Administrators change it in their preferences, with its own form
# (`Policy`, `POST /preferences/watch_history`); the other accounts can't.
# When the saved value can't be read (database error, or the
# `watch_history_setting` table doesn't exist), the removals are refused
# (503) to every account but the administrators until it can (fails
# closed).
module Invidious::WatchHistory
  extend self

  # The error shown when a removal is refused (locale key)
  REFUSED = "watch_history_removal_disabled"
  # The same, in the JSON errors (API, `/watch_ajax?redirect=false`)
  REFUSED_MESSAGE = "Removing videos from the watch history is disabled on this instance."

  # The error shown when a removal is refused because the setting can't be
  # read (locale key), and the same in the JSON errors. Neither carries the
  # database error.
  UNAVAILABLE         = "watch_history_removal_unavailable"
  UNAVAILABLE_MESSAGE = "The instance setting for removing videos from the watch history can't be read right now. Nothing was removed, try again later."

  # Why a removal is refused: HTTP status, locale key of the error page and
  # message of the JSON error
  record Refusal, status : Int32, key : String, message : String

  # Whether the accounts that aren't administrators can remove videos from
  # their own watch history (current value of `allow_clear_watch_history`,
  # see `Store.allowed?`)
  def allowed?(config : Config = CONFIG) : Bool
    Store.allowed?(config)
  end

  # Whether *user* can remove videos from their own watch history
  def removal_allowed?(user : Invidious::User?, config : Config = CONFIG) : Bool
    return false if user.nil?
    return refusal(user, config).nil?
  end

  # Why *user* can't remove videos from their own watch history, nil when
  # they can. Administrators first: the setting isn't read for them.
  def refusal(user : Invidious::User, config : Config = CONFIG) : Refusal?
    return nil if Invidious::RestrictedMode.admin?(user, config)
    state = Store.state(config)
    return nil if state.value
    return Refusal.new(503, UNAVAILABLE, UNAVAILABLE_MESSAGE) if Store.notice(state)
    return Refusal.new(403, REFUSED, REFUSED_MESSAGE)
  end
end

# The current value of `allow_clear_watch_history`, where it comes from, and
# whether the administrators can change it from their preferences. The same
# sources, precedence and storage as `descriptions_enabled`
# (`Invidious::Descriptions::Store`), in its own table.
#
# Precedence (highest first), read for each request:
# 1. the `INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY` environment variable,
#    whatever its value (`false` included): the value loaded at startup;
#    read-only in the preferences, nothing is read from the database;
# 2. the value saved by an administrator (`.save`), stored in the database
#    (table `watch_history_setting`, a single row), shared by every process
#    and container that uses the same database and kept across restarts,
#    whatever the configuration source (file or inline `INVIDIOUS_CONFIG`,
#    as in the standard docker-compose.yml);
# 3. when nothing was saved (the table has no row):
#    `allow_clear_watch_history` of the configuration (file or inline), or
#    its default (true).
#
# Nothing is kept in memory between requests: another process's change
# applies on the next request. Within a request the value is read once
# (`Descriptions::RequestHandler` makes the request known to the fiber). If
# the database can't be read, or the table doesn't exist (`check_tables`
# off and migrations not run: a saved value can't be told apart from none),
# the removals are refused to every account but the administrators (fails
# closed, never the configuration value) until it can, and the
# administrators are told why in their preferences (`.notice`).
#
# Nothing is written to the configuration: `Invidious::AdminSettings`
# doesn't know this setting.
module Invidious::WatchHistory::Store
  extend self

  KEY     = "allow_clear_watch_history"
  ENV_KEY = "INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY"

  class Error < Exception
  end

  # The save failed in a way that doesn't tell whether it was applied (a
  # connection lost after the database committed it...): the saved value
  # may be the new one or the previous one
  class OutcomeUnknown < Error
  end

  # The `watch_history_setting` table doesn't exist
  class MissingTable < Error
    def initialize
      super("the watch_history_setting table doesn't exist (check_tables: true, --migrate, or config/sql/watch_history_setting.sql)")
    end
  end

  enum Source
    Environment   # INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY
    Database      # saved by an administrator
    Configuration # nothing saved (empty table): configuration or default
    Unavailable   # the database can't be read: fails closed
    MissingTable  # the table doesn't exist: fails closed
  end

  record State, value : Bool, source : Source

  # Where the administrators' value is stored
  abstract class Backend
    # The saved value, nil when none was saved. Raises `MissingTable` when
    # the storage doesn't exist, another error when it can't be read.
    abstract def read : Bool?

    # Saves *value*. Raises (`MissingTable` included) when it can't be
    # saved.
    abstract def write(value : Bool) : Nil
  end

  # The `watch_history_setting` table (see
  # config/sql/watch_history_setting.sql and the migration
  # `CreateWatchHistorySettingTable`)
  class DatabaseBackend < Backend
    TABLE = "public.watch_history_setting"

    # SQLSTATE undefined_table
    UNDEFINED_TABLE = "42P01"

    def initialize(@db : DB::Database)
    end

    # A missing table (not created yet: `check_tables` off and migrations
    # not run) raises `MissingTable`: it isn't the same as nothing saved.
    def read : Bool?
      @db.query_one?("SELECT allow_clear FROM #{TABLE} WHERE id", as: Bool)
    rescue ex : PQ::PQError
      raise missing(ex)
    end

    # One statement: concurrent saves (other processes) are each applied
    # whole, the last one is kept
    def write(value : Bool) : Nil
      @db.exec(<<-SQL, value)
        INSERT INTO #{TABLE} (id, allow_clear, updated_at) VALUES (true, $1, now())
        ON CONFLICT (id) DO UPDATE SET allow_clear = EXCLUDED.allow_clear, updated_at = EXCLUDED.updated_at
        SQL

    rescue ex : PQ::PQError
      raise missing(ex)
    end

    private def missing(ex : PQ::PQError) : Exception
      ex.field_message(:code) == UNDEFINED_TABLE ? MissingTable.new : ex
    end
  end

  @@env_override = false
  @@backend : Backend? = nil

  # Called by `Config.load`: whether INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY is
  # set
  def configure(*, env_override : Bool) : Nil
    @@env_override = env_override
  end

  def env_override? : Bool
    @@env_override
  end

  # The storage (tests). Defaults to the database of the instance (`PG_DB`).
  def backend=(backend : Backend?) : Nil
    @@backend = backend
  end

  def backend : Backend
    if backend = @@backend
      return backend
    end
    {% if @top_level.has_constant?(:PG_DB) %}
      return @@backend = DatabaseBackend.new(PG_DB)
    {% else %}
      raise Error.new("no database")
    {% end %}
  end

  # The current value and its source. *config*: the process configuration
  # (environment variable, configuration file or inline configuration).
  # Read once per request (the request handled by the current fiber, see
  # `Descriptions::RequestHandler`), from the source otherwise.
  def state(config : Config = CONFIG) : State
    fiber = Fiber.current
    request = fiber.invidious_request
    if request && (memo = fiber.invidious_watch_history_state) && memo[0].same?(request)
      return memo[1]
    end
    state = read_state(config)
    fiber.invidious_watch_history_state = {request, state} if request
    return state
  end

  private def read_state(config : Config) : State
    return State.new(config.allow_clear_watch_history, Source::Environment) if @@env_override
    saved = begin
      backend.read
    rescue ex : MissingTable
      {% if @top_level.has_constant?(:LOGGER) %}
        LOGGER.error("allow_clear_watch_history: #{ex.message}, only the administrators can remove videos from their watch history")
      {% end %}
      return State.new(false, Source::MissingTable)
    rescue ex
      {% if @top_level.has_constant?(:LOGGER) %}
        LOGGER.error("allow_clear_watch_history: the saved setting can't be read (#{ex.class}), only the administrators can remove videos from their watch history")
      {% end %}
      return State.new(false, Source::Unavailable)
    end
    return State.new(config.allow_clear_watch_history, Source::Configuration) if saved.nil?
    return State.new(saved, Source::Database)
  end

  # The current value of `allow_clear_watch_history`
  def allowed?(config : Config = CONFIG) : Bool
    state(config).value
  end

  # Saves the administrators' *value*, shared by every process and kept
  # across restarts. Raises `Error` (nothing saved) when it is set by the
  # environment variable or the storage refused it (`MissingTable`...), and
  # `OutcomeUnknown` (an `Error` too) on any other failure: it may have
  # been saved or not, the current value must be read again. The error
  # doesn't carry the database error message.
  def save(value : Bool) : Nil
    raise Error.new("set by #{ENV_KEY}") if @@env_override
    begin
      backend.write(value)
    rescue ex : Error
      raise ex
    rescue ex
      raise OutcomeUnknown.new("can't be saved (#{ex.class}), it may or may not have been saved")
    end
    fiber = Fiber.current
    if request = fiber.invidious_request
      fiber.invidious_watch_history_state = {request, State.new(value, Source::Database)}
    end
  end

  # The translation key of the notice for the administrators when the
  # saved value can't be read (*state*), nil otherwise
  def notice(state : State) : String?
    case state.source
    when .missing_table? then "preferences_watch_history_policy_missing_table"
    when .unavailable?   then "preferences_watch_history_policy_unavailable"
    else                      nil
    end
  end

  # The translation key explaining why the setting can't be changed from
  # the preferences, nil when it can
  def read_only_reason : String?
    return "preferences_watch_history_policy_read_only_env" if @@env_override
    return nil
  end
end

# The administrators' change of `allow_clear_watch_history` from their
# preferences (`POST /preferences/watch_history`, its own form: it is never
# read from the preferences form, `POST /preferences`).
#
# Only considered when the form says it carries the setting (`MARKER`): an
# absent checkbox alone doesn't turn it off. Then it must come from an
# authenticated administrator with a CSRF token of their session, valid for
# this route only (`Tokens`). It is compared with the saved value only:
# while nothing is saved, an explicit choice is saved even if it is the
# configuration value; while the saved value can't be read (or the table is
# missing), nothing is reported as done. A change is saved alone
# (`Store.save`) and only applies once saved.
module Invidious::WatchHistory::Policy
  extend self

  MARKER     = "watch_history_policy_form"
  CSRF_FIELD = "watch_history_csrf_token"
  # Only valid for its own form (`POST /preferences/watch_history`)
  CSRF_SCOPE = ":preferences/watch_history"

  enum Outcome
    Absent       # the form doesn't carry the setting: unchanged
    Unchanged    # same value as the saved one
    Change       # to be saved (`.wanted`)
    Forbidden    # not an authenticated administrator
    InvalidToken # missing or wrong CSRF token
    ReadOnly     # set by the environment (see `Store.read_only_reason`)
    Unavailable  # the saved value can't be read, or no table (`Store.notice`)

    def error? : Bool
      forbidden? || invalid_token? || read_only? || unavailable?
    end
  end

  # CSRF token for the form of the session *sid*
  def csrf_token(sid : String, key : String = HMAC_KEY) : String
    Invidious::Helpers::Tokens.generate_response(sid, {CSRF_SCOPE}, key, 2.hours)
  end

  # The value the form *body* asks for
  def wanted(body : HTTP::Params) : Bool
    body[Store::KEY]? == "on"
  end

  # Decides what to do with the setting of the form *body*. Changes
  # nothing.
  def apply(body : HTTP::Params, user : Invidious::User?, sid : String?, request : HTTP::Request,
            config : Config = CONFIG, key : String = HMAC_KEY) : Outcome
    return Outcome::Absent if !body.has_key?(MARKER)
    return Outcome::Forbidden if user.nil? || sid.nil? || !Invidious::RestrictedMode.admin?(user, config)

    begin
      Invidious::Helpers::Tokens.validate_request(body[CSRF_FIELD]?, sid, request, key)
    rescue
      return Outcome::InvalidToken
    end

    return Outcome::ReadOnly if Store.read_only_reason # even when equal
    state = Store.state(config)
    return Outcome::Unavailable if Store.notice(state)
    return Outcome::Unchanged if state.source.database? && wanted(body) == state.value
    return Outcome::Change
  end
end

class Fiber
  # `allow_clear_watch_history` as read for a request handled by this fiber
  # (`WatchHistory::Store`): only used for that same request
  # (`#invidious_request`)
  property invidious_watch_history_state : {HTTP::Server::Context, Invidious::WatchHistory::Store::State}? = nil
end
