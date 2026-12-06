require "pg"

# Instance-wide visibility of the descriptions of YouTube videos, channels
# and playlists (`descriptions_enabled`, see `config/config.example.yml`).
#
# When `descriptions_enabled` is false, the server doesn't send these
# descriptions (nor the links they contain) to anyone but the instance
# administrators. Every place that sends one asks `.visible?` and sends an
# empty description instead (API and feed fields are kept, empty). The
# decision is made for each request, from the authenticated user of that
# request: nothing is removed from the shared (cached) objects, and nothing
# a non-administrator sends (preferences, cookies, parameters) is read.
#
# Only descriptions are concerned: titles, comments, community posts,
# chapters, keywords and playlists created on this instance are unchanged.
# It is independent of `Invidious::RestrictedMode`.
module Invidious::Descriptions
  extend self

  # Whether the descriptions are sent to everyone (current value of
  # `descriptions_enabled`, see `Store.enabled?`)
  def enabled?(config : Config = CONFIG) : Bool
    Store.enabled?(config)
  end

  # Whether the descriptions are sent to *user* (nil: anonymous)
  def visible_to?(user : Invidious::User?, config : Config = CONFIG) : Bool
    return true if enabled?(config)
    return Invidious::RestrictedMode.admin?(user, config)
  end

  # Whether the descriptions are sent in response to the request *env*.
  #
  # The response is marked private and not stored (shared caches and
  # proxies must not keep it) unless it can't change until restart
  # (`INVIDIOUS_DESCRIPTIONS_ENABLED=true`): while they are only sent to
  # the administrators it depends on who asks, and while the administrators
  # can switch them off a stored copy would keep showing them afterwards.
  def visible?(env : HTTP::Server::Context) : Bool
    state = Store.state
    return true if state.value && state.source.environment?
    mark_private(env)
    return true if state.value
    return visible_to?(env.get?("user").try &.as(Invidious::User))
  end

  # Marks the response to *env* as depending on who asks (identity or
  # instance policy): not stored by caches. Static assets never get here.
  def mark_private(env : HTTP::Server::Context) : Nil
    env.response.headers["Cache-Control"] = "private, no-store"
  end

  # Whether the descriptions are sent in response to the request handled
  # by the current fiber (see `RequestHandler`). Used by the serializers
  # that don't have the request at hand.
  #
  # Fails closed: outside of a request (e.g. in a fiber spawned by a route
  # or a background job), they are only sent when `descriptions_enabled`
  # is true.
  def visible? : Bool
    env = Fiber.current.invidious_request
    return enabled? if env.nil?
    return visible?(env)
  end

  # The *description* (text or HTML) if the descriptions are sent in
  # response to the current request, an empty string otherwise
  def filter(description : String) : String
    return visible? ? description : ""
  end

  # Removes the descriptions of a YouTube RSS feed (`media:description`)
  # that is passed through, when they aren't sent in response to the
  # current request. The elements are kept, empty.
  def filter_feed!(document : XML::Node) : XML::Node
    return document if visible?
    document.xpath_nodes(%q(//*[local-name()="description" and namespace-uri()="http://search.yahoo.com/mrss/"])).each do |node|
      node.content = ""
    end
    return document
  end

  # Makes the request *context* available to `.visible?` while the block
  # runs (in the current fiber only); `descriptions_enabled` is read once
  # for it (see `Store.state`)
  def within_request(context : HTTP::Server::Context, &)
    fiber = Fiber.current
    previous = fiber.invidious_request
    previous_state = fiber.invidious_descriptions_state
    fiber.invidious_request = context
    fiber.invidious_descriptions_state = nil
    begin
      yield
    ensure
      fiber.invidious_request = previous
      fiber.invidious_descriptions_state = previous_state
    end
  end

  # Makes the request being handled available to `.visible?`, for the
  # duration of the request only
  class RequestHandler
    include HTTP::Handler

    def call(context : HTTP::Server::Context)
      Invidious::Descriptions.within_request(context) { call_next(context) }
    end
  end
end

# The current value of `descriptions_enabled`, where it comes from, and
# whether the administrators can change it from their preferences.
#
# Precedence (highest first), read for each request:
# 1. the `INVIDIOUS_DESCRIPTIONS_ENABLED` environment variable, whatever its
#    value (`false` included): the value loaded at startup; read-only in the
#    preferences;
# 2. the value saved by an administrator (`.save`), stored in the database
#    (table `descriptions_setting`, a single row), shared by every process
#    and container that uses the same database and kept across restarts,
#    whatever the configuration source (file or inline `INVIDIOUS_CONFIG`,
#    as in the standard docker-compose.yml);
# 3. when nothing was saved (the table has no row): `descriptions_enabled`
#    of the configuration (file or inline), or its default (true).
#
# Nothing is kept in memory between requests: another process's change
# applies on the next request. Within a request the value is read once
# (`RequestHandler`). If the database can't be read, or the table doesn't
# exist (`check_tables` off and migrations not run: a saved value can't be
# told apart from none), the descriptions are only sent to the
# administrators (fails closed) until it can, and the administrators are
# told why in their preferences (`.notice`).
#
# Only this setting is stored in the database; the other administrator
# settings are written by `Invidious::AdminSettings`.
module Invidious::Descriptions::Store
  extend self

  KEY     = "descriptions_enabled"
  ENV_KEY = "INVIDIOUS_DESCRIPTIONS_ENABLED"

  class Error < Exception
  end

  # The save failed in a way that doesn't tell whether it was applied (a
  # connection lost after the database committed it...): the saved value
  # may be the new one or the previous one
  class OutcomeUnknown < Error
  end

  # The `descriptions_setting` table doesn't exist
  class MissingTable < Error
    def initialize
      super("the descriptions_setting table doesn't exist (check_tables: true, --migrate, or config/sql/descriptions_setting.sql)")
    end
  end

  enum Source
    Environment   # INVIDIOUS_DESCRIPTIONS_ENABLED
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

  # The `descriptions_setting` table (see config/sql/descriptions_setting.sql
  # and the migration `CreateDescriptionsSettingTable`)
  class DatabaseBackend < Backend
    TABLE = "public.descriptions_setting"

    # SQLSTATE undefined_table
    UNDEFINED_TABLE = "42P01"

    def initialize(@db : DB::Database)
    end

    # A missing table (not created yet: `check_tables` off and migrations
    # not run) raises `MissingTable`: it isn't the same as nothing saved.
    def read : Bool?
      @db.query_one?("SELECT enabled FROM #{TABLE} WHERE id", as: Bool)
    rescue ex : PQ::PQError
      raise missing(ex)
    end

    def write(value : Bool) : Nil
      @db.exec(<<-SQL, value)
        INSERT INTO #{TABLE} (id, enabled, updated_at) VALUES (true, $1, now())
        ON CONFLICT (id) DO UPDATE SET enabled = EXCLUDED.enabled, updated_at = EXCLUDED.updated_at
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

  # Called by `Config.load`: whether INVIDIOUS_DESCRIPTIONS_ENABLED is set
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
  # Read once per request (`RequestHandler`), from the source otherwise.
  def state(config : Config = CONFIG) : State
    fiber = Fiber.current
    if fiber.invidious_request && (memo = fiber.invidious_descriptions_state)
      return memo
    end
    state = read_state(config)
    fiber.invidious_descriptions_state = state if fiber.invidious_request
    return state
  end

  private def read_state(config : Config) : State
    return State.new(config.descriptions_enabled, Source::Environment) if @@env_override
    saved = begin
      backend.read
    rescue ex : MissingTable
      {% if @top_level.has_constant?(:LOGGER) %}
        LOGGER.error("descriptions_enabled: #{ex.message}, descriptions are only sent to the administrators")
      {% end %}
      return State.new(false, Source::MissingTable)
    rescue ex
      {% if @top_level.has_constant?(:LOGGER) %}
        LOGGER.error("descriptions_enabled: the saved setting can't be read (#{ex.class}), descriptions are only sent to the administrators")
      {% end %}
      return State.new(false, Source::Unavailable)
    end
    return State.new(config.descriptions_enabled, Source::Configuration) if saved.nil?
    return State.new(saved, Source::Database)
  end

  # The current value of `descriptions_enabled`
  def enabled?(config : Config = CONFIG) : Bool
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
    fiber.invidious_descriptions_state = State.new(value, Source::Database) if fiber.invidious_request
  end

  # The translation key of the notice for the administrators when the
  # saved value can't be read (*state*), nil otherwise
  def notice(state : State) : String?
    case state.source
    when .missing_table? then "preferences_descriptions_missing_table"
    when .unavailable?   then "preferences_descriptions_unavailable"
    else                      nil
    end
  end

  # The translation key explaining why the setting can't be changed from
  # the preferences, nil when it can
  def read_only_reason : String?
    return "preferences_descriptions_read_only_env" if @@env_override
    return nil
  end
end

# The administrators' change of `descriptions_enabled` from the preferences
# form (`POST /preferences`).
#
# Only considered when the form says it carries the setting (`MARKER`): an
# older form, or any other preferences save, leaves it as it is (an absent
# checkbox doesn't turn it off). Then it must come from an authenticated
# administrator with a CSRF token of their session (`Tokens`). It is
# compared with the saved value only: while nothing is saved, an explicit
# choice is saved even if it is the configuration value; while the saved
# value can't be read (or the table is missing), nothing is reported as
# done. It is posted
# by its own form (`POST /preferences/descriptions`), separate from the
# other administrator settings (configuration file): a change is saved alone
# (`Store.save`) and only applies once saved.
module Invidious::Descriptions::Policy
  extend self

  MARKER     = "descriptions_policy_form"
  CSRF_FIELD = "descriptions_csrf_token"
  # Only valid for the description form (`POST /preferences/descriptions`)
  CSRF_SCOPE = ":preferences/descriptions"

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

  # CSRF token for the administrator form of the session *sid*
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
  # The request handled by this fiber, set by
  # `Invidious::Descriptions::RequestHandler` (request scoped)
  property invidious_request : HTTP::Server::Context? = nil

  # `descriptions_enabled` as read for that request (`Descriptions::Store`)
  property invidious_descriptions_state : Invidious::Descriptions::Store::State? = nil
end
