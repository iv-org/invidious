require "../../spec_helper"
require "../../../src/invidious/database/base.cr"
require "../../../src/invidious/database/migration.cr"
require "../../../src/invidious/database/migrator.cr"
require "../../../src/invidious/database/migrations/0008_create_playlists_table.cr"
require "../../../src/invidious/database/migrations/0009_create_playlist_videos_table.cr"
require "../../../src/invidious/database/playlists.cr"
require "../../../src/invidious/exceptions.cr"
require "../../../src/invidious/user/imports.cr"

# Regression harness of the locked playlist writes (see the "Videos
# (locked)" section of src/invidious/database/playlists.cr), against a real
# PostgreSQL server.
#
# These examples are skipped unless `INVIDIOUS_SPEC_DATABASE_URL` points to
# a throwaway database whose name starts with "invidious_spec" (anything
# else is refused: the examples create and fill the playlist tables). Only
# synthetic rows are used and no request is made to YouTube. For example:
#
#   docker run -d --name invidious-spec-pg -p 127.0.0.1:54329:5432 \
#     -e POSTGRES_PASSWORD=spec -e POSTGRES_DB=invidious_spec postgres:16
#   INVIDIOUS_SPEC_DATABASE_URL=postgres://postgres:spec@127.0.0.1:54329/invidious_spec \
#     crystal spec spec/invidious/database/playlists_spec.cr
#
# The overlapping requests are made deterministic with a gate: a separate
# connection holds the row lock of the playlist while the writers are
# started, they are released once PostgreSQL reports all of them waiting.
# Without the lock of `Database::Playlists` the writers would have made
# their checks before the gate opens, and the "exactly one" examples fail.

private SPEC_DATABASE_URL = ENV["INVIDIOUS_SPEC_DATABASE_URL"]?.presence

# Allow this file to be executed independently of other specs
{% if !@type.has_constant?("PG_DB") %}
  PG_DB = begin
    # Without a database the examples are skipped: this placeholder is
    # never connected (no initial connection, see below)
    uri = URI.parse(SPEC_DATABASE_URL || "postgres://unset.invalid/invidious_spec_unset")
    name = uri.path.lchop('/')
    raise "Refusing to use the database #{name.inspect}: its name must start with \"invidious_spec\"" if !name.starts_with?("invidious_spec")

    params = uri.query_params
    # Connect on first use
    params["initial_pool_size"] = "0"
    uri.query = params.to_s
    DB.open(uri)
  end
{% end %}

private alias Playlists = Invidious::Database::Playlists
private alias AddStatus = Invidious::Database::Playlists::AddVideoStatus
private alias RemoveStatus = Invidious::Database::Playlists::RemoveVideoStatus
private alias DeleteStatus = Invidious::Database::Playlists::DeleteStatus

private OWNER       = "owner@spec.invalid"
private OTHER_OWNER = "other@spec.invalid"
private STALE_TIME  = Time.utc(2020, 1, 1)

# What the examples compare: the playlist row and its video rows
private record PlaylistState,
  index : Array(Int64),
  video_count : Int32,
  updated : Time,
  # {video ID, index} of the `playlist_videos` rows, sorted
  rows : Array({String, Int64})

