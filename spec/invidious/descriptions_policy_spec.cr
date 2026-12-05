require "../spec_helper"
require "file_utils"
require "../../src/invidious/config.cr"
require "../../src/invidious/user/preferences.cr"
require "../../src/invidious/user/user.cr"
require "../../src/invidious/restricted_mode.cr"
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

private POLICY_ADMIN = "parent@spec.invalid"
private POLICY_CHILD = "child@spec.invalid"
private ADMIN_SID    = "sid-admin-spec"
private CHILD_SID    = "sid-child-spec"

# Synthetic configuration file: fake credentials, comments, a nested key
# with the same name, a commented one
private CONFIG_TEXT = <<-YAML
  # synthetic, not a real configuration
  database_url: postgres://kemal:not-a-password@db.invalid/invidious
  hmac_key: "synthetic-hmac-key"
  admins: ["Parent@Spec.Invalid"]
  #descriptions_enabled: true
  default_user_preferences:
    locale: en-US
  descriptions_enabled: false # set by hand
  login_enabled: true

  YAML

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

Spectator.describe Invidious::Descriptions::Store do
  let(dir) { File.join(Dir.tempdir, "iv-desc-spec-#{Random::Secure.hex(6)}") }
  let(path) { File.join(dir, "custom-config.yml") }
  let(config) { Config.from_yaml(CONFIG_TEXT) }

  before_each do
    Dir.mkdir_p(dir)
    File.write(path, CONFIG_TEXT, perm: 0o640)
    Store.configure(path, inline: false, env_override: false)
  end

  after_each do
    File.chmod(dir, 0o700) if Dir.exists?(dir)
    FileUtils.rm_rf(dir)
    Store.configure(nil, inline: false, env_override: false)
  end

  describe ".update_text" do
    it "only changes the top-level line, nothing else (credentials untouched, none added)" do
      updated = Store.update_text(CONFIG_TEXT, true)
      expect(updated).to eq(CONFIG_TEXT.sub("descriptions_enabled: false # set by hand", "descriptions_enabled: true"))
      expect(updated).to contain("#descriptions_enabled: true\n")
      expect(Config.from_yaml(updated).descriptions_enabled).to eq(true)
    end

    it "appends the setting when the file doesn't have it" do
      text = "hmac_key: \"synthetic\"\nlogin_enabled: true"
      updated = Store.update_text(text, false)
      expect(updated).to eq("hmac_key: \"synthetic\"\nlogin_enabled: true\ndescriptions_enabled: false\n")
      expect(Store.update_text("", false)).to eq("descriptions_enabled: false\n")
    end

    it "refuses a file it can't update safely" do
      expect { Store.update_text(%({"login_enabled": true}), false) }.to raise_error(Store::Error)
      expect { Store.update_text("login_enabled: [", false) }.to raise_error(Store::Error)
    end
  end

  describe ".save" do
    it "writes the file the configuration was loaded from (custom path), then applies it" do
      Store.save(true, config)
      expect(config.descriptions_enabled).to eq(true)
      text = File.read(path)
      expect(text).to eq(CONFIG_TEXT.sub("descriptions_enabled: false # set by hand", "descriptions_enabled: true"))
      expect(File.info(path).permissions.value).to eq(0o640)
      expect(Dir.children(dir)).to eq(["custom-config.yml"]) # no temporary file left

      # Restart: loaded from the same file
      expect(Config.from_yaml(File.read(path)).descriptions_enabled).to eq(true)
      Store.save(false, config)
      expect(Config.from_yaml(File.read(path)).descriptions_enabled).to eq(false)
    end

    it "writes the file a symbolic link points to, and keeps the link" do
      link = File.join(dir, "link.yml")
      File.symlink(path, link)
      Store.configure(link, inline: false, env_override: false)
      Store.save(true, config)
      expect(File.symlink?(link)).to eq(true)
      expect(Config.from_yaml(File.read(path)).descriptions_enabled).to eq(true)
    end

    it "changes nothing when the file can't be written" do
      File.chmod(dir, 0o500)
      File.chmod(path, 0o440)
      expect(Store.read_only_reason).to eq("preferences_descriptions_read_only_unwritable")
      expect { Store.save(true, config) }.to raise_error(Store::Error)
      expect(config.descriptions_enabled).to eq(false)
      expect(File.read(path)).to eq(CONFIG_TEXT)
    end

    it "changes nothing when the file can't be updated safely" do
      File.write(path, "{\"descriptions_enabled\": false}")
      expect { Store.save(true, config) }.to raise_error(Store::Error)
      expect(config.descriptions_enabled).to eq(false)
      expect(File.read(path)).to eq("{\"descriptions_enabled\": false}")
    end

    it "changes nothing when the file is gone" do
      File.delete(path)
      expect { Store.save(true, config) }.to raise_error(Store::Error)
      expect(config.descriptions_enabled).to eq(false)
    end
  end

  describe ".read_only_reason" do
    it "is nil for a writable configuration file" do
      expect(Store.read_only_reason).to be_nil
    end

    it "explains inline configuration (INVIDIOUS_CONFIG)" do
      Store.configure(nil, inline: true, env_override: false)
      expect(Store.read_only_reason).to eq("preferences_descriptions_read_only_inline")
      expect { Store.save(true, config) }.to raise_error(Store::Error)
      expect(config.descriptions_enabled).to eq(false)
    end

    it "explains the environment override (INVIDIOUS_DESCRIPTIONS_ENABLED)" do
      Store.configure(path, inline: false, env_override: true)
      expect(Store.read_only_reason).to eq("preferences_descriptions_read_only_env")
      expect { Store.save(true, config) }.to raise_error(Store::Error)
      expect(File.read(path)).to eq(CONFIG_TEXT)
    end
  end
