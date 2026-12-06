require "db"
require "pg"
require "uri"

# Disposable PostgreSQL databases for the specs that need a real server.
#
# Nothing is ever dropped, truncated or deleted: each fixture is a new,
# empty database with a generated name (`<prefix><pid>_<random>`) and a
# marker comment, checked before anything is written to it. The fixture
# databases are left behind: discard the throwaway server afterwards.
#
#   docker run -d --rm --name iv-spec-pg -p 127.0.0.1:55432:5432 \
#     -e POSTGRES_PASSWORD=spec-only postgres:16-alpine
#   IV_DESCRIPTIONS_SPEC_PG=postgres://postgres:spec-only@127.0.0.1:55432/postgres \
#     crystal spec spec/invidious/<file>_spec.cr
#   docker stop iv-spec-pg
#
# The server must look disposable, otherwise nothing is created (`Refused`):
# - a loopback host, a postgres:// URL with an administration database in
#   its path and no query string other than sslmode;
# - the administration database has no tables;
# - the server has no database other than postgres, template0, template1
#   and earlier fixture databases (a server with an application database
#   is refused, even when its administration database is empty);
# - the server has no role other than its bootstrap superuser and the
#   built-in pg_* roles (an application server has its own roles).
module DisposablePg
  ENV_KEY           = "IV_DESCRIPTIONS_SPEC_PG"
  PREFIXES          = {"iv_desc_spec_", "iv_wh_spec_"}
  NAME              = /\Aiv_(?:desc|wh)_spec_[0-9]+_[0-9a-f]{16}\z/
  MARKER            = "invidious spec fixture "
  LOOPBACK          = {"localhost", "127.0.0.1", "::1", "[::1]"}
  DEFAULT_DATABASES = {"postgres", "template0", "template1"}

  class Refused < Exception
  end

  record Fixture, name : String, url : String

  # The throwaway server's URL, or a `Refused` error
  def self.admin_uri(raw : String) : URI
    uri = URI.parse(raw)
    raise Refused.new("#{ENV_KEY}: postgres:// URL expected") unless {"postgres", "postgresql"}.includes?(uri.scheme)
    raise Refused.new("#{ENV_KEY}: loopback host only (throwaway server)") unless LOOPBACK.includes?(uri.host.to_s.downcase)
    if query = uri.query
      unless URI::Params.parse(query).all? { |key, _| key == "sslmode" }
        raise Refused.new("#{ENV_KEY}: only sslmode is accepted in the query string")
      end
    end
    raise Refused.new("#{ENV_KEY}: administration database expected in the path") if uri.path.lchop("/").empty?
    uri
  end

  # The URL of the fixture database *name* on the server of *admin*
  def self.url_for(admin : URI, name : String) : String
    raise Refused.new("not a fixture name: #{name}") unless NAME.matches?(name)
    uri = admin.dup
    uri.path = "/#{name}"
    uri.to_s
  end

  def self.user_tables(db : DB::Database | DB::Connection) : Int64
    db.query_one("SELECT count(*) FROM pg_catalog.pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema')", as: Int64)
  end

  # Raises `Refused` unless the server of the administration database *db*
  # is a throwaway one (see the module documentation)
  def self.verify_server!(db : DB::Database | DB::Connection) : Nil
    databases = db.query_all("SELECT datname FROM pg_catalog.pg_database ORDER BY datname", as: String)
    roles = db.query_one(<<-SQL, as: Int64)
      SELECT count(*) FROM pg_catalog.pg_roles
      WHERE rolname NOT LIKE 'pg\\_%' AND oid <> 10
      SQL
    if problem = server_problem(user_tables(db), databases, roles)
      raise Refused.new("#{ENV_KEY}: #{problem}, not a throwaway server")
    end
  end

  # Why a server with *tables* in its administration database, the
  # *databases* and *roles* roles of its own (not the bootstrap superuser
  # nor pg_*) isn't a throwaway one, nil if it is
  def self.server_problem(tables : Int64, databases : Array(String), roles : Int64) : String?
    return "the administration database has tables" if tables != 0
    others = databases.reject { |name| DEFAULT_DATABASES.includes?(name) || NAME.matches?(name) }
    return "the server has other databases (#{others.size})" if !others.empty?
    return "the server has roles of its own (#{roles})" if roles != 0
    return nil
  end

  # A new, empty database, verified before it is returned
  def self.create(raw : String, prefix : String) : Fixture
    raise Refused.new("unknown fixture prefix: #{prefix}") unless PREFIXES.includes?(prefix)
    admin = admin_uri(raw)
    name = "#{prefix}#{Process.pid}_#{Random::Secure.hex(8)}"
    url = url_for(admin, name)
    DB.open(admin.to_s) do |db|
      verify_server!(db)
      db.exec(%(CREATE DATABASE "#{name}" TEMPLATE template0))
      db.exec(%(COMMENT ON DATABASE "#{name}" IS '#{MARKER}#{name}'))
    end
    DB.open(url) { |db| verify!(db, name, empty: true) }
    Fixture.new(name, url)
  end

  # *db* is the fixture database *name* (and empty, with *empty*)
  def self.verify!(db : DB::Database, name : String, *, empty : Bool) : Nil
    raise Refused.new("not a fixture name: #{name}") unless NAME.matches?(name)
    current, comment = db.query_one(<<-SQL, as: {String, String?})
      SELECT current_database(), shobj_description(d.oid, 'pg_database')
      FROM pg_catalog.pg_database d WHERE d.datname = current_database()
      SQL
    raise Refused.new("connected to #{current}, not the fixture #{name}") unless current == name
    raise Refused.new("#{name} has no fixture marker") unless comment == "#{MARKER}#{name}"
    raise Refused.new("#{name} is not empty") if empty && user_tables(db) != 0
  end

  # *url* (given to a worker) is a fixture database
  def self.verify_url!(url : String) : Nil
    DB.open(url) { |db| verify!(db, URI.parse(url).path.lchop("/"), empty: false) }
  end
end