private module PlaylistSpec
  extend self

  @@schema_ready = false
  @@sequence = 0

  # Creates the two tables with the application's own migrations
  def prepare_schema
    return if @@schema_ready
    PG_DB.using_connection do |conn|
      # Serializes the spec processes that share the database
      conn.exec("SELECT pg_advisory_lock(4674)")
      begin
        Invidious::Database::Migrations::CreatePlaylistsTable.new(PG_DB).up(conn)
        Invidious::Database::Migrations::CreatePlaylistVideosTable.new(PG_DB).up(conn)
      ensure
        conn.exec("SELECT pg_advisory_unlock(4674)")
      end
    end
    @@schema_ready = true
  end

  def video(plid : String, id : String, index : Int64) : PlaylistVideo
    PlaylistVideo.new({
      title: "Synthetic #{id}", id: id, author: "Synthetic channel", ucid: "UCsyntheticsyntheticsynt",
      length_seconds: 60, published: STALE_TIME, plid: plid, live_now: false, index: index,
    })
  end

  # Reading of the monotonic clock: `Time.instant` from Crystal 1.19
  # (where `Time.monotonic` is deprecated), `Time.monotonic` before it
  def monotonic_now
    {% if compare_versions(Crystal::VERSION, "1.19.0") >= 0 %}
      Time.instant
    {% else %}
      Time.monotonic
    {% end %}
  end

  # Inserts a playlist of *size* videos ("seed0", "seed1", ... with the
  # index values 1, 2, ...) and returns its ID. The rows are written with
  # plain SQL, not with the methods under test.
  def seed(size : Int32, author : String = OWNER) : String
    prepare_schema
    plid = "IVPLspec#{Process.pid}x#{@@sequence += 1}"
    index = (1_i64..size.to_i64).to_a

    request = <<-SQL
      INSERT INTO playlists (title, id, author, description, video_count, created, updated, privacy, index)
      VALUES ('Synthetic', $1, $2, '', $3, $4, $4, 'Private', $5)
      SQL
    PG_DB.exec(request, plid, author, size, STALE_TIME, index)

    index.each { |i| insert_row(plid, "seed#{i - 1}", i) }
    return plid
  end

  def insert_row(plid : String, id : String, index : Int64)
    row = video(plid, id, index).to_a
    PG_DB.exec("INSERT INTO playlist_videos VALUES (#{arg_array(row)})", args: row)
  end

  def state(plid : String) : PlaylistState?
    playlist = PG_DB.query_one?("SELECT index, video_count, updated FROM playlists WHERE id = $1",
      plid, as: {Array(Int64), Int32, Time})
    return if playlist.nil?
    return PlaylistState.new(playlist[0], playlist[1], playlist[2], rows(plid))
  end

  def state!(plid : String) : PlaylistState
    state(plid) || raise "No playlist #{plid}"
  end

  def rows(plid : String) : Array({String, Int64})
    PG_DB.query_all("SELECT id, index FROM playlist_videos WHERE plid = $1 ORDER BY index, id", plid, as: {String, Int64})
  end

  # Runs the *writers* concurrently, as overlapping requests: none of them
  # can get the lock of the playlist before all of them are waiting for it.
  # Returns their results, in the order of *writers*.
  def overlap(plid : String, writers : Array(Proc(T))) : Array(T) forall T
    results = Channel({Int32, T | Exception}).new(writers.size)

    DB.connect(SPEC_DATABASE_URL.not_nil!) do |gate|
      gate.exec("BEGIN")
      begin
        gate.exec("SELECT 1 FROM playlists WHERE id = $1 FOR UPDATE", plid)

        writers.each_with_index do |writer, i|
          spawn do
            results.send({i, writer.call})
          rescue ex
            results.send({i, ex})
          end
        end

        # Every writer is blocked by this gate: directly, or behind another
        # writer that waits for it (row lock queue). Other backends, e.g.
        # of another spec process sharing the database, aren't counted.
        # (Asked outside of the transaction of the gate, where the activity
        # would be a snapshot.)
        gate_pid = gate.query_one("SELECT pg_backend_pid()", as: Int32)
        waiting_request = <<-SQL
          WITH RECURSIVE blocked(pid) AS (
            SELECT pid FROM pg_stat_activity
            WHERE $1 = ANY (pg_blocking_pids(pid))
            UNION
            SELECT a.pid FROM pg_stat_activity a, blocked b
            WHERE b.pid = ANY (pg_blocking_pids(a.pid))
          )
          SELECT count(*) FROM blocked
          SQL
        deadline = monotonic_now + 20.seconds
        loop do
          waiting = PG_DB.query_one(waiting_request, gate_pid, as: Int64)
          break if waiting == writers.size
          raise "#{waiting} of #{writers.size} writers are waiting for the playlist" if monotonic_now > deadline
          sleep 5.milliseconds
        end
      ensure
        gate.exec("COMMIT")
      end
    end

    collected = Array(T?).new(writers.size, nil)
    writers.size.times do
      select
      when result = results.receive
        value = result[1]
        raise value if value.is_a?(Exception)
        collected[result[0]] = value
      when timeout(20.seconds)
        raise "A writer did not finish"
      end
    end
    return collected.map(&.not_nil!)
  end
end

