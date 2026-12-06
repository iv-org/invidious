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
# session and the CSRF tokens set as `before_all` does.
#
# The examples that must not touch the database run without one: `PG_DB`
# is then a placeholder that is never reachable (a database call would
# raise). The examples that change synthetic watch histories need a
# disposable server (`DisposablePg`, IV_DESCRIPTIONS_SPEC_PG) and run when
# this file is run alone (`crystal spec spec/invidious/watch_history_spec.cr`):
# a new fixture database, with the tables of config/sql (users, playlists,
# descriptions_setting).

{% if !@type.has_constant?("CONFIG") %}
  CONFIG = Config.from_yaml("")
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
    if raw = ENV[DisposablePg::ENV_KEY]?
      fixture = DisposablePg.create(raw, "iv_wh_spec_")
      db = DB.open(fixture.url)
      DisposablePg.verify!(db, fixture.name, empty: true)
      # The tables the requested pages read (startup SQL of the application)
      db.using_connection do |conn|
        {"users", "playlists", "descriptions_setting"}.each do |table|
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
  def seed(email : String, watched = SEED) : Invidious::User
    user = user(email, watched)
    PG_DB.exec("DELETE FROM users WHERE email = $1", email) # fixture database only
    PG_DB.exec(<<-SQL, Time.utc, email, user.preferences.to_json, watched)
      INSERT INTO users (updated, notifications, subscriptions, email, preferences, password, token, watched, feed_needs_update)
      VALUES ($1, '{}', '{}', $2, $3, NULL, '', $4, false)
      SQL
    user
  end

  def watched(email : String) : Array(String)
    PG_DB.query_one("SELECT watched FROM users WHERE email = $1", email, as: Array(String))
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
    Kemal::RouteHandler::INSTANCE.call(context)
    response.close unless response.closed?
    Result.new(response.status_code, response.headers["Location"]?, io.to_s)
  end

  # The preferences form as rendered for an administrator from *config*
  # (`baseline`), with the administrator section as the browser posts it
  # (an unchecked box is absent), *changes* applied to it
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
     "statistics_enabled" => config.statistics_enabled, "allow_clear_watch_history" => config.allow_clear_watch_history}.each do |name, on|
      params[name] = "on" if on
    end
    params["modified_source_code_url"] = config.modified_source_code_url.to_s
    changes.each do |name, value|
      params.delete_all(name)
      params[name] = value if value
    end
    params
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

