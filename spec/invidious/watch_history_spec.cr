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
private alias WHPolicy = Invidious::WatchHistory::Policy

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

  def read : Bool?
    @reads += 1
    raise IO::Error.new("database unavailable (#{DETAIL})") if failing?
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

  # What the form of the setting posts (`POST /preferences/watch_history`):
  # its marker, a CSRF token (of the session *sid* unless *token* is given)
  # and the checkbox, *on* or absent
  def policy_form(sid : String, on : Bool, *, token : String? = WHPolicy.csrf_token(sid, HMAC_KEY), marker = true) : HTTP::Params
    params = HTTP::Params.new
    params[WHPolicy::MARKER] = "1" if marker
    params[WHPolicy::CSRF_FIELD] = token if token
    params[WHStore::KEY] = "on" if on
    params
  end

  # The administrator posts a form of the setting made by hand, with a
  # valid CSRF token of their session (not the one of their preferences
  # page: there is none while it is read-only)
  def force_policy(on : Bool) : Result
    call("POST", "/preferences/watch_history?referer=%2Fpreferences", user(WH_ADMIN), form: policy_form(WH_SID[WH_ADMIN], on))
  end

  # The form of the setting in the administrator's preferences page: its
  # action and hidden fields (marker, CSRF token), nil when it has none
  def page_policy_form : {String, HTTP::Params}?
    page = call("GET", "/preferences?referer=%2Ffeed%2Fhistory", user(WH_ADMIN)).body
    form = page.match(/<form id="watch_history_policy" action="([^"]+)" method="post">(.*?)<\/form>/m) || return nil
    params = HTTP::Params.new
    form[2].scan(/<input type="hidden" name="([^"]+)" value="([^"]*)">/) { |field| params[field[1]] = HTML.unescape(field[2]) }
    {HTML.unescape(form[1]), params}
  end

  # The administrator saves the setting as a browser does: the form of
  # their preferences page, with the checkbox *on* or absent. nil when the
  # page has no form (read-only).
  def save_policy(on : Bool) : Result?
    action, params = page_policy_form || return nil
    params[WHStore::KEY] = "on" if on
    call("POST", action, user(WH_ADMIN), form: params)
  end

  # The setting's checkbox in the administrator's preferences: "checked" or
  # "unchecked", then " read-only" when it can't be changed there and
  # " notice" when the page says the saved value can't be read
  def policy_checkbox : String
    page = call("GET", "/preferences", user(WH_ADMIN)).body
    tag = page.match(/<input[^>]*\bid="allow_clear_watch_history"[^>]*>/).try(&.[0]) || return "absent"
    state = tag.matches?(/\bchecked\b/) ? "checked" : "unchecked"
    state += " read-only" if tag.matches?(/\bdisabled\b/)
    state += " notice" if page.includes?(%(id="allow_clear_watch_history_unavailable"))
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
  STDOUT.puts "ready"
  STDOUT.flush
  while line = STDIN.gets
    words = line.split(' ')
    who = words[1]?.try { |name| WH.user(name == "admin" ? WH_ADMIN : WH_MEMBER) }
    answer = case words[0]?
             when "policy" # the administrator saves the setting from their preferences page
               WH.save_policy(words[1]? == "on").try(&.status.to_s) || "no-form"
             when "force" # the same, with a form made by hand (valid CSRF token)
               WH.force_policy(words[1]? == "on").status.to_s
             when "checkbox" # as the administrator's preferences show it
               WH.policy_checkbox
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

  describe "the administrator setting (POST /preferences/watch_history, its own form)" do
    private def post(user : Invidious::User?, form : HTTP::Params) : Int32
      WH.call("POST", "/preferences/watch_history?referer=%2Fpreferences", user, form: form).status
    end

    it "is saved by an administrator, both ways, and applies to the next request of every account" do
      expect(post(admin, WH.policy_form(WH_SID[WH_ADMIN], false))).to eq(302)
      expect(policy.saved).to eq(false)
      expect(WH.call("DELETE", "/api/v1/auth/history", member).status).to eq(403)

      expect(post(admin, WH.policy_form(WH_SID[WH_ADMIN], true))).to eq(302)
      expect(policy.saved).to eq(true)
      expect(WH.call("GET", "/clear_watch_history", member).status).to eq(200)
    end

    it "saves an explicit choice even when it is the configuration value, and nothing when it is the saved one" do
      CONFIG.allow_clear_watch_history = false
      expect(post(admin, WH.policy_form(WH_SID[WH_ADMIN], false))).to eq(302)
      expect(policy.saved).to eq(false) # a later configuration change doesn't override the choice
      expect(policy.writes).to eq(1)
      expect(post(admin, WH.policy_form(WH_SID[WH_ADMIN], false))).to eq(302)
      expect(policy.writes).to eq(1)
    end

    it "is refused without a valid CSRF token of the administrator's session for this form, nothing saved" do
      sid = WH_SID[WH_ADMIN]
      [
        WH.policy_form(sid, false, token: nil),
        WH.policy_form(sid, false, token: WHPolicy.csrf_token(WH_SID[WH_MEMBER], HMAC_KEY)),          # another session's
        WH.policy_form(sid, false, token: WHPolicy.csrf_token(sid, "another-key")),                   # forged
        WH.policy_form(sid, false, token: Invidious::AdminSettings.csrf_token(sid, HMAC_KEY)),        # the preferences form's
        WH.policy_form(sid, false, token: Invidious::Descriptions::Policy.csrf_token(sid, HMAC_KEY)), # the descriptions form's
        WH.policy_form(sid, false, token: WH.token(sid, ":clear_watch_history")),
        WH.policy_form(sid, false, token: "not json"),
      ].each do |form|
        expect(post(admin, form)).to eq(403)
      end
      expect(policy.writes).to eq(0)
      expect(policy.saved).to be_nil
    end

    it "can't be changed by other accounts nor anonymous visitors, even with a valid token of their own session" do
      expect(post(member, WH.policy_form(WH_SID[WH_MEMBER], false))).to eq(403)
      expect(post(member, WH.policy_form(WH_SID[WH_ADMIN], false))).to eq(403)
      expect(post(nil, WH.policy_form("no-session", false))).to eq(403)
      expect(policy.writes).to eq(0)
      expect(policy.reads).to eq(0) # refused before anything is read
    end

    it "is ignored without its marker: an absent checkbox alone doesn't turn it off" do
      policy.saved = true
      expect(post(admin, WH.policy_form(WH_SID[WH_ADMIN], false, marker: false))).to eq(302)
      expect(post(member, HTTP::Params.new)).to eq(302)
      expect(policy.saved).to eq(true)
      expect(policy.writes).to eq(0)
    end

    it "is read-only while INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY is set (409), even for the same value" do
      policy.saved = true
      WHStore.configure(env_override: true)
      CONFIG.allow_clear_watch_history = false # the environment value
      expect(post(admin, WH.policy_form(WH_SID[WH_ADMIN], true))).to eq(409)
      expect(post(admin, WH.policy_form(WH_SID[WH_ADMIN], false))).to eq(409)
      expect(policy.writes).to eq(0)
      expect(policy.saved).to eq(true)
    end

    it "tells the administrator to reload when a save may or may not have been applied (500)" do
      policy.saved = true
      policy.lost_ack = true
      result = WH.call("POST", "/preferences/watch_history", admin, form: WH.policy_form(WH_SID[WH_ADMIN], false))
      expect(result.status).to eq(500)
      expect(result.body).to contain("may or may not have been saved")
      expect(result.body).to contain("Reload the preferences")
      expect(result.body).not_to contain("Nothing was changed")
      expect(result.body).not_to contain(MemoryPolicy::DETAIL)
      expect(policy.saved).to eq(false) # it was saved
      policy.lost_ack = false
      expect(WHStore.state.value).to eq(false) # what a reload shows

      # A refusal (nothing saved) still says so
      policy.missing = true
      expect { WHStore.save(true) }.to raise_error(WHStore::MissingTable)
    end

    it "is never reported as saved when the saved value can't be read or the table is missing (503), false included" do
      {:failing, :missing}.each do |broken|
        policy.failing = broken == :failing
        policy.missing = broken == :missing
        {true, false}.each do |on|
          result = WH.call("POST", "/preferences/watch_history", admin, form: WH.policy_form(WH_SID[WH_ADMIN], on))
          expect(result.status).to eq(503)
          expect(result.body).not_to contain(MemoryPolicy::DETAIL)
        end
        # Authorization first
        expect(post(member, WH.policy_form(WH_SID[WH_MEMBER], true))).to eq(403)
        expect(post(admin, WH.policy_form(WH_SID[WH_ADMIN], true, token: "not json"))).to eq(403)
      end
      expect(policy.writes).to eq(0)
    end

    it "isn't one of the settings of the preferences form anymore (configuration file)" do
      expect(Invidious::AdminSettings::TOP_KEYS).not_to contain("allow_clear_watch_history")
      expect(Invidious::AdminSettings.baseline(CONFIG)).not_to contain("allow_clear_watch_history")
      expect(Invidious::AdminSettings.env_overrides_from({WHStore::ENV_KEY => "false"})).to be_empty
    end

    describe "with the preferences page" do
      let(dir) { File.join(Dir.tempdir, "iv-wh-spec-#{Random::Secure.hex(6)}") }
      let(path) { File.join(dir, "config.yml") }
      let(statistics) { CONFIG.statistics_enabled }

      before_each do
        statistics
        CONFIG.allow_clear_watch_history = true
        Dir.mkdir_p(dir)
        File.write(path, "# synthetic\nhmac_key: \"synthetic\"\n", perm: 0o600)
        Invidious::AdminSettings.configure(path, inline: false, env_overrides: Set(String).new)
      end

      after_each do
        Invidious::AdminSettings.configure(nil, inline: false, env_overrides: Set(String).new)
        CONFIG.statistics_enabled = statistics
        FileUtils.rm_rf(dir)
      end

      it "is shown to the administrators only, in its own form with a marker and a CSRF token" do
        anonymous = WH.call("GET", "/preferences").body
        expect(anonymous).not_to contain(%(id="allow_clear_watch_history"))
        expect(anonymous).not_to contain("watch_history_policy")
        skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
        WH.seed(WH_ADMIN)
        WH.seed(WH_MEMBER)
        page = WH.call("GET", "/preferences", admin)
        expect(page.status).to eq(200)
        expect(page.body).to contain(%(<input name="allow_clear_watch_history" id="allow_clear_watch_history" type="checkbox" form="watch_history_policy" checked>))
        expect(page.body).to contain(%(<button type="submit" form="watch_history_policy" id="watch_history_policy_save"))
        action, fields = WH.page_policy_form.not_nil!
        expect(action).to eq("/preferences/watch_history?referer=%2Ffeed%2Fhistory")
        expect(fields.to_h.keys.sort).to eq([WHPolicy::CSRF_FIELD, WHPolicy::MARKER].sort)
        # The other administrator settings keep their form, baseline and token
        expect(page.body).to contain(%(name="#{Invidious::AdminSettings::BASELINE_FIELD}"))
        expect(page.body).to contain(%(name="#{Invidious::AdminSettings::CSRF_FIELD}"))
        expect(page.body).to contain(%(<form id="descriptions_policy"))

        policy.saved = false # e.g. by another process
        expect(WH.policy_checkbox).to eq("unchecked")

        member_page = WH.call("GET", "/preferences", member)
        expect(member_page.status).to eq(200)
        expect(member_page.body).not_to contain(%(id="allow_clear_watch_history"))
        expect(member_page.body).not_to contain("watch_history_policy")
        expect(member_page.body).not_to contain(WHPolicy::CSRF_FIELD)
      end

      it "is saved from the page as a browser posts it, and never by the preferences form, which keeps saving the others" do
        skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
        WH.seed(WH_ADMIN)
        WH.seed(WH_MEMBER)

        expect(WH.save_policy(false).not_nil!.status).to eq(302)
        expect(policy.saved).to eq(false)
        expect(WH.policy_checkbox).to eq("unchecked")
        expect(WH.call("DELETE", "/api/v1/auth/history", member).status).to eq(403)
        expect(File.read(path)).to eq("# synthetic\nhmac_key: \"synthetic\"\n") # nothing written to the configuration

        # "Save preferences": as the browser posts it (the checkbox belongs
        # to the other form), then with the field forged
        {nil, "on"}.each do |forged|
          form = WH.admin_form(CONFIG, WH_SID[WH_ADMIN], changes: {"allow_clear_watch_history" => forged, "statistics_enabled" => "on"})
          expect(WH.call("POST", "/preferences", admin, form: form).status).to eq(302)
        end
        expect(CONFIG.statistics_enabled).to eq(true)
        expect(File.read(path)).to eq("# synthetic\nhmac_key: \"synthetic\"\nstatistics_enabled: true\n")
        expect(policy.saved).to eq(false)
        expect(policy.writes).to eq(1)
        expect(CONFIG.allow_clear_watch_history).to eq(true) # the process configuration isn't changed either

        # An account that isn't an administrator: its preferences are saved, nothing else
        form = WH.admin_form(CONFIG, WH_SID[WH_MEMBER], changes: {"allow_clear_watch_history" => "on"})
        expect(WH.call("POST", "/preferences", member, form: form).status).to eq(302)
        expect(policy.saved).to eq(false)
      end

      it "is shown read-only, without its form, while INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY is set" do
        skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
        WH.seed(WH_ADMIN)
        policy.saved = false
        WHStore.configure(env_override: true) # the environment value: true (CONFIG)
        page = WH.call("GET", "/preferences", admin).body
        expect(WH.policy_checkbox).to eq("checked read-only")
        expect(page).to contain(%(id="allow_clear_watch_history_read_only"))
        expect(page).to contain("INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY")
        expect(page).not_to contain(%(<form id="watch_history_policy"))
        expect(page).not_to contain(WHPolicy::CSRF_FIELD)
        expect(WH.save_policy(false)).to be_nil
        expect(policy.reads).to eq(0)
      end

      it "tells the administrators why when the saved value can't be read or the table is missing" do
        skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
        WH.seed(WH_ADMIN)
        policy.missing = true
        page = WH.call("GET", "/preferences", admin).body
        expect(WH.policy_checkbox).to eq("unchecked notice")
        expect(page).to contain("config/sql/watch_history_setting.sql")
        expect(page).to contain("check_tables: true")
        expect(page).to contain("invidious --migrate")
        expect(WH.save_policy(true).not_nil!.status).to eq(503)

        policy.missing = false
        policy.failing = true
        page = WH.call("GET", "/preferences", admin).body
        expect(WH.policy_checkbox).to eq("unchecked notice")
        expect(page).not_to contain(MemoryPolicy::DETAIL)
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
          # An explicit choice is saved even when it is the configuration value
          expect(say(process, "policy off")).to eq("302")
          expect(saved(db)).to eq([false])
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
          expect(say(allowed, "policy off")).to eq("no-form") # the page offers no form
          expect(say(allowed, "force off")).to eq("409")      # a forged one is refused, even for the saved value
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
          expect(say(process, "policy on")).to eq("503")
          expect(say(process, "policy off")).to eq("503")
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
            expect(first.output.gets).to eq("302")
            expect(second.output.gets).to eq("302")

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

    it "saves it from its own route only, after the policy, never with the configuration file" do
      route = File.read(File.join(SRC, "routes/preferences.cr"))
      start = route.index!("def self.update(env)")
      update = route[start...route.index!("env.redirect referer\n  end", start)]
      expect(update).not_to contain("WatchHistory::Policy")
      expect(update).not_to contain("WatchHistory::Store")

      start = route.index!("def self.update_watch_history")
      own = route[start...route.index!("def self.toggle_theme", start)]
      expect(own.index!("WatchHistory::Policy.apply")).to be < own.index!("WatchHistory::Store.save")
      expect(own).not_to contain("AdminSettings")
      expect(own).not_to contain("update_preferences")
      # A save that can't be made or checked is never reported as done
      expect(own).to match(/when \.unavailable\?\s+then return Errors\.error_template\(503, /)
      expect(own).to match(/when \.read_only\?\s+then return Errors\.error_template\(409, /)

      routing = File.read(File.join(SRC, "routing.cr"))
      expect(routing).to contain(%(post "/preferences/watch_history", Routes::PreferencesRoute, :update_watch_history))
      expect(Invidious::RestrictedMode::ALLOWED_ROUTES).to contain("POST /preferences/watch_history")
      expect(File.read(File.join(SRC, "admin_settings.cr"))).not_to match(/allow_clear_watch_history["\]]/)
    end

    it "has its own form in the administrator section, after the preferences form, unless read-only" do
      view = File.read(File.join(SRC, "views/user/preferences.ecr"))
      admin_section = view.index!("Invidious::RestrictedMode.admin?(env.get?(\"user\")")
      checkbox = view.index!(%(name="allow_clear_watch_history" id="allow_clear_watch_history" type="checkbox" form="watch_history_policy"))
      main_form_end = view.index!("</form>")
      own_form = view.index!(%(<form id="watch_history_policy" action="/preferences/watch_history?referer=))
      expect(admin_section < checkbox && checkbox < main_form_end && main_form_end < own_form).to eq(true)
      expect(view.index!("WatchHistory::Policy::MARKER")).to be > own_form # marker and token only in its own form
      expect(view.index!("WatchHistory::Policy::CSRF_FIELD")).to be > own_form
      expect(view).to match(/<% if watch_history_read_only %>\s*<input id="allow_clear_watch_history" type="checkbox" disabled/)
      expect(view).to contain("<% if watch_history_csrf_token && !watch_history_read_only %>")

      locale = JSON.parse(File.read(File.join(ROOT, "locales/en-US.json")))
      {"preferences_watch_history_policy_read_only_env", "preferences_watch_history_policy_save",
       "preferences_watch_history_policy_unavailable", "preferences_watch_history_policy_missing_table",
       "preferences_watch_history_policy_save_failed", "preferences_watch_history_policy_forbidden",
       "preferences_watch_history_policy_invalid_token", "watch_history_removal_unavailable"}.each do |key|
        expect(locale[key]?).not_to be_nil, key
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
