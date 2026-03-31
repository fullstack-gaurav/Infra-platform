-- Run as CNPG superuser (postgres) against database app.
-- llm.requests: one row per LLM call through the LLM router (metadata only;
-- prompts/completions are not stored). litellm: LiteLLM proxy tables
-- (virtual keys, budgets, spend) created by the router on startup.
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA IF NOT EXISTS llm;
ALTER SCHEMA llm OWNER TO app;

CREATE SCHEMA IF NOT EXISTS litellm;
ALTER SCHEMA litellm OWNER TO app;

CREATE TABLE IF NOT EXISTS llm.requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at timestamptz NOT NULL DEFAULT now(),
    request_id text,
    app text NOT NULL,
    task text,
    data_class text,
    route text,
    route_reason text,
    model_group text,
    provider text,
    model text,
    prompt_tokens integer,
    completion_tokens integer,
    cost_usd numeric(14, 8),
    latency_ms integer,
    status text NOT NULL,
    error text,
    trace_id text
);

CREATE INDEX IF NOT EXISTS llm_requests_app_created_at_idx
    ON llm.requests (app, created_at DESC);

CREATE INDEX IF NOT EXISTS llm_requests_created_at_idx
    ON llm.requests (created_at DESC);

ALTER TABLE llm.requests OWNER TO app;
GRANT USAGE ON SCHEMA llm TO app;
GRANT ALL ON TABLE llm.requests TO app;
