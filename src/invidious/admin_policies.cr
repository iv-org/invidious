require "json"
require "openssl/hmac"
require "crypto/subtle"
require "pg"
require "./descriptions"
require "./watch_history"

# The two instance settings stored in the database that the administrators
# change from the administrator section of their preferences, with the
# other settings and the same "Save preferences" button (`POST /preferences`):
# `descriptions_enabled` (`Invidious::Descriptions::Store`) and
# `allow_clear_watch_history` (`Invidious::WatchHistory::Store`).
#
# The form carries the state each checkbox was rendered with (`.baseline`,
# one snapshot taken when the page is rendered: the checkboxes show the
# same values), signed for the administrator's session (`.signature`). A
# POST is read as follows (`.changes`):
# - no baseline (a form of an earlier version, where these checkboxes
#   belonged to other forms): both settings are left as they are, whatever
#   the form carries, the rest of the form is saved;
# - a baseline whose signature isn't the session's (`InvalidBaseline`) or
#   that isn't one of this version (`StaleForm`): nothing at all is saved;
# - a setting rendered read-only (environment variable) or unavailable
#   (database unreadable, table missing; `"locked"`): left as it is, the
#   absent (disabled) checkbox doesn't turn it off;
# - otherwise the checkbox is the administrator's choice (absent: off), and
#   only a setting whose choice differs from the value it was rendered with
#   is written (an unchanged checkbox writes nothing, inserts no row).
#
# Changes are checked before anything is written (`.preflight`), then
# written together in one database transaction (`.commit`) that compares
# each setting with the value its checkbox was rendered with: when another
# administrator changed it since (`Conflict`), nothing is written. A setting
# the form didn't change is never written, so it never reverts someone
# else's change.
module Invidious::AdminPolicies
  extend self

  BASELINE_FIELD  = "admin_policies_baseline"
  SIGNATURE_FIELD = "admin_policies_signature"

  # The settings, in the order of the baseline
  FIELDS = {Descriptions::Store::KEY, WatchHistory::Store::KEY}

  ON     = "on"
  OFF    = "off"
  LOCKED = "locked"

  class Error < Exception
  end

  # The baseline isn't signed for the session (forged, another session's,
  # or a key that changed): nothing is saved
  class InvalidBaseline < Error
  end

  # The baseline can't be read as one of this version: nothing is saved
  class StaleForm < Error
  end

  # The setting can't be changed from the preferences (environment
  # variable); *reason* is the translation key
  class ReadOnly < Error
    getter reason : String

    def initialize(@reason)
      super("set by the environment")
    end
  end

  # The saved value can't be read (database error, table missing): nothing
  # is written; *notice* is the translation key
  class Unavailable < Error
    getter notice : String

    def initialize(@notice)
      super("the saved value can't be read")
    end
  end

  # Another administrator changed a setting this form changes, after the
  # form was rendered: nothing is written
  class Conflict < Error
  end

  # The database didn't confirm the commit: the changes may or may not have
  # been saved
  class OutcomeUnknown < Error
  end

  # A setting as its checkbox is rendered: its value, whether it is a
  # saved one (not the configuration's), the version of the saved row
  # (nil: nothing saved), and why it can't be changed there (translation
  # key: environment variable, unreadable value), nil when it can
  record Control, value : Bool, saved : Bool, version : String?, locked_reason : String? do
    def editable? : Bool
      locked_reason.nil?
    end

    # "on" or "off", then ":" and the row version (empty when nothing is
    # saved); "locked" when it can't be changed
    def baseline : String
      return LOCKED if !editable?
      "#{value ? ON : OFF}:#{version}"
    end
  end

  # A setting the form changes: *from* the value its checkbox was rendered
  # with and *version* the version of the saved row then (nil: nothing
  # saved), *to* the administrator's choice
  record Change, field : String, from : Bool, version : String?, to : Bool

  # Both settings as the checkboxes show them, read once (one snapshot for
  # the controls and the baseline)
  def snapshot(config : Config = CONFIG) : Hash(String, Control)
    FIELDS.to_h { |field| {field, control(field, config)} }
  end

  def control(field : String, config : Config = CONFIG) : Control
    case field
    when Descriptions::Store::KEY
      state = Descriptions::Store.state(config)
      Control.new(state.value, state.source.database?, state.version, Descriptions::Store.read_only_reason || Descriptions::Store.notice(state))
    when WatchHistory::Store::KEY
      state = WatchHistory::Store.state(config)
      Control.new(state.value, state.source.database?, state.version, WatchHistory::Store.read_only_reason || WatchHistory::Store.notice(state))
    else
      raise ArgumentError.new("unknown setting #{field}")
    end
  end

  # The baseline of the *snapshot* (`BASELINE_FIELD`)
  def baseline(snapshot : Hash(String, Control)) : String
    FIELDS.to_h { |field| {field, snapshot[field].baseline} }.to_json
  end

  # The signature of *baseline* for the session *sid* (`SIGNATURE_FIELD`)
  def signature(baseline : String, sid : String, key : String = HMAC_KEY) : String
    OpenSSL::HMAC.hexdigest(:sha256, key, "admin_policies\n#{sid}\n#{baseline}")
  end

  # The settings the form *body* of the session *sid* changes. Empty when
  # the form has no baseline (earlier version). Raises `InvalidBaseline` or
  # `StaleForm` (nothing must be saved). Reads nothing.
  def changes(body : HTTP::Params, sid : String, key : String = HMAC_KEY) : Array(Change)
    raw = body[BASELINE_FIELD]?
    return [] of Change if raw.nil?
    given = body[SIGNATURE_FIELD]? || raise InvalidBaseline.new("the baseline isn't signed")
    if !Crypto::Subtle.constant_time_compare(given, signature(raw, sid, key))
      raise InvalidBaseline.new("the baseline isn't signed for this session")
    end
    baseline = begin
      JSON.parse(raw).as_h.transform_values(&.as_s)
    rescue ex
      raise StaleForm.new("the baseline can't be read (#{ex.class})")
    end
    if baseline.keys.sort! != FIELDS.to_a.sort || !baseline.values.all? { |value| value == LOCKED || value.matches?(/\A(on|off):[0-9]*\z/) }
      raise StaleForm.new("the baseline isn't one of this version")
    end

    FIELDS.compact_map do |field|
      rendered = baseline[field]
      next if rendered == LOCKED
      state, version = rendered.split(':', 2)
      wanted = body[field]? == "on"
      from = state == ON
      next if wanted == from
      Change.new(field, from, version.presence, wanted)
    end.to_a
  end

  # What to do with *change*, given the *saved* value and its *version*
  # (nil: nothing saved) and the *configured* value: true to write it,
  # false when it already has the wanted value (written by someone else).
  # Raises `Conflict` when the setting changed after the form was rendered
  # and its value isn't the wanted one. While nothing is saved the choice is
  # written even if it is the configuration value (a later configuration
  # change doesn't override it).
  def write?(change : Change, saved : Bool?, version : String?, configured : Bool) : Bool
    return false if !saved.nil? && saved == change.to
    current = saved.nil? ? configured : saved
    if version != change.version || current != change.from
      raise Conflict.new("#{change.field} was changed after the form was rendered")
    end
    return true
  end

  # Checks the *changes* against the current values before anything is
  # written: raises `ReadOnly`, `Unavailable` or `Conflict`. Nothing is
  # read when there is no change.
  def preflight(changes : Array(Change), config : Config = CONFIG) : Nil
    changes.each do |change|
      if reason = read_only_reason(change.field)
        raise ReadOnly.new(reason)
      end
      current = control(change.field, config)
      if notice = current.locked_reason
        raise Unavailable.new(notice)
      end
      saved = current.saved ? current.value : nil
      write?(change, saved, current.version, current.value)
    end
  end

  private def read_only_reason(field : String) : String?
    field == Descriptions::Store::KEY ? Descriptions::Store.read_only_reason : WatchHistory::Store.read_only_reason
  end

  # Writes the *changes* together: in one transaction of the database
  # (tables locked against other saves, each value compared with the one
  # its checkbox was rendered with), nothing written on any error. A setting
  # that already has the wanted value isn't written. Raises `Conflict`,
  # `Unavailable` (table missing), `Error` (nothing written) or
  # `OutcomeUnknown` (the commit wasn't confirmed). Error messages don't
  # carry the database error.
  def commit(changes : Array(Change), config : Config = CONFIG) : Nil
    return if changes.empty?
    preflight(changes, config) # read-only first: nothing is read from the database for those
    descriptions = Descriptions::Store.backend
    watch_history = WatchHistory::Store.backend
    if descriptions.is_a?(Descriptions::Store::DatabaseBackend) && watch_history.is_a?(WatchHistory::Store::DatabaseBackend) &&
       descriptions.db.same?(watch_history.db)
      commit_database(descriptions.db, changes, config)
    else
      commit_each(changes, config)
    end
    forget_request_state
  end

  # The table, column and configuration value of *field*
  private def storage(field : String, config : Config) : {String, String, Bool}
    if field == Descriptions::Store::KEY
      {Descriptions::Store::DatabaseBackend::TABLE, "enabled", Descriptions::Store.configured(config)}
    else
      {WatchHistory::Store::DatabaseBackend::TABLE, "allow_clear", WatchHistory::Store.configured(config)}
    end
  end

  private UNDEFINED_TABLE = "42P01"

  private def commit_database(db : DB::Database, changes : Array(Change), config : Config) : Nil
    committing = false
    db.using_connection do |connection|
      begin
        connection.transaction do |transaction|
          cx = transaction.connection
          tables = changes.map { |change| storage(change.field, config)[0] }.uniq!.sort!
          # Serializes against the other saves (other processes) until the
          # commit; readers aren't blocked
          cx.exec("LOCK TABLE #{tables.join(", ")} IN SHARE ROW EXCLUSIVE MODE")
          changes.each do |change|
            table, column, configured = storage(change.field, config)
            row = cx.query_one?("SELECT #{column}, xmin::text FROM #{table} WHERE id", as: {Bool, String})
            next if !write?(change, row.try(&.[0]), row.try(&.[1]), configured)
            cx.exec(<<-SQL, change.to)
              INSERT INTO #{table} (id, #{column}, updated_at) VALUES (true, $1, now())
              ON CONFLICT (id) DO UPDATE SET #{column} = EXCLUDED.#{column}, updated_at = EXCLUDED.updated_at
              SQL
          end
          committing = true
        end
      rescue ex : Error
        raise ex
      rescue ex : PQ::PQError
        raise OutcomeUnknown.new("the commit wasn't confirmed (#{ex.class})") if committing
        if ex.field_message(:code) == UNDEFINED_TABLE
          field = changes.find { |change| ex.message.to_s.includes?(storage(change.field, config)[0].lchop("public.")) }.try(&.field) || changes[0].field
          raise Unavailable.new(field == Descriptions::Store::KEY ? "preferences_descriptions_missing_table" : "preferences_watch_history_policy_missing_table")
        end
        raise Error.new("not saved (#{ex.class})")
      rescue ex
        raise OutcomeUnknown.new("the commit wasn't confirmed (#{ex.class})") if committing
        raise Error.new("not saved (#{ex.class})")
      end
    end
  rescue ex : Error
    raise ex
  rescue ex
    # No connection
    raise Error.new("not saved (#{ex.class})")
  end

  # Storage other than one database (tests): each setting compared, then
  # written, one after the other (not atomic: once one is written, a later
  # failure is `OutcomeUnknown`, never "nothing written")
  private def commit_each(changes : Array(Change), config : Config) : Nil
    written = false
    changes.each do |change|
      backend = change.field == Descriptions::Store::KEY ? Descriptions::Store.backend : WatchHistory::Store.backend
      begin
        row = backend.read_versioned
        next if !write?(change, row.try(&.[0]), row.try(&.[1]), storage(change.field, config)[2])
      rescue ex
        raise OutcomeUnknown.new("partly saved (#{ex.class})") if written
        raise ex if ex.is_a?(Error)
        raise Error.new("not saved (#{ex.class})")
      end
      written = true
      begin
        backend.write(change.to)
      rescue ex
        raise OutcomeUnknown.new("the write wasn't confirmed (#{ex.class})")
      end
    end
  end

  # The values read for the current request are now outdated
  private def forget_request_state : Nil
    fiber = Fiber.current
    fiber.invidious_descriptions_state = nil
    fiber.invidious_watch_history_state = nil
  end
end
