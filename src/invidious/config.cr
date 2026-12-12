struct DBConfig
  include YAML::Serializable

  property user : String
  property password : String
  property host : String
  property port : Int32
  property dbname : String
end

struct SocketBindingConfig
  include YAML::Serializable

  property path : String
  property permissions : String
end

struct ConfigPreferences
  include YAML::Serializable

  property annotations : Bool = false
  property annotations_subscribed : Bool = false
  property preload : Bool = true
  property autoplay : Bool = false
  property captions : Array(String) = ["", "", ""]
  property comments : Array(String) = ["youtube", ""]
  property continue : Bool = false
  property continue_autoplay : Bool = true
  property dark_mode : String = ""
  property latest_only : Bool = false
  property listen : Bool = false
  property local : Bool = false
  property locale : String = "en-US"
  property watch_history : Bool = true
  property max_results : Int32 = 40
  property notifications_only : Bool = false
  property player_style : String = "invidious"
  property quality : String = "dash"
  property quality_dash : String = "auto"
  property default_home : String? = "Popular"
  property feed_menu : Array(String) = ["Popular", "Trending", "Subscriptions", "Playlists"]
  property automatic_instance_redirect : Bool = false
  property region : String = "US"
  property related_videos : Bool = true
  property sort : String = "published"
  property speed : Float32 = 1.0_f32
  property thin_mode : Bool = false
  property unseen_only : Bool = false
  property video_loop : Bool = false
  property extend_desc : Bool = false
  property volume : Int32 = 100
  property vr_mode : Bool = true
  property show_nick : Bool = true
  property save_player_pos : Bool = false
  @[YAML::Field(ignore: true)]
  property default_playlist : String? = nil
  property search_privacy : Bool = false

  def to_tuple
    {% begin %}
      {
        {{ (@type.instance_vars.map { |var| "#{var.name}: #{var.name}".id }).splat }}
      }
    {% end %}
  end
end

# Outbound proxy configuration. The name is kept for config backwards
# compatibility; `type` selects the protocol (HTTP CONNECT or SOCKS5).
struct HTTPProxyConfig
  include YAML::Serializable

  # Proxy protocol: "http" (HTTP CONNECT, the default), "socks5", or "socks5h".
  # SOCKS5 resolves target hostnames on the proxy side (SOCKS5h semantics).
  property type : String = "http"
  # Credentials are optional: omit both for an unauthenticated proxy.
  property user : String? = nil
  property password : String? = nil
  property host : String
  property port : Int32
end

# Structure used for global per-page feature toggles
struct PagesEnabled
  include YAML::Serializable

  KEYS = {"trending", "popular", "search"}

  getter trending : Bool = true

  # Presence is tracked so that the deprecated `popular_enabled` option is
  # only overridden by an explicit `popular` key.
  @[YAML::Field(presence: true)]
  getter popular : Bool = true

  @[YAML::Field(ignore: true)]
  getter? popular_present : Bool = false

  getter search : Bool = true

  def initialize(@trending : Bool = true, @popular : Bool = true, @search : Bool = true, @popular_present : Bool = true)
  end

  def copy_with(*, popular : Bool) : PagesEnabled
    PagesEnabled.new(trending: @trending, popular: popular, search: @search, popular_present: @popular_present)
  end

  def [](key : String) : Bool
    fetch(key) { raise KeyError.new("Unknown page '#{key}'") }
  end

  def []?(key : String) : Bool?
    fetch(key) { nil }
  end

  private def fetch(key : String, &)
    case key
    when "trending" then @trending
    when "popular"  then @popular
    when "search"   then @search
    else                 yield
    end
  end
end

# Restricted ("family") mode configuration. See `Invidious::RestrictedMode`
# and config/config.example.yml.
struct RestrictedModeConfig
  include YAML::Serializable

  # Explicit opt-in. Disabling pages never enables restricted mode.
  property enabled : Bool = false

  # Channel IDs approved by the administrator in the configuration file.
  property allowed_channels : Array(String) = [] of String

  # Also approve the channels the `admins` accounts are subscribed to.
  # Explicit opt-in: subscriptions are easy to change by accident.
  property admin_subscriptions : Bool = false

  # Operator confirmation that every Invidious companion reachable directly
  # by browsers (i.e. not through the /companion built-in proxy) runs with
  # request verification enabled. Invidious can not check this itself.
  property companion_verify_requests : Bool = false

  def initialize
  end
end