Spectator.describe Invidious::Database::Playlists do
  before_each do
    skip "INVIDIOUS_SPEC_DATABASE_URL is not set (see the top of this file)" if SPEC_DATABASE_URL.nil?
  end

  private def seed(size, author = OWNER)
    PlaylistSpec.seed(size, author)
  end

  private def state(plid)
    PlaylistSpec.state!(plid)
  end

  private def video(plid, id, index)
    PlaylistSpec.video(plid, id, index.to_i64)
  end

  # The playlist is consistent: one row per index entry, counted once
  private def expect_consistent(plid)
    now = state(plid)
    expect(now.video_count).to eq(now.index.size)
    expect(now.rows.map(&.[1]).sort!).to eq(now.index.sort)
  end

  describe ".add_video" do
    it "writes the row, the ordered index and the count together" do
      plid = seed(2)
      result = Playlists.add_video(video(plid, "newvideo001", 77), OWNER, 5)

      expect(result.status).to eq(AddStatus::Added)
      expect(result.position).to eq(2)
      now = state(plid)
      expect(now.index).to eq([1_i64, 2_i64, 77_i64])
      expect(now.video_count).to eq(3)
      expect(now.rows).to eq([{"seed0", 1_i64}, {"seed1", 2_i64}, {"newvideo001", 77_i64}])
      expect(now.updated).to be > STALE_TIME
    end

    it "adds the same video once when two requests overlap (web and API share this path)" do
      plid = seed(2)
      # Each route draws its own random index for the same video
      results = PlaylistSpec.overlap(plid, [
        -> { Playlists.add_video(video(plid, "samevideo01", 100), OWNER, 5) },
        -> { Playlists.add_video(video(plid, "samevideo01", 200), OWNER, 5) },
      ])

      expect(results.map(&.status).sort!).to eq([AddStatus::Added, AddStatus::Duplicate])
      winner = results[0].status.added? ? 100_i64 : 200_i64
      now = state(plid)
      expect(now.index).to eq([1_i64, 2_i64, winner])
      expect(now.video_count).to eq(3)
      expect(now.rows).to eq([{"seed0", 1_i64}, {"seed1", 2_i64}, {"samevideo01", winner}])
      expect(results.find!(&.status.added?).position).to eq(2)
    end

    it "does not exceed the length limit when distinct videos are added at once" do
      limit = 5
      plid = seed(limit - 1)
      results = PlaylistSpec.overlap(plid, [
        -> { Playlists.add_video(video(plid, "distinct001", 100), OWNER, limit) },
        -> { Playlists.add_video(video(plid, "distinct002", 200), OWNER, limit) },
        -> { Playlists.add_video(video(plid, "distinct003", 300), OWNER, limit) },
      ])

      expect(results.map(&.status).sort!).to eq([AddStatus::Added, AddStatus::Full, AddStatus::Full])
      winner = [100_i64, 200_i64, 300_i64][results.index!(&.status.added?)]
      now = state(plid)
      expect(now.index).to eq([1_i64, 2_i64, 3_i64, 4_i64, winner])
      expect(now.video_count).to eq(limit)
      expect(now.rows.size).to eq(limit)
      expect_consistent(plid)
    end

    it "counts every video of overlapping requests that fit" do
      plid = seed(2)
      results = PlaylistSpec.overlap(plid, [
        -> { Playlists.add_video(video(plid, "distinct001", 100), OWNER, 5) },
        -> { Playlists.add_video(video(plid, "distinct002", 200), OWNER, 5) },
      ])

      expect(results.map(&.status)).to eq([AddStatus::Added, AddStatus::Added])
      # Each one got its own position, in the order of the index
      expect(results.map(&.position).sort!).to eq([2, 3])
      now = state(plid)
      expected = results[0].position == 2 ? [100_i64, 200_i64] : [200_i64, 100_i64]
      expect(now.index).to eq([1_i64, 2_i64] + expected)
      expect(now.video_count).to eq(4)
      expect_consistent(plid)
    end

    it "refuses without writing anything" do
      plid = seed(3)
      before = state(plid)

      {
        # Already there
        {video(plid, "seed1", 50), OWNER, 5, AddStatus::Duplicate},
        # Already there and full: still a duplicate
        {video(plid, "seed1", 51), OWNER, 3, AddStatus::Duplicate},
        {video(plid, "newvideo001", 52), OWNER, 3, AddStatus::Full},
        {video(plid, "newvideo001", 53), OWNER, 2, AddStatus::Full},
        {video(plid, "newvideo001", 54), OTHER_OWNER, 5, AddStatus::NotOwner},
        # The owner is checked first
        {video(plid, "seed1", 55), OTHER_OWNER, 3, AddStatus::NotOwner},
      }.each do |added, author, limit, expected|
        expect(Playlists.add_video(added, author, limit).status).to eq(expected)
        expect(state(plid)).to eq(before)
      end

      missing = "#{plid}missing"
      expect(Playlists.add_video(video(missing, "newvideo001", 56), OWNER, 5).status).to eq(AddStatus::NotFound)
      expect(PlaylistSpec.state(missing)).to be_nil
      expect(PlaylistSpec.rows(missing)).to be_empty
    end

    it "keeps the rows written before the lock (same video twice, stale count)" do
      plid = seed(2)
      # Legacy state: "seed0" a second time, and a count that was not updated
      PlaylistSpec.insert_row(plid, "seed0", 9_i64)
      PG_DB.exec("UPDATE playlists SET index = array_append(index, 9::int8) WHERE id = $1", plid)
      before = state(plid)
      expect(before.video_count).to eq(2)

      expect(Playlists.add_video(video(plid, "seed0", 60), OWNER, 10).status).to eq(AddStatus::Duplicate)
      expect(state(plid)).to eq(before)

      expect(Playlists.add_video(video(plid, "newvideo001", 61), OWNER, 10).status).to eq(AddStatus::Added)
      now = state(plid)
      expect(now.index).to eq([1_i64, 2_i64, 9_i64, 61_i64])
      expect(now.rows).to eq([{"seed0", 1_i64}, {"seed1", 2_i64}, {"seed0", 9_i64}, {"newvideo001", 61_i64}])
      expect(now.video_count).to eq(4)

      # One of the two copies can still be removed
      expect(Playlists.remove_video(plid, OWNER, 9_i64)).to eq(RemoveStatus::Removed)
      now = state(plid)
      expect(now.index).to eq([1_i64, 2_i64, 61_i64])
      expect(now.rows).to eq([{"seed0", 1_i64}, {"seed1", 2_i64}, {"newvideo001", 61_i64}])
      expect(now.video_count).to eq(3)
    end
  end

  describe ".append_video" do
    it "appends without the duplicate and length checks (imports)" do
      plid = seed(1)
      expect(Playlists.append_video(video(plid, "seed0", 70))).to eq(true)

      now = state(plid)
      expect(now.index).to eq([1_i64, 70_i64])
      expect(now.video_count).to eq(2)
      expect(now.rows).to eq([{"seed0", 1_i64}, {"seed0", 70_i64}])
    end

    it "writes nothing when the playlist is gone" do
      missing = "#{seed(0)}missing"
      expect(Playlists.append_video(video(missing, "newvideo001", 71))).to eq(false)
      expect(PlaylistSpec.rows(missing)).to be_empty
    end
  end

  describe "imported videos (User::Import.append_imported_video)" do
    it "adds the video of a playlist being imported" do
      plid = seed(1)
      Invidious::User::Import.append_imported_video(video(plid, "newvideo001", 72), "Synthetic")

      expect(state(plid).rows).to eq([{"seed0", 1_i64}, {"newvideo001", 72_i64}])
    end

    it "reports an import interrupted by the deletion of the playlist, without writing" do
      # Regression: the import stopped silently and was reported as complete
      missing = "#{seed(0)}missing"
      expect do
        Invidious::User::Import.append_imported_video(video(missing, "newvideo001", 73), "Deleted list")
      end.to raise_error(ImportInterruptedException, /"Deleted list" was deleted while it was being imported: that playlist and the videos already imported into it are gone\. .*the other data it had already imported is kept/)
      expect(PlaylistSpec.rows(missing)).to be_empty
    end
  end

  describe ".remove_video" do
    it "removes the row and the index entry, and counts it once" do
      plid = seed(3)
      expect(Playlists.remove_video(plid, OWNER, 2_i64)).to eq(RemoveStatus::Removed)

      now = state(plid)
      expect(now.index).to eq([1_i64, 3_i64])
      expect(now.video_count).to eq(2)
      expect(now.rows).to eq([{"seed0", 1_i64}, {"seed2", 3_i64}])
      expect(now.updated).to be > STALE_TIME
    end

    it "refuses without writing anything" do
      plid = seed(3)
      before = state(plid)

      expect(Playlists.remove_video(plid, OWNER, 99_i64)).to eq(RemoveStatus::Missing)
      expect(state(plid)).to eq(before)
      expect(Playlists.remove_video(plid, OTHER_OWNER, 2_i64)).to eq(RemoveStatus::NotOwner)
      expect(state(plid)).to eq(before)
      expect(Playlists.remove_video("#{plid}missing", OWNER, 2_i64)).to eq(RemoveStatus::NotFound)
      expect(state(plid)).to eq(before)
    end

    it "counts a video removed by two overlapping requests once" do
      plid = seed(3)
      results = PlaylistSpec.overlap(plid, [
        -> { Playlists.remove_video(plid, OWNER, 2_i64) },
        -> { Playlists.remove_video(plid, OWNER, 2_i64) },
      ])

      expect(results.sort).to eq([RemoveStatus::Removed, RemoveStatus::Missing])
      now = state(plid)
      expect(now.index).to eq([1_i64, 3_i64])
      expect(now.video_count).to eq(2)
      expect(now.rows).to eq([{"seed0", 1_i64}, {"seed2", 3_i64}])
    end

    it "stays consistent when a removal and an add overlap on a full playlist" do
      limit = 3
      plid = seed(limit)
      added = removed = nil
      PlaylistSpec.overlap(plid, [
        -> { removed = Playlists.remove_video(plid, OWNER, 2_i64); true },
        -> { added = Playlists.add_video(video(plid, "newvideo001", 80), OWNER, limit).status; true },
      ])

      expect(removed).to eq(RemoveStatus::Removed)
      now = state(plid)
      # Either the removal made room for the add, or the add was refused
      if added == AddStatus::Added
        expect(now.index).to eq([1_i64, 3_i64, 80_i64])
      else
        expect(added).to eq(AddStatus::Full)
        expect(now.index).to eq([1_i64, 3_i64])
      end
      expect_consistent(plid)
    end
  end

  describe ".delete" do
    it "deletes the playlist and its videos" do
      plid = seed(2)
      other = seed(1)
      expect(Playlists.delete(plid, OWNER)).to eq(DeleteStatus::Deleted)

      expect(PlaylistSpec.state(plid)).to be_nil
      expect(PlaylistSpec.rows(plid)).to be_empty
      # Nothing else is touched
      expect(state(other).rows).to eq([{"seed0", 1_i64}])
    end

    it "refuses without writing anything" do
      plid = seed(2)
      before = state(plid)

      expect(Playlists.delete(plid, OTHER_OWNER)).to eq(DeleteStatus::NotOwner)
      expect(state(plid)).to eq(before)
      expect(Playlists.delete("#{plid}missing", OWNER)).to eq(DeleteStatus::NotFound)
      expect(state(plid)).to eq(before)
    end

    it "leaves no video behind when an add overlaps the deletion" do
      plid = seed(2)
      added = deleted = nil
      PlaylistSpec.overlap(plid, [
        -> { deleted = Playlists.delete(plid, OWNER); true },
        -> { added = Playlists.add_video(video(plid, "newvideo001", 90), OWNER, 5).status; true },
      ])

      expect(deleted).to eq(DeleteStatus::Deleted)
      # Added before the deletion (and deleted with it), or refused after it
      expect([AddStatus::Added, AddStatus::NotFound]).to contain(added)
      expect(PlaylistSpec.state(plid)).to be_nil
      expect(PlaylistSpec.rows(plid)).to be_empty
    end
  end
