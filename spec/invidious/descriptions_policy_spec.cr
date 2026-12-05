require "../spec_helper"
require "file_utils"
require "../../src/invidious/config.cr"
require "../../src/invidious/user/preferences.cr"
require "../../src/invidious/user/user.cr"
require "../../src/invidious/restricted_mode.cr"
require "../../src/invidious/admin_settings.cr"
require "../../src/invidious/descriptions.cr"
require "../../src/invidious/database/nonces.cr"

# Allow this file to be executed independently of other specs
{% if !@type.has_constant?("CONFIG") %}
  CONFIG = Config.from_yaml("")
{% end %}

{% if !@type.has_constant?("HMAC_KEY") %}
  HMAC_KEY = "spec-hmac-key-not-a-secret"
{% end %}

# The tokens of this form have no nonce: the database is never used. This
# placeholder is never connected (no initial connection).
{% if !@type.has_constant?("PG_DB") %}
  PG_DB = DB.open("postgres://unset.invalid/invidious_spec_unset?initial_pool_size=0")
{% end %}

private alias Store = Invidious::Descriptions::Store
private alias Policy = Invidious::Descriptions::Policy
private alias AdminSettings = Invidious::AdminSettings

private POLICY_ADMIN = "parent@spec.invalid"
private POLICY_CHILD = "child@spec.invalid"
private ADMIN_SID    = "sid-admin-spec"
private CHILD_SID    = "sid-child-spec"

# Synthetic configuration file: fake credentials, comments, a nested key
# with the same name, a commented one, a quoted key
private CONFIG_TEXT = <<-YAML
  # synthetic, not a real configuration
  database_url: postgres://kemal:not-a-password@db.invalid/invidious
  hmac_key: "synthetic-hmac-key"
  admins: ["Parent@Spec.Invalid"]
  #descriptions_enabled: true
  default_user_preferences:
    locale: en-US
    descriptions_enabled: true
    # the default home of the instance
    default_home: Popular
    feed_menu:
      - Popular
      - Trending
    # kept

  descriptions_enabled: false # set by hand
  'login_enabled' : true
  pages_enabled:
    trending: true # kept
  modified_source_code_url: "https://source.invalid/fork"

  YAML

private NO_ENV = Set(String).new

private def configure_file(path : String?, env : Enumerable(String) = NO_ENV, inline = false)
  AdminSettings.configure(path, inline: inline, env_overrides: env)
  Store.reset
end

# The administrator settings of *config*, with the changes given
private def values_of(config : Config, *, descriptions : Bool? = nil, login : Bool? = nil,
                      statistics : Bool? = nil, popular : Bool? = nil, search : Bool? = nil,
                      feed_menu : Array(String)? = nil, default_home : String? = "",
                      source : String? = "") : AdminSettings::Values
  pages = config.pages_enabled
  AdminSettings::Values.new(
    default_home: default_home == "" ? config.default_user_preferences.default_home : default_home,
    feed_menu: feed_menu || config.default_user_preferences.feed_menu,
    pages_enabled: PagesEnabled.new(trending: pages.trending, popular: popular.nil? ? pages.popular : popular,
      search: search.nil? ? pages.search : search),
    captcha_enabled: config.captcha_enabled,
    login_enabled: login.nil? ? config.login_enabled : login,
    registration_enabled: config.registration_enabled,
    statistics_enabled: statistics.nil? ? config.statistics_enabled : statistics,
    modified_source_code_url: source == "" ? config.modified_source_code_url : source,
    descriptions_enabled: descriptions,
  )
end

# Another Invidious process (this spec binary, run again): loads the
# configuration file at startup, then answers each line read with the
# current `descriptions_enabled` value (as for each request), or saves
# `descriptions_enabled` repeatedly.
if worker_path = ENV["IV_DESCRIPTIONS_SPEC_WORKER"]?
  worker_config = AdminSettings.load_text(File.read(worker_path))
  configure_file(worker_path)
  if ENV["IV_DESCRIPTIONS_SPEC_SAVES"]?
    ENV["IV_DESCRIPTIONS_SPEC_SAVES"].to_i.times do |index|
      AdminSettings.save(values_of(worker_config, descriptions: index.even?), worker_config)
    end
    STDOUT.puts "saved"
  else
    STDOUT.puts "ready #{worker_config.descriptions_enabled}"
    STDOUT.flush
    while STDIN.gets
      STDOUT.puts Store.enabled?(worker_config)
      STDOUT.flush
    end
  end
  STDOUT.flush
  LibC._exit(0)
