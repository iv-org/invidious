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

  # Whether the descriptions are sent to *user* (nil: anonymous)
  def visible_to?(user : Invidious::User?, config : Config = CONFIG) : Bool
    return true if config.descriptions_enabled
    return Invidious::RestrictedMode.admin?(user, config)
  end

  # Whether the descriptions are sent in response to the request *env*.
  #
  # While they are only sent to the administrators, the response depends on
  # who asks: it is marked private and not stored (shared caches and
  # proxies must not hand it to someone else).
  def visible?(env : HTTP::Server::Context) : Bool
    return true if CONFIG.descriptions_enabled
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
    return true if CONFIG.descriptions_enabled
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

# Where `descriptions_enabled` is persisted when an administrator changes it:
# the file the configuration was loaded from (`INVIDIOUS_CONFIG_FILE`, or
# `config/config.yml`). Only the top-level `descriptions_enabled` line of
# that file is written (atomically), nothing else of it is changed.
#
# It can't be changed from the preferences when the setting wouldn't
# survive a restart: configuration passed inline (`INVIDIOUS_CONFIG`), the
# setting overridden by `INVIDIOUS_DESCRIPTIONS_ENABLED`, or a file (or its
# directory) that can't be written.
module Invidious::Descriptions::Store
  extend self

  KEY = "descriptions_enabled"

  # Top-level line of the setting (not indented, not commented)
  private LINE = /(?m)^descriptions_enabled[ \t]*:[^\r\n]*/

  class Error < Exception
  end

  @@path : String? = nil
  @@static_reason : String? = nil
  @@mutex = Mutex.new

  # Called by `Config.load`. *path*: the configuration file (nil when the
  # configuration is passed inline).
  def configure(path : String?, *, inline : Bool, env_override : Bool) : Nil
    @@path = path
    @@static_reason = if inline
                        "preferences_descriptions_read_only_inline"
                      elsif env_override
                        "preferences_descriptions_read_only_env"
                      elsif path.nil?
                        "preferences_descriptions_read_only_unwritable"
                      end
  end

  def path : String?
    @@path
  end

  # The translation key explaining why the setting can't be changed from
  # the preferences, nil when it can
  def read_only_reason : String?
    return @@static_reason if @@static_reason
    target = target_path
    return "preferences_descriptions_read_only_unwritable" if target.nil?
    return nil if File::Info.writable?(target) && File::Info.writable?(File.dirname(target))
    return "preferences_descriptions_read_only_unwritable"
  end

  # The configuration file itself (symbolic links followed, the link is
  # kept), nil if there is none
  private def target_path : String?
    path = @@path
    return nil if path.nil?
    return File.realpath(path)
  rescue File::Error
    return nil
  end

  # *text* (configuration file contents) with the top-level setting set to
  # *value*, everything else unchanged. Raises `Error` if the result
  # wouldn't load to the same configuration with only this setting changed.
  def update_text(text : String, value : Bool) : String
    line = "#{KEY}: #{value}"
    updated = text.gsub(LINE, line)
    if updated == text && !text.matches?(LINE)
      updated += "\n" if !updated.empty? && !updated.ends_with?("\n")
      updated += line + "\n"
    end

    begin
      expected = Config.from_yaml(text)
      expected.descriptions_enabled = value
      result = Config.from_yaml(updated)
    rescue ex
      raise Error.new("the configuration file can't be updated safely (#{ex.class})")
    end
    if result.descriptions_enabled != value || result.to_yaml != expected.to_yaml
      raise Error.new("the configuration file can't be updated safely")
    end
    return updated
  end

  # Writes *value* to the configuration file, then (only once it is
  # written) applies it to *config*. Raises `Error` on failure, *config*
  # is then unchanged. Error messages don't contain the file contents.
  def save(value : Bool, config : Config = CONFIG) : Nil
    @@mutex.synchronize do
      if reason = read_only_reason
        raise Error.new("read-only (#{reason})")
      end
      target = target_path || raise Error.new("no configuration file")

      text = File.read(target)
      updated = update_text(text, value)
      if updated != text
        temp = File.join(File.dirname(target), ".#{File.basename(target)}.#{Random::Secure.hex(8)}.tmp")
        begin
          File.open(temp, "w", perm: File.info(target).permissions) do |file|
            file.print(updated)
            file.fsync
          end
          File.rename(temp, target)
        rescue ex : File::Error | IO::Error
          raise Error.new("the configuration file can't be written (#{ex.class})")
        ensure
          File.delete?(temp)
        end
      end

      config.descriptions_enabled = value
    end
  end
end

# The administrators' change of `descriptions_enabled` from the preferences
# form (`POST /preferences`).
#
# Only considered when the form says it carries the setting (`MARKER`): an
# older form, or any other preferences save, leaves it as it is (an absent
# checkbox doesn't turn it off). Then it must come from an authenticated
# administrator with a CSRF token of their session (`Tokens`), and it is
# persisted before it applies (see `Store`).
module Invidious::Descriptions::Policy
  extend self

  MARKER     = "descriptions_policy_form"
  CSRF_FIELD = "descriptions_csrf_token"
  CSRF_SCOPE = ":preferences"

  enum Outcome
    Absent       # the form doesn't carry the setting: unchanged
    Unchanged    # same value
    Saved        # persisted, then applied
    Forbidden    # not an authenticated administrator
    InvalidToken # missing or wrong CSRF token
    ReadOnly     # can't survive a restart (see `Store.read_only_reason`)
    Failed       # couldn't be persisted: unchanged

    def error? : Bool
      forbidden? || invalid_token? || read_only? || failed?
    end
  end

  # CSRF token for the administrator form of the session *sid*
  def csrf_token(sid : String, key : String = HMAC_KEY) : String
    Invidious::Helpers::Tokens.generate_response(sid, {CSRF_SCOPE}, key, 2.hours)
  end

  def apply(body : HTTP::Params, user : Invidious::User?, sid : String?, request : HTTP::Request,
            config : Config = CONFIG, key : String = HMAC_KEY) : Outcome
    return Outcome::Absent if !body.has_key?(MARKER)
    return Outcome::Forbidden if user.nil? || sid.nil? || !Invidious::RestrictedMode.admin?(user, config)

    begin
      Invidious::Helpers::Tokens.validate_request(body[CSRF_FIELD]?, sid, request, key)
    rescue
      return Outcome::InvalidToken
    end

    wanted = body[Store::KEY]? == "on"
    return Outcome::Unchanged if wanted == config.descriptions_enabled
    return Outcome::ReadOnly if Store.read_only_reason

    begin
      Store.save(wanted, config)
    rescue ex : Store::Error
      {% if @top_level.has_constant?(:LOGGER) %}
        LOGGER.error("descriptions_enabled: not saved, #{ex.message}")
      {% end %}
      return Outcome::Failed
    end
    return Outcome::Saved
  end
end

class Fiber
  # The request handled by this fiber, set by
  # `Invidious::Descriptions::RequestHandler` (request scoped)
  property invidious_request : HTTP::Server::Context? = nil
end
