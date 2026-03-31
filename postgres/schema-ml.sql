-- Run as CNPG superuser (postgres) against database app.
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA IF NOT EXISTS ml;
ALTER SCHEMA ml OWNER TO app;

CREATE TABLE IF NOT EXISTS ml.ml_models (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at timestamptz NOT NULL DEFAULT now(),
    model_name text NOT NULL,
    model_type text,
    model_version text,
    request_id text,
    http_path text,
    http_status integer,
    latency_ms integer,
    request_body jsonb,
    prediction jsonb,
    error text
);

CREATE INDEX IF NOT EXISTS ml_models_model_name_created_at_idx
    ON ml.ml_models (model_name, created_at DESC);

-- Multiple NULLs are allowed; KServe request/response CloudEvents share request_id.
CREATE UNIQUE INDEX IF NOT EXISTS ml_models_request_id_uidx
    ON ml.ml_models (request_id);

ALTER TABLE ml.ml_models OWNER TO app;
GRANT USAGE ON SCHEMA ml TO app;
GRANT ALL ON TABLE ml.ml_models TO app;
