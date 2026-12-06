require "../spec_helper"
require "../disposable_pg_helper"
require "file_utils"
require "../../src/invidious/exceptions.cr"
require "../../src/invidious/jobs.cr"
require "../../src/invidious/jobs/*"
require "../../src/invidious/config.cr"
require "../../src/invidious/user/preferences.cr"
require "../../src/invidious/user/user.cr"
require "../../src/invidious/restricted_mode.cr"
require "../../src/invidious/admin_settings.cr"
require "../../src/invidious/descriptions.cr"
require "../../src/invidious/watch_history.cr"
require "../../src/invidious/database/nonces.cr"
require "../../src/invidious/database/migration.cr"
require "../../src/invidious/database/migrator.cr"
require "../../src/invidious/database/migrations/*"

# Allow this file to be executed independently of other specs
{% if !@type.has_constant?("CONFIG") %}
  CONFIG = Config.from_yaml("")
{% end %}

{% if !@type.has_constant?("MAX_ITEMS_PER_PAGE") %}
  MAX_ITEMS_PER_PAGE = 1500
{% end %}

{% if !HTTP::Server::Context::STORE_MAPPINGS.includes?(Invidious::User) %}
  add_context_storage_type(Invidious::User)
{% end %}

{% if !@type.has_constant?("HMAC_KEY") %}
  HMAC_KEY = "spec-hmac-key-not-a-secret"
{% end %}

# The tokens of this form have no nonce, and the examples give the
# descriptions store its own backend: this placeholder is never connected
# (no initial connection). The database examples use IV_DESCRIPTIONS_SPEC_PG.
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
end

# The administrators' saved value, in memory (the database examples use
# `Store::DatabaseBackend`)
private class MemoryBackend < Invidious::Descriptions::Store::Backend
  property saved : Bool? = nil
  property? failing = false
  # The table isn't there (`check_tables` off, migrations not run)
  property? missing = false
  getter reads = 0
  getter writes = 0

  def read : Bool?
    @reads += 1
    raise IO::Error.new("database unavailable (spec)") if failing?
    raise Invidious::Descriptions::Store::MissingTable.new if missing?
    @saved
  end

  # Saved, then the connection is lost before the success is reported
  property? lost_ack = false

  def write(value : Bool) : Nil
    raise IO::Error.new("database unavailable (spec)") if failing?
    raise Invidious::Descriptions::Store::MissingTable.new if missing?
    @writes += 1
    @saved = value
    raise IO::Error.new("connection lost (spec)") if lost_ack?
  end
end

private def use_backend(backend : Invidious::Descriptions::Store::Backend? = MemoryBackend.new, env_override = false)
  Store.configure(env_override: env_override)
  Store.backend = backend
  backend
end

# The administrator settings of *config*, with the changes given
private def values_of(config : Config, *, login : Bool? = nil,
                      statistics : Bool? = nil, popular : Bool? = nil, search : Bool? = nil,
                      feed_menu : Array(String)? = nil, default_home : String? = "",
                      source : String? = "", captcha : Bool? = nil) : AdminSettings::Values
  pages = config.pages_enabled
  AdminSettings::Values.new(
    default_home: default_home == "" ? config.default_user_preferences.default_home : default_home,
    feed_menu: feed_menu || config.default_user_preferences.feed_menu,
    pages_enabled: PagesEnabled.new(trending: pages.trending, popular: popular.nil? ? pages.popular : popular,
      search: search.nil? ? pages.search : search),
    captcha_enabled: captcha.nil? ? config.captcha_enabled : captcha,
    login_enabled: login.nil? ? config.login_enabled : login,
    registration_enabled: config.registration_enabled,
    statistics_enabled: statistics.nil? ? config.statistics_enabled : statistics,
    modified_source_code_url: source == "" ? config.modified_source_code_url : source,
  )
end

# Runs `getfacl` (ACL entries of *path*, without the header), nil when the
# tool or ACLs aren't available
private def acl_of(path : String) : String?
  output = IO::Memory.new
  status = Process.run("getfacl", {"--omit-header", "--absolute-names", "--numeric", path}, output: output, error: Process::Redirect::Close)
  status.success? ? output.to_s : nil
rescue File::NotFoundError | IO::Error
  nil
end

private def setfacl(*args : String) : Bool
  Process.run("setfacl", args, output: Process::Redirect::Close, error: Process::Redirect::Close).success?
rescue File::NotFoundError | IO::Error
  false
end

# Fresh, isolated PostgreSQL fixtures for the database examples: each
# example gets its own new, empty, named database (`iv_desc_spec_<pid>_<random>`)
# on a throwaway server given by IV_DESCRIPTIONS_SPEC_PG, see
# `DisposablePg` (spec/disposable_pg_helper.cr) for the procedure and what
# is refused. Nothing is ever dropped, truncated or deleted.
private alias DescriptionsPgFixture = DisposablePg
private DESCRIPTIONS_FIXTURE = "iv_desc_spec_"

# Another Invidious process (this spec binary, run again) using the same
# fixture database (`DisposablePg`): started with an inline configuration
# (INVIDIOUS_CONFIG) and its own environment only, loaded by `Config.load`
# as Invidious does (environment variables included), it answers each line
# read with the current `descriptions_enabled` value (as for each request,
# see `RequestHandler`), or saves the value given on the line ("save true").
if worker_db = ENV["IV_DESCRIPTIONS_SPEC_WORKER_DB"]?
  worker_config = Config.load         # also configures AdminSettings and Store
  DisposablePg.verify_url!(worker_db) # a fixture database only
  Store.backend = Store::DatabaseBackend.new(DB.open(worker_db))
  STDOUT.puts "ready"
  STDOUT.flush
  while line = STDIN.gets
    if line.starts_with?("save ")
      begin
        Store.save(line == "save true")
        STDOUT.puts "saved"
      rescue ex : Store::Error
        STDOUT.puts "refused"
      end
    else
      context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(IO::Memory.new))
      Invidious::Descriptions.within_request(context) { STDOUT.puts Store.enabled?(worker_config) }
    end
    STDOUT.flush
  end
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

