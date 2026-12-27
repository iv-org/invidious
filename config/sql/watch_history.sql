-- Table: public.watch_history

-- DROP TABLE public.watch_history;

CREATE TABLE IF NOT EXISTS public.watch_history
(
  email text NOT NULL,
  id text NOT NULL,
  last_played timestamp with time zone NOT NULL DEFAULT now(),
  playback_position integer NOT NULL DEFAULT 0,
  CONSTRAINT watch_history_email_id_key PRIMARY KEY (email, id),
  CONSTRAINT watch_history_email_fkey FOREIGN KEY (email)
    REFERENCES public.users (email) ON DELETE CASCADE
);

GRANT ALL ON TABLE public.watch_history TO current_user;

-- Index: public.watch_history_email_last_played_idx

-- DROP INDEX public.watch_history_email_last_played_idx;

CREATE INDEX IF NOT EXISTS watch_history_email_last_played_idx
  ON public.watch_history
  USING btree
  (email COLLATE pg_catalog."default", last_played DESC);