end

Spectator.describe Invidious::Descriptions::Policy do
  let(dir) { File.join(Dir.tempdir, "iv-desc-policy-#{Random::Secure.hex(6)}") }
  let(path) { File.join(dir, "config.yml") }
  let(config) { Config.from_yaml(CONFIG_TEXT) }
  let(admin) { policy_user(POLICY_ADMIN) }
  let(child) { policy_user(POLICY_CHILD) }

  before_each do
    Dir.mkdir_p(dir)
    File.write(path, CONFIG_TEXT)
    Store.configure(path, inline: false, env_override: false)
  end

  after_each do
    FileUtils.rm_rf(dir)
    Store.configure(nil, inline: false, env_override: false)
  end

  private def apply(params, user, sid)
    Policy.apply(params, user, sid, preferences_request, config, HMAC_KEY)
  end

  private def persisted : Bool
    Config.from_yaml(File.read(path)).descriptions_enabled
  end

  it "saves the administrator's change with a token of their session" do
    expect(apply(admin_form, admin, ADMIN_SID)).to eq(Policy::Outcome::Saved)
    expect(config.descriptions_enabled).to eq(true)
    expect(persisted).to eq(true)
    expect(apply(admin_form(on: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Saved)
    expect(config.descriptions_enabled).to eq(false)
    expect(persisted).to eq(false)
  end

  it "matches the administrator without regard to case (no identity drift)" do
    expect(apply(admin_form, policy_user("PARENT@spec.invalid"), ADMIN_SID)).to eq(Policy::Outcome::Saved)
    expect(apply(admin_form, policy_user("parent@spec.invalid.evil"), ADMIN_SID)).to eq(Policy::Outcome::Forbidden)
  end

  it "doesn't write the same value again" do
    File.write(path, CONFIG_TEXT + "\n# untouched\n")
    expect(apply(admin_form(on: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Unchanged)
    expect(File.read(path)).to eq(CONFIG_TEXT + "\n# untouched\n")
  end

  it "ignores a form without the marker (older form, other saves): an absent checkbox doesn't turn it off" do
    config.descriptions_enabled = true
    expect(apply(admin_form(on: false, marker: false), admin, ADMIN_SID)).to eq(Policy::Outcome::Absent)
    expect(apply(admin_form(on: false, marker: false), child, CHILD_SID)).to eq(Policy::Outcome::Absent)
    expect(apply(HTTP::Params.new, nil, nil)).to eq(Policy::Outcome::Absent)
    expect(config.descriptions_enabled).to eq(true)
    expect(File.read(path)).to eq(CONFIG_TEXT)
  end

  it "refuses an ordinary account, even with a valid token of its own session" do
    expect(apply(admin_form(CHILD_SID), child, CHILD_SID)).to eq(Policy::Outcome::Forbidden)
    expect(apply(admin_form(ADMIN_SID), child, CHILD_SID)).to eq(Policy::Outcome::Forbidden)
    expect(config.descriptions_enabled).to eq(false)
    expect(File.read(path)).to eq(CONFIG_TEXT)
  end

  it "refuses anonymous requests" do
    expect(apply(admin_form, nil, nil)).to eq(Policy::Outcome::Forbidden)
    expect(apply(admin_form, nil, ADMIN_SID)).to eq(Policy::Outcome::Forbidden)
    expect(File.read(path)).to eq(CONFIG_TEXT)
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

    expect(config.descriptions_enabled).to eq(false)
    expect(File.read(path)).to eq(CONFIG_TEXT)
  end

  it "refuses a change that can't survive a restart, and changes nothing" do
    Store.configure(nil, inline: true, env_override: false)
    expect(apply(admin_form, admin, ADMIN_SID)).to eq(Policy::Outcome::ReadOnly)
    Store.configure(path, inline: false, env_override: true)
    expect(apply(admin_form, admin, ADMIN_SID)).to eq(Policy::Outcome::ReadOnly)
    expect(config.descriptions_enabled).to eq(false)
    expect(File.read(path)).to eq(CONFIG_TEXT)
  end

  it "doesn't apply a change it couldn't persist" do
    File.write(path, "{\"descriptions_enabled\": false}")
    expect(apply(admin_form, admin, ADMIN_SID)).to eq(Policy::Outcome::Failed)
    expect(config.descriptions_enabled).to eq(false)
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
  end

  it "only sends the marker and token in the administrator section, unless read-only" do
    view = File.read(File.join(SRC, "views/user/preferences.ecr"))
    admin = view.index!("Invidious::RestrictedMode.admin?(env.get?(\"user\")")
    expect(view.index!("Policy::MARKER")).to be > admin
    expect(view).to match(/<% if descriptions_read_only %>\s*<input id="descriptions_enabled" type="checkbox" disabled/)
  end
end