private def descriptions_request : HTTP::Request
  HTTP::Request.new("POST", "/preferences/descriptions?referer=%2Ffeed%2Fpopular")
end

# What the description form posts (`descriptions_enabled` *on* or absent)
private def admin_form(sid = ADMIN_SID, on = true, token : String? = nil, marker = true) : HTTP::Params
  params = HTTP::Params.new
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
      text = %("login_enabled": false\nhmac_key: "synthetic"\n)
      expect(AdminSettings.update_text(text, [change("login_enabled", true)])).to eq(%("login_enabled": true\nhmac_key: "synthetic"\n))
    end

    it "refuses a key that appears more than once (quoted or not)" do
      text = %(login_enabled: true\n"login_enabled": false\n)
      expect { AdminSettings.update_text(text, [change("login_enabled", true)]) }.to raise_error(AdminSettings::Error)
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

    it "reuses the trailing comma of a flow mapping, keeps empty and comma-less ones valid" do
      {
        "pages_enabled: {trending: true,}\n"         => "pages_enabled: {trending: true, search: false}\n",
        "pages_enabled: {trending: true , }\n"       => "pages_enabled: {trending: true ,  search: false}\n",
        "pages_enabled: {trending: true}\n"          => "pages_enabled: {trending: true, search: false}\n",
        "pages_enabled: {}\n"                        => "pages_enabled: {search: false}\n",
        "pages_enabled: {trending: true # a, b\n}\n" => "pages_enabled: {trending: true # a, b\n, search: false}\n",
      }.each do |text, expected|
        updated = AdminSettings.update_text(text, [change("pages_enabled.search", false)])
        expect(updated).to eq(expected)
        expect(AdminSettings.load_text(updated).pages_enabled.search).to eq(false)
        expect(AdminSettings.load_text(updated).pages_enabled.trending).to eq(true)
      end
    end

    it "appends the settings the file doesn't have" do
      text = "hmac_key: \"synthetic\"\nlogin_enabled: true"
      updated = AdminSettings.update_text(text, [change("statistics_enabled", false), change("pages_enabled.popular", false)])
      expect(updated).to eq("hmac_key: \"synthetic\"\nlogin_enabled: true\nstatistics_enabled: false\npages_enabled: {popular: false}\n")
      expect(AdminSettings.update_text("", [change("statistics_enabled", false)])).to eq("statistics_enabled: false\n")
      expect(AdminSettings.update_text("# only comments\n", [change("statistics_enabled", false)])).to eq("# only comments\nstatistics_enabled: false\n")
    end

    it "writes strings as escaped scalars" do
      updated = AdminSettings.update_text(CONFIG_TEXT, [change("modified_source_code_url", "https://x.invalid/\"a\"\n# b: c")])
      expect(Config.from_yaml(updated).modified_source_code_url).to eq("https://x.invalid/\"a\"\n# b: c")
      expect(Config.from_yaml(updated).hmac_key).to eq("synthetic-hmac-key")
    end

    it "refuses a file it can't update safely" do
      [%({"login_enabled": true}), "login_enabled: [", "a: 1\n---\nb: 2\n", "a: 1\r\nb: 2\r\n", "a: 1\n...\n", "- a\n"].each do |text|
        expect { AdminSettings.update_text(text, [change("login_enabled", false)]) }.to raise_error(AdminSettings::Error)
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
      AdminSettings.save(values_of(config, login: false, statistics: true), config)
      expect(config.login_enabled).to eq(false)
      expect(config.statistics_enabled).to eq(true)
      text = File.read(path)
      expect(text).to eq(CONFIG_TEXT.sub("'login_enabled' : true", "'login_enabled': false") + "statistics_enabled: true\n")
      expect(text).not_to contain("value-from-the-environment")
      expect(File.info(path).permissions.value).to eq(0o640)
      expect(Dir.children(dir)).to eq(["custom-config.yml"]) # no temporary file left

      # Restart: loaded from the same file
      expect(AdminSettings.load_text(File.read(path)).login_enabled).to eq(false)
    end

    it "writes nothing when nothing differs from the file" do
      before = File.info(path).modification_time
      AdminSettings.save(values_of(config), config)
      expect(File.read(path)).to eq(CONFIG_TEXT)
      expect(File.info(path).modification_time).to eq(before)
    end

    it "never writes nor applies descriptions_enabled (database, see Descriptions::Store)" do
      config.descriptions_enabled = true # differs from the file
      AdminSettings.save(values_of(config, login: false), config)
      expect(File.read(path)).to contain("descriptions_enabled: false # set by hand")
      expect(config.descriptions_enabled).to eq(true)
      expect(AdminSettings::TOP_KEYS).not_to contain("descriptions_enabled")
      expect(AdminSettings.env_overrides_from({"INVIDIOUS_DESCRIPTIONS_ENABLED" => "false"})).to be_empty
    end

    it "only applies the settings set by an environment variable, never writes them" do
      configure_file(path, {"login_enabled", "pages_enabled"})
      AdminSettings.save(values_of(config, login: false, search: false, statistics: true), config)
      expect(config.login_enabled).to eq(false)
      expect(config.pages_enabled.search).to eq(false)
      expect(File.read(path)).to eq(CONFIG_TEXT + "statistics_enabled: true\n")
    end

    it "writes nothing with an inline configuration (no file, not config/config.yml), applies in the process" do
      configure_file("config/config.yml", inline: true)
      expect(AdminSettings.path).to be_nil
      AdminSettings.save(values_of(config, login: false), config)
      expect(config.login_enabled).to eq(false)
      expect(File.read(path)).to eq(CONFIG_TEXT)
    end

    it "writes the file a symbolic link points to, and keeps the link" do
      link = File.join(dir, "link.yml")
      File.symlink(path, link)
      configure_file(link)
      AdminSettings.save(values_of(config, statistics: true), config)
      expect(File.symlink?(link)).to eq(true)
      expect(AdminSettings.load_text(File.read(path)).statistics_enabled).to eq(true)
    end

    it "changes nothing when the file can't be written (permissions)" do
      File.chmod(dir, 0o500)
      File.chmod(path, 0o440)
      # A process that bypasses the permissions (CAP_DAC_OVERRIDE, root)
      # can still write: the next example fails the replacement instead
      writable = begin
        File.write(File.join(dir, ".probe"), "")
        true
      rescue File::Error
        false
      end
      skip "this process can write to a read-only directory (privileged)" if writable
      expect { AdminSettings.save(values_of(config, login: false), config) }.to raise_error(AdminSettings::Error)
      expect(config.login_enabled).to eq(true)
      expect(File.read(path)).to eq(CONFIG_TEXT)
    end

    it "changes nothing when the file can't be replaced, whatever the privileges of the process" do
      AdminSettings.before_replace = ->(temp : String) { raise File::Error.new("replacement refused (spec)", file: temp) }
      begin
        expect { AdminSettings.save(values_of(config, login: false), config) }.to raise_error(AdminSettings::Error)
      ensure
        AdminSettings.before_replace = nil
      end
      expect(config.login_enabled).to eq(true)
      expect(File.read(path)).to eq(CONFIG_TEXT)
      expect(Dir.children(dir)).to eq(["custom-config.yml"]) # no temporary file left
    end

    it "refuses the save, and doesn't undo it, when the mode of the file changes during the save" do
      File.chmod(path, 0o640)
      # An operator tightens the mode after the save read it
      AdminSettings.before_replace = ->(temp : String) { File.chmod(path, 0o600); nil }
      begin
        expect { AdminSettings.save(values_of(config, login: false), config) }.to raise_error(AdminSettings::Error, /changed during the save/)
      ensure
        AdminSettings.before_replace = nil
      end
      expect(File.info(path).permissions.value).to eq(0o600)
      expect(File.read(path)).to eq(CONFIG_TEXT)
      expect(config.login_enabled).to eq(true)
      expect(Dir.children(dir)).to eq(["custom-config.yml"]) # no temporary file left
    end

    it "does nothing, the file not even looked for, when no instance setting changed" do
      File.delete(path) # moved since startup
      AdminSettings.save(values_of(config, login: false), config, changed: Set(Array(String)).new)
      expect(config.login_enabled).to eq(true)
      expect(File.exists?(path)).to eq(false)
      # A change still needs the file
      expect { AdminSettings.save(values_of(config, login: false), config, changed: Set{["login_enabled"]}) }.to raise_error(AdminSettings::Error)
      expect(config.login_enabled).to eq(true)
    end

    it "keeps the owner, group and mode (special bits included) of the file" do
      groups = `id -G`.split.map(&.to_i)
      other = groups.find { |gid| gid != groups.first }
      File.chown(path, gid: other) if other # not the primary group of the process
      File.chmod(path, 0o2640)
      before = File.info(path)
      AdminSettings.save(values_of(config, login: false), config)
      after = File.info(path)
      expect(AdminSettings.load_text(File.read(path)).login_enabled).to eq(false)
      expect({after.owner_id, after.group_id, after.permissions.value, after.flags.set_group?})
        .to eq({before.owner_id, before.group_id, 0o640, true})
    end

    it "keeps the ACL entries of the file, and doesn't add the default ACL of the directory" do
      skip "no ACL support (getfacl/setfacl, file system)" unless setfacl("-m", "u:65534:r", path)
      before = acl_of(path).not_nil!
      expect(before).to contain("user:65534:r--")
      # A new file of the directory would get this entry
      skip "no default ACL support" unless setfacl("-d", "-m", "u:65533:rw", dir)
      AdminSettings.save(values_of(config, login: false), config)
      expect(AdminSettings.load_text(File.read(path)).login_enabled).to eq(false)
      expect(acl_of(path)).to eq(before)

      setfacl("-b", path) # no ACL: none is added
      plain = acl_of(path)
      AdminSettings.save(values_of(config, login: true), config)
      expect(acl_of(path)).to eq(plain)
      expect(acl_of(path)).not_to contain("65533")
    end

    it "never writes nor applies allow_clear_watch_history (database, see WatchHistory::Store)" do
      config.allow_clear_watch_history = false # differs from the file (default: true)
      AdminSettings.save(values_of(config, login: false), config)
      expect(File.read(path)).not_to contain("allow_clear_watch_history")
      expect(config.allow_clear_watch_history).to eq(false)
      expect(AdminSettings::TOP_KEYS).not_to contain("allow_clear_watch_history")
      expect(AdminSettings.env_overrides_from({"INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY" => "false"})).to be_empty
      expect(AdminSettings.baseline(config)).not_to contain("allow_clear_watch_history")

      # A configuration file that sets it (the value used while nothing is
      # saved in the database) keeps it, byte for byte
      text = CONFIG_TEXT + "allow_clear_watch_history: false # set by hand\n"
      File.write(path, text)
      AdminSettings.save(values_of(config, login: true, statistics: true), config)
      expect(File.read(path)).to eq(text + "statistics_enabled: true\n")
    end

    it "keeps the other administrator's changes when two stale forms are saved, in both orders" do
      {true, false}.each do |search_first|
        File.write(path, CONFIG_TEXT)
        running = AdminSettings.load_text(CONFIG_TEXT)
        rendered = AdminSettings::Values.of(running) # both forms rendered now
        # One turns Search off, the other changes CAPTCHA, statistics and
        # the source URL
        search = values_of(running, search: false)
        others = values_of(running, captcha: false, statistics: true, source: "https://other.invalid/fork")
        saves = [search, others]
        saves.reverse! unless search_first
        saves.each { |values| AdminSettings.save(values, running, changed: values.changed_from(rendered)) }

        {AdminSettings.load_text(File.read(path)), running}.each do |result|
          expect(result.pages_enabled.search).to eq(false)
          expect(result.captcha_enabled).to eq(false)
          expect(result.statistics_enabled).to eq(true)
          expect(result.modified_source_code_url).to eq("https://other.invalid/fork")
          expect(result.login_enabled).to eq(true)
          expect(result.pages_enabled.trending).to eq(true)
        end
      end
    end

    it "only takes the settings the form changed (baseline), refuses a form without a valid baseline" do
      rendered = AdminSettings.baseline(config)
      body = HTTP::Params.new
      body[AdminSettings::BASELINE_FIELD] = rendered
      values = values_of(config, search: false, login: false)
      expect(AdminSettings.changes(values, body)).to eq(Set{["pages_enabled", "search"], ["login_enabled"]})
      expect(AdminSettings.changes(values_of(config), body)).to be_empty

      ["", "not json", "{}", %({"login_enabled": "true"}), rendered.sub(%("login_enabled"), %("other_setting"))].each do |broken|
        body[AdminSettings::BASELINE_FIELD] = broken
        expect { AdminSettings.changes(values, body) }.to raise_error(AdminSettings::StaleForm)
      end
      expect { AdminSettings.changes(values, HTTP::Params.new) }.to raise_error(AdminSettings::StaleForm)
    end

    it "never writes Popular while only INVIDIOUS_POPULAR_ENABLED sets it, Trending and Search stay writable" do
      configure_file(path, AdminSettings.env_overrides_from({"INVIDIOUS_POPULAR_ENABLED" => "false"}))
      running = AdminSettings.load_text(CONFIG_TEXT)
      running.pages_enabled = running.pages_enabled.copy_with(popular: false) # the environment value
      values = values_of(running, captcha: false, search: false)
      AdminSettings.save(values, running) # every setting of the form
      text = File.read(path)
      expect(text).not_to contain("popular")
      expect(AdminSettings.load_text(text).pages_enabled.search).to eq(false)
      expect(AdminSettings.load_text(text).captcha_enabled).to eq(false)
      expect(running.pages_enabled.popular).to eq(false)

      # Changed by the administrator: applied in the process only
      AdminSettings.save(values_of(running, popular: true), running)
      expect(running.pages_enabled.popular).to eq(true)
      expect(File.read(path)).not_to contain("popular")

      # When the file sets it, it wins over the variable: it is written
      File.write(path, CONFIG_TEXT.sub("trending: true # kept", "trending: true # kept\n  popular: true"))
      AdminSettings.save(values_of(running, popular: false), running)
      expect(AdminSettings.load_text(File.read(path)).pages_enabled.popular).to eq(false)
    end

    it "changes nothing when the file can't be updated safely" do
      File.write(path, "{\"login_enabled\": true}")
      expect { AdminSettings.save(values_of(config, login: false), config) }.to raise_error(AdminSettings::Error)
      expect(config.login_enabled).to eq(true)
      expect(File.read(path)).to eq("{\"login_enabled\": true}")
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
  let(config) { AdminSettings.load_text(CONFIG_TEXT) } # descriptions_enabled: false
  let(backend) { MemoryBackend.new }

  before_each { use_backend(backend) }
  after_each { use_backend(nil) }

  private def request_context : HTTP::Server::Context
    HTTP::Server::Context.new(HTTP::Request.new("GET", "/watch?v=descvideo01"), HTTP::Server::Response.new(IO::Memory.new))
  end

  describe ".state" do
    it "is the configuration value (file, inline or default) only while nothing is saved" do
      expect(Store.state(config)).to eq(Store::State.new(false, Store::Source::Configuration))
      expect(Store.state(Config.from_yaml(""))).to eq(Store::State.new(true, Store::Source::Configuration))
      configure_file(nil, inline: true) # inline INVIDIOUS_CONFIG: same rules
      expect(Store.state(config)).to eq(Store::State.new(false, Store::Source::Configuration))
    end

    it "is the saved value over the configuration, both ways" do
      backend.saved = true
      expect(Store.state(config)).to eq(Store::State.new(true, Store::Source::Database))
      backend.saved = false
      expect(Store.state(Config.from_yaml(""))).to eq(Store::State.new(false, Store::Source::Database))
    end

    it "is the INVIDIOUS_DESCRIPTIONS_ENABLED value over the saved one, false included, without reading it" do
      backend.saved = true
      use_backend(backend, env_override: true)
      expect(Store.state(config)).to eq(Store::State.new(false, Store::Source::Environment)) # env value false
      backend.saved = false
      env_true = Config.from_yaml("descriptions_enabled: true")
      expect(Store.state(env_true)).to eq(Store::State.new(true, Store::Source::Environment))
      expect(backend.reads).to eq(0)
      expect(Store.read_only_reason).to eq("preferences_descriptions_read_only_env")
    end

    it "fails closed when the saved value can't be read, never falls back to the configuration" do
      backend.failing = true
      expect(Store.state(Config.from_yaml(""))).to eq(Store::State.new(false, Store::Source::Unavailable))
      expect(Invidious::Descriptions.visible_to?(policy_user(POLICY_CHILD), Config.from_yaml(%(admins: ["#{POLICY_ADMIN}"])))).to eq(false)
      # Administrators still see them
      expect(Invidious::Descriptions.visible_to?(policy_user(POLICY_ADMIN), Config.from_yaml(%(admins: ["#{POLICY_ADMIN}"])))).to eq(true)
      expect(Store.notice(Store.state(config))).to eq("preferences_descriptions_unavailable")
    end

    it "fails closed when the table is missing, never as if nothing was saved, with a notice for the administrators" do
      backend.missing = true
      expect(Store.state(Config.from_yaml(""))).to eq(Store::State.new(false, Store::Source::MissingTable))
      admins = Config.from_yaml(%(admins: ["#{POLICY_ADMIN}"]))
      expect(Invidious::Descriptions.visible_to?(policy_user(POLICY_CHILD), admins)).to eq(false)
      expect(Invidious::Descriptions.visible_to?(nil, admins)).to eq(false)
      expect(Invidious::Descriptions.visible_to?(policy_user(POLICY_ADMIN), admins)).to eq(true)
      expect(Store.notice(Store.state(config))).to eq("preferences_descriptions_missing_table")

      backend.missing = false # empty table: nothing saved, no notice
      expect(Store.state(config)).to eq(Store::State.new(false, Store::Source::Configuration))
      expect(Store.notice(Store.state(config))).to be_nil
    end

    it "is read again for each request (another process's change applies), once within a request" do
      backend.saved = true
      Invidious::Descriptions.within_request(request_context) do
        expect(Store.enabled?(config)).to eq(true)
        backend.saved = false                      # another process
        expect(Store.enabled?(config)).to eq(true) # same request: one value
      end
      expect(backend.reads).to eq(1)
      Invidious::Descriptions.within_request(request_context) do
        expect(Store.enabled?(config)).to eq(false) # next request
      end
      expect(Store.enabled?(config)).to eq(false) # outside of a request: read each time
      expect(Store.enabled?(config)).to eq(false)
      expect(backend.reads).to eq(4)
    end
  end

  describe ".save" do
    it "saves the value (shared), whatever the configuration source, and applies it to the current request" do
      configure_file(nil, inline: true)
      Invidious::Descriptions.within_request(request_context) do
        expect(Store.enabled?(config)).to eq(false)
        Store.save(true)
        expect(Store.enabled?(config)).to eq(true)
      end
      expect(backend.saved).to eq(true)
      expect(Store.read_only_reason).to be_nil
    end

    it "refuses when INVIDIOUS_DESCRIPTIONS_ENABLED is set, saves nothing" do
      use_backend(backend, env_override: true)
      expect { Store.save(true) }.to raise_error(Store::Error)
      expect(backend.writes).to eq(0)
    end

    it "raises an error without the database error message when it can't save" do
      backend.failing = true
      expect { Store.save(false) }.to raise_error(Store::OutcomeUnknown, "can't be saved (IO::Error), it may or may not have been saved")
      backend.failing = false
      expect(backend.saved).to be_nil
    end

    it "reports an unknown outcome, not a refusal, when the save may have been applied" do
      backend.lost_ack = true
      expect { Store.save(false) }.to raise_error(Store::OutcomeUnknown)
      expect(backend.saved).to eq(false) # it was
      # A refusal (nothing saved) is not reported as unknown
      backend.lost_ack = false
      backend.missing = true
      begin
        Store.save(true)
      rescue ex : Store::Error
        expect(ex.is_a?(Store::OutcomeUnknown)).to eq(false)
      end
      expect(backend.saved).to eq(false)
    end

    it "raises when the table is missing, saves nothing" do
      backend.missing = true
      expect { Store.save(true) }.to raise_error(Store::MissingTable)
      expect(backend.writes).to eq(0)
    end
  end