Spectator.describe "allow_clear_watch_history" do
  let(saved_admins) { CONFIG.admins.dup }
  let(saved_allow) { CONFIG.allow_clear_watch_history }

  before_each do
    saved_admins
    saved_allow
    CONFIG.admins = ["Parent@Spec.Invalid"] # matched without regard to case
  end

  after_each do
    CONFIG.admins = saved_admins
    CONFIG.allow_clear_watch_history = saved_allow
  end

  private def member : Invidious::User
    WH.user(WH_MEMBER)
  end

  private def admin : Invidious::User
    WH.user(WH_ADMIN)
  end

  it "defaults to true (every account can clear its history, as before)" do
    expect(Config.from_yaml("").allow_clear_watch_history).to eq(true)
    expect(Config.from_yaml("allow_clear_watch_history: false").allow_clear_watch_history).to eq(false)
  end

  describe "when disabled, an account that isn't an administrator" do
    before_each { CONFIG.allow_clear_watch_history = false }

    # No database here: a call to it would raise, the refusals are made
    # before anything is read or written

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
  end

  describe "the administrator setting (POST /preferences)" do
    let(dir) { File.join(Dir.tempdir, "iv-wh-spec-#{Random::Secure.hex(6)}") }
    let(path) { File.join(dir, "config.yml") }

    before_each do
      CONFIG.allow_clear_watch_history = true
      Dir.mkdir_p(dir)
      File.write(path, "# synthetic\nhmac_key: \"synthetic\"\n", perm: 0o600)
      Invidious::AdminSettings.configure(path, inline: false, env_overrides: Set(String).new)
    end

    after_each do
      Invidious::AdminSettings.configure(nil, inline: false, env_overrides: Set(String).new)
      FileUtils.rm_rf(dir)
    end

    it "is shown to the administrators only, with the form's baseline and CSRF token" do
      expect(WH.call("GET", "/preferences").body).not_to contain(%(name="allow_clear_watch_history"))
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      WH.seed(WH_ADMIN)
      WH.seed(WH_MEMBER)
      page = WH.call("GET", "/preferences", admin)
      expect(page.status).to eq(200)
      expect(page.body).to contain(%(name="allow_clear_watch_history"))
      expect(page.body).to contain(%(name="#{Invidious::AdminSettings::BASELINE_FIELD}"))
      expect(page.body).to contain(%(name="#{Invidious::AdminSettings::CSRF_FIELD}"))
      member_page = WH.call("GET", "/preferences", member)
      expect(member_page.body).not_to contain(%(name="allow_clear_watch_history"))
      expect(member_page.body).not_to contain(Invidious::AdminSettings::CSRF_FIELD)
    end

    it "is refused without a valid CSRF token of the administrator's session, nothing changed" do
      sid = WH_SID[WH_ADMIN]
      unchecked = {"allow_clear_watch_history" => nil}
      [
        WH.admin_form(CONFIG, sid, csrf: false, changes: unchecked),
        WH.admin_form(CONFIG, WH_SID[WH_MEMBER], changes: unchecked), # another session's token
        WH.admin_form(CONFIG, sid, changes: unchecked.merge({Invidious::AdminSettings::CSRF_FIELD => WH.token(sid, ":clear_watch_history")})),
      ].each do |form|
        expect(WH.call("POST", "/preferences", admin, form: form).status).to eq(403)
      end
      expect(CONFIG.allow_clear_watch_history).to eq(true)
      expect(File.read(path)).to eq("# synthetic\nhmac_key: \"synthetic\"\n")
    end

    it "is refused from a form without the baseline (older or forged form), nothing changed" do
      form = WH.admin_form(CONFIG, WH_SID[WH_ADMIN], baseline: nil, changes: {"allow_clear_watch_history" => nil})
      expect(WH.call("POST", "/preferences", admin, form: form).status).to eq(409)
      expect(CONFIG.allow_clear_watch_history).to eq(true)
      expect(File.read(path)).to eq("# synthetic\nhmac_key: \"synthetic\"\n")
    end

    it "can't be changed by anonymous visitors (preferences cookie only)" do
      form = WH.admin_form(CONFIG, "no-session", changes: {"allow_clear_watch_history" => nil})
      result = WH.call("POST", "/preferences", nil, form: form)
      expect(result.status).to eq(302)
      expect(result.body).to contain("Set-Cookie: PREFS=")
      expect(CONFIG.allow_clear_watch_history).to eq(true)
      expect(File.read(path)).to eq("# synthetic\nhmac_key: \"synthetic\"\n")
    end

    it "is saved by an administrator's form (file and running instance), and can't be changed by other accounts" do
      skip "run this file alone with #{DisposablePg::ENV_KEY} (disposable server)" unless WH.db?
      WH.seed(WH_ADMIN)
      WH.seed(WH_MEMBER)

      # An account that isn't an administrator, with a valid token of its session
      form = WH.admin_form(CONFIG, WH_SID[WH_MEMBER], changes: {"allow_clear_watch_history" => nil})
      expect(WH.call("POST", "/preferences", member, form: form).status).to eq(302)
      expect(CONFIG.allow_clear_watch_history).to eq(true)
      expect(File.read(path)).to eq("# synthetic\nhmac_key: \"synthetic\"\n")

      rendered = WH.admin_form(CONFIG, WH_SID[WH_ADMIN], changes: {"allow_clear_watch_history" => nil})
      expect(WH.call("POST", "/preferences", admin, form: rendered).status).to eq(302)
      expect(CONFIG.allow_clear_watch_history).to eq(false)
      expect(File.read(path)).to eq("# synthetic\nhmac_key: \"synthetic\"\nallow_clear_watch_history: false\n")
      expect(WH.call("DELETE", "/api/v1/auth/history", member).status).to eq(403)

      # A stale form of the other administrator session (rendered while it
      # was true) that changes something else doesn't turn it back on
      stale = WH.admin_form(CONFIG, WH_SID[WH_ADMIN], baseline: rendered[Invidious::AdminSettings::BASELINE_FIELD],
        changes: {"allow_clear_watch_history" => "on", "statistics_enabled" => "on"})
      expect(WH.call("POST", "/preferences", admin, form: stale).status).to eq(302)
      expect(CONFIG.allow_clear_watch_history).to eq(false)
      expect(CONFIG.statistics_enabled).to eq(true)
      expect(Invidious::AdminSettings.load_text(File.read(path)).allow_clear_watch_history).to eq(false)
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
end