end

private def policy_user(email) : Invidious::User
  Invidious::User.new({
    updated:           Time.utc,
    notifications:     [] of String,
    subscriptions:     [] of String,
    email:             email,
    preferences:       Preferences.from_json("{}"),
    password:          nil,
    token:             "",
    watched:           [] of String,
    feed_needs_update: false,
  })
end

private def preferences_request : HTTP::Request
  HTTP::Request.new("POST", "/preferences?referer=%2Ffeed%2Fpopular")
end

# What the administrator form posts (`descriptions_enabled` *on* or absent)
private def admin_form(sid = ADMIN_SID, on = true, token : String? = nil, marker = true) : HTTP::Params
  params = HTTP::Params.new
  params["popular_enabled"] = "on"
  params["login_enabled"] = "on"
  params[Policy::MARKER] = "1" if marker
  params[Policy::CSRF_FIELD] = token || Policy.csrf_token(sid, HMAC_KEY)
  params["descriptions_enabled"] = "on" if on
  params
end

private def change(path : String, value) : {Array(String), String}
  {path.split('.'), value.to_json}
end

Spectator.describe Invidious::AdminSettings do
  describe ".update_text" do
    it "only changes the value of the key, whatever its quoting: comments, nested and commented keys, credentials untouched" do
      updated = AdminSettings.update_text(CONFIG_TEXT, [change("descriptions_enabled", true), change("login_enabled", false)])
      expect(updated).to eq(CONFIG_TEXT
        .sub("descriptions_enabled: false # set by hand", "descriptions_enabled: true # set by hand")
        .sub("'login_enabled' : true", "'login_enabled': false"))
      expect(updated.scan(/descriptions_enabled/).size).to eq(CONFIG_TEXT.scan(/descriptions_enabled/).size)
      expect(updated.scan(/login_enabled/).size).to eq(1) # no competing duplicate
      config = Config.from_yaml(updated)
      expect(config.descriptions_enabled).to eq(true)
      expect(config.login_enabled).to eq(false)
    end

    it "changes a double-quoted key in place instead of adding a duplicate" do
      text = %("descriptions_enabled": false\nhmac_key: "synthetic"\n)
      expect(AdminSettings.update_text(text, [change("descriptions_enabled", true)])).to eq(%("descriptions_enabled": true\nhmac_key: "synthetic"\n))
    end

    it "refuses a key that appears more than once (quoted or not)" do
      text = %(descriptions_enabled: true\n"descriptions_enabled": false\n)
      expect { AdminSettings.update_text(text, [change("descriptions_enabled", true)]) }.to raise_error(AdminSettings::Error)
    end

    it "changes, inserts and appends nested settings, keeping the comments around them" do
      updated = AdminSettings.update_text(CONFIG_TEXT, [
        change("default_user_preferences.feed_menu", ["Subscriptions"]),
        change("pages_enabled.trending", false),
        change("pages_enabled.search", false),
      ])
      expect(updated).to eq(CONFIG_TEXT
        .sub("  feed_menu:\n    - Popular\n    - Trending\n", "  feed_menu: [\"Subscriptions\"]\n")
        .sub("  trending: true # kept", "  search: false\n  trending: false # kept"))
      expect(updated).to contain("  # kept\n\n")
      config = Config.from_yaml(updated)
      expect(config.default_user_preferences.feed_menu).to eq(["Subscriptions"])
      expect(config.default_user_preferences.locale).to eq("en-US")
      expect(config.pages_enabled.trending).to eq(false)
      expect(config.pages_enabled.search).to eq(false)

      flow = AdminSettings.update_text("pages_enabled: {trending: true}\n", [change("pages_enabled.search", false)])
      expect(flow).to eq("pages_enabled: {trending: true, search: false}\n")
    end

    it "appends the settings the file doesn't have" do
      text = "hmac_key: \"synthetic\"\nlogin_enabled: true"
      updated = AdminSettings.update_text(text, [change("descriptions_enabled", false), change("pages_enabled.popular", false)])
      expect(updated).to eq("hmac_key: \"synthetic\"\nlogin_enabled: true\ndescriptions_enabled: false\npages_enabled: {popular: false}\n")
      expect(AdminSettings.update_text("", [change("descriptions_enabled", false)])).to eq("descriptions_enabled: false\n")
      expect(AdminSettings.update_text("# only comments\n", [change("descriptions_enabled", false)])).to eq("# only comments\ndescriptions_enabled: false\n")
    end

    it "writes strings as escaped scalars" do
      updated = AdminSettings.update_text(CONFIG_TEXT, [change("modified_source_code_url", "https://x.invalid/\"a\"\n# b: c")])
      expect(Config.from_yaml(updated).modified_source_code_url).to eq("https://x.invalid/\"a\"\n# b: c")
      expect(Config.from_yaml(updated).hmac_key).to eq("synthetic-hmac-key")
    end

    it "refuses a file it can't update safely" do
      [%({"login_enabled": true}), "login_enabled: [", "a: 1\n---\nb: 2\n", "a: 1\r\nb: 2\r\n", "a: 1\n...\n", "- a\n"].each do |text|
        expect { AdminSettings.update_text(text, [change("descriptions_enabled", false)]) }.to raise_error(AdminSettings::Error)
      end
      expect { AdminSettings.update_text("pages_enabled: true\n", [change("pages_enabled.search", false)]) }.to raise_error(AdminSettings::Error)
    end
  end

  describe ".save" do
    let(dir) { File.join(Dir.tempdir, "iv-admin-spec-#{Random::Secure.hex(6)}") }
    let(path) { File.join(dir, "custom-config.yml") }
    let(config) { AdminSettings.load_text(CONFIG_TEXT) }

    before_each do
      Dir.mkdir_p(dir)
      File.write(path, CONFIG_TEXT, perm: 0o640)
      configure_file(path)
    end

    after_each do
      File.chmod(dir, 0o700) if Dir.exists?(dir)
      FileUtils.rm_rf(dir)
      configure_file(nil)
    end

    it "writes only the changed keys to the configured file (custom path), then applies them" do
      config.hmac_key = "value-from-the-environment" # running configuration: never serialized
      AdminSettings.save(values_of(config, descriptions: true, statistics: true), config)
      expect(config.descriptions_enabled).to eq(true)
      expect(config.statistics_enabled).to eq(true)
      text = File.read(path)
      expect(text).to eq(CONFIG_TEXT.sub("descriptions_enabled: false # set by hand", "descriptions_enabled: true # set by hand") + "statistics_enabled: true\n")
      expect(text).not_to contain("value-from-the-environment")
      expect(File.info(path).permissions.value).to eq(0o640)
      expect(Dir.children(dir)).to eq(["custom-config.yml"]) # no temporary file left

      # Restart: loaded from the same file
      expect(AdminSettings.load_text(File.read(path)).descriptions_enabled).to eq(true)
    end

    it "writes nothing when nothing differs from the file" do
      before = File.info(path).modification_time
      AdminSettings.save(values_of(config), config)
      expect(File.read(path)).to eq(CONFIG_TEXT)
      expect(File.info(path).modification_time).to eq(before)
    end

    it "keeps the file's descriptions_enabled over a stale process value" do
      config.descriptions_enabled = true # stale: another process turned it off
      AdminSettings.save(values_of(config, login: false), config)
      persisted = AdminSettings.load_text(File.read(path))
      expect(persisted.descriptions_enabled).to eq(false)
      expect(persisted.login_enabled).to eq(false)
      expect(File.read(path)).to contain("descriptions_enabled: false # set by hand")
    end

    it "only applies the settings set by an environment variable, never writes them" do
      configure_file(path, {"login_enabled", "pages_enabled"})
      AdminSettings.save(values_of(config, login: false, search: false, statistics: true), config)
      expect(config.login_enabled).to eq(false)
      expect(config.pages_enabled.search).to eq(false)
      expect(File.read(path)).to eq(CONFIG_TEXT + "statistics_enabled: true\n")
    end

    it "writes nothing with an inline configuration (no file, not config/config.yml), applies in the process, refuses descriptions" do
      configure_file("config/config.yml", inline: true)
      expect(AdminSettings.path).to be_nil
      AdminSettings.save(values_of(config, login: false), config)
      expect(config.login_enabled).to eq(false)
      expect { AdminSettings.save(values_of(config, descriptions: true), config) }.to raise_error(AdminSettings::Error)
      expect(config.descriptions_enabled).to eq(false)
      expect(File.read(path)).to eq(CONFIG_TEXT)
    end

    it "writes the file a symbolic link points to, and keeps the link" do
      link = File.join(dir, "link.yml")
      File.symlink(path, link)
      configure_file(link)
      AdminSettings.save(values_of(config, descriptions: true), config)
      expect(File.symlink?(link)).to eq(true)
      expect(AdminSettings.load_text(File.read(path)).descriptions_enabled).to eq(true)
    end

    it "changes nothing when the file can't be written" do
      File.chmod(dir, 0o500)
      File.chmod(path, 0o440)
      expect(Store.read_only_reason).to eq("preferences_descriptions_read_only_unwritable")
      expect { AdminSettings.save(values_of(config, login: false), config) }.to raise_error(AdminSettings::Error)
      expect(config.login_enabled).to eq(true)
      expect(File.read(path)).to eq(CONFIG_TEXT)
    end

    it "changes nothing when the file can't be updated safely" do
      File.write(path, "{\"descriptions_enabled\": false}")
      expect { AdminSettings.save(values_of(config, descriptions: true), config) }.to raise_error(AdminSettings::Error)
      expect(config.descriptions_enabled).to eq(false)
      expect(File.read(path)).to eq("{\"descriptions_enabled\": false}")
    end

    it "changes nothing when the file is gone" do
      File.delete(path)
      expect { AdminSettings.save(values_of(config, login: false), config) }.to raise_error(AdminSettings::Error)
      expect(config.login_enabled).to eq(true)
    end

    it "changes nothing while another save holds the lock" do
      AdminSettings.lock_timeout = 200.milliseconds
      begin
        File.open(dir, "r") do |lock|
          lock.flock_exclusive
          expect { AdminSettings.save(values_of(config, login: false), config) }.to raise_error(AdminSettings::Error)
        end
      ensure
        AdminSettings.lock_timeout = AdminSettings::LOCK_TIMEOUT
      end
      expect(config.login_enabled).to eq(true)
      expect(File.read(path)).to eq(CONFIG_TEXT)
    end
  end
