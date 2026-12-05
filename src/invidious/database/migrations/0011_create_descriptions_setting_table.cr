module Invidious::Database::Migrations
  class CreateDescriptionsSettingTable < Migration
    version 11

    def up(conn : DB::Connection)
      conn.exec <<-SQL
        CREATE TABLE IF NOT EXISTS public.descriptions_setting
        (
          id boolean NOT NULL DEFAULT true,
          enabled boolean NOT NULL,
          updated_at timestamp with time zone NOT NULL DEFAULT now(),
          CONSTRAINT descriptions_setting_pkey PRIMARY KEY (id),
          CONSTRAINT descriptions_setting_single_row CHECK (id)
        );
        SQL

      conn.exec <<-SQL
        GRANT ALL ON TABLE public.descriptions_setting TO current_user;
        SQL
    end
  end
end
