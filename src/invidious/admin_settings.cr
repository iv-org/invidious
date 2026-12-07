require "json"
require "set"
require "yaml"

# The instance settings the administrators change from their preferences
# (`POST /preferences`, administrator section), and the only place they are
# written. `descriptions_enabled` and `allow_clear_watch_history` aren't
# among them: they are posted by the same form but stored in the database
# (`Invidious::AdminPolicies`).
#
# Source and precedence (highest first), the same as when the
# configuration is loaded (`Config.load`):
# 1. an `INVIDIOUS_<SETTING>` environment variable: the setting is only
#    changed in the running process (it would be overridden at restart),
#    never written;
# 2. the configuration file the configuration was loaded from
#    (`INVIDIOUS_CONFIG_FILE`, or `config/config.yml`): the settings that
#    differ from the file are written to it, then applied;
# 3. the default value.
#
# When the configuration is passed inline (`INVIDIOUS_CONFIG`), there is no
# file: the settings are only changed in the running process (nothing is
# written, in particular not `config/config.yml`).
#
# Writes (`.save`):
# - only the settings the administrator changed are written: those that
#   differ from the values their form was rendered with (`.baseline`, sent
#   back with the form). A setting the form didn't change keeps the value of
#   the file, even if another administrator changed it after this form was
#   rendered (a stale form never reverts it). The deprecated
#   INVIDIOUS_POPULAR_ENABLED counts as an environment variable of
#   `pages_enabled.popular` unless the file sets that key itself (the same
#   precedence as `Config.load`);
# - only these keys are written, from the values the administrator
#   submitted, in place in the file (`.update_text`): comments, other
#   settings and credentials are kept byte for byte, nothing of the running
#   configuration (environment variables included) is serialized;
# - the result must load to the configuration of the file with only these
#   settings changed, otherwise nothing is written;
# - the file is replaced atomically (temporary file in the same directory,
#   fsync, rename), under a lock of its directory shared by the processes
#   of the host (`flock`), and read under that lock: concurrent saves are
#   serialized and each one is applied to the latest file;
# - the new file keeps the owner, group, mode (special bits included) and
#   extended attributes (POSIX ACL entries, SELinux label...) of the file it
#   replaces; when they can't all be set and checked on the temporary file
#   (e.g. the file belongs to another user than the service, or the
#   platform isn't Linux), nothing is replaced;
# - the settings are applied to the running process only once written; on
#   failure (`Error`) nothing is written nor applied.
#
# The file must be writable, its directory too (temporary file, rename):
# with Docker, mount the directory, not the file alone (a file mount can't
# be replaced, the save then fails and nothing changes).
module Invidious::AdminSettings
  extend self

  class Error < Exception
  end

  # The top-level keys of the configuration that hold these settings
  TOP_KEYS = {
    "default_user_preferences", "pages_enabled", "captcha_enabled",
    "login_enabled", "registration_enabled", "statistics_enabled", "modified_source_code_url",
  }

  # Deprecated keys whose environment variable sets one of these settings:
  # INVIDIOUS_POPULAR_ENABLED sets `pages_enabled.popular` unless the file
  # sets it (see `Config#process_deprecation`)
  DEPRECATED_ENV_KEYS = {"popular_enabled"}

  POPULAR = ["pages_enabled", "popular"]

  # The hidden fields of the administrator form: the values it was
  # rendered with (`.baseline`) and its CSRF token (`.csrf_token`)
  BASELINE_FIELD = "admin_settings_baseline"
  CSRF_FIELD     = "admin_settings_csrf_token"
  # Only valid for the preferences form (`POST /preferences`)
  CSRF_SCOPE = ":preferences"

  # The form isn't a complete administrator form of this version (no or
  # unexpected `BASELINE_FIELD`): nothing can be told apart, nothing is saved
  class StaleForm < Error
  end

  # How long a save waits for another one (other process) to finish
  LOCK_TIMEOUT = 10.seconds

  @@path : String? = nil
  @@inline = false
  @@env_overrides = Set(String).new
  @@mutex = Mutex.new
  class_property lock_timeout : Time::Span = LOCK_TIMEOUT

  # Called by `Config.load`. *path*: the configuration file (nil when the
  # configuration is passed inline). *env_overrides*: the `TOP_KEYS` set by
  # an environment variable.
  def configure(path : String?, *, inline : Bool, env_overrides : Enumerable(String)) : Nil
    @@path = inline ? nil : path
    @@inline = inline
    @@env_overrides = env_overrides.to_set
  end

  # The `TOP_KEYS` and `DEPRECATED_ENV_KEYS` set by an environment variable
  # (`INVIDIOUS_<KEY>`)
  def env_overrides_from(env = ENV) : Set(String)
    (TOP_KEYS.to_a + DEPRECATED_ENV_KEYS.to_a).select { |key| env.has_key?("INVIDIOUS_#{key.upcase}") }.to_set
  end

  # The configuration file, nil when there is none (inline configuration)
  def path : String?
    @@path
  end

  def inline? : Bool
    @@inline
  end

  # Whether *key* (top-level) is set by an environment variable
  def env_override?(key : String) : Bool
    @@env_overrides.includes?(key)
  end

  # Whether *key* (top-level) is written to the configuration file
  def persisted?(key : String) : Bool
    !@@path.nil? && !env_override?(key)
  end

  # Whether the setting *path* is written to the configuration file whose
  # configuration is *file* (without the environment variables): not when
  # an environment variable sets it, including INVIDIOUS_POPULAR_ENABLED
  # for `pages_enabled.popular` while the file doesn't set that key (it
  # would then win over the environment variable at the next start)
  def persisted_path?(path : Array(String), file : Config) : Bool
    return false if !persisted?(path[0])
    if path == POPULAR && env_override?("popular_enabled")
      return file.pages_enabled_present && file.pages_enabled.popular_present?
    end
    return true
  end

  # The configuration file itself (symbolic links followed, the link is
  # kept), nil if there is none
  def target_path : String?
    path = @@path
    return if path.nil?
    return File.realpath(path)
  rescue File::Error
    return
  end

  # Whether the configuration file and its directory can be written
  def writable? : Bool
    target = target_path
    return false if target.nil?
    return File::Info.writable?(target) && File::Info.writable?(File.dirname(target))
  end

  # The settings of the administrator form
  struct Values
    getter default_home : String?
    getter feed_menu : Array(String)
    getter pages_enabled : PagesEnabled
    getter captcha_enabled : Bool
    getter login_enabled : Bool
    getter registration_enabled : Bool
    getter statistics_enabled : Bool
    getter modified_source_code_url : String?

    def initialize(*, @default_home, @feed_menu, @pages_enabled, @captcha_enabled, @login_enabled,
                   @registration_enabled, @statistics_enabled, @modified_source_code_url)
    end

    # The settings of *config*
    def self.of(config : Config) : Values
      preferences = config.default_user_preferences
      new(
        default_home: preferences.default_home,
        feed_menu: preferences.feed_menu.dup,
        pages_enabled: config.pages_enabled,
        captcha_enabled: config.captcha_enabled,
        login_enabled: config.login_enabled,
        registration_enabled: config.registration_enabled,
        statistics_enabled: config.statistics_enabled,
        modified_source_code_url: config.modified_source_code_url.presence,
      )
    end

    # Each setting: path in the file (top-level key, child key) and value
    # (JSON, a valid YAML flow node)
    def entries : Array({Array(String), String})
      [
        {["default_user_preferences", "default_home"], @default_home.to_json},
        {["default_user_preferences", "feed_menu"], @feed_menu.to_json},
        {["pages_enabled", "trending"], @pages_enabled.trending.to_json},
        {POPULAR, @pages_enabled.popular.to_json},
        {["pages_enabled", "search"], @pages_enabled.search.to_json},
        {["captcha_enabled"], @captcha_enabled.to_json},
        {["login_enabled"], @login_enabled.to_json},
        {["registration_enabled"], @registration_enabled.to_json},
        {["statistics_enabled"], @statistics_enabled.to_json},
        {["modified_source_code_url"], @modified_source_code_url.to_json},
      ]
    end

    # The administrator section of the preferences form *body*, as it has
    # always been read (an absent checkbox is off). `descriptions_enabled`
    # and `allow_clear_watch_history` aren't read (see `AdminPolicies`).
    def self.from_form(body : HTTP::Params, config : Config) : Values
      feed_menu = [] of String
      4.times do |index|
        option = body["admin_feed_menu[#{index}]"]? || ""
        feed_menu << option if !option.empty?
      end
      checked = ->(name : String) { (body[name]? || "off") == "on" }

      new(
        default_home: body["admin_default_home"]? || config.default_user_preferences.default_home,
        feed_menu: feed_menu,
        pages_enabled: PagesEnabled.new(
          popular: checked.call("popular_enabled"),
          trending: checked.call("trending_enabled"),
          search: checked.call("search_enabled"),
        ),
        captcha_enabled: checked.call("captcha_enabled"),
        login_enabled: checked.call("login_enabled"),
        registration_enabled: checked.call("registration_enabled"),
        statistics_enabled: checked.call("statistics_enabled"),
        modified_source_code_url: body["modified_source_code_url"]?.presence,
      )
    end

    # The paths of the settings that differ from *other*
    def changed_from(other : Values) : Set(Array(String))
      before = other.entries.to_h
      entries.reject { |(path, value)| before[path] == value }.map(&.[0]).to_set
    end

    # Sets the settings *paths* (all of them when nil) in *config*
    def apply(config : Config, paths : Set(Array(String))? = nil) : Nil
      wanted = ->(path : Array(String)) { paths.nil? || paths.includes?(path) }
      preferences = config.default_user_preferences
      preferences.default_home = @default_home if wanted.call(["default_user_preferences", "default_home"])
      preferences.feed_menu = @feed_menu.dup if wanted.call(["default_user_preferences", "feed_menu"])
      config.default_user_preferences = preferences

      pages = config.pages_enabled
      popular = wanted.call(POPULAR)
      config.pages_enabled = PagesEnabled.new(
        trending: wanted.call(["pages_enabled", "trending"]) ? @pages_enabled.trending : pages.trending,
        popular: popular ? @pages_enabled.popular : pages.popular,
        search: wanted.call(["pages_enabled", "search"]) ? @pages_enabled.search : pages.search,
        popular_present: popular || pages.popular_present?,
      )
      config.captcha_enabled = @captcha_enabled if wanted.call(["captcha_enabled"])
      config.login_enabled = @login_enabled if wanted.call(["login_enabled"])
      config.registration_enabled = @registration_enabled if wanted.call(["registration_enabled"])
      config.statistics_enabled = @statistics_enabled if wanted.call(["statistics_enabled"])
      config.modified_source_code_url = @modified_source_code_url if wanted.call(["modified_source_code_url"])
    end
  end

  # The settings of *config*: path in the file (top-level key, child key)
  # and value (JSON, a valid YAML flow node)
  def snapshot(config : Config) : Array({Array(String), String})
    Values.of(config).entries
  end

  # The values the administrator form is rendered with (`BASELINE_FIELD`),
  # from *config*
  def baseline(config : Config = CONFIG) : String
    baseline(Values.of(config))
  end

  # The same, from the snapshot *values* the form controls are rendered with
  def baseline(values : Values) : String
    values.entries.to_h { |(path, value)| {path.join('.'), value} }.to_json
  end

  # The settings changed by the form *body*: those that differ from the
  # values it was rendered with (`BASELINE_FIELD`). Raises `StaleForm`
  # without a complete baseline of this version.
  def changes(values : Values, body : HTTP::Params) : Set(Array(String))
    raw = body[BASELINE_FIELD]? || raise StaleForm.new("the form has no baseline")
    baseline = begin
      JSON.parse(raw).as_h.transform_values(&.as_s)
    rescue ex
      raise StaleForm.new("the baseline of the form can't be read (#{ex.class})")
    end
    entries = values.entries
    if baseline.keys.sort! != entries.map(&.[0].join('.')).sort!
      raise StaleForm.new("the baseline of the form isn't one of this version")
    end
    entries.reject { |(path, value)| baseline[path.join('.')] == value }.map(&.[0]).to_set
  end

  # CSRF token for the administrator form of the session *sid*
  def csrf_token(sid : String, key : String = HMAC_KEY) : String
    Invidious::Helpers::Tokens.generate_response(sid, {CSRF_SCOPE}, key, 2.hours)
  end

  # The configuration of the file contents *text*, as it is loaded (without
  # the environment variables)
  def load_text(text : String) : Config
    config = Config.from_yaml(text)
    config.process_deprecation(IO::Memory.new)
    return config
  end

  # Checks, before anything is written (here or in the database), that the
  # settings *changed* can be written: raises `Error` when one of them is
  # written to the configuration file and the file or its directory can't
  # be written. Not a guarantee (the save can still fail), it avoids writing
  # the database settings of the same form (`AdminPolicies`) for nothing.
  def preflight(changed : Set(Array(String))) : Nil
    return if @@path.nil? || changed.none? { |path| persisted?(path[0]) }
    raise Error.new("the configuration file or its directory can't be written") if !writable?
  end

  # Writes the settings *changed* (all of them when nil) of *values* that
  # differ from the configuration file (persisted ones only), then applies
  # the *changed* ones to *config*. Raises `Error` (nothing written nor
  # applied) on failure. Error messages don't contain the file contents.
  # Nothing is done (the file isn't even looked for) when *changed* is
  # empty: no instance setting was changed.
  def save(values : Values, config : Config = CONFIG, *, changed : Set(Array(String))? = nil) : Nil
    return if changed && changed.empty?
    @@mutex.synchronize do
      if @@path
        target = target_path || raise Error.new("no configuration file")
        with_lock(File.dirname(target)) { write(target, values, changed) }
      end

      values.apply(config, changed)
    end
  end

  private def write(target : String, values : Values, changed : Set(Array(String))?) : Nil
    text = begin
      File.read(target)
    rescue ex : File::Error | IO::Error
      raise Error.new("the configuration file can't be read (#{ex.class})")
    end

    begin
      current = load_text(text)
      wanted = load_text(text)
    rescue ex
      raise Error.new("the configuration file can't be loaded (#{ex.class})")
    end
    paths = values.entries.map(&.[0]).select { |path| changed.nil? || changed.includes?(path) }
    values.apply(wanted, paths.select { |path| persisted_path?(path, current) }.to_set)

    before = snapshot(current).to_h
    changes = snapshot(wanted).reject { |(path, value)| before[path] == value }
    return if changes.empty?

    begin
      updated = update_text(text, changes)
      result = load_text(updated)
    rescue ex : Error
      raise ex
    rescue ex
      raise Error.new("the configuration file can't be updated safely (#{ex.class})")
    end
    if result.to_yaml != wanted.to_yaml
      raise Error.new("the configuration file can't be updated safely")
    end

    replace(target, updated)
  end

  # Called with the temporary file just before it replaces the
  # configuration file (specs: a failure at that point)
  # :nodoc:
  class_property before_replace : Proc(String, Nil)? = nil

  # Replaces the file *target* by *text*, atomically, keeping its owner,
  # group, mode and extended attributes (`Metadata`)
  private def replace(target : String, text : String) : Nil
    dir = File.dirname(target)
    temp = File.join(dir, ".#{File.basename(target)}.#{Random::Secure.hex(8)}.tmp")
    begin
      original = Metadata.read(target)
      # Owner only until the metadata of the target is set and checked
      File.open(temp, "w", perm: 0o600) do |file|
        file.print(text)
        file.flush
        original.apply(file)
        file.fsync
      end
      if Metadata.read(temp) != original
        raise Error.new("the owner, group, mode or ACL of the configuration file can't be kept")
      end
      @@before_replace.try &.call(temp)
      # The owner, group, mode or ACL of the configuration file changed
      # during the save (an operator's chmod...): don't undo it. (Only
      # narrows the window to the time between this check and the rename.)
      if Metadata.read(target) != original
        raise Error.new("the owner, group, mode or ACL of the configuration file changed during the save")
      end
      File.rename(temp, target)
      File.open(dir, "r", &.fsync) rescue nil
    rescue ex : File::Error | IO::Error
      raise Error.new("the configuration file can't be written (#{ex.class})")
    ensure
      File.delete?(temp) rescue nil
    end
  end

  # The owner, group, mode (special bits included) and extended attributes
  # (POSIX ACL entries, SELinux label...) of a file
  struct Metadata
    getter owner : String
    getter group : String
    getter mode : Int32
    getter xattrs : Hash(String, Bytes)

    def initialize(@owner, @group, @mode, @xattrs)
    end

    def ==(other : Metadata) : Bool
      owner == other.owner && group == other.group && mode == other.mode && xattrs == other.xattrs
    end

    # Raises `Error` when they can't be read (not Linux: the extended
    # attributes can't be read, so they can't be kept)
    def self.read(path : String) : Metadata
      info = File.info(path, follow_symlinks: false)
      new(info.owner_id, info.group_id, mode_of(info), Xattr.read(path))
    end

    def self.mode_of(info : File::Info) : Int32
      mode = info.permissions.value.to_i32
      mode |= 0o4000 if info.flags.set_user?
      mode |= 0o2000 if info.flags.set_group?
      mode |= 0o1000 if info.flags.sticky?
      mode
    end

    # Sets them on the open *file* (the temporary file). Raises `Error` when
    # one can't be set.
    def apply(file : File) : Nil
      current = File.info(file.path, follow_symlinks: false)
      begin
        if current.owner_id != owner || current.group_id != group
          file.chown(owner.to_i, group.to_i)
        end
      rescue ex : File::Error
        raise Error.new("the owner and group of the configuration file can't be kept (#{ex.class})")
      end
      Xattr.copy(xattrs, file)
      # After chown (clears the setuid and setgid bits) and the ACL (the
      # mode sets its mask)
      file.chmod(mode)
    end
  end

  # Extended attributes, Linux only (`listxattr(2)`, `getxattr(2)`...)
  # :nodoc:
  module Xattr
    extend self

    {% if flag?(:linux) %}
      lib LibXattr
        fun listxattr(path : LibC::Char*, list : LibC::Char*, size : LibC::SizeT) : LibC::SSizeT
        fun getxattr(path : LibC::Char*, name : LibC::Char*, value : Void*, size : LibC::SizeT) : LibC::SSizeT
        fun fsetxattr(fd : LibC::Int, name : LibC::Char*, value : Void*, size : LibC::SizeT, flags : LibC::Int) : LibC::Int
        fun fremovexattr(fd : LibC::Int, name : LibC::Char*) : LibC::Int
      end

      def read(path : String) : Hash(String, Bytes)
        names(path).to_h { |name| {name, value(path, name)} }
      end

      # Makes the extended attributes of *file* exactly *wanted*
      def copy(wanted : Hash(String, Bytes), file : File) : Nil
        current = read(file.path)
        (current.keys - wanted.keys).each do |name|
          if LibXattr.fremovexattr(file.fd, name) != 0
            raise Error.new("an extended attribute of the configuration file can't be removed (#{Errno.value})")
          end
        end
        wanted.each do |name, value|
          next if current[name]? == value
          if LibXattr.fsetxattr(file.fd, name, value.to_unsafe.as(Void*), value.size, 0) != 0
            raise Error.new("an extended attribute (ACL) of the configuration file can't be kept (#{Errno.value})")
          end
        end
      end

      private def names(path : String) : Array(String)
        loop do
          size = LibXattr.listxattr(path, nil, 0)
          # A file system without extended attributes (nor ACL in them)
          return [] of String if size < 0 && Errno.value == Errno::EOPNOTSUPP
          raise Error.new("the extended attributes can't be read (#{Errno.value})") if size < 0
          return [] of String if size == 0
          buffer = Bytes.new(size)
          read = LibXattr.listxattr(path, buffer.to_unsafe.as(LibC::Char*), buffer.size)
          next if read < 0 && Errno.value == Errno::ERANGE # changed meanwhile
          raise Error.new("the extended attributes can't be read (#{Errno.value})") if read < 0
          return String.new(buffer[0, read]).split('\0', remove_empty: true)
        end
      end

      private def value(path : String, name : String) : Bytes
        loop do
          size = LibXattr.getxattr(path, name, nil, 0)
          raise Error.new("an extended attribute can't be read (#{Errno.value})") if size < 0
          buffer = Bytes.new(size)
          read = LibXattr.getxattr(path, name, buffer.to_unsafe.as(Void*), buffer.size)
          next if read < 0 && Errno.value == Errno::ERANGE
          raise Error.new("an extended attribute can't be read (#{Errno.value})") if read < 0
          return buffer[0, read]
        end
      end
    {% else %}
      def read(path : String) : Hash(String, Bytes)
        raise Error.new("the ACL of the configuration file can't be kept on this platform")
      end

      def copy(wanted : Hash(String, Bytes), file : File) : Nil
        raise Error.new("the ACL of the configuration file can't be kept on this platform")
      end
    {% end %}
  end

  # Runs the block under the lock of *dir*, shared with the other processes
  # of the host (`flock`)
  private def with_lock(dir : String, &)
    lock = begin
      File.open(dir, "r")
    rescue ex : File::Error
      raise Error.new("the configuration directory can't be locked (#{ex.class})")
    end
    begin
      deadline = monotonic_now + @@lock_timeout
      loop do
        begin
          lock.flock_exclusive(blocking: false)
          break
        rescue IO::Error
          raise Error.new("the configuration file is locked by another save") if monotonic_now >= deadline
          sleep 50.milliseconds
        end
      end
      yield
    ensure
      lock.close
    end
  end

  # Reading of the monotonic clock: `Time.instant` from Crystal 1.19
  # (where `Time.monotonic` is deprecated), `Time.monotonic` before it
  private def monotonic_now
    {% if compare_versions(Crystal::VERSION, "1.19.0") >= 0 %}
      Time.instant
    {% else %}
      Time.monotonic
    {% end %}
  end

  # ———— In place edition of the configuration file ————

  # A key/value pair of a mapping of the file (byte offsets)
  private class Entry
    getter key : String
    getter line_start : Int32
    getter key_start : Int32
    getter key_end : Int32
    getter value_end : Int32
    getter mapping : Mapping?
    getter? null : Bool

    def initialize(@key, @line_start, @key_start, @key_end, @value_end, @mapping, @null)
    end
  end

  private class Mapping
    getter? block : Bool
    getter entries = [] of Entry
    property end_start = 0

    def initialize(@block)
    end

    # The entry of *key*, nil if there is none. Raises `Error` for a key
    # that appears more than once (whatever its quoting).
    def [](key : String) : Entry?
      found = entries.select { |entry| entry.key == key }
      raise Error.new("duplicate key in the configuration file") if found.size > 1
      found.first?
    end
  end

  private class Scanner
    @line_starts = [0]

    def initialize(@text : String)
      @text.each_byte.with_index { |byte, index| @line_starts << index + 1 if byte == '\n'.ord }
    end

    # Byte offset of a position of the parser (line and column from 1, in
    # characters)
    def offset(line : Int32, column : Int32) : Int32
      # End of the stream, after a last line without line break
      return @text.bytesize if line == @line_starts.size + 1 && column == 1
      start = @line_starts[line - 1]? || raise Error.new("unexpected position")
      stop = @line_starts[line]? || @text.bytesize
      byte = @text.byte_slice(start, stop - start).char_index_to_byte_index(column - 1)
      raise Error.new("unexpected position") if byte.nil?
      start + byte
    end

    def line_start(offset : Int32) : Int32
      @line_starts[(@line_starts.bsearch_index { |start| start > offset } || @line_starts.size) - 1]
    end

    # The end of a value starting at *start* and ending at *stop* (as
    # reported by the parser), without the blank and comment lines that
    # follow it (they are kept)
    def trimmed_end(start : Int32, stop : Int32) : Int32
      bytes = @text.to_slice
      while stop > start
        last_newline = (start...stop).reverse_each.find { |index| bytes[index] == '\n'.ord }
        break if last_newline.nil?
        tail = @text.byte_slice(last_newline + 1, stop - last_newline - 1).lstrip
        break if !tail.empty? && !tail.starts_with?('#')
        stop = last_newline
      end
      stop
    end
  end

  # Reads the mappings of the file with their positions
  private class Reader
    @last_end = {1, 1}

    def initialize(@text : String, @scanner : Scanner)
    end

    # The top-level mapping, nil for an empty document
    def read : Mapping?
      YAML::PullParser.new(@text) do |parser|
        parser.read_next
        return if parser.kind.stream_end?
        parser.read_document_start
        root = case parser.kind
               when .mapping_start?
                 read_mapping(parser)
               when .scalar?
                 raise Error.new("the configuration file isn't a mapping") if !parser.value.empty?
                 parser.read_next
                 nil
               else
                 raise Error.new("the configuration file isn't a mapping")
               end
        parser.read_document_end
        raise Error.new("more than one document in the configuration file") if !parser.kind.stream_end?
        return root
      end
    rescue ex : YAML::ParseException
      raise Error.new("the configuration file can't be parsed (line #{ex.line_number})")
    end

    private def read_mapping(parser : YAML::PullParser) : Mapping
      mapping = Mapping.new(parser.mapping_style.block?)
      parser.read_next
      until parser.kind.mapping_end?
        if !parser.kind.scalar?
          skip(parser) # key
          skip(parser) # value
          next
        end
        key = parser.value
        key_start = @scanner.offset(parser.start_line, parser.start_column)
        key_end = @scanner.offset(parser.end_line, parser.end_column)
        parser.read_next

        value_start = @scanner.offset(parser.start_line, parser.start_column)
        null = parser.kind.scalar? && parser.scalar_style.plain? && parser.value.in?("", "~", "null", "Null", "NULL")
        child = nil
        if parser.kind.mapping_start?
          child = read_mapping(parser)
        else
          skip(parser)
        end
        value_end = @scanner.trimmed_end(value_start, @scanner.offset(*@last_end))
        mapping.entries << Entry.new(key, @scanner.line_start(key_start), key_start, key_end, value_end, child, null)
      end
      mapping.end_start = @scanner.offset(parser.start_line, parser.start_column)
      @last_end = {parser.end_line, parser.end_column}
      parser.read_next
      mapping
    end

    # Skips a node, its end is then in `@last_end`
    private def skip(parser : YAML::PullParser) : Nil
      depth = 0
      loop do
        kind = parser.kind
        depth += 1 if kind.sequence_start? || kind.mapping_start?
        depth -= 1 if kind.sequence_end? || kind.mapping_end?
        @last_end = {parser.end_line, parser.end_column}
        parser.read_next
        break if depth <= 0
      end
    end
  end

  # *text* (configuration file contents) with the settings of *changes*
  # (path, JSON value) set, everything else unchanged byte for byte:
  # existing keys are written in place (whatever their quoting), missing
  # child keys are inserted in their mapping, missing top-level keys are
  # appended. Raises `Error` when it can't be done safely: a key that
  # appears more than once, a top-level flow mapping, several documents,
  # unusual line breaks...
  def update_text(text : String, changes : Enumerable({Array(String), String})) : String
    if text.starts_with?('﻿') || text.includes?('\r') || text.matches?(/[\x{85}\x{2028}\x{2029}]/) || text.matches?(/(?m)^\.\.\.(\s|$)/)
      raise Error.new("the configuration file can't be updated safely (line breaks or document markers)")
    end

    scanner = Scanner.new(text)
    root = Reader.new(text, scanner).read
    raise Error.new("the configuration file isn't a block mapping") if root && !root.block?

    edits = [] of {Int32, Int32, String}
    appended = [] of String

    changes.group_by { |(path, _)| path[0] }.each do |top, items|
      entry = root.try &.[top]
      if items.any? { |(path, _)| path.size == 1 }
        raise Error.new("unexpected setting") if items.size != 1
        value = items[0][1]
        if entry
          edits << {entry.key_end, entry.value_end, ": #{value}"}
        else
          appended << "#{top}: #{value}"
        end
        next
      end

      children = items.map { |(path, value)| {path[1], value} }
      flow = "{#{children.join(", ") { |(child, value)| "#{child}: #{value}" }}}"
      if entry.nil?
        appended << "#{top}: #{flow}"
      elsif mapping = entry.mapping
        missing = [] of {String, String}
        children.each do |(child, value)|
          if existing = mapping[child]
            edits << {existing.key_end, existing.value_end, ": #{value}"}
          else
            missing << {child, value}
          end
        end
        next if missing.empty?

        if mapping.block?
          first = mapping.entries.first? || raise Error.new("unexpected mapping")
          indent = text.byte_slice(first.line_start, first.key_start - first.line_start)
          raise Error.new("unexpected indentation") if indent.empty? || !indent.each_char.all?(' ')
          edits << {first.line_start, first.line_start, missing.join { |(child, value)| "#{indent}#{child}: #{value}\n" }}
        else
          # A trailing comma (`{trending: true,}`) is reused
          last = mapping.entries.last?
          gap = last ? text.byte_slice(last.value_end, mapping.end_start - last.value_end) : ""
          trailing = gap.gsub(/#[^\n]*/, "").includes?(',') # not in a comment
          separator = last.nil? ? "" : (trailing ? " " : ", ")
          edits << {mapping.end_start, mapping.end_start, separator + missing.join(", ") { |(child, value)| "#{child}: #{value}" }}
        end
      elsif entry.null?
        edits << {entry.key_end, entry.value_end, ": #{flow}"}
      else
        raise Error.new("#{top} isn't a mapping")
      end
    end

    edits.sort_by! { |(start, _, _)| start }
    edits.each_cons_pair do |previous, following|
      raise Error.new("overlapping changes") if previous[1] > following[0]
    end

    updated = String.build do |io|
      position = 0
      edits.each do |(start, stop, replacement)|
        io.write(text.to_slice[position, start - position])
        io << replacement
        position = stop
      end
      io.write(text.to_slice[position, text.bytesize - position])
      if !appended.empty?
        io << '\n' if !text.empty? && !text.ends_with?('\n')
        appended.each { |line| io << line << '\n' }
      end
    end
    return updated
  end
end
