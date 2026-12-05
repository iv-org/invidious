-- Table: public.descriptions_setting

-- The administrators' descriptions_enabled setting (see
-- Invidious::Descriptions::Store): a single row, absent until saved.

-- DROP TABLE public.descriptions_setting;

CREATE TABLE IF NOT EXISTS public.descriptions_setting
(
  id boolean NOT NULL DEFAULT true,
  enabled boolean NOT NULL,
  updated_at timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT descriptions_setting_pkey PRIMARY KEY (id),
  CONSTRAINT descriptions_setting_single_row CHECK (id)
);

GRANT ALL ON TABLE public.descriptions_setting TO current_user;