class Config
  include YAML::Serializable

  class CompanionConfig
    include YAML::Serializable

    @[YAML::Field(converter: Preferences::URIConverter)]
    property private_url : URI = URI.parse("")

    @[YAML::Field(converter: Preferences::URIConverter)]
    property public_url : URI = URI.parse("")

    # Indicates if this companion instance uses the built-in proxy
    property builtin_proxy : Bool = false

    # Path of the built-in proxy (see `Config.load`)
    BUILTIN_PROXY_PATH = "/companion"

    # Whether browsers reach this companion through the built-in proxy of
    # this instance, derived from the effective `public_url`: the
    # `builtin_proxy` flag is serialized with the configuration (see
    # `Routes::PreferencesRoute.update`) and can be stale when `public_url`
    # is changed afterwards.
    def through_builtin_proxy? : Bool
      url = @public_url
      return true if url.to_s.empty? # Config.load sets the built-in proxy path
      return url.scheme.nil? && url.host.nil? && url.port.nil? && url.user.nil? &&
        url.path == BUILTIN_PROXY_PATH && url.query.nil? && url.fragment.nil?
    end
  end

  # Number of threads to use for crawling videos from channels (for updating subscriptions)
  property channel_threads : Int32 = 1
  # Time interval between two executions of the job that crawls channel videos (subscriptions update).
  @[YAML::Field(converter: Preferences::TimeSpanConverter)]
  property channel_refresh_interval : Time::Span = 30.minutes
  # Number of threads to use for updating feeds
  property feed_threads : Int32 = 1
  # Log file path or STDOUT
  property output : String = "STDOUT"
  # Default log level, valid YAML values are ints and strings, see src/invidious/helpers/logger.cr
  property log_level : LogLevel = LogLevel::Info
  # Enables colors in logs. Useful for debugging purposes
  property colorize_logs : Bool = false
  # Database configuration with separate parameters (username, hostname, etc)
  property db : DBConfig? = nil

  # Database configuration using 12-Factor "Database URL" syntax
  @[YAML::Field(converter: Preferences::URIConverter)]
  property database_url : URI = URI.parse("")
  # Used for crawling channels: threads should check all videos uploaded by a channel
  property full_refresh : Bool = false

  # Jobs config structure. See jobs.cr and jobs/base_job.cr
  property jobs = Invidious::Jobs::JobsConfig.new

  # Used to tell Invidious it is behind a proxy, so links to resources should be https://
  property https_only : Bool?

  # HMAC signing key for CSRF tokens and verifying pubsub subscriptions
  property hmac_key : String = ""
  # Domain to be used for links to resources on the site where an absolute URL is required
  property domain : String?
  # Additional domain list that is going to be used for cookie domain validation
  property alternative_domains : Array(String) = [] of String
  # Subscribe to channels using PubSubHubbub (requires domain, hmac_key)
  property use_pubsub_feeds : Bool | Int32 = false

  # —————————————————————————————————————————————————————————————————————————————————————

  # A @{{key}}_present variable is required for both fields in order to handle the precedence for
  # the deprecated `popular_enabled` in relations to `pages_enabled`

  # DEPRECATED: use `pages_enabled["popular"]` instead.
  @[Deprecated("`popular_enabled` will be removed in a future release; use pages_enabled[\"popular\"] instead")]
  @[YAML::Field(presence: true)]
  property popular_enabled : Bool = true

  @[YAML::Field(ignore: true)]
  property popular_enabled_present : Bool

  # Global per-page feature toggles.
  # Valid keys: "trending", "popular", "search"
  # If someone sets both `popular_enabled` and `pages_enabled["popular"]`, the latter takes precedence.
  @[YAML::Field(presence: true)]
  property pages_enabled : PagesEnabled = PagesEnabled.from_yaml("")

  @[YAML::Field(ignore: true)]
  property pages_enabled_present : Bool

  # Show the descriptions of YouTube videos, channels and playlists to
  # everyone. When false, only the `admins` get them (see
  # `Invidious::Descriptions`). Used until an administrator saves a value
  # from the preferences (stored in the database), unless set by
  # INVIDIOUS_DESCRIPTIONS_ENABLED (always used).
  property descriptions_enabled : Bool = true

  # Let the users remove videos from their own watch history (clear it, or
  # remove one video). When false, only the `admins` can: the other
  # accounts can't remove anything from it, by any route (web, API,
  # import), see `Invidious::WatchHistory`. Recording is unchanged. Used
  # until an administrator saves a value from the preferences (stored in
  # the database), unless set by INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY
  # (always used).
  property allow_clear_watch_history : Bool = true
  # —————————————————————————————————————————————————————————————————————————————————————

  property captcha_enabled : Bool = true
  property login_enabled : Bool = true
  property registration_enabled : Bool = true
  property statistics_enabled : Bool = false
  property admins : Array(String) = [] of String
  property external_port : Int32? = nil
  property default_user_preferences : ConfigPreferences = ConfigPreferences.from_yaml("")
  # For compliance with DMCA, disables download widget using list of video IDs
  property dmca_content : Array(String) = [] of String
  # Check table integrity, automatically try to add any missing columns, create tables, etc.
  property check_tables : Bool = false
  # Cache annotations requested from IA, will not cache empty annotations or annotations that only contain cards
  property cache_annotations : Bool = false
  # Optional banner to be displayed along top of page for announcements, etc.
  property banner : String? = nil
  # Optional footer banner to be displayed along the bottom of the page. Can be used for maintainer contact info, etc.
  property footer : String? = nil
  # Enables 'Strict-Transport-Security'. Ensure that `domain` and all subdomains are served securely
  property hsts : Bool? = true
  # Disable proxying server-wide: options: 'dash', 'livestreams', 'downloads', 'local'
  property disable_proxy : Bool? | Array(String)? = false
  # Enable the user notifications for all users
  property enable_user_notifications : Bool = true

  # URL to the modified source code to be easily AGPL compliant
  # Will display in the footer, next to the main source code link
  property modified_source_code_url : String? = nil

  # Connect to YouTube over 'ipv6', 'ipv4'. Will sometimes resolve fix issues with rate-limiting (see https://github.com/ytdl-org/youtube-dl/issues/21729)
  @[YAML::Field(converter: Preferences::FamilyConverter)]
  property force_resolve : Socket::Family = Socket::Family::UNSPEC

  # Port to listen for connections (overridden by command line argument)
  property port : Int32 = 3000
  # Host to bind (overridden by command line argument)
  property host_binding : String = "0.0.0.0"
  # Path and permissions to make Invidious listen on a UNIX socket instead of a TCP port
  property socket_binding : SocketBindingConfig? = nil
  # Pool size for HTTP requests to youtube.com and ytimg.com (each domain has a separate pool of `pool_size`)
  property pool_size : Int32 = 100
  # HTTP Proxy configuration
  property http_proxy : HTTPProxyConfig? = nil

  # Use Innertube's transcripts API instead of timedtext for closed captions
  property use_innertube_for_captions : Bool = false

  # Invidious companion
  property invidious_companion : Array(CompanionConfig) = [] of CompanionConfig

  # Invidious companion API key
  property invidious_companion_key : String = ""

  # Saved cookies in "name1=value1; name2=value2..." format
  @[YAML::Field(converter: Preferences::StringToCookies)]
  property cookies : HTTP::Cookies = HTTP::Cookies.new

  # Playlist length limit
  property playlist_length_limit : Int32 = 500

  # Disable easy to abuse API endpoints
  property disable_abusable_api : Bool = false

  property videojs : VideoJSConfig = VideoJSConfig.from_yaml("")

  struct VideoJSConfig
    include YAML::Serializable
    include JSON::Serializable

    # This are the default values that VideoJS uses.
    # See `assets/videojs/video.js/video.js` file
    # and search for `GOAL_BUFFER_LENGTH` and `MAX_GOAL_BUFFER_LENGTH`
    property goal_buffer_length : Int32? = 30
    property max_goal_buffer_length : Int32? = 60
  end

  def disabled?(option)
    case disabled = CONFIG.disable_proxy
    when Bool
      return disabled
    when Array
      disabled.includes?(option)
    else
      false
    end
  end

  # Restricted ("family") mode, see `Invidious::RestrictedMode`
  property restricted_mode : RestrictedModeConfig = RestrictedModeConfig.new

  # Centralized page toggle. The deprecated `popular_enabled` is folded into
  # `pages_enabled` by `#process_deprecation`.
  def page_enabled?(page : String) : Bool
    return @pages_enabled[page]
  end

  CHANNEL_ID_REGEX = /\AUC[a-zA-Z0-9_-]{22}\z/

  # Returns the restricted mode configuration problems that must prevent
  # Invidious from starting (empty when restricted mode is disabled).
  def restricted_mode_errors : Array(String)
    errors = [] of String
    return errors if !@restricted_mode.enabled

    @restricted_mode.allowed_channels.each do |ucid|
      if !CHANNEL_ID_REGEX.matches?(ucid)
        errors << "restricted_mode.allowed_channels: '#{ucid}' is not a channel ID (expected UC followed by 22 characters)"
      end
    end

    # Not the `builtin_proxy` flag, which can be stale (see
    # `CompanionConfig#through_builtin_proxy?`)
    direct = @invidious_companion.reject(&.through_builtin_proxy?)
    if !direct.empty? && !@restricted_mode.companion_verify_requests
      errors << "restricted_mode: browsers reach Invidious companion directly (#{direct.map(&.public_url.to_s).join(", ")}), " \
                "so Invidious can't check those requests. Either use the built-in proxy (leave public_url unset), or " \
                "enable request verification in companion (SERVER_VERIFY_REQUESTS=true) and set " \
                "restricted_mode.companion_verify_requests: true"
    end

    return errors
  end

  def self.load
    # Load config from file or YAML string env var
    env_config_file = "INVIDIOUS_CONFIG_FILE"
    env_config_yaml = "INVIDIOUS_CONFIG"

    config_file = ENV.has_key?(env_config_file) ? ENV.fetch(env_config_file) : "config/config.yml"
    config_yaml = if ENV.has_key?(env_config_yaml)
                    ENV.fetch(env_config_yaml)
                  else
                    begin
                      File.read(config_file)
                    rescue ex
                      puts "Config: Failed to load configuration file: #{ex.message}"
                      exit(1)
                    end
                  end

    config = Config.from_yaml(config_yaml)

    # Where the administrators' settings changes are written (the file the
    # configuration is loaded from, except the settings set by environment
    # variables), see `Invidious::AdminSettings`
    Invidious::AdminSettings.configure(
      config_file,
      inline: ENV.has_key?(env_config_yaml),
      env_overrides: Invidious::AdminSettings.env_overrides_from(ENV),
    )
    # `descriptions_enabled`: an INVIDIOUS_DESCRIPTIONS_ENABLED value comes
    # first, then the administrators' value saved in the database, then the
    # configuration (see `Invidious::Descriptions::Store`)
    Invidious::Descriptions::Store.configure(env_override: ENV.has_key?(Invidious::Descriptions::Store::ENV_KEY))
    # `allow_clear_watch_history`: the same sources and precedence, an
    # INVIDIOUS_ALLOW_CLEAR_WATCH_HISTORY value first (see
    # `Invidious::WatchHistory::Store`)
    Invidious::WatchHistory::Store.configure(env_override: ENV.has_key?(Invidious::WatchHistory::Store::ENV_KEY))

    # Update config from env vars (upcased and prefixed with "INVIDIOUS_")
    #
    # Also checks if any top-level config options are set to "CHANGE_ME!!"
    # TODO: Support non-top-level config options such as the ones in DBConfig
    {% for ivar in Config.instance_vars %}
        {% env_id = "INVIDIOUS_#{ivar.id.upcase}" %}

        if ENV.has_key?({{ env_id }})
            env_value = ENV.fetch({{ env_id }})
            success = false

            # Use YAML converter if specified
            {% ann = ivar.annotation(::YAML::Field) %}
            {% if ann && ann[:converter] %}
                config.{{ ivar.id }} = {{ ann[:converter] }}.from_yaml(YAML::ParseContext.new, YAML::Nodes.parse(ENV.fetch({{ env_id }})).nodes[0])
                success = true

            # Use regular YAML parser otherwise
            {% else %}
                {% ivar_types = ivar.type.union? ? ivar.type.union_types : [ivar.type] %}
                # Sort types to avoid parsing nulls and numbers as strings
                {% ivar_types = ivar_types.sort_by { |ivar_type| ivar_type == Nil ? 0 : ivar_type == Int32 ? 1 : 2 } %}
                {{ ivar_types }}.each do |ivar_type|
                    if !success
                        begin
                            config.{{ ivar.id }} = ivar_type.from_yaml(env_value)
                            success = true

                            # Update associated _present key if any
                            {% other_ivar = @type.instance_vars.find { |other_ivar| other_ivar.name == ivar.name + "_present" } %}
                            {% if other_ivar && (ann = other_ivar.annotation(YAML::Field)) && ann[:ignore] == true %}
                              config.{{ other_ivar.name.id }} = true
                            {% end %}
                        rescue
                            # nop
                        end
                    end
                end
            {% end %}

            # Exit on fail
            if !success
                puts %(Config.{{ ivar.id }} failed to parse #{env_value} as {{ ivar.type }})
                exit(1)
            end
        end

        # Warn when any config attribute is set to "CHANGE_ME!!"
        if config.{{ ivar.id }} == "CHANGE_ME!!"
          puts "Config: The value of '#{ {{ ivar.stringify }} }' needs to be changed!!"
          exit(1)
        end
    {% end %}

    if config.invidious_companion.present?
      if config.invidious_companion_key.empty?
        puts "Config: Please configure a key if you are using invidious companion."
        exit(1)
      elsif config.invidious_companion_key == "CHANGE_ME!!"
        puts "Config: The value of 'invidious_companion_key' needs to be changed!!"
        exit(1)
      elsif config.invidious_companion_key.size != 16
        puts "Config: The value of 'invidious_companion_key' needs to be a size of 16 characters."
        exit(1)
      end

      # Set public_url to built-in proxy path when omitted
      config.invidious_companion.each do |companion|
        if companion.public_url.to_s.empty?
          companion.public_url = URI.parse("/companion")
          companion.builtin_proxy = true
        end
      end
    else
      puts("WARNING: Invidious companion is required to view and playback videos. For more information see https://docs.invidious.io/installation/")
    end

    # HMAC_key is mandatory
    # See: https://github.com/iv-org/invidious/issues/3854
    if config.hmac_key.empty?
      puts "Config: 'hmac_key' is required/can't be empty"
      exit(1)
    end

    config.process_deprecation

    config.restricted_mode_errors.each do |error|
      puts "Config: #{error}"
    end
    exit(1) if !config.restricted_mode_errors.empty?

    # Build database_url from db.* if it's not set directly
    if config.database_url.to_s.empty?
      if db = config.db
        config.database_url = URI.new(
          scheme: "postgres",
          user: db.user,
          password: db.password,
          host: db.host,
          port: db.port,
          path: db.dbname,
        )
      else
        puts "Config: Either database_url or db.* is required"
        exit(1)
      end
    end

    # Check if the socket configuration is valid
    if sb = config.socket_binding
      if sb.path.ends_with?("/") || File.directory?(sb.path)
        puts "Config: The socket path " + sb.path + " must not be a directory!"
        exit(1)
      end
      d = File.dirname(sb.path)
      if !File.directory?(d)
        puts "Config: Socket directory " + sb.path + " does not exist or is not a directory!"
        exit(1)
      end
      p = sb.permissions.to_i?(base: 8)
      if !p || p < 0 || p > 0o777
        puts "Config: Socket permissions must be an octal between 0 and 777!"
        exit(1)
      end
    end

    # Check if the domain configuration is valid
    if (domain = config.domain)
      if parsed_domain = begin
           URI.parse(domain)
         rescue
           puts "Config (Hint): Failed to parse domain. Please check it's value!"
           exit(1)
         end
        if port = parsed_domain.path.to_i?
          puts "Config (Hint): Remove the port from your domain: ':#{port}'"
          exit(1)
        end
        if (path_items = parsed_domain.path.split("/")).size > 1
          path = path_items[1..].join("/")
          puts "Config (Hint): Remove the path from your domain: '/#{path}'"
          exit(1)
        end
        if scheme = parsed_domain.scheme.presence
          puts "Config (Hint): Remove the scheme from your domain: '#{scheme}://'"
          exit(1)
        end
      end
    end

    return config
  end

  # Processes deprecated values
  #
  # Warns when they are set and handles any precedence issue that may arise when present alongside a successor attribute
  #
  # This method is public as to allow specs to test the behavior without going through #load
  #
  # :nodoc:
  def process_deprecation(log_io : IO = STDOUT)
    # Handle deprecated popular_enabled config and warn if it is set
    if self.popular_enabled_present
      log_io.puts "Warning: `popular_enabled` has been deprecated and replaced by the `pages_enabled` config"
      log_io.puts "If both are set `pages_enabled` will take precedence over `popular_enabled`"
      log_io.flush

      # Only use popular_enabled value when pages_enabled doesn't set popular
      if !self.pages_enabled_present || !self.pages_enabled.popular_present?
        self.pages_enabled = self.pages_enabled.copy_with(popular: self.popular_enabled)
      end
    end
  end
end