end

Spectator.describe Invidious::Descriptions::Store do
  let(dir) { File.join(Dir.tempdir, "iv-desc-spec-#{Random::Secure.hex(6)}") }
  let(path) { File.join(dir, "custom-config.yml") }
  let(config) { AdminSettings.load_text(CONFIG_TEXT) }

  before_each do
    Dir.mkdir_p(dir)
    File.write(path, CONFIG_TEXT, perm: 0o640)
    configure_file(path)
  end

  after_each do
    FileUtils.rm_rf(dir)
    configure_file(nil)
  end

  private def replace(text)
    temp = path + ".new"
    File.write(temp, text)
    File.rename(temp, path)
  end

  describe ".enabled?" do
    it "is the current value of the file, read again when it changes" do
      config.descriptions_enabled = true # value of the process: stale
      expect(Store.enabled?(config)).to eq(false)
      replace(CONFIG_TEXT.sub("descriptions_enabled: false", "descriptions_enabled: true"))
      expect(Store.enabled?(config)).to eq(true)
      replace(CONFIG_TEXT)
      expect(Store.enabled?(config)).to eq(false)
    end

    it "fails closed when the file can't be read or loaded" do
      config.descriptions_enabled = true
      replace("descriptions_enabled: [")
      expect(Store.enabled?(config)).to eq(false)
      File.delete(path)
      expect(Store.enabled?(config)).to eq(false)
    end

    it "is the value of the process for an environment variable or an inline configuration" do
      config.descriptions_enabled = true
      configure_file(path, {"descriptions_enabled"})
      expect(Store.enabled?(config)).to eq(true)
      configure_file(path, inline: true)
      expect(Store.enabled?(config)).to eq(true)
    end
  end

  describe ".read_only_reason" do
    it "is nil for a writable configuration file" do
      expect(Store.read_only_reason).to be_nil
    end

    it "explains inline configuration (INVIDIOUS_CONFIG)" do
      configure_file(nil, inline: true)
      expect(Store.read_only_reason).to eq("preferences_descriptions_read_only_inline")
    end

    it "explains the environment override (INVIDIOUS_DESCRIPTIONS_ENABLED)" do
      configure_file(path, {"descriptions_enabled"})
      expect(Store.read_only_reason).to eq("preferences_descriptions_read_only_env")
      expect(AdminSettings.env_overrides_from({"INVIDIOUS_DESCRIPTIONS_ENABLED" => "true", "INVIDIOUS_HMAC_KEY" => "x"})).to eq(Set{"descriptions_enabled"})
    end
  end