end

# The fixture harness itself (runs without a database)
Spectator.describe "descriptions database fixtures" do
  it "accepts a loopback throwaway server only" do
    expect(DescriptionsPgFixture.admin_uri("postgres://u:p@127.0.0.1:55432/postgres").host).to eq("127.0.0.1")
    expect(DescriptionsPgFixture.admin_uri("postgresql://u@localhost/postgres?sslmode=disable").host).to eq("localhost")
    expect(DescriptionsPgFixture.admin_uri("postgres://u@[::1]:5432/postgres").path).to eq("/postgres")
    {
      "postgres://kemal:pw@db.invalid/invidious",         # external host
      "postgres://kemal:pw@invidious-db:5432/invidious",  # compose service
      "postgres://u@10.0.0.5/postgres",                   # not loopback
      "mysql://u@127.0.0.1/postgres",                     # not PostgreSQL
      "postgres://u@127.0.0.1/postgres?host=/var/run/pg", # redirected
      "postgres://u@127.0.0.1",                           # no database
      "not a url",
    }.each do |raw|
      expect { DescriptionsPgFixture.admin_uri(raw) }.to raise_error(DescriptionsPgFixture::Refused)
    end
  end

  it "refuses a server that isn't a throwaway one, before creating anything" do
    expect(DisposablePg.server_problem(0, ["postgres", "template0", "template1"], 0)).to be_nil
    expect(DisposablePg.server_problem(0, ["iv_desc_spec_42_0123456789abcdef", "postgres", "template0", "template1"], 0)).to be_nil
    # An empty administration database next to an application database
    expect(DisposablePg.server_problem(0, ["invidious", "postgres", "template0", "template1"], 0)).not_to be_nil
    expect(DisposablePg.server_problem(1, ["postgres", "template0", "template1"], 0)).not_to be_nil
    expect(DisposablePg.server_problem(0, ["postgres", "template0", "template1"], 1)).not_to be_nil # an application role
    expect { DisposablePg.create("postgres://u@127.0.0.1/postgres", "iv_other_") }.to raise_error(DisposablePg::Refused)
  end

  it "builds fixture URLs for fixture names only" do
    admin = DescriptionsPgFixture.admin_uri("postgres://u:p@127.0.0.1:55432/postgres?sslmode=disable")
    expect(DescriptionsPgFixture.url_for(admin, "iv_desc_spec_42_0123456789abcdef"))
      .to eq("postgres://u:p@127.0.0.1:55432/iv_desc_spec_42_0123456789abcdef?sslmode=disable")
    {"invidious", "postgres", "iv_desc_spec_", %(iv_desc_spec_1_0123456789abcdef"; x)}.each do |name|
      expect { DescriptionsPgFixture.url_for(admin, name) }.to raise_error(DescriptionsPgFixture::Refused)
    end
  end
end

# A real PostgreSQL database: one new, verified fixture database per example
# (`DescriptionsPgFixture`, IV_DESCRIPTIONS_SPEC_PG). Skipped otherwise.
Spectator.describe "descriptions_enabled in the database" do
  let(db_url) { ENV[DescriptionsPgFixture::ENV_KEY]? }

  # Started with its own environment only (`clear_env`): nothing of the
  # parent's (INVIDIOUS_DESCRIPTIONS_ENABLED, INVIDIOUS_CONFIG_FILE...),
  # *env* added. Waits for it to be ready (`Config.load` may print
  # warnings first).
  private def worker(url : String, config_text : String, env = {} of String => String) : Process
    process = Process.new(Process.executable_path.not_nil!,
      env: {"IV_DESCRIPTIONS_SPEC_WORKER_DB" => url, "INVIDIOUS_CONFIG" => config_text}.merge(env),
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

  # A synthetic inline configuration for a worker (no file, as with the
  # standard docker-compose.yml); its database URL is never used (the
  # worker uses its fixture database)
  private def inline(extra = "") : String
    "hmac_key: \"synthetic\"\ndatabase_url: postgres://unused.invalid/unused\n#{extra}"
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

  # A new, empty, verified fixture database (never an existing one)
  private def fresh(url : String, & : DB::Database ->)
    fixture = DescriptionsPgFixture.create(url, DESCRIPTIONS_FIXTURE)
    DB.open(fixture.url) do |db|
      DescriptionsPgFixture.verify!(db, fixture.name, empty: true)
      yield db
    end
  end

  private def startup_sql : String
    File.read(File.join(__DIR__, "../../config/sql/descriptions_setting.sql"))
  end

  private def migration_versions(db : DB::Database) : Array(Int64)
    db.query_all("SELECT version FROM public.invidious_migrations ORDER BY version", as: Int64)
  end

  it "creates the table additively, startup SQL (check_tables, docker init) then migrations, idempotent" do
    url = db_url
    skip "IV_DESCRIPTIONS_SPEC_PG not set" if url.nil?
    fresh(url) do |db|
      backend = Store::DatabaseBackend.new(db)
      # No table yet: not the same as nothing saved (fails closed)
      expect { backend.read }.to raise_error(Store::MissingTable)
      expect { backend.write(true) }.to raise_error(Store::MissingTable)
      use_backend(backend)
      begin
        expect(Store.state(Config.from_yaml(""))).to eq(Store::State.new(false, Store::Source::MissingTable))
      ensure
        use_backend(nil)
      end

      2.times { db.using_connection { |conn| conn.as(PG::Connection).exec_all(startup_sql) } }
      expect(backend.read).to be_nil # no row
      2.times { Invidious::Database::Migrator.new(db).migrate }
      expect(migration_versions(db)).to eq((1_i64..12_i64).to_a) # each once
      backend.write(false)
      backend.write(true)
      expect(backend.read).to eq(true)
      expect(db.query_one("SELECT count(*) FROM public.descriptions_setting", as: Int64)).to eq(1)
      expect { db.exec("INSERT INTO public.descriptions_setting (id, enabled) VALUES (false, true)") }.to raise_error(PQ::PQError)
    end
  end

  it "creates the table additively, migrations then startup SQL, idempotent" do
    url = db_url
    skip "IV_DESCRIPTIONS_SPEC_PG not set" if url.nil?
    fresh(url) do |db|
      backend = Store::DatabaseBackend.new(db)
      2.times { Invidious::Database::Migrator.new(db).migrate }
      expect(migration_versions(db)).to eq((1_i64..12_i64).to_a) # each once
      expect(backend.read).to be_nil
      2.times { db.using_connection { |conn| conn.as(PG::Connection).exec_all(startup_sql) } }
      expect(backend.read).to be_nil
      backend.write(true)
      expect(backend.read).to eq(true)
    end
  end

  it "fails closed on a database error other than a missing table" do
    url = db_url
    skip "IV_DESCRIPTIONS_SPEC_PG not set" if url.nil?
    fresh(url) do |db|
      db.exec("CREATE TABLE public.descriptions_setting (id boolean PRIMARY KEY, enabled text NOT NULL)")
      db.exec("INSERT INTO public.descriptions_setting VALUES (true, 'not a boolean')")
      use_backend(Store::DatabaseBackend.new(db))
      begin
        expect(Store.state(Config.from_yaml(""))).to eq(Store::State.new(false, Store::Source::Unavailable))
      ensure
        use_backend(nil)
      end
    end
  end

  it "is shared by processes with an inline configuration, kept across restarts, env first" do
    raw = db_url
    skip "IV_DESCRIPTIONS_SPEC_PG not set" if raw.nil?
    fixture = DescriptionsPgFixture.create(raw, DESCRIPTIONS_FIXTURE)
    url = fixture.url
    DB.open(url) do |db|
      DescriptionsPgFixture.verify!(db, fixture.name, empty: true)
      db.using_connection { |conn| conn.as(PG::Connection).exec_all(startup_sql) }
    end

    # Each started worker is stopped, even when the next one can't start
    workers = [] of Process
    begin
      workers << worker(url, inline)
      workers << worker(url, inline)
      first, second = workers
      expect(say(second, "request")).to eq("true") # nothing saved: configuration default

      expect(say(first, "save false")).to eq("saved")
      expect(say(second, "request")).to eq("false") # next request of the other process
      expect(say(first, "request")).to eq("false")
    ensure
      workers.each { |process| stop(process) }
    end

    # Restart, with a configuration that says true: the saved value wins
    restarted = worker(url, inline("descriptions_enabled: true\n"))
    begin
      expect(say(restarted, "request")).to eq("false")
      expect(say(restarted, "save true")).to eq("saved")
      expect(say(restarted, "request")).to eq("true")
    ensure
      stop(restarted)
    end

    # INVIDIOUS_DESCRIPTIONS_ENABLED=false (parsed by `Config.load`) wins
    # over the saved true and over the configuration (true): only the
    # environment value can give false here. It can't be saved.
    overridden = worker(url, inline("descriptions_enabled: true\n"), {Store::ENV_KEY => "false"})
    begin
      expect(say(overridden, "request")).to eq("false")
      expect(say(overridden, "save true")).to eq("refused")
    ensure
      stop(overridden)
    end
    # The same with INVIDIOUS_DESCRIPTIONS_ENABLED=true over a saved false
    # and a configuration that says false: only the environment value can
    # give true here. It can't be saved.
    saver = worker(url, inline)
    begin
      expect(say(saver, "save false")).to eq("saved")
      expect(say(saver, "request")).to eq("false")
    ensure
      stop(saver)
    end
    overridden = worker(url, inline("descriptions_enabled: false\n"), {Store::ENV_KEY => "true"})
    begin
      expect(say(overridden, "request")).to eq("true")
      expect(say(overridden, "save true")).to eq("refused")
    ensure
      stop(overridden)
    end
    DB.open(url) do |db|
      expect(db.query_one("SELECT enabled FROM public.descriptions_setting", as: Bool)).to eq(false)
      expect(Dir.glob(File.join(Dir.current, "config", "*.yml.*.tmp"))).to be_empty
    end
  end
end

Spectator.describe Invidious::Descriptions::Policy do
  let(config) { AdminSettings.load_text(CONFIG_TEXT) } # descriptions_enabled: false
  let(admin) { policy_user(POLICY_ADMIN) }
  let(child) { policy_user(POLICY_CHILD) }
  let(backend) { MemoryBackend.new }

  before_each { use_backend(backend) }
  after_each { use_backend(nil) }

  private def apply(params, user, sid)
    Policy.apply(params, user, sid, descriptions_request, config, HMAC_KEY)
  end

  it "asks for the administrator's change with a token of their session, changes nothing itself" do
    expect(apply(admin_form, admin, ADMIN_SID)).to eq(Policy::Outcome::Change)
    expect(Policy.wanted(admin_form)).to eq(true)
    backend.saved = false
    expect(apply(admin_form(on: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Unchanged) # already saved
    expect(backend.writes).to eq(0)
  end

  it "saves an explicit choice while nothing is saved, even the configuration value" do
    # Empty table, the configuration says false: false is still saved, so
    # that a later configuration change doesn't override the choice
    expect(Store.state(config).source.configuration?).to eq(true)
    expect(apply(admin_form(on: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Change)
    expect(apply(admin_form(on: true), admin, ADMIN_SID)).to eq(Policy::Outcome::Change)
  end

  it "never reports success when the saved value can't be read or the table is missing, false included" do
    backend.failing = true
    expect(apply(admin_form(on: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Unavailable)
    expect(apply(admin_form(on: true), admin, ADMIN_SID)).to eq(Policy::Outcome::Unavailable)
    backend.failing = false
    backend.missing = true
    expect(apply(admin_form(on: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Unavailable)
    expect(apply(admin_form(on: true), admin, ADMIN_SID)).to eq(Policy::Outcome::Unavailable)
    expect(Policy::Outcome::Unavailable.error?).to eq(true)
    # Authorization first
    expect(apply(admin_form(CHILD_SID), child, CHILD_SID)).to eq(Policy::Outcome::Forbidden)
    expect(apply(admin_form(token: "not json"), admin, ADMIN_SID)).to eq(Policy::Outcome::InvalidToken)
    expect(backend.writes).to eq(0)
  end

  it "compares with the current shared value, not the process one" do
    backend.saved = true # saved by another process; the configuration says false
    expect(apply(admin_form(on: true), admin, ADMIN_SID)).to eq(Policy::Outcome::Unchanged)
    expect(apply(admin_form(on: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Change)
  end

  it "matches the administrator without regard to case (no identity drift)" do
    expect(apply(admin_form, policy_user("PARENT@spec.invalid"), ADMIN_SID)).to eq(Policy::Outcome::Change)
    expect(apply(admin_form, policy_user("parent@spec.invalid.evil"), ADMIN_SID)).to eq(Policy::Outcome::Forbidden)
  end

  it "ignores a form without the marker (older form): an absent checkbox doesn't turn it off" do
    backend.saved = true
    expect(apply(admin_form(on: false, marker: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Absent)
    expect(apply(admin_form(on: false, marker: false), child, CHILD_SID)).to eq(Policy::Outcome::Absent)
    expect(apply(HTTP::Params.new, nil, nil)).to eq(Policy::Outcome::Absent)
    expect(backend.saved).to eq(true)
  end

  it "refuses an ordinary account, even with a valid token of its own session" do
    expect(apply(admin_form(CHILD_SID), child, CHILD_SID)).to eq(Policy::Outcome::Forbidden)
    expect(apply(admin_form(ADMIN_SID), child, CHILD_SID)).to eq(Policy::Outcome::Forbidden)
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
    preferences_scope = Invidious::Helpers::Tokens.generate_response(ADMIN_SID, {":preferences"}, HMAC_KEY)
    expect(apply(admin_form(token: preferences_scope), admin, ADMIN_SID)).to eq(Policy::Outcome::InvalidToken)

    expect(apply(admin_form(token: "not json"), admin, ADMIN_SID)).to eq(Policy::Outcome::InvalidToken)
  end

  it "is read-only only for INVIDIOUS_DESCRIPTIONS_ENABLED, not for an inline configuration" do
    configure_file(nil, inline: true)
    expect(apply(admin_form, admin, ADMIN_SID)).to eq(Policy::Outcome::Change)
    use_backend(backend, env_override: true)
    expect(apply(admin_form, admin, ADMIN_SID)).to eq(Policy::Outcome::ReadOnly)
    # Even when the form asks for the environment value (false here)
    expect(apply(admin_form(on: false), admin, ADMIN_SID)).to eq(Policy::Outcome::ReadOnly)
    configure_file(nil)
  end
end

Spectator.describe "descriptions policy responses" do
  around_each do |example|
    enabled = CONFIG.descriptions_enabled
    use_backend(MemoryBackend.new)
    begin
      example.call
    ensure
      CONFIG.descriptions_enabled = enabled
      use_backend(nil)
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

  it "are not stored while the administrators can switch the descriptions off (no stale shared copy)" do
    CONFIG.descriptions_enabled = true # nothing saved: the configuration says true
    env = context
    expect(Invidious::Descriptions.visible?(env)).to eq(true)
    expect(env.response.headers["Cache-Control"]?).to eq("private, no-store")

    backend = MemoryBackend.new
    backend.saved = true
    use_backend(backend)
    env = context
    Invidious::Descriptions.within_request(env) { expect(Invidious::Descriptions.visible?).to eq(true) }
    expect(env.response.headers["Cache-Control"]?).to eq("private, no-store")
  end

  it "fail closed and are not stored when the table is missing" do
    backend = MemoryBackend.new
    backend.missing = true
    use_backend(backend)
    CONFIG.descriptions_enabled = true
    env = context
    expect(Invidious::Descriptions.visible?(env)).to eq(false)
    expect(env.response.headers["Cache-Control"]?).to eq("private, no-store")
  end

  it "keep their caching when INVIDIOUS_DESCRIPTIONS_ENABLED=true (fixed until restart)" do
    use_backend(MemoryBackend.new, env_override: true)
    CONFIG.descriptions_enabled = true
    env = context
    expect(Invidious::Descriptions.visible?(env)).to eq(true)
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

  it "saves descriptions_enabled from its own route only, after the policy, never from the preferences form" do
    route = File.read(File.join(SRC, "routes/preferences.cr"))
    start = route.index!("def self.update(env)")
    update = route[start...route.index!("env.redirect referer\n  end", start)]
    expect(update).not_to contain("Descriptions::Policy")
    expect(update).not_to contain("Descriptions::Store")
    expect(update.index!("AdminSettings.save")).to be < update.index!("Invidious::Database::Users.update_preferences")
    expect(route).not_to contain(%(CONFIG.descriptions_enabled = ))

    start = route.index!("def self.update_descriptions")
    descriptions = route[start...route.index!("def self.update_watch_history", start)]
    expect(descriptions.index!("Descriptions::Policy.apply")).to be < descriptions.index!("Descriptions::Store.save")
    expect(descriptions).not_to contain("AdminSettings")
    expect(descriptions).not_to contain("update_preferences")
    # A save that can't be made or checked is never reported as done
    expect(descriptions).to match(/when \.unavailable\?\s+then return Errors\.error_template\(503, /)

    routing = File.read(File.join(SRC, "routing.cr"))
    expect(routing).to contain(%(post "/preferences/descriptions", Routes::PreferencesRoute, :update_descriptions))
  end

  it "writes the administrator settings in one place only (no whole configuration dump)" do
    route = File.read(File.join(SRC, "routes/preferences.cr"))
    expect(route).not_to contain("File.write")
    expect(route).not_to contain("to_yaml")
    Dir.glob(File.join(SRC, "**/*.cr")).each do |file|
      expect(File.read(file)).not_to match(/File\.write\([^)]*config|CONFIG\.to_yaml/)
    end
  end

  it "has its own form for the descriptions in the administrator section, next to Search, unless read-only" do
    view = File.read(File.join(SRC, "views/user/preferences.ecr"))
    admin = view.index!("Invidious::RestrictedMode.admin?(env.get?(\"user\")")
    search = view.index!(%(id="search_enabled"))
    checkbox = view.index!(%(name="descriptions_enabled" id="descriptions_enabled" type="checkbox" form="descriptions_policy"))
    main_form_end = view.index!("</form>")
    own_form = view.index!(%(<form id="descriptions_policy" action="/preferences/descriptions?referer=))
    expect(admin < search && search < checkbox && checkbox < main_form_end && main_form_end < own_form).to eq(true)
    expect(view.index!("Policy::MARKER")).to be > own_form # marker and token only in its own form
    expect(view.index!("Policy::CSRF_FIELD")).to be > own_form
    expect(view).to contain(%(<button type="submit" form="descriptions_policy"))
    expect(view).to match(/<% if descriptions_read_only %>\s*<input id="descriptions_enabled" type="checkbox" disabled/)
    expect(view).to contain("<% if descriptions_csrf_token && !descriptions_read_only %>")
    # The administrators are told why (database unreadable, table missing)
    expect(view).to contain(%(<% if descriptions_notice = descriptions_state.try { |state| Invidious::Descriptions::Store.notice(state) } %>))
    locale = JSON.parse(File.read(File.join(__DIR__, "../../locales/en-US.json")))
    {"preferences_descriptions_unavailable", "preferences_descriptions_missing_table"}.each do |key|
      expect(locale[key]?).not_to be_nil
    end
    expect(locale["preferences_descriptions_missing_table"].as_s).to contain("check_tables")
    expect(locale["preferences_descriptions_missing_table"].as_s).to contain("--migrate")
  end
end