end

# The routes and the imports must not write playlist videos by themselves:
# every write goes through the locked methods of `Database::Playlists`.
# (Runs without a database.)
Spectator.describe "playlist video writers" do
  private WRITERS = {
    "routes/playlists.cr", "routes/api/v1/authenticated.cr", "user/imports.cr",
  }

  private def source(file) : String
    File.read(File.join(__DIR__, "../../../src/invidious", file))
  end

  it "only use the locked methods" do
    WRITERS.each do |file|
      code = source(file)
      expect(code).not_to match(/PlaylistVideos\.(insert|delete|delete_by_playlist)\b/), file
      expect(code).not_to match(/Playlists\.update_video_(added|removed)\b/), file
      expect(code).to match(/Database::Playlists\.(add_video|append_video)\(/), file
    end
  end

  it "add, remove and delete through them on the web and in the API" do
    {"routes/playlists.cr", "routes/api/v1/authenticated.cr"}.each do |file|
      code = source(file)
      expect(code).to match(/Database::Playlists\.add_video\(playlist_video, user\.email, CONFIG\.playlist_length_limit\)/), file
      expect(code).to match(/Database::Playlists\.remove_video\(\w+, user\.email, index\)/), file
      expect(code).to match(/Database::Playlists\.delete\(plid, user\.email\)/), file
    end
  end

  it "have no other writer in the sources" do
    writers = Dir.glob(File.join(__DIR__, "../../../src/invidious/**/*.cr")).select do |path|
      next false if path.ends_with?("/database/playlists.cr")
      File.read(path).matches?(/PlaylistVideos\.(insert|delete|delete_by_playlist)\b|\b(INSERT INTO|DELETE FROM|UPDATE) playlist(s|_videos)\b/)
    end
    expect(writers.map { |path| File.basename(path) }).to be_empty
  end
end
