require "json"
require "set"
require "yaml"

# The instance settings the administrators change from their preferences
# (`POST /preferences`, administrator section), and the only place they are
# written.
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
# - only the keys of the changed settings are written, from the values the
#   administrator submitted, in place in the file (`.update_text`): comments,
#   other settings and credentials are kept byte for byte, nothing of the
#   running configuration (environment variables included) is serialized;
# - the result must load to the configuration of the file with only these
#   settings changed, otherwise nothing is written;
# - the file is replaced atomically (temporary file in the same directory,
#   fsync, rename), under a lock of its directory shared by the processes
#   of the host (`flock`), and read under that lock: concurrent saves are
#   serialized and each one is applied to the latest file;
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
    "default_user_preferences", "pages_enabled", "descriptions_enabled", "captcha_enabled",
    "login_enabled", "registration_enabled", "statistics_enabled", "modified_source_code_url",
  }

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

  # The `TOP_KEYS` set by an environment variable (`INVIDIOUS_<KEY>`)
  def env_overrides_from(env = ENV) : Set(String)
    TOP_KEYS.select { |key| env.has_key?("INVIDIOUS_#{key.upcase}") }.to_set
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

  # The configuration file itself (symbolic links followed, the link is
  # kept), nil if there is none
  def target_path : String?
    path = @@path
    return nil if path.nil?
    return File.realpath(path)
  rescue File::Error
    return nil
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
    # nil: not changed (see `Descriptions::Policy`)
    getter descriptions_enabled : Bool?

    def initialize(*, @default_home, @feed_menu, @pages_enabled, @captcha_enabled, @login_enabled,
                   @registration_enabled, @statistics_enabled, @modified_source_code_url,
                   @descriptions_enabled = nil)
    end

    # The administrator section of the preferences form *body*, as it has
    # always been read (an absent checkbox is off). *descriptions_enabled*
    # is decided by `Descriptions::Policy`.
    def self.from_form(body : HTTP::Params, config : Config, descriptions_enabled : Bool?) : Values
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
        descriptions_enabled: descriptions_enabled,
      )
    end

    # Sets these settings in *config*, only those of the *only* top-level
    # keys when given
    def apply(config : Config, only : Set(String)? = nil) : Nil
      wanted = ->(key : String) { only.nil? || only.includes?(key) }
      if wanted.call("default_user_preferences")
        preferences = config.default_user_preferences
        preferences.default_home = @default_home
        preferences.feed_menu = @feed_menu.dup
        config.default_user_preferences = preferences
      end
      config.pages_enabled = @pages_enabled if wanted.call("pages_enabled")
      config.captcha_enabled = @captcha_enabled if wanted.call("captcha_enabled")
      config.login_enabled = @login_enabled if wanted.call("login_enabled")
      config.registration_enabled = @registration_enabled if wanted.call("registration_enabled")
      config.statistics_enabled = @statistics_enabled if wanted.call("statistics_enabled")
      config.modified_source_code_url = @modified_source_code_url if wanted.call("modified_source_code_url")
      if !(descriptions = @descriptions_enabled).nil? && wanted.call("descriptions_enabled")
        config.descriptions_enabled = descriptions
      end
    end
  end

  # The settings of *config*: path in the file (top-level key, child key)
  # and value (JSON, a valid YAML flow node)
  def snapshot(config : Config) : Array({Array(String), String})
    preferences = config.default_user_preferences
    pages = config.pages_enabled
    [
      {["default_user_preferences", "default_home"], preferences.default_home.to_json},
      {["default_user_preferences", "feed_menu"], preferences.feed_menu.to_json},
      {["pages_enabled", "trending"], pages.trending.to_json},
      {["pages_enabled", "popular"], pages.popular.to_json},
      {["pages_enabled", "search"], pages.search.to_json},
      {["descriptions_enabled"], config.descriptions_enabled.to_json},
      {["captcha_enabled"], config.captcha_enabled.to_json},
      {["login_enabled"], config.login_enabled.to_json},
      {["registration_enabled"], config.registration_enabled.to_json},
      {["statistics_enabled"], config.statistics_enabled.to_json},
      {["modified_source_code_url"], config.modified_source_code_url.to_json},
    ]
  end

  # The configuration of the file contents *text*, as it is loaded (without
  # the environment variables)
  def load_text(text : String) : Config
    config = Config.from_yaml(text)
    config.process_deprecation(IO::Memory.new)
    return config
  end

  # Writes the settings of *values* that differ from the configuration file
  # (persisted ones only), then applies all of them to *config*. Raises
  # `Error` (nothing written nor applied) on failure. A change of
  # `descriptions_enabled` is refused unless it is persisted. Error
  # messages don't contain the file contents.
  def save(values : Values, config : Config = CONFIG) : Nil
    @@mutex.synchronize do
      if values.descriptions_enabled != nil && !persisted?("descriptions_enabled")
        raise Error.new("descriptions_enabled can't be persisted")
      end

      if @@path
        persisted = TOP_KEYS.select { |key| persisted?(key) }.to_set
        target = target_path || raise Error.new("no configuration file")
        with_lock(File.dirname(target)) { write(target, values, persisted) }
      end

      values.apply(config)
    end
  end

  private def write(target : String, values : Values, persisted : Set(String)) : Nil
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
    values.apply(wanted, persisted)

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

  # Replaces the file *target* by *text*, atomically
  private def replace(target : String, text : String) : Nil
    dir = File.dirname(target)
    temp = File.join(dir, ".#{File.basename(target)}.#{Random::Secure.hex(8)}.tmp")
    begin
      File.open(temp, "w", perm: File.info(target).permissions) do |file|
        file.print(text)
        file.fsync
      end
      File.rename(temp, target)
      File.open(dir, "r", &.fsync) rescue nil
    rescue ex : File::Error | IO::Error
      raise Error.new("the configuration file can't be written (#{ex.class})")
    ensure
      File.delete?(temp) rescue nil
    end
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
      deadline = Time.monotonic + @@lock_timeout
      loop do
        begin
          lock.flock_exclusive(blocking: false)
          break
        rescue ex : IO::Error
          raise Error.new("the configuration file is locked by another save") if Time.monotonic >= deadline
          sleep 50.milliseconds
        end
      end
      yield
    ensure
      lock.close
    end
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
        return nil if parser.kind.stream_end?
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
          separator = mapping.entries.empty? ? "" : ", "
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
