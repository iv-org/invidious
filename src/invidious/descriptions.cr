require "./admin_settings"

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
  # While they are only sent to the administrators, the response depends on
  # who asks: it is marked private and not stored (shared caches and
  # proxies must not hand it to someone else).
  def visible?(env : HTTP::Server::Context) : Bool
    return true if enabled?
    mark_private(env)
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
    return true if enabled?
    env = Fiber.current.invidious_request
    return false if env.nil?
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
  # runs (in the current fiber only)
  def within_request(context : HTTP::Server::Context, &)
    previous = Fiber.current.invidious_request
    Fiber.current.invidious_request = context
    begin
      yield
    ensure
      Fiber.current.invidious_request = previous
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

# The current value of `descriptions_enabled`, and whether the
# administrators can change it from their preferences.
#
# The value is read for each request from its source (see
# `Invidious::AdminSettings` for the precedence):
# - the `INVIDIOUS_DESCRIPTIONS_ENABLED` environment variable, or the
#   inline configuration (`INVIDIOUS_CONFIG`): the value loaded at startup;
# - the configuration file otherwise: the value currently in the file, so
#   that every process that loads the same file (other workers, other
#   containers mounting the same directory) applies an administrator's
#   change on its next request, not only the process that saved it. The file
#   is only read again when it changes (`stat`: file, size, modification
#   time; it is replaced atomically by `AdminSettings.save`). If it can't be
#   read or loaded, the descriptions are only sent to the administrators
#   (fails closed) until it can.
#
# It can't be changed from the preferences when the change wouldn't survive
# a restart: configuration passed inline, the setting overridden by
# `INVIDIOUS_DESCRIPTIONS_ENABLED`, or a file (or its directory) that can't
# be written.
module Invidious::Descriptions::Store
  extend self

  KEY = "descriptions_enabled"

  # The value read from the file, for the file state *info*
  private record Cached, path : String, info : File::Info, value : Bool

  @@cached : Cached? = nil

  # The current value of `descriptions_enabled`. *config*: the process
  # configuration (value of the environment variable or of the inline
  # configuration).
  def enabled?(config : Config = CONFIG) : Bool
    path = AdminSettings.path
    return config.descriptions_enabled if path.nil? || AdminSettings.env_override?(KEY)

    info = File.info?(path)
    return false if info.nil?
    if (cached = @@cached) && same_state?(cached, path, info)
      return cached.value
    end
    return read(path)
  end

  private def same_state?(cached : Cached, path : String, info : File::Info) : Bool
    cached.path == path && cached.info.same_file?(info) &&
      cached.info.size == info.size && cached.info.modification_time == info.modification_time
  end

  # Reads the file *path*, the value is remembered with the state of the
  # file it was read from
  private def read(path : String) : Bool
    File.open(path) do |file|
      info = file.info
      value = begin
        Config.from_yaml(file.gets_to_end).descriptions_enabled
      rescue ex
        {% if @top_level.has_constant?(:LOGGER) %}
          LOGGER.error("descriptions_enabled: the configuration file can't be loaded (#{ex.class}), descriptions are only sent to the administrators")
        {% end %}
        false
      end
      @@cached = Cached.new(path, info, value)
      return value
    end
  rescue File::Error | IO::Error
    return false
  end

  # Forgets the value read from the file (tests)
  def reset : Nil
    @@cached = nil
  end

  # The translation key explaining why the setting can't be changed from
  # the preferences, nil when it can
  def read_only_reason : String?
    return "preferences_descriptions_read_only_inline" if AdminSettings.inline?
    return "preferences_descriptions_read_only_env" if AdminSettings.env_override?(KEY)
    return "preferences_descriptions_read_only_unwritable" if !AdminSettings.writable?
    return nil
  end
end

# The administrators' change of `descriptions_enabled` from the preferences
# form (`POST /preferences`).
#
# Only considered when the form says it carries the setting (`MARKER`): an
# older form, or any other preferences save, leaves it as it is (an absent
# checkbox doesn't turn it off). Then it must come from an authenticated
# administrator with a CSRF token of their session (`Tokens`). A change is
# then saved with the other administrator settings, in a single write
# (`AdminSettings.save`), and only applies once written.
module Invidious::Descriptions::Policy
  extend self

  MARKER     = "descriptions_policy_form"
  CSRF_FIELD = "descriptions_csrf_token"
  CSRF_SCOPE = ":preferences"

  enum Outcome
    Absent       # the form doesn't carry the setting: unchanged
    Unchanged    # same value as the current one
    Change       # to be saved (`.wanted`)
    Forbidden    # not an authenticated administrator
    InvalidToken # missing or wrong CSRF token
    ReadOnly     # can't survive a restart (see `Store.read_only_reason`)

    def error? : Bool
      forbidden? || invalid_token? || read_only?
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

    return Outcome::Unchanged if wanted(body) == Store.enabled?(config)
    return Outcome::ReadOnly if Store.read_only_reason
    return Outcome::Change
  end
end

class Fiber
  # The request handled by this fiber, set by
  # `Invidious::Descriptions::RequestHandler` (request scoped)
  property invidious_request : HTTP::Server::Context? = nil
end
