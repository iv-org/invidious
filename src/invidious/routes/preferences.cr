{% skip_file if flag?(:api_only) %}

module Invidious::Routes::PreferencesRoute
  def self.show(env)
    preferences = env.get("preferences").as(Preferences)
    locale = preferences.locale

    referer = get_referer(env)

    # The administrator section carries a CSRF token of the session and the
    # instance settings: not for caches
    if (sid = env.get?("sid").try &.as(String)) && Invidious::RestrictedMode.admin?(env.get?("user").try &.as(Invidious::User))
      descriptions_csrf_token = Invidious::Descriptions::Policy.csrf_token(sid)
      # The administrator settings form: its CSRF token and the values it is
      # rendered with (only the settings changed from them are saved)
      admin_settings_csrf_token = Invidious::AdminSettings.csrf_token(sid)
      # One snapshot of the configuration for both the baseline and the
      # controls: a save applied while the page is rendered can't make
      # them differ (an unchanged control would then revert it)
      admin_settings_values = Invidious::AdminSettings::Values.of(CONFIG)
      admin_settings_baseline = Invidious::AdminSettings.baseline(admin_settings_values)
      descriptions_read_only = Invidious::Descriptions::Store.read_only_reason
      descriptions_state = Invidious::Descriptions::Store.state
      # `allow_clear_watch_history`: its own form too
      watch_history_csrf_token = Invidious::WatchHistory::Policy.csrf_token(sid)
      watch_history_read_only = Invidious::WatchHistory::Store.read_only_reason
      watch_history_state = Invidious::WatchHistory::Store.state
      Invidious::Descriptions.mark_private(env)
    end

    templated "user/preferences"
  end

  def self.update(env)
    locale = env.get("preferences").as(Preferences).locale
    referer = get_referer(env)

    # `descriptions_enabled` and `allow_clear_watch_history` (instance-wide)
    # aren't read here, whatever the form carries: each has its own form
    # (`update_descriptions`, `update_watch_history`), so an older form
    # (marker included) or an absent checkbox never changes them.

    video_loop = env.params.body["video_loop"]?.try &.as(String)
    video_loop ||= "off"
    video_loop = video_loop == "on"

    annotations = env.params.body["annotations"]?.try &.as(String)
    annotations ||= "off"
    annotations = annotations == "on"

    annotations_subscribed = env.params.body["annotations_subscribed"]?.try &.as(String)
    annotations_subscribed ||= "off"
    annotations_subscribed = annotations_subscribed == "on"

    preload = env.params.body["preload"]?.try &.as(String)
    preload ||= "off"
    preload = preload == "on"

    autoplay = env.params.body["autoplay"]?.try &.as(String)
    autoplay ||= "off"
    autoplay = autoplay == "on"

    continue = env.params.body["continue"]?.try &.as(String)
    continue ||= "off"
    continue = continue == "on"

    continue_autoplay = env.params.body["continue_autoplay"]?.try &.as(String)
    continue_autoplay ||= "off"
    continue_autoplay = continue_autoplay == "on"

    listen = env.params.body["listen"]?.try &.as(String)
    listen ||= "off"
    listen = listen == "on"

    local = env.params.body["local"]?.try &.as(String)
    local ||= "off"
    local = local == "on"

    watch_history = env.params.body["watch_history"]?.try &.as(String)
    watch_history ||= "off"
    watch_history = watch_history == "on"

    speed = env.params.body["speed"]?.try &.as(String).to_f32?
    speed ||= CONFIG.default_user_preferences.speed

    player_style = env.params.body["player_style"]?.try &.as(String)
    player_style ||= CONFIG.default_user_preferences.player_style

    quality = env.params.body["quality"]?.try &.as(String)
    quality ||= CONFIG.default_user_preferences.quality

    quality_dash = env.params.body["quality_dash"]?.try &.as(String)
    quality_dash ||= CONFIG.default_user_preferences.quality_dash

    volume = env.params.body["volume"]?.try &.as(String).to_i?
    volume ||= CONFIG.default_user_preferences.volume

    extend_desc = env.params.body["extend_desc"]?.try &.as(String)
    extend_desc ||= "off"
    extend_desc = extend_desc == "on"

    vr_mode = env.params.body["vr_mode"]?.try &.as(String)
    vr_mode ||= "off"
    vr_mode = vr_mode == "on"

    save_player_pos = env.params.body["save_player_pos"]?.try &.as(String)
    save_player_pos ||= "off"
    save_player_pos = save_player_pos == "on"

    show_nick = env.params.body["show_nick"]?.try &.as(String)
    show_nick ||= "off"
    show_nick = show_nick == "on"

    comments = [] of String
    2.times do |i|
      comments << (env.params.body["comments[#{i}]"]?.try &.as(String) || CONFIG.default_user_preferences.comments[i])
    end

    captions = [] of String
    3.times do |i|
      captions << (env.params.body["captions[#{i}]"]?.try &.as(String) || CONFIG.default_user_preferences.captions[i])
    end

    related_videos = env.params.body["related_videos"]?.try &.as(String)
    related_videos ||= "off"
    related_videos = related_videos == "on"

    default_home = env.params.body["default_home"]?.try &.as(String) || CONFIG.default_user_preferences.default_home

    feed_menu = [] of String
    4.times do |index|
      option = env.params.body["feed_menu[#{index}]"]?.try &.as(String) || ""
      if !option.empty?
        feed_menu << option
      end
    end

    automatic_instance_redirect = env.params.body["automatic_instance_redirect"]?.try &.as(String)
    automatic_instance_redirect ||= "off"
    automatic_instance_redirect = automatic_instance_redirect == "on"

    region = env.params.body["region"]?.try &.as(String)

    locale = env.params.body["locale"]?.try &.as(String)
    locale ||= CONFIG.default_user_preferences.locale

    dark_mode = env.params.body["dark_mode"]?.try &.as(String)
    dark_mode ||= CONFIG.default_user_preferences.dark_mode

    thin_mode = env.params.body["thin_mode"]?.try &.as(String)
    thin_mode ||= "off"
    thin_mode = thin_mode == "on"

    max_results = env.params.body["max_results"]?.try &.as(String).to_i?
    max_results ||= CONFIG.default_user_preferences.max_results

    sort = env.params.body["sort"]?.try &.as(String)
    sort ||= CONFIG.default_user_preferences.sort

    latest_only = env.params.body["latest_only"]?.try &.as(String)
    latest_only ||= "off"
    latest_only = latest_only == "on"

    unseen_only = env.params.body["unseen_only"]?.try &.as(String)
    unseen_only ||= "off"
    unseen_only = unseen_only == "on"

    notifications_only = env.params.body["notifications_only"]?.try &.as(String)
    notifications_only ||= "off"
    notifications_only = notifications_only == "on"

    default_playlist = env.params.body["default_playlist"]?.try &.as(String)

    search_privacy = env.params.body["search_privacy"]?.try &.as(String)
    search_privacy ||= "off"
    search_privacy = search_privacy == "on"

    # Convert to JSON and back again to take advantage of converters used for compatibility
    preferences = Preferences.from_json({
      annotations:                 annotations,
      annotations_subscribed:      annotations_subscribed,
      preload:                     preload,
      autoplay:                    autoplay,
      captions:                    captions,
      comments:                    comments,
      continue:                    continue,
      continue_autoplay:           continue_autoplay,
      dark_mode:                   dark_mode,
      latest_only:                 latest_only,
      listen:                      listen,
      local:                       local,
      watch_history:               watch_history,
      locale:                      locale,
      max_results:                 max_results,
      notifications_only:          notifications_only,
      player_style:                player_style,
      quality:                     quality,
      quality_dash:                quality_dash,
      default_home:                default_home,
      feed_menu:                   feed_menu,
      automatic_instance_redirect: automatic_instance_redirect,
      region:                      region,
      related_videos:              related_videos,
      sort:                        sort,
      speed:                       speed,
      thin_mode:                   thin_mode,
      unseen_only:                 unseen_only,
      video_loop:                  video_loop,
      volume:                      volume,
      extend_desc:                 extend_desc,
      vr_mode:                     vr_mode,
      show_nick:                   show_nick,
      save_player_pos:             save_player_pos,
      default_playlist:            default_playlist,
      search_privacy:              search_privacy,
    }.to_json)

    if user = env.get? "user"
      user = user.as(User)

      # The instance settings of the administrator section (`admins` is
      # matched without regard to case, as everywhere else): written to the
      # configuration file, then applied, before anything else is saved; on
      # failure nothing is changed. Only the settings changed from the
      # values the form was rendered with are saved (a stale form doesn't
      # revert another administrator's change), with a CSRF token of the
      # session. Other accounts can't change them: their form has no
      # administrator section and these fields are ignored. See
      # `Invidious::AdminSettings`.
      if Invidious::RestrictedMode.admin?(user)
        begin
          sid = env.get?("sid").try(&.as(String)) || raise "no session"
          Invidious::Helpers::Tokens.validate_request(
            env.params.body[Invidious::AdminSettings::CSRF_FIELD]?, sid, env.request, HMAC_KEY)
        rescue
          return Errors.error_template(403, "preferences_admin_settings_invalid_token")
        end

        admin_settings = Invidious::AdminSettings::Values.from_form(env.params.body, CONFIG)
        begin
          changed = Invidious::AdminSettings.changes(admin_settings, env.params.body)
          Invidious::AdminSettings.save(admin_settings, changed: changed)
        rescue ex : Invidious::AdminSettings::StaleForm
          LOGGER.error("preferences: administrator settings not saved, #{ex.message}")
          return Errors.error_template(409, "preferences_admin_settings_invalid_token")
        rescue ex : Invidious::AdminSettings::Error
          LOGGER.error("preferences: administrator settings not saved, #{ex.message}")
          return Errors.error_template(500, "preferences_admin_settings_save_failed")
        end
      end

      user.preferences = preferences
      Invidious::Database::Users.update_preferences(user)
    else
      host = env.get("header_x-forwarded-host")
      if alt = CONFIG.alternative_domains.index(host)
        env.response.cookies["PREFS"] = Invidious::User::Cookies.prefs(CONFIG.alternative_domains[alt], preferences)
      else
        env.response.cookies["PREFS"] = Invidious::User::Cookies.prefs(CONFIG.domain, preferences)
      end
    end

    env.redirect referer
  end

  # The administrators' `descriptions_enabled` (`POST /preferences/descriptions`,
  # its own form in the administrator section): saved alone, shared by
  # every process (database, see `Invidious::Descriptions::Store`). Requires
  # the form marker, an administrator and a CSRF token of their session.
  def self.update_descriptions(env)
    referer = get_referer(env)
    body = env.params.body

    policy = Invidious::Descriptions::Policy.apply(
      body, env.get?("user").try(&.as(User)), env.get?("sid").try(&.as(String)), env.request)
    case policy
    when .forbidden?     then return Errors.error_template(403, "preferences_descriptions_forbidden")
    when .invalid_token? then return Errors.error_template(403, "preferences_descriptions_invalid_token")
    when .read_only?     then return Errors.error_template(409, Invidious::Descriptions::Store.read_only_reason || "preferences_descriptions_read_only_env")
    when .unavailable?   then return Errors.error_template(503, Invidious::Descriptions::Store.notice(Invidious::Descriptions::Store.state) || "preferences_descriptions_unavailable")
    when .change?
      begin
        Invidious::Descriptions::Store.save(Invidious::Descriptions::Policy.wanted(body))
      rescue ex : Invidious::Descriptions::Store::OutcomeUnknown
        LOGGER.error("preferences: descriptions_enabled, #{ex.message}")
        return Errors.error_template(500, "preferences_descriptions_save_unknown")
      rescue ex : Invidious::Descriptions::Store::Error
        LOGGER.error("preferences: descriptions_enabled not saved, #{ex.message}")
        return Errors.error_template(500, "preferences_descriptions_save_failed")
      end
    end

    env.redirect referer
  end

  # The administrators' `allow_clear_watch_history`
  # (`POST /preferences/watch_history`, its own form in the administrator
  # section): saved alone, shared by every process (database, see
  # `Invidious::WatchHistory::Store`). Requires the form marker, an
  # administrator and a CSRF token of their session.
  def self.update_watch_history(env)
    referer = get_referer(env)
    body = env.params.body

    policy = Invidious::WatchHistory::Policy.apply(
      body, env.get?("user").try(&.as(User)), env.get?("sid").try(&.as(String)), env.request)
    case policy
    when .forbidden?     then return Errors.error_template(403, "preferences_watch_history_policy_forbidden")
    when .invalid_token? then return Errors.error_template(403, "preferences_watch_history_policy_invalid_token")
    when .read_only?     then return Errors.error_template(409, Invidious::WatchHistory::Store.read_only_reason || "preferences_watch_history_policy_read_only_env")
    when .unavailable?   then return Errors.error_template(503, Invidious::WatchHistory::Store.notice(Invidious::WatchHistory::Store.state) || "preferences_watch_history_policy_unavailable")
    when .change?
      begin
        Invidious::WatchHistory::Store.save(Invidious::WatchHistory::Policy.wanted(body))
      rescue ex : Invidious::WatchHistory::Store::OutcomeUnknown
        LOGGER.error("preferences: allow_clear_watch_history, #{ex.message}")
        return Errors.error_template(500, "preferences_watch_history_policy_save_unknown")
      rescue ex : Invidious::WatchHistory::Store::Error
        LOGGER.error("preferences: allow_clear_watch_history not saved, #{ex.message}")
        return Errors.error_template(500, "preferences_watch_history_policy_save_failed")
      end
    end

    env.redirect referer
  end

  def self.toggle_theme(env)
    locale = env.get("preferences").as(Preferences).locale
    referer = get_referer(env, unroll: false)

    redirect = env.params.query["redirect"]?
    redirect ||= "true"
    redirect = redirect == "true"

    if user = env.get? "user"
      user = user.as(User)

      case user.preferences.dark_mode
      when "dark"
        user.preferences.dark_mode = "light"
      else
        user.preferences.dark_mode = "dark"
      end

      Invidious::Database::Users.update_preferences(user)
    else
      preferences = env.get("preferences").as(Preferences)

      case preferences.dark_mode
      when "dark"
        preferences.dark_mode = "light"
      else
        preferences.dark_mode = "dark"
      end

      host = env.get("header_x-forwarded-host")
      if alt = CONFIG.alternative_domains.index(host)
        env.response.cookies["PREFS"] = Invidious::User::Cookies.prefs(CONFIG.alternative_domains[alt], preferences)
      else
        env.response.cookies["PREFS"] = Invidious::User::Cookies.prefs(CONFIG.domain, preferences)
      end
    end

    if redirect
      env.redirect referer
    else
      env.response.content_type = "application/json"
      "{}"
    end
  end

  def self.data_control(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    referer = get_referer(env)

    if !user
      return env.redirect referer
    end

    user = user.as(User)

    templated "user/data_control"
  end

  def self.update_data_control(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    referer = get_referer(env)

    if user
      user = user.as(User)

      # TODO: Find a way to prevent browser timeout

      HTTP::FormData.parse(env.request) do |part|
        body = part.body.gets_to_end
        type = part.headers["Content-Type"]

        next if body.empty?

        # TODO: Unify into single import based on content-type
        case part.name
        when "import_invidious"
          Invidious::User::Import.from_invidious(user, body)
        when "import_youtube"
          filename = part.filename || ""
          success = Invidious::User::Import.from_youtube(user, body, filename, type)

          if !success
            haltf(env, status_code: 415,
              response: Errors.error_template(415, "Invalid subscription file uploaded")
            )
          end
        when "import_youtube_pl"
          filename = part.filename || ""
          success = Invidious::User::Import.from_youtube_pl(user, body, filename, type)

          if !success
            haltf(env, status_code: 415,
              response: Errors.error_template(415, "Invalid playlist file uploaded")
            )
          end
        when "import_youtube_wh"
          filename = part.filename || ""
          success = Invidious::User::Import.from_youtube_wh(user, body, filename, type)

          if !success
            haltf(env, status_code: 415,
              response: Errors.error_template(415, "Invalid watch history file uploaded")
            )
          end
        when "import_freetube"
          Invidious::User::Import.from_freetube(user, body)
        when "import_newpipe_subscriptions"
          Invidious::User::Import.from_newpipe_subs(user, body)
        when "import_newpipe"
          success = Invidious::User::Import.from_newpipe(user, body)

          if !success
            haltf(env, status_code: 415,
              response: Errors.error_template(415, "Uploaded file is too large")
            )
          end
        end
      end
    end

    env.redirect referer
  rescue ex : ImportInterruptedException
    # A partial import: report it instead of redirecting as if the import
    # was complete
    haltf(env, status_code: 409, response: import_interrupted(env, ex))
  end

  # The page of an interrupted import (409). The playlist title comes from
  # the upload (file name, file contents): shown as text, never as markup.
  def self.import_interrupted(env, ex : ImportInterruptedException) : String
    Errors.error_template(409, ImportInterruptedException::TRANSLATION_KEY, HTML.escape(ex.playlist_title))
  end
end
