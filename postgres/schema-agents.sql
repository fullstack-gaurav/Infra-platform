-- Run as CNPG superuser (postgres) against database app.
-- State for platform agents (agents-platform): async tasks, RCA reports,
-- long-term memory (pgvector), and evaluation results.
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS vector;

CREATE SCHEMA IF NOT EXISTS agents;
ALTER SCHEMA agents OWNER TO app;

CREATE TABLE IF NOT EXISTS agents.tasks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    agent text NOT NULL,
    app text NOT NULL,
    status text NOT NULL,
    input jsonb NOT NULL DEFAULT '{}'::jsonb,
    output jsonb,
    error text,
    trace_id text
);

CREATE INDEX IF NOT EXISTS agents_tasks_agent_created_at_idx
    ON agents.tasks (agent, created_at DESC);

CREATE TABLE IF NOT EXISTS agents.rca_reports (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    task_id uuid REFERENCES agents.tasks (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    trigger text NOT NULL,
    namespace text NOT NULL,
    service text,
    window_start timestamptz NOT NULL,
    window_end timestamptz NOT NULL,
    summary text,
    root_cause text,
    confidence real,
    report jsonb NOT NULL DEFAULT '{}'::jsonb,
    feedback text CHECK (feedback IN ('correct', 'partially_correct', 'incorrect')),
    feedback_note text,
    feedback_at timestamptz
);

CREATE INDEX IF NOT EXISTS agents_rca_reports_namespace_created_at_idx
    ON agents.rca_reports (namespace, created_at DESC);

-- 768 dims: bge-base (in-house) or text-embedding-3-small with dimensions=768.
CREATE TABLE IF NOT EXISTS agents.memory (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at timestamptz NOT NULL DEFAULT now(),
    app text NOT NULL,
    kind text NOT NULL,
    content text NOT NULL,
    metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    embedding vector(768) NOT NULL
);

CREATE INDEX IF NOT EXISTS agents_memory_app_kind_idx
    ON agents.memory (app, kind);

CREATE INDEX IF NOT EXISTS agents_memory_embedding_hnsw_idx
    ON agents.memory USING hnsw (embedding vector_cosine_ops);

CREATE TABLE IF NOT EXISTS agents.evals (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at timestamptz NOT NULL DEFAULT now(),
    suite text NOT NULL,
    subject_id text,
    app text,
    score real,
    verdict text,
    details jsonb NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS agents_evals_suite_created_at_idx
    ON agents.evals (suite, created_at DESC);

ALTER TABLE agents.tasks OWNER TO app;
ALTER TABLE agents.rca_reports OWNER TO app;
ALTER TABLE agents.memory OWNER TO app;
ALTER TABLE agents.evals OWNER TO app;
GRANT USAGE ON SCHEMA agents TO app;
GRANT ALL ON ALL TABLES IN SCHEMA agents TO app;