end

Spectator.describe "descriptions_enabled across processes" do
  let(dir) { File.join(Dir.tempdir, "iv-desc-procs-#{Random::Secure.hex(6)}") }
  let(path) { File.join(dir, "config.yml") }

  before_each do
    Dir.mkdir_p(dir)
    File.write(path, CONFIG_TEXT.sub("descriptions_enabled: false", "descriptions_enabled: true"))
    configure_file(path)
  end

  after_each do
    FileUtils.rm_rf(dir)
    configure_file(nil)
  end

  private def worker(env = {} of String => String) : Process
    Process.new(Process.executable_path.not_nil!, env: {"IV_DESCRIPTIONS_SPEC_WORKER" => path}.merge(env),
      input: :pipe, output: :pipe, error: :inherit)
  end

  private def ask(process : Process) : String
    process.input.puts "request"
    process.input.flush
    process.output.gets.not_nil!
  end

  it "applies a save of one process to the next request of another, fails closed on an unreadable file" do
    other = worker
    begin
      expect(other.output.gets).to eq("ready true")
      expect(ask(other)).to eq("true")

      config = AdminSettings.load_text(File.read(path))
      AdminSettings.save(values_of(config, descriptions: false), config)
      expect(ask(other)).to eq("false") # its configuration, loaded at startup, still says true

      AdminSettings.save(values_of(config, descriptions: true), config)
      expect(ask(other)).to eq("true")

      File.write(path + ".new", "descriptions_enabled: [")
      File.rename(path + ".new", path)
      expect(ask(other)).to eq("false")
    ensure
      other.input.close
      other.wait
    end
  end

  it "serializes concurrent saves of two processes: the file is always complete" do
    savers = Array.new(2) { worker({"IV_DESCRIPTIONS_SPEC_SAVES" => "25"}) }
    reads = 0
    until savers.all?(&.terminated?)
      text = File.read(path)
      expect(text).to start_with(CONFIG_TEXT.lines.first)
      AdminSettings.load_text(text)
      expect(text.scan(/^descriptions_enabled:/m).size).to eq(1)
      reads += 1
      Fiber.yield
    end
    savers.each do |saver|
      expect(saver.output.gets_to_end).to eq("saved\n")
      expect(saver.wait.success?).to eq(true)
    end
    expect(reads).to be > 0
    expect(Dir.children(dir)).to eq(["config.yml"])
    final = File.read(path)
    expect(final.sub(/^descriptions_enabled: (true|false) # set by hand/m, "X")).to eq(CONFIG_TEXT.sub("descriptions_enabled: false # set by hand", "X"))
  end
end

Spectator.describe Invidious::Descriptions::Policy do
  let(dir) { File.join(Dir.tempdir, "iv-desc-policy-#{Random::Secure.hex(6)}") }
  let(path) { File.join(dir, "config.yml") }
  let(config) { AdminSettings.load_text(CONFIG_TEXT) }
  let(admin) { policy_user(POLICY_ADMIN) }
  let(child) { policy_user(POLICY_CHILD) }

  before_each do
    Dir.mkdir_p(dir)
    File.write(path, CONFIG_TEXT)
    configure_file(path)
  end

  after_each do
    FileUtils.rm_rf(dir)
    configure_file(nil)
  end

  private def apply(params, user, sid)
    Policy.apply(params, user, sid, preferences_request, config, HMAC_KEY)
  end

  it "asks for the administrator's change with a token of their session, changes nothing itself" do
    expect(apply(admin_form, admin, ADMIN_SID)).to eq(Policy::Outcome::Change)
    expect(Policy.wanted(admin_form)).to eq(true)
    expect(apply(admin_form(on: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Unchanged)
    expect(File.read(path)).to eq(CONFIG_TEXT)
  end

  it "compares with the current shared value, not the process one" do
    config.descriptions_enabled = true # stale
    expect(apply(admin_form(on: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Unchanged)
    expect(apply(admin_form(on: true), admin, ADMIN_SID)).to eq(Policy::Outcome::Change)
  end

  it "matches the administrator without regard to case (no identity drift)" do
    expect(apply(admin_form, policy_user("PARENT@spec.invalid"), ADMIN_SID)).to eq(Policy::Outcome::Change)
    expect(apply(admin_form, policy_user("parent@spec.invalid.evil"), ADMIN_SID)).to eq(Policy::Outcome::Forbidden)
  end

  it "ignores a form without the marker (older form, other saves): an absent checkbox doesn't turn it off" do
    replace_text = CONFIG_TEXT.sub("descriptions_enabled: false", "descriptions_enabled: true")
    File.write(path, replace_text)
    Store.reset
    expect(apply(admin_form(on: false, marker: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Absent)
    expect(apply(admin_form(on: false, marker: false), child, CHILD_SID)).to eq(Policy::Outcome::Absent)
    expect(apply(HTTP::Params.new, nil, nil)).to eq(Policy::Outcome::Absent)

    # The rest of an older administrator form is still saved, without
    # touching descriptions_enabled
    AdminSettings.save(AdminSettings::Values.from_form(admin_form(on: false, marker: false), config, descriptions_enabled: nil), config)
    persisted = AdminSettings.load_text(File.read(path))
    expect(persisted.descriptions_enabled).to eq(true)
    expect(persisted.pages_enabled.search).to eq(false)
    expect(persisted.captcha_enabled).to eq(false)
  end

  it "refuses an ordinary account, even with a valid token of its own session" do
    expect(apply(admin_form(CHILD_SID), child, CHILD_SID)).to eq(Policy::Outcome::Forbidden)
    expect(apply(admin_form(ADMIN_SID), child, CHILD_SID)).to eq(Policy::Outcome::Forbidden)
    expect(File.read(path)).to eq(CONFIG_TEXT)
  end

  it "refuses anonymous requests" do
    expect(apply(admin_form, nil, nil)).to eq(Policy::Outcome::Forbidden)
    expect(apply(admin_form, nil, ADMIN_SID)).to eq(Policy::Outcome::Forbidden)
  end

  it "refuses a missing, foreign, forged or out of scope token" do
    missing = admin_form
    missing.delete(Policy::CSRF_FIELD)
    expect(apply(missing, admin, ADMIN_SID)).to eq(Policy::Outcome::InvalidToken)

    other_session = admin_form(token: Policy.csrf_token(CHILD_SID, HMAC_KEY))
    expect(apply(other_session, admin, ADMIN_SID)).to eq(Policy::Outcome::InvalidToken)

    forged = admin_form(token: Policy.csrf_token(ADMIN_SID, "another-key"))
    expect(apply(forged, admin, ADMIN_SID)).to eq(Policy::Outcome::InvalidToken)

    other_scope = Invidious::Helpers::Tokens.generate_response(ADMIN_SID, {":playlist_ajax"}, HMAC_KEY)
    expect(apply(admin_form(token: other_scope), admin, ADMIN_SID)).to eq(Policy::Outcome::InvalidToken)

    expect(apply(admin_form(token: "not json"), admin, ADMIN_SID)).to eq(Policy::Outcome::InvalidToken)
    expect(File.read(path)).to eq(CONFIG_TEXT)
  end

  it "refuses a change that can't survive a restart" do
    configure_file(nil, inline: true)
    expect(apply(admin_form, admin, ADMIN_SID)).to eq(Policy::Outcome::ReadOnly)
    configure_file(path, {"descriptions_enabled"})
    expect(apply(admin_form, admin, ADMIN_SID)).to eq(Policy::Outcome::ReadOnly)
    expect(File.read(path)).to eq(CONFIG_TEXT)
  end
end

Spectator.describe "descriptions policy responses" do
  around_each do |example|
    enabled = CONFIG.descriptions_enabled
    begin
      example.call
    ensure
      CONFIG.descriptions_enabled = enabled
    end
  end

  private def context : HTTP::Server::Context
    HTTP::Server::Context.new(HTTP::Request.new("GET", "/watch?v=descvideo01"), HTTP::Server::Response.new(IO::Memory.new))
  end

  it "are private and not stored while the descriptions depend on who asks" do
    CONFIG.descriptions_enabled = false
    env = context
    Invidious::Descriptions.visible?(env)
    expect(env.response.headers["Cache-Control"]?).to eq("private, no-store")
  end

  it "keep their caching otherwise" do
    CONFIG.descriptions_enabled = true
    env = context
    Invidious::Descriptions.visible?(env)
    expect(env.response.headers["Cache-Control"]?).to be_nil
  end
end

# (Runs without a server.)
Spectator.describe "descriptions policy sources" do
  private SRC = File.join(__DIR__, "../../src/invidious")

  it "refuses the registration of the administrator emails whatever the settings" do
    login = File.read(File.join(SRC, "routes/login.cr"))
    expect(login).to contain("        if Invidious::RestrictedMode.admin_email?(email)\n          return Errors.error_template(403, \"restricted_mode_admin_registration\")")
    expect(Invidious::RestrictedMode.admin_email?("parent@spec.invalid", Config.from_yaml(%(admins: ["Parent@Spec.Invalid"])))).to eq(true)
  end

  it "decides the policy before anything else of the preferences is saved" do
    route = File.read(File.join(SRC, "routes/preferences.cr"))
    update = route[route.index!("def self.update")..]
    expect(update.index!("Descriptions::Policy.apply")).to be < update.index!("Invidious::Database::Users.update_preferences")
    expect(route).not_to contain(%(CONFIG.descriptions_enabled = ))
    expect(update.index!("AdminSettings.save")).to be < update.index!("Invidious::Database::Users.update_preferences")
  end

  it "writes the administrator settings in one place only (no whole configuration dump)" do
    route = File.read(File.join(SRC, "routes/preferences.cr"))
    expect(route).not_to contain("File.write")
    expect(route).not_to contain("to_yaml")
    Dir.glob(File.join(SRC, "**/*.cr")).each do |file|
      expect(File.read(file)).not_to match(/File\.write\([^)]*config|CONFIG\.to_yaml/)
    end
  end

  it "only sends the marker and token in the administrator section, unless read-only" do
    view = File.read(File.join(SRC, "views/user/preferences.ecr"))
    admin = view.index!("Invidious::RestrictedMode.admin?(env.get?(\"user\")")
    expect(view.index!("Policy::MARKER")).to be > admin
    expect(view).to match(/<% if descriptions_read_only %>\s*<input id="descriptions_enabled" type="checkbox" disabled/)
  end
end
