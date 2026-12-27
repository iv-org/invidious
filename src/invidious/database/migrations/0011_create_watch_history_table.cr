module Invidious::Database::Migrations
  class CreateWatchHistoryTable < Migration
    version 11

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        CREATE TABLE IF NOT EXISTS public.watch_history
        (
          email text NOT NULL,
          id text NOT NULL,
          last_played timestamp with time zone NOT NULL DEFAULT now(),
          playback_position integer NOT NULL DEFAULT 0,
          CONSTRAINT watch_history_email_id_key PRIMARY KEY (email, id)
        );
        SQL

      conn.exec <<-SQL
        GRANT ALL ON TABLE public.watch_history TO current_user;
        SQL

      conn.exec <<-SQL
        CREATE INDEX IF NOT EXISTS watch_history_email_last_played_idx
          ON public.watch_history
          USING btree
          (email COLLATE pg_catalog."default", last_played DESC);
        SQL

      conn.exec <<-SQL
        DO $$
        BEGIN
          LOCK TABLE users IN ACCESS EXCLUSIVE MODE;
          IF EXISTS (
            SELECT 1 FROM information_schema.columns
            WHERE table_schema = 'public'
              AND table_name = 'users'
              AND column_name = 'watched'
          ) THEN
            INSERT INTO watch_history (email, id, last_played, playback_position)
            SELECT u.email, w.id,
                   now() - make_interval(secs => (COALESCE(array_length(u.watched, 1), 0) - w.ord)::double precision),
                   0
            FROM users u, LATERAL unnest(u.watched) WITH ORDINALITY AS w(id, ord)
            WHERE u.watched IS NOT NULL
            ON CONFLICT (email, id) DO NOTHING;

            ALTER TABLE users DROP COLUMN watched;
          END IF;
        END $$;
        SQL
    end
  end
end
