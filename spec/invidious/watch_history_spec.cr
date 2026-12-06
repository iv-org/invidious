require "../spec_helper"
require "../parsers_helper"
require "../disposable_pg_helper"
require "digest/md5"
require "file_utils"
require "http_proxy"
require "athena-negotiation"
require "option_parser"
require "sqlite3"
require "xml"
require "compress/zip"
require "../../src/ext/kemal_static_file_handler.cr"
require "../../src/invidious/database/*"
require "../../src/invidious/database/migrations/*"
require "../../src/invidious/http_server/*"
require "../../src/invidious/helpers/*"
require "../../src/invidious/yt_backend/*"
require "../../src/invidious/frontend/*"
require "../../src/invidious/videos/*"
require "../../src/invidious/jsonify/**"
require "../../src/invidious/*"
require "../../src/invidious/comments/*"
require "../../src/invidious/channels/*"
require "../../src/invidious/playlists/*"
require "../../src/invidious/feeds/*"
require "../../src/invidious/user/*"
require "../../src/invidious/search/*"
require "../../src/invidious/routes/**"
require "../../src/invidious/jobs/base_job"
require "../../src/invidious/jobs/*"

# `allow_clear_watch_history` (see `Invidious::WatchHistory`), through the
# real routes: the requests are dispatched by Kemal's route handler to the
# controllers registered in src/invidious/routing.cr, with the user, the
# session and the CSRF tokens set as `before_all` does, inside the request
# scope of the first handler (`Descriptions::RequestHandler`).
#
# The examples that must not touch the database run without one: `PG_DB`
# is then a placeholder that is never reachable (a database call would
# raise), and the administrators' saved value is in memory
# (`MemoryPolicy`). The examples that change synthetic watch histories, or
# that are about the saved value in the database, need a disposable server
# (`DisposablePg`, IV_DESCRIPTIONS_SPEC_PG) and run when this file is run
# alone (`crystal spec spec/invidious/watch_history_spec.cr`): new fixture
# databases, with the tables of config/sql (users, playlists,
# descriptions_setting, watch_history_setting). Nothing is ever dropped.
#
# The examples of the standard docker-compose.yml start this spec binary
# again as independent Invidious processes (see the worker below).

# Another Invidious process (this spec binary, run again, see the worker
# below): the URL of the fixture database it uses
WATCH_HISTORY_WORKER_DB = ENV["IV_WATCH_HISTORY_SPEC_WORKER_DB"]?

{% if !@type.has_constant?("CONFIG") %}
  # A worker loads its inline configuration as Invidious does
  CONFIG = WATCH_HISTORY_WORKER_DB ? Config.load : Config.from_yaml("")
{% end %}

{% if !@type.has_constant?("IV") %}
  alias IV = Invidious
{% end %}

{% if !@type.has_constant?("HMAC_KEY") %}
  HMAC_KEY = "spec-hmac-key-not-a-secret"
{% end %}

{% if !@type.has_constant?("PG_DB") %}
  WATCH_HISTORY_SPEC_DB = true
  PG_DB                 = begin
    if worker_db = WATCH_HISTORY_WORKER_DB
      DisposablePg.verify_url!(worker_db) # a fixture database only
      DB.open(worker_db)
    elsif raw = ENV[DisposablePg::ENV_KEY]?
      fixture = DisposablePg.create(raw, "iv_wh_spec_")
      db = DB.open(fixture.url)
      DisposablePg.verify!(db, fixture.name, empty: true)
      # The tables the requested pages read (startup SQL of the application)
      db.using_connection do |conn|
        {"users", "playlists", "descriptions_setting", "watch_history_setting"}.each do |table|
          conn.as(PG::Connection).exec_all(File.read(File.join(__DIR__, "../../config/sql/#{table}.sql")))
        end
      end
      db
    else
      # Never connected (no initial connection, unreachable host)
      DB.open("postgres://unset.invalid/invidious_spec_unset?initial_pool_size=0")
    end
  end
{% else %}
  WATCH_HISTORY_SPEC_DB = false
{% end %}

{% for name, value in {"HOST_URL" => "\"http://localhost:3000\"", "MAX_ITEMS_PER_PAGE" => "1500",
                       "CURRENT_BRANCH" => "\"spec\"", "CURRENT_COMMIT" => "\"spec\"", "CURRENT_VERSION" => "\"spec\"",
                       "CURRENT_TAG" => "\"\"", "ASSET_COMMIT" => "\"spec\""} %}
  {% if !@type.has_constant?(name) %}
    {{ name.id }} = {{ value.id }}
  {% end %}
{% end %}

{% if !@type.has_constant?("SOFTWARE") %}
  SOFTWARE = {"name" => "invidious", "version" => "spec", "branch" => "spec"}
{% end %}

{% if !@type.has_constant?("YT_POOL") %}
  YT_POOL = YoutubeConnectionPool.new(URI.parse("https://www.youtube.com"), capacity: 1)
{% end %}

{% if !@type.has_constant?("GGPHT_POOL") %}
  GGPHT_POOL = YoutubeConnectionPool.new(URI.parse("https://yt3.ggpht.com"), capacity: 1)
{% end %}

{% if !@type.has_constant?("NOTIFICATION_CHANNEL") %}
  NOTIFICATION_CHANNEL = ::Channel(VideoNotification).new(32)
{% end %}

{% if !@type.has_constant?("CONNECTION_CHANNEL") %}
  CONNECTION_CHANNEL = ::Channel({Bool, ::Channel(PQ::Notification)}).new(32)
{% end %}

# Defined by src/invidious.cr (the popular page isn't requested here)
def popular_videos
  Invidious::Jobs::PullPopularVideosJob::POPULAR_VIDEOS.get
end

{% if !@type.has_constant?("COMPANION_POOL") %}
  COMPANION_POOL = CompanionConnectionPool.new(capacity: 1)
{% end %}

# The context storage types of src/invidious.cr
{% for type in [Array(String), Preferences, Invidious::User, Invidious::RestrictedMode::Approval, Invidious::RestrictedMode::ClipSource] %}
  {% if !HTTP::Server::Context::STORE_MAPPINGS.includes?(type) %}
    add_context_storage_type({{ type }})
  {% end %}
{% end %}

private WH_ADMIN  = "parent@spec.invalid"
private WH_MEMBER = "child@spec.invalid"
private WH_SID    = {WH_ADMIN => "sid-wh-admin-spec", WH_MEMBER => "sid-wh-member-spec"}
private SEED      = ["seedvideo00", "seedvideo01", "seedvideo02"]

private alias WHStore = Invidious::WatchHistory::Store
private alias Policies = Invidious::AdminPolicies

# The tables the requested pages read (startup SQL of the application)
private WH_TABLES = ["users", "playlists", "descriptions_setting", "watch_history_setting"]
# The same, as an instance upgraded without `check_tables` nor migrations
private WH_TABLES_BEFORE = WH_TABLES - ["watch_history_setting"]

# The administrators' saved value, in memory (the database examples use
# `Store::DatabaseBackend`). Its errors carry a detail that must never be
# shown.
private class MemoryPolicy < Invidious::WatchHistory::Store::Backend
  DETAIL = "spec-database-detail"

  property saved : Bool? = nil
  property? failing = false
  # The table isn't there (`check_tables` off, migrations not run)
  property? missing = false
  getter reads = 0
  getter writes = 0

  # Reads after this many fail (the database lost between the checks and
  # the save)
  property fail_reads_after : Int32? = nil

  def read : Bool?
    @reads += 1
    raise IO::Error.new("database unavailable (#{DETAIL})") if failing? || fail_reads_after.try { |count| @reads > count }
    raise Invidious::WatchHistory::Store::MissingTable.new if missing?
    @saved
  end

  # Saved, then the connection is lost before the success is reported
  property? lost_ack = false

  def write(value : Bool) : Nil
    raise IO::Error.new("database unavailable (#{DETAIL})") if failing?
    raise Invidious::WatchHistory::Store::MissingTable.new if missing?
    @writes += 1
    @saved = value
    raise IO::Error.new("connection lost (#{DETAIL})") if lost_ack?
  end
end

# `descriptions_enabled` saved by the administrators, in memory
private class MemoryDescriptions < Invidious::Descriptions::Store::Backend
  property saved : Bool? = nil
  getter writes = 0

  def read : Bool?
    @saved
  end

  def write(value : Bool) : Nil
    @writes += 1
    @saved = value
  end
end

