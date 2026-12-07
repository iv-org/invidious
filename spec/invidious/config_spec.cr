require "../spec_helper"
require "../../src/invidious/jobs.cr"
require "../../src/invidious/jobs/*"
require "../../src/invidious/config.cr"
require "../../src/invidious/user/preferences.cr"

# Allow this file to be executed independently of other specs
{% if !@type.has_constant?("CONFIG") %}
  CONFIG = Config.from_yaml("")
{% end %}

private def construct_config(yaml)
  config = Config.from_yaml(yaml)
  File.open(File::NULL, "w") { |io| config.process_deprecation(io) }
  return config
end

Spectator.describe Config do
  context "page_enabled" do
    it "Has the documented defaults" do
      config = construct_config("")

      # Every page stays enabled by default, as on upstream master
      expect(config.page_enabled?("trending")).to eq(true)
      expect(config.page_enabled?("popular")).to eq(true)
      expect(config.page_enabled?("search")).to eq(true)
    end

    it "Can disable pages" do
      config = construct_config <<-YAML
        pages_enabled:
          popular: false
          search: false
        YAML

      # Keys that are not set keep their default
      expect(config.page_enabled?("trending")).to eq(true)
      expect(config.page_enabled?("popular")).to eq(false)
      expect(config.page_enabled?("search")).to eq(false)
    end

    it "Takes precedence over popular_enabled" do
      config = construct_config <<-YAML
        popular_enabled: false
        pages_enabled:
          popular: true
        YAML

      expect(config.page_enabled?("popular")).to eq(true)
    end

    it "Keeps the legacy popular_enabled when pages_enabled doesn't set popular" do
      config = construct_config <<-YAML
        popular_enabled: false
        pages_enabled:
          search: false
        YAML

      expect(config.page_enabled?("popular")).to eq(false)
      expect(config.page_enabled?("search")).to eq(false)
    end

    it "Refuses unknown page names" do
      config = construct_config("")
      expect { config.page_enabled?("bogus") }.to raise_error(KeyError)
    end
  end

  it "Deprecated popular_enabled still works" do
    config = construct_config <<-YAML
      popular_enabled: false
      YAML

    expect(config.page_enabled?("popular")).to eq(false)
  end

  context "restricted_mode" do
    it "is disabled by default" do
      expect(construct_config("").restricted_mode.enabled).to eq(false)
    end

    it "is not enabled by disabling every page" do
      config = construct_config <<-YAML
        pages_enabled:
          popular: false
          trending: false
          search: false
        YAML

      expect(config.restricted_mode.enabled).to eq(false)
    end

    it "accepts a valid configuration" do
      config = construct_config <<-YAML
        admins: ["parent"]
        restricted_mode:
          enabled: true
          allowed_channels: ["UC4QobU6STFB0P71PMvOGN5A"]
        YAML

      expect(config.restricted_mode.enabled).to eq(true)
      # Administrators' subscriptions are an explicit opt-in
      expect(config.restricted_mode.admin_subscriptions).to eq(false)
      expect(config.restricted_mode_errors).to be_empty
    end

    it "only approves administrators' subscriptions when explicitly enabled" do
      config = construct_config <<-YAML
        admins: ["parent"]
        restricted_mode:
          enabled: true
          admin_subscriptions: true
        YAML

      expect(config.restricted_mode.admin_subscriptions).to eq(true)
      expect(config.restricted_mode_errors).to be_empty
    end

    it "refuses malformed channel IDs in the allowlist" do
      config = construct_config <<-YAML
        restricted_mode:
          enabled: true
          allowed_channels: ["UC4QobU6STFB0P71PMvOGN5A", "not-a-channel"]
        YAML

      expect(config.restricted_mode_errors.size).to eq(1)
      expect(config.restricted_mode_errors[0]).to contain("not-a-channel")
    end

    it "refuses a directly reachable companion unless request verification is confirmed" do
      yaml = ->(confirmed : Bool) do
        <<-YAML
          invidious_companion_key: "0123456789abcdef"
          invidious_companion:
            - private_url: "http://companion:8282/companion"
              public_url: "https://companion.example.com/companion"
          restricted_mode:
            enabled: true
            companion_verify_requests: #{confirmed}
          YAML
      end

      expect(construct_config(yaml.call(false)).restricted_mode_errors.size).to eq(1)
      expect(construct_config(yaml.call(true)).restricted_mode_errors).to be_empty
    end

    it "accepts a companion reached through the built-in proxy" do
      config = construct_config <<-YAML
        invidious_companion_key: "0123456789abcdef"
        invidious_companion:
          - private_url: "http://companion:8282/companion"
        restricted_mode:
          enabled: true
        YAML

      # Config.load sets builtin_proxy for companions without a public_url
      config.invidious_companion.each(&.builtin_proxy=(true))
      expect(config.restricted_mode_errors).to be_empty
    end

    it "derives companion directness from public_url, not a stale builtin_proxy flag" do
      # Regression: saving the preferences as an administrator persists
      # `builtin_proxy: true` (CONFIG.to_yaml). Changing only public_url to
      # an external URL afterwards left the flag set, so the directly
      # reachable companion was accepted without request verification.
      yaml = ->(public_url : String, confirmed : Bool) do
        <<-YAML
          invidious_companion_key: "0123456789abcdef"
          invidious_companion:
            - private_url: "http://companion:8282/companion"
              public_url: "#{public_url}"
              builtin_proxy: true
          restricted_mode:
            enabled: true
            companion_verify_requests: #{confirmed}
          YAML
      end

      {
        "https://companion.example.com/companion", "//companion.example.com/companion",
        "http://localhost:8282/companion", "/companion/other", "/elsewhere",
      }.each do |url|
        config = construct_config(yaml.call(url, false))
        expect(config.invidious_companion[0].builtin_proxy).to eq(true)
        expect(config.restricted_mode_errors.size).to eq(1), url
        expect(construct_config(yaml.call(url, true)).restricted_mode_errors).to be_empty
      end

      # The built-in proxy path, as persisted by CONFIG.to_yaml
      expect(construct_config(yaml.call("/companion", false)).restricted_mode_errors).to be_empty
    end

    it "doesn't validate anything while disabled" do
      config = construct_config <<-YAML
        restricted_mode:
          allowed_channels: ["not-a-channel"]
        YAML

      expect(config.restricted_mode_errors).to be_empty
    end
  end
end
