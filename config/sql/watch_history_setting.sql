-- Table: public.watch_history_setting

-- The administrators' allow_clear_watch_history setting (see
-- Invidious::WatchHistory::Store): a single row, absent until saved.
-- Additive: it only creates the table when it doesn't exist, and can be
-- applied again at any time (nothing saved is changed).

CREATE TABLE IF NOT EXISTS public.watch_history_setting
(
  id boolean NOT NULL DEFAULT true,
  allow_clear boolean NOT NULL,
  updated_at timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT watch_history_setting_pkey PRIMARY KEY (id),
  CONSTRAINT watch_history_setting_single_row CHECK (id)
);

GRANT ALL ON TABLE public.watch_history_setting TO current_user;