private module WatchHistorySpec
  extend self

  @@routes = false

  def register_routes : Nil
    return if @@routes
    Invidious::Routing.register_all
    @@routes = true
  end

  def db? : Bool
    WATCH_HISTORY_SPEC_DB && ENV.has_key?(DisposablePg::ENV_KEY)
  end

  # A new, empty, verified fixture database (never an existing one, see
  # `DisposablePg`) with the *tables* of config/sql, and its URL
  def fresh(tables : Array(String), & : DB::Database, String ->)
    fixture = DisposablePg.create(ENV[DisposablePg::ENV_KEY], "iv_wh_spec_")
    DB.open(fixture.url) do |db|
      DisposablePg.verify!(db, fixture.name, empty: true)
      db.using_connection do |conn|
        tables.each { |table| conn.as(PG::Connection).exec_all(startup_sql(table)) }
      end
      yield db, fixture.url
    end
  end

  def startup_sql(table : String) : String
    File.read(File.join(__DIR__, "../../config/sql/#{table}.sql"))
  end

  def user(email : String, watched = SEED) : Invidious::User
    Invidious::User.new({
      updated:           Time.utc,
      notifications:     [] of String,
      subscriptions:     [] of String,
      email:             email,
      preferences:       Preferences.from_json("{}"),
      password:          nil,
      token:             "",
      watched:           watched.dup,
      feed_needs_update: false,
    })
  end

  # Inserts (or resets) the synthetic account *email* with *watched*
  def seed(email : String, watched = SEED, db : DB::Database = PG_DB) : Invidious::User
    user = user(email, watched)
    db.exec("DELETE FROM users WHERE email = $1", email) # fixture database only
    db.exec(<<-SQL, Time.utc, email, user.preferences.to_json, watched)
      INSERT INTO users (updated, notifications, subscriptions, email, preferences, password, token, watched, feed_needs_update)
      VALUES ($1, '{}', '{}', $2, $3, NULL, '', $4, false)
      SQL
    user
  end

  def watched(email : String, db : DB::Database = PG_DB) : Array(String)
    db.query_one("SELECT watched FROM users WHERE email = $1", email, as: Array(String))
  end

  def token(sid : String, scope : String) : String
    Invidious::Helpers::Tokens.generate_response(sid, {scope}, HMAC_KEY)
  end

  record Result, status : Int32, location : String?, body : String

  # Dispatches the request to the registered route, as the session of
  # *user* (none: anonymous), the CSRF tokens set as `before_all` does
  def call(method : String, resource : String, user : Invidious::User? = nil, *,
           form : HTTP::Params? = nil, body : String? = nil, content_type : String? = nil) : Result
    register_routes
    headers = HTTP::Headers.new
    payload = body
    if form
      payload = form.to_s
      headers["Content-Type"] = "application/x-www-form-urlencoded"
    end
    headers["Content-Type"] = content_type if content_type
    request = HTTP::Request.new(method, resource, headers, payload)
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(request, response)
    preferences = user.try(&.preferences) || Preferences.from_json("{}")
    context.set "preferences", preferences
    context.set "current_page", "/feed/history"
    context.set "header_x-forwarded-host", "localhost:3000"
    if user
      sid = WH_SID[user.email]
      context.set "user", user
      context.set "sid", sid
      context.set "csrf_token", token(sid, ":watch_ajax")
    end
    # As the first handler of src/invidious.cr does for each request
    Invidious::Descriptions.within_request(context) { Kemal::RouteHandler::INSTANCE.call(context) }
    response.close unless response.closed?
    Result.new(response.status_code, response.headers["Location"]?, io.to_s)
  end

  # The preferences form as rendered for an administrator from *config*
  # (`baseline`), with the administrator section as the browser posts it
  # (an unchecked box is absent; the `allow_clear_watch_history` box belongs
  # to another form), *changes* applied to it
  def admin_form(config : Config, sid : String, *, csrf = true, baseline : String? = Invidious::AdminSettings.baseline(config),
                 changes = {} of String => String?) : HTTP::Params
    params = HTTP::Params.new
    params["locale"] = "en-US"
    params[Invidious::AdminSettings::BASELINE_FIELD] = baseline if baseline
    params[Invidious::AdminSettings::CSRF_FIELD] = Invidious::AdminSettings.csrf_token(sid, HMAC_KEY) if csrf
    params["admin_default_home"] = config.default_user_preferences.default_home.to_s
    config.default_user_preferences.feed_menu.each_with_index { |option, index| params["admin_feed_menu[#{index}]"] = option }
    {"popular_enabled" => config.pages_enabled.popular, "trending_enabled" => config.pages_enabled.trending,
     "search_enabled" => config.pages_enabled.search, "captcha_enabled" => config.captcha_enabled,
     "login_enabled" => config.login_enabled, "registration_enabled" => config.registration_enabled,
     "statistics_enabled" => config.statistics_enabled}.each do |name, on|
      params[name] = "on" if on
    end
    params["modified_source_code_url"] = config.modified_source_code_url.to_s
    changes.each do |name, value|
      params.delete_all(name)
      params[name] = value if value
    end
    params
  end

  # The preferences form of *page* as a browser posts it on "Save
  # preferences" (no JavaScript): its action, and each named control that
  # isn't disabled: hidden, text, url, number and range inputs with their
  # value, checked checkboxes ("on" unless they have a value), selects with
  # their selected option (the first one otherwise). nil when the page has
  # no such form.
  def browser_form(page : String) : {String, HTTP::Params}?
    document = XML.parse_html(page)
    form = document.xpath_node(%q(//form[starts-with(@action, "/preferences")])) || return nil
    params = HTTP::Params.new
    form.xpath_nodes(".//input[@name] | .//select[@name]").each do |control|
      next if control["disabled"]?
      name = control["name"]
      if control.name == "select"
        options = control.xpath_nodes(".//option")
        option = options.find { |item| item["selected"]? } || options.first?
        params.add(name, option.try { |item| item["value"]? || item.content } || "")
      elsif control["type"]? == "checkbox"
        params.add(name, control["value"]? || "on") if control["checked"]?
      else
        params.add(name, control["value"]? || "")
      end
    end
    {form["action"], params}
  end

  # The administrator's preferences form, as the browser posts it
  def page_form(user : Invidious::User = user(WH_ADMIN)) : {String, HTTP::Params}
    browser_form(call("GET", "/preferences?referer=%2Ffeed%2Fhistory", user).body).not_nil!
  end

  # The administrator saves their preferences as a browser does, with the
  # setting's checkbox *on* or off, the rest unchanged. nil when the
  # checkbox can't be changed (disabled: read-only or unavailable).
  def save_policy(on : Bool) : Result?
    page = call("GET", "/preferences?referer=%2Ffeed%2Fhistory", user(WH_ADMIN)).body
    return nil if !page.matches?(/<input name="allow_clear_watch_history"/)
    action, params = browser_form(page).not_nil!
    params.delete_all(WHStore::KEY)
    params[WHStore::KEY] = "on" if on
    call("POST", action, user(WH_ADMIN), form: params)
  end

  # The fields of the database settings for a form made by hand: each
  # setting as if its checkbox had been rendered with *rendered* ("on:",
  # "off:<version>", "locked"...), signed for *sid* unless *signature* is
  # given
  def policy_fields(sid : String, rendered : Hash(String, String), *, signature : String? = nil) : HTTP::Params
    baseline = Policies::FIELDS.to_h { |field| {field, rendered[field]? || "locked"} }.to_json
    params = HTTP::Params.new
    params[Policies::BASELINE_FIELD] = baseline
    params[Policies::SIGNATURE_FIELD] = signature || Policies.signature(baseline, sid, HMAC_KEY)
    params
  end

  # The administrator posts their preferences form made by hand: it claims
  # the setting's checkbox was rendered editable with the opposite value,
  # with valid CSRF token and signature of their session
  def force_policy(on : Bool) : Result
    form = admin_form(CONFIG, WH_SID[WH_ADMIN])
    policy_fields(WH_SID[WH_ADMIN], {WHStore::KEY => on ? "off:" : "on:"}).each { |name, value| form[name] = value }
    form[WHStore::KEY] = "on" if on
    call("POST", "/preferences?referer=%2Fpreferences", user(WH_ADMIN), form: form)
  end

  # The setting's checkbox in the administrator's preferences: "checked" or
  # "unchecked", then " read-only" when the environment variable sets it or
  # " notice" when the saved value can't be read (both: disabled, the
  # reason in its title)
  def policy_checkbox : String
    page = call("GET", "/preferences", user(WH_ADMIN)).body
    tag = page.match(/<input[^>]*\bid="allow_clear_watch_history"[^>]*>/).try(&.[0]) || return "absent"
    state = tag.matches?(/\bchecked\b/) ? "checked" : "unchecked"
    if tag.matches?(/\bdisabled\b/)
      state += tag.includes?(WHStore::ENV_KEY) ? " read-only" : " notice"
    end
    state
  end

  def form(**values) : HTTP::Params
    params = HTTP::Params.new
    values.each { |key, value| params[key.to_s] = value }
    params
  end

  # The multipart body of the import form of /data_control
  def multipart(name : String, filename : String, type : String, content : String) : {String, String}
    io = IO::Memory.new
    builder = HTTP::FormData::Builder.new(io)
    headers = HTTP::Headers{"Content-Type" => type}
    builder.file(name, IO::Memory.new(content), HTTP::FormData::FileMetadata.new(filename: filename), headers)
    builder.finish
    {io.to_s, builder.content_type}
  end
end

private alias WH = WatchHistorySpec

# Another Invidious process (this spec binary, run again) using the same
# fixture database (`DisposablePg`), as a second container of the standard
# docker-compose.yml would: started with an inline configuration
# (INVIDIOUS_CONFIG) and its own environment only, loaded by `Config.load`
# as Invidious does (environment variables included), with the setting's
# storage as the application wires it (`PG_DB`). It answers each line read
# with what the real route answers to the request of that line.
if WATCH_HISTORY_WORKER_DB
  # The administrator's preferences form held since "hold" (a page left open)
  held = nil.as({String, HTTP::Params}?)
  STDOUT.puts "ready"
  STDOUT.flush
  while line = STDIN.gets
    words = line.split(' ')
    who = words[1]?.try { |name| WH.user(name == "admin" ? WH_ADMIN : WH_MEMBER) }
    answer = case words[0]?
             when "policy" # the administrator saves the setting from their preferences page
               WH.save_policy(words[1]? == "on").try(&.status.to_s) || "locked"
             when "force" # the same, with a form made by hand (valid CSRF token)
               WH.force_policy(words[1]? == "on").status.to_s
             when "checkbox" # as the administrator's preferences show it
               WH.policy_checkbox
             when "dcheckbox" # descriptions_enabled, as the administrator's preferences show it
               tag = WH.call("GET", "/preferences", WH.user(WH_ADMIN)).body.match(/<input[^>]*\bid="descriptions_enabled"[^>]*>/).try(&.[0])
               tag.nil? ? "absent" : (tag.matches?(/\bchecked\b/) ? "checked" : "unchecked") + (tag.includes?("disabled") ? " disabled" : "")
             when "hold" # the administrator opens their preferences page
               held = WH.page_form
               "held"
             when "submit" # ...and saves it later: allow_clear_watch_history and descriptions_enabled on, off or kept
               action, params = held.not_nil!
               params = HTTP::Params.parse(params.to_s)
               {WHStore::KEY => words[1]?, "descriptions_enabled" => words[2]?}.each do |name, value|
                 next if value.nil? || value == "keep"
                 params.delete_all(name)
                 params[name] = "on" if value == "on"
               end
               WH.call("POST", action, WH.user(WH_ADMIN), form: params).status.to_s
             when "confirm"
               WH.call("GET", "/clear_watch_history", who).status.to_s
             when "clear"
               WH.call("DELETE", "/api/v1/auth/history", who).status.to_s
             when "error" # the refusal as an API client gets it (one line)
               result = WH.call("DELETE", "/api/v1/auth/history", who)
               "#{result.status} #{result.body.lines.last?}"
             when "unwatch"
               token = WH.token(WH_SID[who.not_nil!.email], ":watch_ajax")
               WH.call("POST", "/watch_ajax?action=mark_unwatched&id=#{words[2]}&redirect=false", who,
                 form: WH.form(csrf_token: token)).status.to_s
             when "record"
               token = WH.token(WH_SID[who.not_nil!.email], ":watch_ajax")
               WH.call("POST", "/watch_ajax?action=mark_watched&id=#{words[2]}&redirect=false", who,
                 form: WH.form(csrf_token: token)).status.to_s
             when "offers" # whether the history page offers to remove videos
               WH.call("GET", "/feed/history", who).body.includes?("/clear_watch_history").to_s
             when "privacy" # whether the privacy page says the users can clear it
               WH.call("GET", "/privacy").body.includes?(%(<a href="/clear_watch_history">)).to_s
             when "check_table" # what `check_tables: true` does at startup (`Database.check_integrity`)
               begin
                 Invidious::Database.check_table("watch_history_setting")
                 PG_DB.query_one("SELECT to_regclass('public.watch_history_setting') IS NOT NULL", as: Bool) ? "created" : "missing"
               rescue ex
                 "error #{ex.class}"
               end
             when "check_integrity" # the startup check itself, with this worker's configuration
               begin
                 Invidious::Database.check_integrity(CONFIG)
                 {"watch_history_setting", "annotations"}.map do |table|
                   PG_DB.query_one("SELECT to_regclass('public.#{table}') IS NOT NULL", as: Bool) ? table : "no-#{table}"
                 end.join(' ')
               rescue ex
                 "error #{ex.class}"
               end
             else
               "unknown"
             end
    STDOUT.puts answer
    STDOUT.flush
  end
  LibC._exit(0)
end

Spectator.describe "allow_clear_watch_history" do
  let(saved_admins) { CONFIG.admins.dup }
  let(saved_allow) { CONFIG.allow_clear_watch_history }
  # The administrators' saved value (none yet): in memory here, the
  # examples of the database are further down
  let(policy) { MemoryPolicy.new }

  before_each do
    saved_admins
    saved_allow
    CONFIG.admins = ["Parent@Spec.Invalid"] # matched without regard to case
    WHStore.configure(env_override: false)
    WHStore.backend = policy
  end

  after_each do
    CONFIG.admins = saved_admins
    CONFIG.allow_clear_watch_history = saved_allow
    WHStore.configure(env_override: false)
    WHStore.backend = nil
  end

  private def member : Invidious::User
    WH.user(WH_MEMBER)
  end

  private def admin : Invidious::User
    WH.user(WH_ADMIN)
  end

  private def request_context : HTTP::Server::Context
    HTTP::Server::Context.new(HTTP::Request.new("GET", "/feed/history"), HTTP::Server::Response.new(IO::Memory.new))
  end

  # Every route that removes videos from the history, as *user*, with
  # valid CSRF tokens: the status of each
  private def removals(user : Invidious::User) : Array(Int32)
    sid = WH_SID[user.email]
    ajax = WH.form(csrf_token: WH.token(sid, ":watch_ajax"))
    [
      WH.call("GET", "/clear_watch_history", user),
      WH.call("POST", "/clear_watch_history?referer=%2Ffeed%2Fhistory", user,
        form: WH.form(csrf_token: WH.token(sid, ":clear_watch_history"), submit: "clear_watch_history")),
      WH.call("POST", "/watch_ajax?action=mark_unwatched&id=seedvideo01&redirect=false", user, form: ajax),
      WH.call("POST", "/watch_ajax?action=mark_unwatched&id=seedvideo01&referer=%2Ffeed%2Fhistory", user, form: ajax),
      WH.call("DELETE", "/api/v1/auth/history", user),
      WH.call("DELETE", "/api/v1/auth/history/seedvideo01", user),
    ].map(&.status)
  end

  it "defaults to true (every account can clear its history, as before)" do
    expect(Config.from_yaml("").allow_clear_watch_history).to eq(true)
    expect(Config.from_yaml("allow_clear_watch_history: false").allow_clear_watch_history).to eq(false)
    expect(WHStore.state(Config.from_yaml(""))).to eq(WHStore::State.new(true, WHStore::Source::Configuration))
    expect(Invidious::WatchHistory.removal_allowed?(member, Config.from_yaml(""))).to eq(true)
    expect(Invidious::WatchHistory.removal_allowed?(nil, Config.from_yaml(""))).to eq(false)
  end

  describe "when disabled, an account that isn't an administrator" do
    before_each { CONFIG.allow_clear_watch_history = false }

    # No database here: a call to it would raise, the refusals are made
    # before anything of the account is read or written

    it "gets no confirmation page to clear the history" do
      result = WH.call("GET", "/clear_watch_history", member)
      expect(result.status).to eq(403)
      expect(result.body).not_to contain(%(action="/clear_watch_history))
      expect(result.body).to contain("only the administrators can remove videos")
    end

    it "can't clear it (web form), even with a valid CSRF token" do
      sid = WH_SID[WH_MEMBER]
      result = WH.call("POST", "/clear_watch_history?referer=%2Ffeed%2Fhistory", member,
        form: WH.form(csrf_token: WH.token(sid, ":clear_watch_history"), submit: "clear_watch_history"))
      expect(result.status).to eq(403)
    end

    it "can't remove a video from it (watch_ajax, both forms), even with a valid CSRF token" do
      token = WH.token(WH_SID[WH_MEMBER], ":watch_ajax")
      json = WH.call("POST", "/watch_ajax?action=mark_unwatched&id=seedvideo01&redirect=false", member,
        form: WH.form(csrf_token: token))
      expect(json.status).to eq(403)
      page = WH.call("POST", "/watch_ajax?action=mark_unwatched&id=seedvideo01&referer=%2Ffeed%2Fhistory", member,
        form: WH.form(csrf_token: token))
      expect(page.status).to eq(403)
    end

    it "can't clear it nor remove a video through the API" do
      expect(WH.call("DELETE", "/api/v1/auth/history", member).status).to eq(403)
      expect(WH.call("DELETE", "/api/v1/auth/history/seedvideo01", member).status).to eq(403)
    end

    it "doesn't get the links and buttons that would remove videos" do
      page = WH.call("GET", "/feed/history", member)
      expect(page.status).to eq(200)
      expect(page.body).to contain("seedvideo02")
      expect(page.body).not_to contain("/clear_watch_history")
      expect(page.body).not_to contain("mark_unwatched")
    end

    it "is allowed again once an administrator saved true, whatever this process's configuration says" do
      policy.saved = true
      expect(WH.call("GET", "/clear_watch_history", member).status).to eq(200)
      expect(WH.call("GET", "/feed/history", member).body).to contain("mark_unwatched")
      expect(WH.call("GET", "/privacy").body).to contain(%(<a href="/clear_watch_history">))
    end
  end

  describe "when an administrator saved false, whatever this process's configuration says" do
    before_each do
      CONFIG.allow_clear_watch_history = true
      policy.saved = false
    end

    it "refuses every removal to an account that isn't an administrator, and shows none" do
      expect(removals(member)).to eq([403, 403, 403, 403, 403, 403])
      page = WH.call("GET", "/feed/history", member)
      expect(page.body).not_to contain("/clear_watch_history")
      expect(page.body).not_to contain("mark_unwatched")
      privacy = WH.call("GET", "/privacy").body
      expect(privacy).not_to contain(%(<a href="/clear_watch_history">))
      expect(privacy).to contain("only the administrators can clear their watch history")
    end

    it "doesn't read it for the administrators (exempt)" do
      expect(WH.call("GET", "/clear_watch_history", admin).status).to eq(200)
      expect(WH.call("GET", "/feed/history", admin).body).to contain("mark_unwatched")
      expect(policy.reads).to eq(0)
    end
  end

  # The saved value can't be read (database error), or its table doesn't
  # exist: it isn't known, the configuration isn't used instead
  describe "when the saved value can't be read (fails closed)" do
    before_each { CONFIG.allow_clear_watch_history = true }

    it "refuses every removal to an account that isn't an administrator (503), without the database error" do
      {:failing, :missing}.each do |broken|
        policy.failing = broken == :failing
        policy.missing = broken == :missing
        expect(removals(member)).to eq([503, 503, 503, 503, 503, 503])

        page = WH.call("GET", "/clear_watch_history", member)
        expect(page.body).to contain("be read right now. Nothing was removed")
        expect(page.body).not_to contain(%(action="/clear_watch_history))
        api = WH.call("DELETE", "/api/v1/auth/history", member)
        expect(JSON.parse(api.body.lines.last)["error"].as_s).to eq(Invidious::WatchHistory::UNAVAILABLE_MESSAGE)
        {page.body, api.body}.each do |body|
          expect(body).not_to contain(MemoryPolicy::DETAIL)
          expect(body).not_to contain("IO::Error")
          expect(body).not_to contain("watch_history_setting")
        end

        history = WH.call("GET", "/feed/history", member)
        expect(history.status).to eq(200)
        expect(history.body).to contain("seedvideo02")
        expect(history.body).not_to contain("/clear_watch_history")
        expect(history.body).not_to contain("mark_unwatched")
        expect(WH.call("GET", "/privacy").body).not_to contain(%(<a href="/clear_watch_history">))
      end
    end

    it "keeps the administrators' routes (exempt): the value isn't read for them" do
      {:failing, :missing}.each do |broken|
        policy.failing = broken == :failing
        policy.missing = broken == :missing
        expect(WH.call("GET", "/clear_watch_history", admin).status).to eq(200)
        expect(WH.call("GET", "/feed/history", admin).body).to contain("mark_unwatched")
        expect(Invidious::WatchHistory.refusal(admin)).to be_nil
      end
      expect(policy.reads).to eq(0)
    end

    it "is not consulted while INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY decides (explicit override), both ways" do
      policy.missing = true
      WHStore.configure(env_override: true)
      expect(WH.call("GET", "/clear_watch_history", member).status).to eq(200) # the environment value: true
      CONFIG.allow_clear_watch_history = false                                 # the environment value: false
      expect(removals(member)).to eq([403, 403, 403, 403, 403, 403])           # refused, not unavailable
      expect(policy.reads).to eq(0)
    end

    it "keeps anonymous requests as they were" do
      policy.failing = true
      expect(WH.call("GET", "/clear_watch_history").status).to eq(302)
      expect(WH.call("POST", "/clear_watch_history").status).to eq(302)
      expect(policy.reads).to eq(0)
    end
  end

  describe "the instance-wide value (Store)" do
    let(config) { Config.from_yaml("allow_clear_watch_history: false") }

    it "is the configuration value (file, inline or default) only while nothing is saved" do
      expect(WHStore.state(config)).to eq(WHStore::State.new(false, WHStore::Source::Configuration))
      expect(WHStore.state(Config.from_yaml(""))).to eq(WHStore::State.new(true, WHStore::Source::Configuration))
      Invidious::AdminSettings.configure(nil, inline: true, env_overrides: Set(String).new) # inline INVIDIOUS_CONFIG: same rules
      begin
        expect(WHStore.state(config)).to eq(WHStore::State.new(false, WHStore::Source::Configuration))
        expect(WHStore.read_only_reason).to be_nil
      ensure
        Invidious::AdminSettings.configure(nil, inline: false, env_overrides: Set(String).new)
      end
    end

    it "is the saved value over the configuration, both ways" do
      policy.saved = true
      expect(WHStore.state(config)).to eq(WHStore::State.new(true, WHStore::Source::Database))
      policy.saved = false
      expect(WHStore.state(Config.from_yaml(""))).to eq(WHStore::State.new(false, WHStore::Source::Database))
    end

    it "is the INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY value over the saved one, false included, without reading it" do
      policy.saved = true
      WHStore.configure(env_override: true)
      expect(WHStore.state(config)).to eq(WHStore::State.new(false, WHStore::Source::Environment)) # env value false
      policy.saved = false
      expect(WHStore.state(Config.from_yaml(""))).to eq(WHStore::State.new(true, WHStore::Source::Environment))
      expect(policy.reads).to eq(0)
      expect(WHStore.read_only_reason).to eq("preferences_watch_history_policy_read_only_env")
    end

    it "fails closed when the saved value can't be read or its table is missing, never the configuration" do
      allowing = Config.from_yaml(%(admins: ["#{WH_ADMIN}"])) # default: true
      policy.failing = true
      expect(WHStore.state(allowing)).to eq(WHStore::State.new(false, WHStore::Source::Unavailable))
      expect(WHStore.notice(WHStore.state(allowing))).to eq("preferences_watch_history_policy_unavailable")
      expect(Invidious::WatchHistory.removal_allowed?(member, allowing)).to eq(false)
      expect(Invidious::WatchHistory.removal_allowed?(admin, allowing)).to eq(true)

      policy.failing = false
      policy.missing = true
      expect(WHStore.state(allowing)).to eq(WHStore::State.new(false, WHStore::Source::MissingTable))
      expect(WHStore.notice(WHStore.state(allowing))).to eq("preferences_watch_history_policy_missing_table")
      expect(Invidious::WatchHistory.removal_allowed?(member, allowing)).to eq(false)
      expect(Invidious::WatchHistory.removal_allowed?(admin, allowing)).to eq(true)

      policy.missing = false # empty table: nothing saved, no notice
      expect(WHStore.state(allowing)).to eq(WHStore::State.new(true, WHStore::Source::Configuration))
      expect(WHStore.notice(WHStore.state(allowing))).to be_nil
    end

    it "is read again for each request (another process's change applies), once within a request" do
      policy.saved = true
      Invidious::Descriptions.within_request(request_context) do
        expect(WHStore.allowed?(config)).to eq(true)
        policy.saved = false                         # another process
        expect(WHStore.allowed?(config)).to eq(true) # same request: one value
        expect(Invidious::WatchHistory.removal_allowed?(member, config)).to eq(true)
      end
      expect(policy.reads).to eq(1)
      Invidious::Descriptions.within_request(request_context) do
        expect(WHStore.allowed?(config)).to eq(false) # next request, same fiber
      end
      expect(WHStore.allowed?(config)).to eq(false) # outside of a request: read each time
      expect(WHStore.allowed?(config)).to eq(false)
      expect(policy.reads).to eq(4)
    end

    it "saves the value (shared), whatever the configuration source, and applies it to the current request" do
      Invidious::Descriptions.within_request(request_context) do
        expect(WHStore.allowed?(config)).to eq(false)
        WHStore.save(true)
        expect(WHStore.allowed?(config)).to eq(true)
      end
      expect(policy.saved).to eq(true)
    end

    it "refuses to save when INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY is set, when it can't, or without the table" do
      WHStore.configure(env_override: true)
      expect { WHStore.save(true) }.to raise_error(WHStore::Error)
      WHStore.configure(env_override: false)
      policy.failing = true
      expect { WHStore.save(false) }.to raise_error(WHStore::OutcomeUnknown, "can't be saved (IO::Error), it may or may not have been saved") # no database detail
      policy.failing = false
      policy.missing = true
      expect { WHStore.save(true) }.to raise_error(WHStore::MissingTable)
      expect(policy.writes).to eq(0)
      expect(policy.saved).to be_nil
    end
  end

  describe "the administrator setting (POST /preferences, with the other preferences)" do
    # `descriptions_enabled` (the other database setting of the form), in
    # memory as well
    let(descriptions) { MemoryDescriptions.new }
    let(dir) { File.join(Dir.tempdir, "iv-wh-spec-#{Random::Secure.hex(6)}") }
    let(path) { File.join(dir, "config.yml") }
    let(statistics) { CONFIG.statistics_enabled }
    let(file_text) { "# synthetic\nhmac_key: \"synthetic\"\n" }

    before_each do
      statistics
      CONFIG.allow_clear_watch_history = true
      Invidious::Descriptions::Store.configure(env_override: false)
      Invidious::Descriptions::Store.backend = descriptions
      Dir.mkdir_p(dir)
      File.write(path, file_text, perm: 0o600)
      Invidious::AdminSettings.configure(path, inline: false, env_overrides: Set(String).new)
    end

    after_each do
      Invidious::AdminSettings.configure(nil, inline: false, env_overrides: Set(String).new)
      Invidious::Descriptions::Store.backend = nil
      CONFIG.statistics_enabled = statistics
      FileUtils.rm_rf(dir)
    end

    private def post(user : Invidious::User?, form : HTTP::Params) : WH::Result
      WH.call("POST", "/preferences?referer=%2Fpreferences", user, form: form)
    end

    # The administrator's form made by hand (valid CSRF token), with the
    # database settings rendered as *rendered* and the checkboxes *checked*
    private def hand_form(rendered : Hash(String, String), checked = [] of String, *, sid = WH_SID[WH_ADMIN], signature : String? = nil) : HTTP::Params
      form = WH.admin_form(CONFIG, sid)
      WH.policy_fields(sid, rendered, signature: signature).each { |name, value| form[name] = value }
      checked.each { |name| form[name] = "on" }
      form
    end

    private def file_identity : {String, Time, UInt64}
      info = File.info(path)
      {File.read(path), info.modification_time, info.size.to_u64}
    end

    it "refuses a baseline that isn't signed for the session (403) or isn't one of this version (409), nothing saved" do
      sid = WH_SID[WH_ADMIN]
      before = file_identity
      rendered = {WHStore::KEY => "on:"}
      [
        hand_form(rendered, signature: ""),                                                                                                         # missing
        hand_form(rendered, signature: Policies.signature(%({"x":1}), sid, HMAC_KEY)),                                                              # another baseline's
        hand_form(rendered, signature: Policies.signature(WH.policy_fields(sid, rendered)[Policies::BASELINE_FIELD], WH_SID[WH_MEMBER], HMAC_KEY)), # another session's
        hand_form(rendered, signature: Policies.signature(WH.policy_fields(sid, rendered)[Policies::BASELINE_FIELD], sid, "another-key")),          # forged
      ].each do |form|
        expect(post(admin, form).status).to eq(403)
      end
      # Signed, but not a baseline of this version
      [%({"allow_clear_watch_history":"on:"}), %({"allow_clear_watch_history":"maybe","descriptions_enabled":"locked"}), "not json"].each do |baseline|
        form = WH.admin_form(CONFIG, sid)
        form[Policies::BASELINE_FIELD] = baseline
        form[Policies::SIGNATURE_FIELD] = Policies.signature(baseline, sid, HMAC_KEY)
        expect(post(admin, form).status).to eq(409)
      end
      # Without the CSRF token of the preferences form, even with a valid baseline
      form = hand_form(rendered)
      form.delete_all(Invidious::AdminSettings::CSRF_FIELD)
      expect(post(admin, form).status).to eq(403)
      expect(policy.writes).to eq(0)
      expect(descriptions.writes).to eq(0)
      expect(file_identity).to eq(before)
    end

    it "is read-only while INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY is set (409 when a form changes it), nothing saved" do
      WHStore.configure(env_override: true)
      CONFIG.allow_clear_watch_history = false # the environment value
      expect(post(admin, hand_form({WHStore::KEY => "off:"}, [WHStore::KEY])).status).to eq(409)
      expect(post(admin, hand_form({WHStore::KEY => "on:"})).status).to eq(409)
      expect(policy.writes).to eq(0)
      expect(policy.reads).to eq(0)
    end

    it "is never reported as saved when the saved value can't be read or the table is missing (503)" do
      {:failing, :missing}.each do |broken|
        policy.failing = broken == :failing
        policy.missing = broken == :missing
        result = post(admin, hand_form({WHStore::KEY => "on:"}))
        expect(result.status).to eq(503)
        expect(result.body).not_to contain(MemoryPolicy::DETAIL)
        # Authorization first
        form = hand_form({WHStore::KEY => "on:"})
        form[Invidious::AdminSettings::CSRF_FIELD] = "not json"
        expect(post(admin, form).status).to eq(403)
      end
      expect(policy.writes).to eq(0)
    end

    it "tells the administrator to reload when a save may or may not have been applied (500), nothing else saved" do
      policy.saved = true
      policy.lost_ack = true
      before = file_identity
      form = hand_form({WHStore::KEY => "on:"}, ["statistics_enabled"])
      result = post(admin, form)
      expect(result.status).to eq(500)
      expect(result.body).to contain("may or may not have been saved")
      expect(result.body).to contain("Reload the preferences")
      expect(result.body).not_to contain(MemoryPolicy::DETAIL)
      expect(policy.saved).to eq(false)   # it was saved
      expect(file_identity).to eq(before) # the file setting wasn't
      expect(CONFIG.statistics_enabled).to eq(statistics)
    end

    it "says what was saved when the configuration file can't be written after the database (500, nothing undone)" do
      policy.saved = true
      wanted = !CONFIG.statistics_enabled
      form = hand_form({WHStore::KEY => "on:"}, wanted ? ["statistics_enabled"] : [] of String)
      form.delete_all("statistics_enabled") if !wanted
      # The file can't be replaced after the preflight passed
      Invidious::AdminSettings.before_replace = Proc(String, Nil).new { |_temp| raise File::Error.new("synthetic failure", file: path) }
      begin
        result = post(admin, form)
      ensure
        Invidious::AdminSettings.before_replace = nil
      end
      expect(result.status).to eq(500)
      expect(result.body).to contain("are in place (nothing was undone), but the other administrator settings couldn't be saved")
      expect(result.body).not_to contain("were saved")
      expect(policy.saved).to eq(false) # kept, not undone
      expect(File.read(path)).to eq(file_text)
      expect(CONFIG.statistics_enabled).to eq(!wanted)
    end

    it "says the database settings weren't saved, not the configuration file, when the database fails before writing (500)" do
      policy.saved = true
      policy.fail_reads_after = 1 # the checks read it, the save can't
      before = file_identity
      form = hand_form({WHStore::KEY => "on:"}, CONFIG.statistics_enabled ? [] of String : ["statistics_enabled"])
      form.delete_all("statistics_enabled") if CONFIG.statistics_enabled
      result = post(admin, form)
      expect(result.status).to eq(500)
      expect(result.body).to contain("couldn't be saved to the database. Nothing was changed.")
      expect(result.body).not_to contain("configuration file")
      expect(result.body).not_to contain(MemoryPolicy::DETAIL)
      expect(policy.writes).to eq(0)
      expect(policy.saved).to eq(true)
      expect(file_identity).to eq(before)
      expect(CONFIG.statistics_enabled).to eq(statistics)
    end

    it "never says nothing was changed once one database setting was written (500, may or may not)" do
      policy.saved = true
      descriptions.saved = false
      policy.fail_reads_after = 1
      # Both changed: descriptions_enabled is written first, then the other one can't be read
      result = post(admin, hand_form({WHStore::KEY => "on:", "descriptions_enabled" => "off:"}, ["descriptions_enabled"]))
      expect(result.status).to eq(500)
      expect(result.body).to contain("may or may not have been saved")
      expect(result.body).not_to contain("Nothing was changed")
      expect(result.body).not_to contain(MemoryPolicy::DETAIL)
      expect(descriptions.saved).to eq(true) # kept, not undone
      expect(policy.writes).to eq(0)
    end

    it "says the administrator settings are in place when the account's preferences then fail (500, nothing undone)" do
      detail = "spec-personal-detail"
      Invidious::Routes::PreferencesRoute.before_personal_save = Proc(Nil).new { raise IO::Error.new("synthetic failure (#{detail})") }
      begin
        policy.saved = true
        result = post(admin, hand_form({WHStore::KEY => "on:"}))
        expect(result.status).to eq(500)
        expect(result.body).to contain("The administrator settings you changed are in place (nothing was undone), but your own preferences may not have been saved.")
        expect(result.body).not_to contain(detail)
        expect(policy.saved).to eq(false)
        expect(policy.writes).to eq(1)

        # Already the wanted value (another administrator): nothing written,
        # the same truthful page (in place, not "saved")
        result = post(admin, hand_form({WHStore::KEY => "on:"}))
        expect(result.status).to eq(500)
        expect(result.body).to contain("are in place")
        expect(policy.writes).to eq(1)

        # No administrator setting changed: the error as before
        expect_raises(IO::Error) { post(admin, hand_form({WHStore::KEY => "off:"})) }
        expect_raises(IO::Error) { post(member, WH.form(locale: "en-US")) }
      ensure
        Invidious::Routes::PreferencesRoute.before_personal_save = nil
      end
    end

    it "refuses before writing anything when the configuration file can't be written (preflight)" do
      policy.saved = true
      File.chmod(dir, 0o500)
      begin
        skip "the directory stays writable (privileged process)" if File::Info.writable?(dir)
        form = hand_form({WHStore::KEY => "on:"}, CONFIG.statistics_enabled ? [] of String : ["statistics_enabled"])
        form.delete_all("statistics_enabled") if CONFIG.statistics_enabled
        expect(post(admin, form).status).to eq(500)
      ensure
        File.chmod(dir, 0o700)
      end
      expect(policy.writes).to eq(0)
      expect(policy.saved).to eq(true)
    end

    it "isn't one of the settings written to the configuration file" do
      expect(Invidious::AdminSettings::TOP_KEYS).not_to contain("allow_clear_watch_history")
      expect(Invidious::AdminSettings.baseline(CONFIG)).not_to contain("allow_clear_watch_history")
      expect(Invidious::AdminSettings.env_overrides_from({WHStore::ENV_KEY => "false"})).to be_empty
    end

    describe "with the preferences page" do
      it "is a compact checkbox of the main form, shown to the administrators only, no button or form of its own" do
        anonymous = WH.call("GET", "/preferences").body
        expect(anonymous).not_to contain(%(id="allow_clear_watch_history"))
        expect(anonymous).not_to contain(Policies::BASELINE_FIELD)
        skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
        WH.seed(WH_ADMIN)
        WH.seed(WH_MEMBER)
        page = WH.call("GET", "/preferences", admin)
        expect(page.status).to eq(200)
        expect(page.body).to contain(%(<input name="allow_clear_watch_history" id="allow_clear_watch_history" type="checkbox" checked>))
        expect(page.body).to contain(%(<input name="descriptions_enabled" id="descriptions_enabled" type="checkbox" checked>))
        expect(page.body).not_to contain("admin_policies_status") # nothing locked: no status
        document = XML.parse_html(page.body)
        main = document.xpath_node(%q(//form[starts-with(@action, "/preferences")])).not_nil!
        # One button: "Save preferences"; no control belongs to another form
        expect(main.xpath_nodes(%q(.//button | .//input[@type="submit"])).map(&.content.strip)).to eq(["Save preferences"])
        expect(document.xpath_nodes("//*[@form]").size).to eq(0)
        expect(page.body).not_to contain("watch_history_policy")
        expect(page.body).not_to contain("descriptions_policy")
        expect(page.body).not_to contain("/preferences/watch_history")
        # No description next to the checkbox (as "Search enabled:")
        group = main.xpath_node(%q(.//input[@id="allow_clear_watch_history"]/..)).not_nil!
        expect(group.children.select(&.element?).map(&.name)).to eq(["label", "input"])
        group = main.xpath_node(%q(.//input[@id="descriptions_enabled"]/..)).not_nil!
        expect(group.children.select(&.element?).map(&.name)).to eq(["label", "input"])
        action, fields = WH.page_form
        expect(action).to eq("/preferences?referer=%2Ffeed%2Fhistory")
        expect(fields[WHStore::KEY]?).to eq("on")
        expect(JSON.parse(fields[Policies::BASELINE_FIELD]).as_h.keys.sort).to eq(Policies::FIELDS.to_a.sort)
        expect(fields[Policies::SIGNATURE_FIELD]).to eq(Policies.signature(fields[Policies::BASELINE_FIELD], WH_SID[WH_ADMIN], HMAC_KEY))

        policy.saved = false # e.g. by another process
        expect(WH.policy_checkbox).to eq("unchecked")

        member_page = WH.call("GET", "/preferences", member)
        expect(member_page.status).to eq(200)
        expect(member_page.body).not_to contain(%(id="allow_clear_watch_history"))
        expect(member_page.body).not_to contain(Policies::BASELINE_FIELD)
      end

      it "is saved by \"Save preferences\" as a browser posts it, both ways, the configuration file untouched" do
        skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
        WH.seed(WH_ADMIN)
        WH.seed(WH_MEMBER)
        before = file_identity

        expect(WH.save_policy(false).not_nil!.status).to eq(302)
        expect(policy.saved).to eq(false)
        expect(WH.policy_checkbox).to eq("unchecked")
        expect(WH.call("DELETE", "/api/v1/auth/history", member).status).to eq(403)
        expect(file_identity).to eq(before) # a database setting only: the file isn't rewritten

        expect(WH.save_policy(true).not_nil!.status).to eq(302)
        expect(policy.saved).to eq(true)
        expect(WH.call("GET", "/clear_watch_history", member).status).to eq(200)
        expect(policy.writes).to eq(2)
        expect(descriptions.writes).to eq(0) # its checkbox wasn't changed
        expect(file_identity).to eq(before)
      end

      it "writes nothing (no row) when the checkbox is unchanged, while the other settings are saved" do
        skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
        WH.seed(WH_ADMIN)
        action, form = WH.page_form
        form.delete_all("statistics_enabled")
        form["statistics_enabled"] = "on" if !CONFIG.statistics_enabled
        expect(WH.call("POST", action, admin, form: form).status).to eq(302)
        expect(policy.writes).to eq(0)
        expect(policy.saved).to be_nil
        expect(descriptions.writes).to eq(0)
        expect(File.read(path)).to contain("statistics_enabled: #{!statistics}")

        # The same form again: nothing to write anywhere
        identity = file_identity
        expect(WH.call("POST", action, admin, form: form).status).to eq(302)
        expect(file_identity).to eq(identity)
        expect(policy.writes).to eq(0)
      end

      it "doesn't revert a change saved after the page was rendered when its checkbox is unchanged" do
        skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
        WH.seed(WH_ADMIN)
        action, form = WH.page_form # rendered checked
        policy.saved = false        # another administrator, meanwhile
        form.delete_all("statistics_enabled")
        form["statistics_enabled"] = "on" if !CONFIG.statistics_enabled
        expect(WH.call("POST", action, admin, form: form).status).to eq(302)
        expect(policy.saved).to eq(false)
        expect(policy.writes).to eq(0)
      end

      it "ignores the checkboxes of an older form (no baseline) and of other accounts; their other settings are saved" do
        skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
        WH.seed(WH_ADMIN)
        WH.seed(WH_MEMBER)
        policy.saved = true
        descriptions.saved = true
        # An older form: the checkboxes belonged to other forms (absent), or forged
        {nil, "on"}.each do |forged|
          form = WH.admin_form(CONFIG, WH_SID[WH_ADMIN], changes: {WHStore::KEY => forged, "descriptions_enabled" => forged, "statistics_enabled" => "on"})
          expect(post(admin, form).status).to eq(302)
        end
        expect(CONFIG.statistics_enabled).to eq(true)
        expect(File.read(path)).to eq(file_text + "statistics_enabled: true\n")
        # Another account, with a baseline signed for its own session
        form = WH.admin_form(CONFIG, WH_SID[WH_MEMBER], changes: {WHStore::KEY => nil})
        WH.policy_fields(WH_SID[WH_MEMBER], {WHStore::KEY => "on:"}).each { |name, value| form[name] = value }
        expect(post(member, form).status).to eq(302)
        expect(post(nil, form).status).to eq(302)
        expect(policy.saved).to eq(true)
        expect(descriptions.saved).to eq(true)
        expect(policy.writes + descriptions.writes).to eq(0)
      end

      it "leaves a read-only or unavailable setting as it is (disabled checkbox) and saves the rest" do
        skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
        WH.seed(WH_ADMIN)
        policy.saved = false
        WHStore.configure(env_override: true) # the environment value: true (CONFIG)
        expect(WH.policy_checkbox).to eq("checked read-only")
        expect(WH.save_policy(false)).to be_nil # nothing to change
        action, form = WH.page_form
        expect(form.has_key?(WHStore::KEY)).to eq(false) # disabled: not posted
        expect(JSON.parse(form[Policies::BASELINE_FIELD])[WHStore::KEY]).to eq("locked")
        form["statistics_enabled"] = "on"
        expect(WH.call("POST", action, admin, form: form).status).to eq(302)
        expect(policy.reads).to eq(0)
        expect(policy.writes).to eq(0)

        WHStore.configure(env_override: false)
        policy.missing = true
        expect(WH.policy_checkbox).to eq("unchecked notice")
        page = WH.call("GET", "/preferences", admin).body
        expect(page).to contain("config/sql/watch_history_setting.sql") # in the checkbox's title
        expect(page).not_to contain(%(class="preference-description" id="allow_clear_watch_history))
        # And in the status of the page that the disabled checkbox refers to,
        # its row unchanged (label, checkbox)
        document = XML.parse_html(page)
        status = document.xpath_node(%q(//*[@id="admin_policies_status"][@role="status"])).not_nil!
        expect(status.xpath_node(%q(.//*[@id="allow_clear_watch_history_status"])).not_nil!.content).to contain("config/sql/watch_history_setting.sql")
        expect(status.xpath_node(%q(.//*[@id="descriptions_enabled_status"]))).to be_nil
        checkbox = document.xpath_node(%q(//input[@id="allow_clear_watch_history"])).not_nil!
        expect(checkbox["aria-describedby"]).to eq("allow_clear_watch_history_status")
        expect(checkbox.parent.not_nil!.children.select(&.element?).map(&.name)).to eq(["label", "input"])
        action, form = WH.page_form
        form.delete_all("statistics_enabled")
        expect(WH.call("POST", action, admin, form: form).status).to eq(302) # the rest is saved
        expect(File.read(path)).to contain("statistics_enabled: false")

        policy.missing = false
        policy.failing = true
        expect(WH.policy_checkbox).to eq("unchecked notice")
        expect(WH.call("GET", "/preferences", admin).body).not_to contain(MemoryPolicy::DETAIL)
        expect(policy.writes).to eq(0)
      end
    end
  end

  describe "an interrupted import (409 page of /data_control)" do
    it "shows the playlist title from the upload as text, never as markup" do
      title = %(<img src=x onerror="alert(1)"> & 'list')
      context = HTTP::Server::Context.new(HTTP::Request.new("POST", "/data_control"), HTTP::Server::Response.new(IO::Memory.new))
      context.set "preferences", Preferences.from_json("{}")
      page = Invidious::Routes::PreferencesRoute.import_interrupted(context, ImportInterruptedException.new(title))
      expect(context.response.status_code).to eq(409)
      expect(page).not_to contain("<img")
      expect(page).to contain(%(The playlist "#{HTML.escape(title)}" was deleted while it was being imported))
      expect(page).to contain("the other data it had already imported is kept")
      # The API gets the plain text (JSON)
      expect(ImportInterruptedException.new(title).message).to contain(%(The playlist "#{title}" was deleted))
    end
  end

  describe "anonymous requests" do
    it "are not authenticated: redirected or refused, never anything cleared" do
      CONFIG.allow_clear_watch_history = false
      expect(WH.call("GET", "/clear_watch_history").status).to eq(302)
      expect(WH.call("POST", "/clear_watch_history").status).to eq(302)
      expect(WH.call("POST", "/watch_ajax?action=mark_unwatched&id=seedvideo01&redirect=false").status).to eq(403)
    end
  end

  describe "with a disposable database" do
    it "renders the administrator controls and their baseline from one snapshot, a save applied during rendering" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      pages = CONFIG.pages_enabled
      rendered = ::Channel(String).new(1)
      begin
        PG_DB.using_connection do |lock|
          # The page's playlist query waits while another administrator's
          # save is applied
          lock.exec("BEGIN")
          lock.exec("LOCK TABLE playlists IN ACCESS EXCLUSIVE MODE")
          spawn do
            rendered.send(WH.call("GET", "/preferences", WH.user(WH_ADMIN)).body)
          rescue ex
            rendered.send("error #{ex.class}")
          end
          waiting = false
          100.times do
            sleep 50.milliseconds
            waiting = PG_DB.query_one(<<-SQL, as: Int64) > 0
              SELECT count(*) FROM pg_stat_activity
              WHERE datname = current_database() AND wait_event_type = 'Lock' AND query LIKE '%playlists%'
              SQL
            break if waiting
          end
          expect(waiting).to eq(true)
          CONFIG.pages_enabled = PagesEnabled.new(popular: !pages.popular, trending: !pages.trending,
            search: !pages.search, popular_present: true)
          lock.exec("COMMIT")
        end
        page = select
        when body = rendered.receive then body
        when timeout(30.seconds) then "timeout"
        end
        raw = page.match(/name="#{Invidious::AdminSettings::BASELINE_FIELD}" value="([^"]*)"/).not_nil![1]
        baseline = JSON.parse(HTML.unescape(raw)).as_h
        {"popular", "trending", "search"}.each do |name|
          checked = page.match(/<input name="#{name}_enabled"[^>]*>/).not_nil![0].includes?("checked")
          expect(checked.to_s).to eq(baseline["pages_enabled.#{name}"].as_s), name
        end
      ensure
        CONFIG.pages_enabled = pages
      end
    end

    it "lets every account clear and remove while enabled (default), CSRF still required" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      CONFIG.allow_clear_watch_history = true

      user = WH.seed(WH_MEMBER)
      forged = WH.call("POST", "/clear_watch_history", user, form: WH.form(csrf_token: WH.token("another-session", ":clear_watch_history")))
      expect(forged.status).to eq(400)
      expect(WH.watched(WH_MEMBER)).to eq(SEED)

      token = WH.token(WH_SID[WH_MEMBER], ":watch_ajax")
      expect(WH.call("POST", "/watch_ajax?action=mark_unwatched&id=seedvideo01&redirect=false", user, form: WH.form(csrf_token: token)).status).to eq(200)
      expect(WH.watched(WH_MEMBER)).to eq(["seedvideo00", "seedvideo02"])
      expect(WH.call("DELETE", "/api/v1/auth/history/seedvideo02", user).status).to eq(204)
      expect(WH.watched(WH_MEMBER)).to eq(["seedvideo00"])

      cleared = WH.call("POST", "/clear_watch_history", user, form: WH.form(csrf_token: WH.token(WH_SID[WH_MEMBER], ":clear_watch_history")))
      expect(cleared.status).to eq(302)
      expect(WH.watched(WH_MEMBER)).to be_empty

      WH.seed(WH_MEMBER)
      expect(WH.call("DELETE", "/api/v1/auth/history", user).status).to eq(204)
      expect(WH.watched(WH_MEMBER)).to be_empty
    end

    it "keeps the history of an account that isn't an administrator while disabled, recording still works" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      CONFIG.allow_clear_watch_history = false
      user = WH.seed(WH_MEMBER)
      token = WH.token(WH_SID[WH_MEMBER], ":watch_ajax")

      expect(WH.call("POST", "/clear_watch_history", user, form: WH.form(csrf_token: WH.token(WH_SID[WH_MEMBER], ":clear_watch_history"))).status).to eq(403)
      expect(WH.call("POST", "/watch_ajax?action=mark_unwatched&id=seedvideo01&redirect=false", user, form: WH.form(csrf_token: token)).status).to eq(403)
      expect(WH.call("DELETE", "/api/v1/auth/history/seedvideo01", user).status).to eq(403)
      expect(WH.call("DELETE", "/api/v1/auth/history", user).status).to eq(403)
      expect(WH.watched(WH_MEMBER)).to eq(SEED)

      # Recording is unchanged (a video watched again moves to the end)
      expect(WH.call("POST", "/watch_ajax?action=mark_watched&id=newvideo001&redirect=false", user, form: WH.form(csrf_token: token)).status).to eq(200)
      expect(WH.call("POST", "/api/v1/auth/history/seedvideo00", user).status).to eq(204)
      expect(WH.watched(WH_MEMBER)).to eq(["seedvideo01", "seedvideo02", "newvideo001", "seedvideo00"])
    end

    it "keeps the history while the saved value can't be read; recording, imports and the administrators unchanged" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      CONFIG.allow_clear_watch_history = true
      policy.failing = true
      user = WH.seed(WH_MEMBER)
      expect(removals(user)).to eq([503, 503, 503, 503, 503, 503])
      expect(WH.watched(WH_MEMBER)).to eq(SEED)

      token = WH.token(WH_SID[WH_MEMBER], ":watch_ajax")
      expect(WH.call("POST", "/watch_ajax?action=mark_watched&id=newvideo001&redirect=false", user, form: WH.form(csrf_token: token)).status).to eq(200)
      body = {watch_history: ["imported001"]}.to_json
      expect(WH.call("POST", "/api/v1/auth/import/invidious", user, body: body, content_type: "application/json").status).to eq(204)
      expect(WH.watched(WH_MEMBER)).to eq(SEED + ["newvideo001", "imported001"])

      parent = WH.seed(WH_ADMIN)
      expect(WH.call("DELETE", "/api/v1/auth/history/seedvideo01", parent).status).to eq(204)
      expect(WH.watched(WH_ADMIN)).to eq(["seedvideo00", "seedvideo02"])
      expect(policy.reads).to eq(6) # the six refusals only
    end

    it "lets the administrators clear and remove their own history while disabled (CSRF still required)" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      CONFIG.allow_clear_watch_history = false
      user = WH.seed(WH_ADMIN)

      forged = WH.call("POST", "/clear_watch_history", user, form: WH.form(csrf_token: WH.token(WH_SID[WH_MEMBER], ":clear_watch_history")))
      expect(forged.status).to eq(400)
      expect(WH.watched(WH_ADMIN)).to eq(SEED)

      expect(WH.call("GET", "/clear_watch_history", user).status).to eq(200)
      expect(WH.call("DELETE", "/api/v1/auth/history/seedvideo01", user).status).to eq(204)
      expect(WH.watched(WH_ADMIN)).to eq(["seedvideo00", "seedvideo02"])
      expect(WH.call("POST", "/clear_watch_history", user, form: WH.form(csrf_token: WH.token(WH_SID[WH_ADMIN], ":clear_watch_history"))).status).to eq(302)
      expect(WH.watched(WH_ADMIN)).to be_empty
    end

    it "never lets an import drop a video recorded meanwhile (web and API), while disabled" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      CONFIG.allow_clear_watch_history = false
      stale = WH.seed(WH_MEMBER, [] of String) # loaded before the video below was recorded
      PG_DB.exec("UPDATE users SET watched = $1 WHERE email = $2", ["recorded001"], WH_MEMBER)

      body = {watch_history: ["imported001"]}.to_json
      api = WH.call("POST", "/api/v1/auth/import/invidious", stale, body: body, content_type: "application/json")
      expect(api.status).to eq(204)
      expect(WH.watched(WH_MEMBER)).to eq(["recorded001", "imported001"])

      PG_DB.exec("UPDATE users SET watched = $1 WHERE email = $2", ["recorded001", "imported001", "recorded002"], WH_MEMBER)
      multipart, type = WH.multipart("import_invidious", "export.json", "application/json", {watch_history: ["imported002"]}.to_json)
      web = WH.call("POST", "/data_control?referer=%2Fdata_control", stale, body: multipart, content_type: type)
      expect(web.status).to eq(302)
      expect(WH.watched(WH_MEMBER)).to eq(["recorded001", "imported001", "recorded002", "imported002"])

      youtube = [{titleUrl: "https://www.youtube.com/watch?v=imported003"}].to_json
      multipart, type = WH.multipart("import_youtube_wh", "watch-history.json", "application/json", youtube)
      expect(WH.call("POST", "/data_control", stale, body: multipart, content_type: type).status).to eq(302)
      expect(WH.watched(WH_MEMBER)).to eq(["recorded001", "imported001", "recorded002", "imported002", "imported003"])
      expect(policy.reads).to eq(0) # imports don't depend on the setting
    end

    it "keeps the history when the account turns recording off" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      CONFIG.allow_clear_watch_history = false
      user = WH.seed(WH_MEMBER)
      result = WH.call("POST", "/preferences?referer=%2Ffeed%2Fhistory", user, form: WH.form(locale: "en-US")) # watch_history off
      expect(result.status).to eq(302)
      expect(PG_DB.query_one("SELECT preferences FROM users WHERE email = $1", WH_MEMBER, as: String)).to contain(%("watch_history":false))
      expect(WH.watched(WH_MEMBER)).to eq(SEED)
    end
  end

  # A real PostgreSQL database: one new, verified fixture database per
  # example (`DisposablePg`, IV_DESCRIPTIONS_SPEC_PG). Skipped otherwise.
  describe "in the database (table watch_history_setting)" do
    private def migration_versions(db : DB::Database) : Array(Int64)
      db.query_all("SELECT version FROM public.invidious_migrations ORDER BY version", as: Int64)
    end

    it "creates the table additively, startup SQL (check_tables, docker init) then migrations, idempotent" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      WH.fresh([] of String) do |db, _|
        backend = WHStore::DatabaseBackend.new(db)
        # No table yet: not the same as nothing saved (fails closed)
        expect { backend.read }.to raise_error(WHStore::MissingTable)
        expect { backend.write(true) }.to raise_error(WHStore::MissingTable)
        WHStore.backend = backend
        expect(WHStore.state(Config.from_yaml(""))).to eq(WHStore::State.new(false, WHStore::Source::MissingTable))

        2.times { db.using_connection { |conn| conn.as(PG::Connection).exec_all(WH.startup_sql("watch_history_setting")) } }
        expect(backend.read).to be_nil # no row
        expect(WHStore.state(Config.from_yaml(""))).to eq(WHStore::State.new(true, WHStore::Source::Configuration))
        backend.write(false)
        2.times { Invidious::Database::Migrator.new(db).migrate }
        expect(migration_versions(db)).to eq((1_i64..12_i64).to_a) # each once
        2.times { db.using_connection { |conn| conn.as(PG::Connection).exec_all(WH.startup_sql("watch_history_setting")) } }
        expect(backend.read).to eq(false) # the saved value is kept
        backend.write(true)
        expect(backend.read).to eq(true)
        expect(db.query_one("SELECT count(*) FROM public.watch_history_setting", as: Int64)).to eq(1)
        expect { db.exec("INSERT INTO public.watch_history_setting (id, allow_clear) VALUES (false, true)") }.to raise_error(PQ::PQError)
      end
    end

    it "creates the table additively, migrations then startup SQL, idempotent" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      WH.fresh([] of String) do |db, _|
        backend = WHStore::DatabaseBackend.new(db)
        2.times { Invidious::Database::Migrator.new(db).migrate }
        expect(migration_versions(db)).to eq((1_i64..12_i64).to_a) # each once
        expect(backend.read).to be_nil
        backend.write(false)
        2.times { db.using_connection { |conn| conn.as(PG::Connection).exec_all(WH.startup_sql("watch_history_setting")) } }
        expect(backend.read).to eq(false)
        # The descriptions setting has its own table and row
        expect(db.query_one("SELECT count(*) FROM public.descriptions_setting", as: Int64)).to eq(0)
      end
    end

    it "fails closed on a database error other than a missing table" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      WH.fresh([] of String) do |db, _|
        db.exec("CREATE TABLE public.watch_history_setting (id boolean PRIMARY KEY, allow_clear text NOT NULL)")
        db.exec("INSERT INTO public.watch_history_setting VALUES (true, 'not a boolean')")
        WHStore.backend = WHStore::DatabaseBackend.new(db)
        expect(WHStore.state(Config.from_yaml(""))).to eq(WHStore::State.new(false, WHStore::Source::Unavailable))
        expect(Invidious::WatchHistory.refusal(member).try(&.status)).to eq(503)
        expect(Invidious::WatchHistory.refusal(admin)).to be_nil
      end
    end
  end

  # The standard docker-compose.yml: an inline configuration
  # (INVIDIOUS_CONFIG, no file to write) and one database for every
  # container. Each worker is another process (see the worker above).
  describe "with independent processes and an inline configuration (standard docker-compose.yml)" do
    # Started with its own environment only (`clear_env`), *env* added.
    # Waits for it to be ready (`Config.load` may print warnings first).
    private def worker(url : String, config_text : String, env = {} of String => String) : Process
      process = Process.new(Process.executable_path.not_nil!,
        env: {"IV_WATCH_HISTORY_SPEC_WORKER_DB" => url, "INVIDIOUS_CONFIG" => config_text}.merge(env),
        clear_env: true, input: :pipe, output: :pipe, error: :inherit)
      begin
        20.times do
          line = process.output.gets
          raise "the worker stopped before it was ready" if line.nil?
          return process if line == "ready"
        end
        raise "the worker wasn't ready"
      rescue ex
        stop(process)
        raise ex
      end
    end

    # A synthetic inline configuration (no file); its database URL is
    # never used (the worker uses its fixture database)
    private def inline(extra = "") : String
      %(hmac_key: "synthetic"\ndatabase_url: postgres://unused.invalid/unused\nadmins: ["Parent@Spec.Invalid"]\n#{extra})
    end

    private def say(process : Process, line : String) : String
      process.input.puts line
      process.input.flush
      process.output.gets.not_nil!
    end

    private def stop(process : Process)
      process.input.close rescue nil
      process.terminate rescue nil unless process.terminated?
      process.wait
    end

    # A fixture database with *tables* and the two synthetic accounts
    private def compose(tables = WH_TABLES, & : DB::Database, String ->)
      WH.fresh(tables) do |db, url|
        WH.seed(WH_ADMIN, db: db)
        WH.seed(WH_MEMBER, db: db)
        yield db, url
      end
    end

    private def saved(db : DB::Database) : Array(Bool)
      db.query_all("SELECT allow_clear FROM public.watch_history_setting", as: Bool)
    end

    it "applies an administrator's save to every process on its next request" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      compose do |db, url|
        # Each started worker is stopped, even when the next one can't start
        workers = [] of Process
        begin
          workers << worker(url, inline)
          workers << worker(url, inline)
          first, second = workers
          # Nothing saved: the default (true), in both
          expect(say(first, "checkbox")).to eq("checked")
          expect(say(second, "offers member")).to eq("true")
          expect(say(second, "privacy")).to eq("true")

          expect(say(first, "policy off")).to eq("302")
          # The next request of the other process
          expect(say(second, "offers member")).to eq("false")
          expect(say(second, "confirm member")).to eq("403")
          expect(say(second, "unwatch member seedvideo01")).to eq("403")
          expect(say(second, "clear member")).to eq("403")
          expect(say(first, "clear member")).to eq("403")
          expect(WH.watched(WH_MEMBER, db)).to eq(SEED)
          expect(say(second, "checkbox")).to eq("unchecked")
          expect(say(second, "privacy")).to eq("false")
          # Recording is unchanged, administrators are exempt for their own history
          expect(say(second, "record member newvideo001")).to eq("200")
          expect(say(second, "clear admin")).to eq("204")
          expect(WH.watched(WH_ADMIN, db)).to be_empty
          expect(WH.watched(WH_MEMBER, db)).to eq(SEED + ["newvideo001"])

          # Turned back on from the other process
          expect(say(second, "policy on")).to eq("302")
          expect(say(first, "offers member")).to eq("true")
          expect(say(first, "unwatch member seedvideo01")).to eq("200")
          expect(WH.watched(WH_MEMBER, db)).to eq(["seedvideo00", "seedvideo02", "newvideo001"])
          expect(saved(db)).to eq([true])
        ensure
          workers.each { |process| stop(process) }
        end
        expect(Dir.glob(File.join(Dir.current, "config", "*.yml.*.tmp"))).to be_empty # nothing written to a configuration
      end
    end

    it "keeps an administrator's save across a restart, over the inline configuration" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      compose do |db, url|
        process = worker(url, inline)
        begin
          expect(say(process, "policy off")).to eq("302")
          expect(say(process, "clear member")).to eq("403")
        ensure
          stop(process)
        end

        # Restart, with a configuration that says true: the saved value wins
        restarted = worker(url, inline("allow_clear_watch_history: true\n"))
        begin
          expect(say(restarted, "checkbox")).to eq("unchecked")
          expect(say(restarted, "clear member")).to eq("403")
          expect(WH.watched(WH_MEMBER, db)).to eq(SEED)
          expect(say(restarted, "policy on")).to eq("302")
          expect(say(restarted, "unwatch member seedvideo01")).to eq("200")
          expect(WH.watched(WH_MEMBER, db)).to eq(["seedvideo00", "seedvideo02"])
        ensure
          stop(restarted)
        end

        # Restart, with a configuration that says false: the saved true wins
        restarted = worker(url, inline("allow_clear_watch_history: false\n"))
        begin
          expect(say(restarted, "checkbox")).to eq("checked")
          expect(say(restarted, "clear member")).to eq("204")
        ensure
          stop(restarted)
        end
      end
    end

    it "uses the inline configuration value only while nothing is saved" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      compose do |db, url|
        process = worker(url, inline("allow_clear_watch_history: false\n"))
        begin
          expect(say(process, "checkbox")).to eq("unchecked")
          expect(say(process, "clear member")).to eq("403")
          expect(saved(db)).to be_empty
          # Saving the page with the checkbox unchanged inserts nothing
          expect(say(process, "policy off")).to eq("302")
          expect(saved(db)).to be_empty
          # A change is saved, and then wins over the configuration
          expect(say(process, "policy on")).to eq("302")
          expect(saved(db)).to eq([true])
          expect(say(process, "policy off")).to eq("302")
          expect(saved(db)).to eq([false])
          expect(say(process, "checkbox")).to eq("unchecked")
        ensure
          stop(process)
        end
      end
    end

    it "lets INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY win over the saved value and the configuration, read-only" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      compose do |db, url|
        process = worker(url, inline)
        begin
          expect(say(process, "policy off")).to eq("302")
        ensure
          stop(process)
        end

        # true (parsed by `Config.load`) over the saved false and a configuration that says false
        allowed = worker(url, inline("allow_clear_watch_history: false\n"), {WHStore::ENV_KEY => "true"})
        begin
          expect(say(allowed, "checkbox")).to eq("checked read-only")
          expect(say(allowed, "offers member")).to eq("true")
          expect(say(allowed, "unwatch member seedvideo01")).to eq("200")
          expect(say(allowed, "policy off")).to eq("locked") # the page's checkbox is disabled
          expect(say(allowed, "force off")).to eq("409")     # a forged one is refused, even for the saved value
          expect(say(allowed, "force on")).to eq("409")
        ensure
          stop(allowed)
        end
        expect(saved(db)).to eq([false]) # the saved value is neither used nor changed

        # Without the variable again: the saved value
        process = worker(url, inline)
        begin
          expect(say(process, "clear member")).to eq("403")
          expect(say(process, "policy on")).to eq("302")
        ensure
          stop(process)
        end

        # false over the saved true and a configuration that says true
        refused = worker(url, inline("allow_clear_watch_history: true\n"), {WHStore::ENV_KEY => "false"})
        begin
          expect(say(refused, "checkbox")).to eq("unchecked read-only")
          expect(say(refused, "clear member")).to eq("403")
          expect(say(refused, "force on")).to eq("409")
          expect(say(refused, "clear admin")).to eq("204") # administrators are exempt
        ensure
          stop(refused)
        end
        expect(saved(db)).to eq([true])
        expect(WH.watched(WH_MEMBER, db)).to eq(["seedvideo00", "seedvideo02"])
      end
    end

    it "fails closed without the table (upgraded instance, check_tables off) until it is created, administrators exempt" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      compose(WH_TABLES_BEFORE) do |db, url|
        process = worker(url, inline("allow_clear_watch_history: true\n"))
        begin
          expect(say(process, "offers member")).to eq("false")
          expect(say(process, "privacy")).to eq("false")
          expect(say(process, "confirm member")).to eq("503")
          expect(say(process, "unwatch member seedvideo01")).to eq("503")
          refusal = say(process, "error member")
          expect(refusal).to start_with("503 ")
          expect(JSON.parse(refusal.lchop("503 "))["error"].as_s).to eq(Invidious::WatchHistory::UNAVAILABLE_MESSAGE)
          # A safe error: nothing of the database error
          expect(refusal).not_to match(/relation|42P01|PQ::|watch_history_setting|Backtrace/i)
          expect(WH.watched(WH_MEMBER, db)).to eq(SEED)
          # Recording is unchanged
          expect(say(process, "record member newvideo001")).to eq("200")
          expect(WH.watched(WH_MEMBER, db)).to eq(SEED + ["newvideo001"])

          # The administrators are told why, can't save, and keep their own history routes
          expect(say(process, "checkbox")).to eq("unchecked notice")
          expect(say(process, "policy on")).to eq("locked") # disabled checkbox
          expect(say(process, "force on")).to eq("503")     # a form made by hand is refused
          expect(say(process, "force off")).to eq("503")
          expect(say(process, "clear admin")).to eq("204")
          expect(WH.watched(WH_ADMIN, db)).to be_empty

          # Recovery: the table is created (what check_tables does at
          # startup), nothing else: it applies on the next request
          expect(say(process, "check_table")).to eq("created")
          expect(say(process, "checkbox")).to eq("checked") # nothing saved: the configuration
          expect(say(process, "unwatch member seedvideo01")).to eq("200")
          expect(say(process, "policy off")).to eq("302")
          expect(say(process, "clear member")).to eq("403")
          expect(say(process, "check_table")).to eq("created") # again: the saved value is kept
          expect(saved(db)).to eq([false])
          expect(WH.watched(WH_MEMBER, db)).to eq(["seedvideo00", "seedvideo02", "newvideo001"])
        ensure
          stop(process)
        end
      end
    end

    # Every table `Database.check_integrity` checks, but the setting's own
    # (and annotations, only checked with `cache_annotations`)
    private STARTUP_TABLES = ["channels", "channel_videos", "playlists", "playlist_videos", "nonces",
                              "session_ids", "users", "videos", "descriptions_setting"]
    private STARTUP_CONFIG = "check_tables: true\ncache_annotations: false\n"

    it "is created by the startup check (check_tables: true, cache_annotations: false)" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      WH.fresh(STARTUP_TABLES) do |db, url|
        process = worker(url, inline(STARTUP_CONFIG))
        begin
          expect(say(process, "check_integrity")).to eq("watch_history_setting no-annotations")
          expect(say(process, "check_integrity")).to eq("watch_history_setting no-annotations") # again
        ensure
          stop(process)
        end
        expect(saved(db)).to be_empty # created, nothing saved
      end
    end

    it "keeps starting when another process creates the table during its startup check" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      WH.fresh(STARTUP_TABLES) do |db, url|
        WH.seed(WH_ADMIN, db: db)
        process = worker(url, inline(STARTUP_CONFIG))
        begin
          DB.open(url) do |other|
            other.using_connection do |conn|
              # The other process: its creation isn't committed yet
              conn.exec("BEGIN")
              conn.as(PG::Connection).exec_all(WH.startup_sql("watch_history_setting"))

              process.input.puts "check_integrity"
              process.input.flush
              # This process doesn't see the table and creates it too: its
              # creation waits for the other one's
              waiting = false
              100.times do
                waiting = db.query_one(<<-SQL, as: Int64) > 0
                  SELECT count(*) FROM pg_stat_activity
                  WHERE datname = current_database() AND wait_event_type = 'Lock' AND query LIKE '%watch_history_setting%'
                  SQL
                break if waiting
                sleep 50.milliseconds
              end
              expect(waiting).to eq(true)
              conn.exec("COMMIT")
            end
          end
          expect(process.output.gets).to eq("watch_history_setting no-annotations")
          expect(say(process, "checkbox")).to eq("checked") # still serving
        ensure
          stop(process)
        end
        expect(saved(db)).to be_empty
      end
    end

    it "doesn't need the table while INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY decides (explicit override), both ways" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      compose(WH_TABLES_BEFORE) do |db, url|
        allowed = worker(url, inline, {WHStore::ENV_KEY => "true"})
        begin
          expect(say(allowed, "checkbox")).to eq("checked read-only") # no notice: nothing is read
          expect(say(allowed, "offers member")).to eq("true")
          expect(say(allowed, "unwatch member seedvideo01")).to eq("200")
          expect(say(allowed, "force off")).to eq("409")
        ensure
          stop(allowed)
        end
        refused = worker(url, inline, {WHStore::ENV_KEY => "false"})
        begin
          expect(say(refused, "checkbox")).to eq("unchecked read-only")
          expect(say(refused, "clear member")).to eq("403") # refused by the setting, not unavailable
          expect(say(refused, "clear admin")).to eq("204")
        ensure
          stop(refused)
        end
        expect(WH.watched(WH_MEMBER, db)).to eq(["seedvideo00", "seedvideo02"])
        expect(db.query_one("SELECT to_regclass('public.watch_history_setting') IS NULL", as: Bool)).to eq(true)
      end
    end

    it "saves both database settings with \"Save preferences\" in one transaction, refuses a stale form, writes nothing unchanged" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      compose do |db, url|
        workers = [] of Process
        begin
          workers << worker(url, inline)
          workers << worker(url, inline)
          first, second = workers
          version = ->(table : String) { db.query_one?("SELECT xmin::text FROM public.#{table}", as: String) }

          # A page opened, then another administrator saves meanwhile
          expect(say(first, "hold")).to eq("held") # both rendered checked, nothing saved
          expect(say(second, "policy off")).to eq("302")
          expect(say(second, "policy on")).to eq("302") # back to the value the first page shows
          # The first page's change is stale: refused, nothing written
          wh = version.call("watch_history_setting")
          expect(say(first, "submit off off")).to eq("409")
          expect(saved(db)).to eq([true])
          expect(version.call("watch_history_setting")).to eq(wh)
          expect(version.call("descriptions_setting")).to be_nil # no row inserted
          # Its unchanged checkboxes don't conflict, and write nothing
          expect(say(first, "submit keep keep")).to eq("302")
          expect(version.call("watch_history_setting")).to eq(wh)
          expect(version.call("descriptions_setting")).to be_nil

          # A fresh page: both changed, saved together (one transaction)
          expect(say(first, "hold")).to eq("held")
          expect(say(first, "submit off off")).to eq("302")
          expect(saved(db)).to eq([false])
          expect(db.query_all("SELECT enabled FROM public.descriptions_setting", as: Bool)).to eq([false])
          expect(version.call("descriptions_setting")).to eq(version.call("watch_history_setting"))
          # Applied by the other process on its next request
          expect(say(second, "checkbox")).to eq("unchecked")
          expect(say(second, "dcheckbox")).to eq("unchecked")
          expect(say(second, "clear member")).to eq("403")

          # The same page saved again (no change): nothing written
          before = {version.call("descriptions_setting"), version.call("watch_history_setting")}
          expect(say(first, "hold")).to eq("held")
          expect(say(first, "submit keep keep")).to eq("302")
          expect({version.call("descriptions_setting"), version.call("watch_history_setting")}).to eq(before)

          # One setting changed by each of two pages opened at the same
          # time: both kept (an unchanged checkbox doesn't revert the other)
          expect(say(first, "hold")).to eq("held")
          expect(say(second, "hold")).to eq("held")
          expect(say(first, "submit on keep")).to eq("302")
          expect(say(second, "submit keep on")).to eq("302")
          expect(saved(db)).to eq([true])
          expect(db.query_all("SELECT enabled FROM public.descriptions_setting", as: Bool)).to eq([true])
        ensure
          workers.each { |process| stop(process) }
        end
      end
    end

    it "keeps one value for every process when two of them save at the same time" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      compose do |db, url|
        workers = [] of Process
        begin
          workers << worker(url, inline)
          workers << worker(url, inline)
          first, second = workers
          6.times do |round|
            # Both sent before either answer is read
            first.input.puts(round.even? ? "policy off" : "policy on")
            first.input.flush
            second.input.puts(round.even? ? "policy on" : "policy off")
            second.input.flush
            # Each one renders its page then saves it: the second one to
            # commit is refused (409, nothing written) when the first one
            # committed after its page was rendered
            answers = [first.output.gets, second.output.gets]
            expect(answers.all? { |answer| {"302", "409"}.includes?(answer) }).to eq(true), answers.inspect
            expect(answers).to contain("302")

            rows = saved(db)
            expect(rows.size).to eq(1) # a single row, whole
            shown = rows[0] ? "checked" : "unchecked"
            expect(workers.map { |process| say(process, "checkbox") }).to eq([shown, shown])
            expect(workers.map { |process| say(process, "offers member") }).to eq([rows[0].to_s, rows[0].to_s])
            expect(workers.map { |process| say(process, "confirm member") }).to eq(rows[0] ? ["200", "200"] : ["403", "403"])
          end
        ensure
          workers.each { |process| stop(process) }
        end
      end
    end
  end

  # (Runs without a server.)
  describe "sources" do
    private SRC  = File.join(__DIR__, "../../src/invidious")
    private ROOT = File.join(__DIR__, "../..")

    it "creates the table at startup (check_tables), in new Docker databases and by the migrations, additively" do
      sql = WH.startup_sql("watch_history_setting")
      expect(sql).to contain("CREATE TABLE IF NOT EXISTS public.watch_history_setting")
      expect(sql).not_to match(/\b(DROP|TRUNCATE|DELETE|ALTER|UPDATE)\b/i)
      migration = File.read(File.join(SRC, "database/migrations/0012_create_watch_history_setting_table.cr"))
      expect(migration).to contain("CREATE TABLE IF NOT EXISTS public.watch_history_setting")
      expect(migration).not_to match(/\b(DROP|TRUNCATE|DELETE|ALTER|UPDATE)\b/i)

      # `Database.check_integrity` creating it: see "is created by the startup check"
      init = File.read(File.join(ROOT, "docker/init-invidious-db.sh"))
      expect(init).to contain(%(psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" < config/sql/watch_history_setting.sql))
    end

    it "refuses the removals from the value read for the request, in every route that removes" do
      {"routes/account.cr" => 2, "routes/api/v1/authenticated.cr" => 2, "routes/watch.cr" => 1}.each do |file, count|
        source = File.read(File.join(SRC, file))
        expect(source.scan("if refusal = Invidious::WatchHistory.refusal(user)").size).to eq(count), file
      end
      Dir.glob(File.join(SRC, "**/*.{cr,ecr}")).each do |file|
        next if file.ends_with?("/watch_history.cr") || file.ends_with?("/config.cr")
        # The process configuration is never asked directly
        expect(File.read(file)).not_to match(/CONFIG\.allow_clear_watch_history|config\.allow_clear_watch_history/), file
      end
    end

    it "is saved by the preferences form only (no route of its own), checked before anything is written" do
      route = File.read(File.join(SRC, "routes/preferences.cr"))
      start = route.index!("def self.update(env)")
      update = route[start...route.index!("def self.toggle_theme", start)]
      csrf = update.index!("Tokens.validate_request(")
      preflight = update.index!("AdminPolicies.preflight(policies)")
      commit = update.index!("AdminPolicies.commit(policies)")
      file = update.index!("AdminSettings.save(admin_settings")
      personal = update.index!("Invidious::Database::Users.update_preferences(user)")
      expect(csrf < preflight && preflight < update.index!("AdminSettings.preflight(changed)")).to eq(true)
      expect(update.index!("AdminSettings.preflight(changed)") < commit && commit < file && file < personal).to eq(true)
      expect(update).not_to contain("WatchHistory::Store.save")
      expect(route).not_to contain("def self.update_watch_history")
      expect(route).not_to contain("def self.update_descriptions")

      routing = File.read(File.join(SRC, "routing.cr"))
      expect(routing).not_to contain("/preferences/watch_history")
      expect(routing).not_to contain("/preferences/descriptions")
      expect(Invidious::RestrictedMode::ALLOWED_ROUTES).not_to contain("POST /preferences/watch_history")
      expect(Invidious::RestrictedMode::ALLOWED_ROUTES).not_to contain("POST /preferences/descriptions")
      expect(File.read(File.join(SRC, "admin_settings.cr"))).not_to match(/allow_clear_watch_history["\]]/)
      # Every route that writes it: the preferences form, through `AdminPolicies.commit`
      Dir.glob(File.join(SRC, "**/*.cr")).each do |file|
        next if file.ends_with?("/watch_history.cr") || file.ends_with?("/admin_policies.cr")
        expect(File.read(file)).not_to contain("WatchHistory::Store.save"), file
      end
    end

    it "is a checkbox of the preferences form in the administrator section, nothing next to it" do
      view = File.read(File.join(SRC, "views/user/preferences.ecr"))
      admin_section = view.index!("Invidious::RestrictedMode.admin?(env.get?(\"user\")")
      checkbox = view.index!(%(<input name="allow_clear_watch_history" id="allow_clear_watch_history" type="checkbox" <%))
      main_form_end = view.index!("</form>")
      expect(admin_section < checkbox && checkbox < main_form_end).to eq(true)
      expect(view).not_to contain(%(form="))
      expect(view.scan("<form").size).to eq(1)
      expect(view.scan(%(type="submit")).size).to eq(1)
      expect(view).not_to contain("preferences_allow_clear_watch_history_description")
      # Why a checkbox is disabled: its title, and one status of the page
      # (conditional), not text next to it
      status = view.index!(%(<div id="admin_policies_status" role="status">))
      expect(view.rindex!("<% if descriptions_locked || watch_history_locked %>", status)).to be < status
      expect(status < view.index!(%(id="search_enabled"))).to eq(true)
      expect(view).to contain(%(aria-describedby="allow_clear_watch_history_status"))
      expect(view).to contain(%(<p id="allow_clear_watch_history_status">))
      expect(view).to contain(%(aria-describedby="descriptions_enabled_status"))
      expect(view).to contain(%(<p id="descriptions_enabled_status">))

      locale = JSON.parse(File.read(File.join(ROOT, "locales/en-US.json")))
      {"preferences_watch_history_policy_read_only_env", "preferences_watch_history_policy_unavailable",
       "preferences_watch_history_policy_missing_table", "preferences_admin_policies_conflict",
       "preferences_admin_policies_save_unknown", "preferences_admin_settings_save_partial",
       "watch_history_removal_unavailable"}.each do |key|
        expect(locale[key]?).not_to be_nil, key
      end
      {"preferences_watch_history_policy_save", "preferences_watch_history_policy_forbidden",
       "preferences_watch_history_policy_invalid_token", "preferences_allow_clear_watch_history_description"}.each do |key|
        expect(locale[key]?).to be_nil, key
      end
      expect(locale["preferences_watch_history_policy_read_only_env"].as_s).to contain(WHStore::ENV_KEY)
      {"check_tables: true", "invidious --migrate", "config/sql/watch_history_setting.sql"}.each do |way|
        expect(locale["preferences_watch_history_policy_missing_table"].as_s).to contain(way)
      end
    end

    it "documents the storage, the precedence and the recovery" do
      example = File.read(File.join(ROOT, "config/config.example.yml"))
      start = example.index!("## Let the users remove videos from their own watch history.")
      section = example[start...example.index!("#allow_clear_watch_history: true", start)]
      {"watch_history_setting", "INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY", "check_tables: true", "invidious --migrate",
       "config/sql/watch_history_setting.sql", "docker/init-invidious-db.sh", "recover"}.each do |text|
        expect(section).to contain(text), text
      end
      expect(section).to contain("## Default: true")
    end
  end
end
