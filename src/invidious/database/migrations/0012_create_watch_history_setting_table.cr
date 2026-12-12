module Invidious::Database::Migrations
  class CreateWatchHistorySettingTable < Migration
    version 12

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        CREATE TABLE IF NOT EXISTS public.watch_history_setting
        (
          id boolean NOT NULL DEFAULT true,
          allow_clear boolean NOT NULL,
          updated_at timestamp with time zone NOT NULL DEFAULT now(),
          CONSTRAINT watch_history_setting_pkey PRIMARY KEY (id),
          CONSTRAINT watch_history_setting_single_row CHECK (id)
        );
        SQL

      conn.exec <<-SQL
        GRANT ALL ON TABLE public.watch_history_setting TO current_user;
        SQL
    end
  end
end
