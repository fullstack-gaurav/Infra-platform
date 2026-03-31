"""HTTP ingest for Kong http-log and KServe CloudEvents → ml.ml_models."""

from __future__ import annotations

import os
from contextlib import asynccontextmanager
from typing import Any

import psycopg
from fastapi import FastAPI, Query, Request, Response
from psycopg.types.json import Jsonb

from parse import parse_kong_log, parse_kserve_event, query_from_url

PGHOST = os.environ.get("PGHOST", "postgres-rw.postgres.svc.cluster.local")
PGPORT = os.environ.get("PGPORT", "5432")
PGUSER = os.environ.get("PGUSER", "app")
PGPASSWORD = os.environ.get("PGPASSWORD", "")
PGDATABASE = os.environ.get("PGDATABASE", "app")

INSERT_SQL = """
INSERT INTO ml.ml_models (
    model_name, model_type, model_version, request_id,
    http_path, http_status, latency_ms, request_body, prediction, error
) VALUES (
    %(model_name)s, %(model_type)s, %(model_version)s, %(request_id)s,
    %(http_path)s, %(http_status)s, %(latency_ms)s, %(request_body)s, %(prediction)s, %(error)s
)
"""

UPSERT_SQL = """
INSERT INTO ml.ml_models (
    model_name, model_type, model_version, request_id,
    http_path, http_status, latency_ms, request_body, prediction, error
) VALUES (
    %(model_name)s, %(model_type)s, %(model_version)s, %(request_id)s,
    %(http_path)s, %(http_status)s, %(latency_ms)s, %(request_body)s, %(prediction)s, %(error)s
)
ON CONFLICT (request_id)
DO UPDATE SET
    model_type = COALESCE(EXCLUDED.model_type, ml.ml_models.model_type),
    model_version = COALESCE(EXCLUDED.model_version, ml.ml_models.model_version),
    http_path = COALESCE(EXCLUDED.http_path, ml.ml_models.http_path),
    http_status = COALESCE(EXCLUDED.http_status, ml.ml_models.http_status),
    latency_ms = COALESCE(EXCLUDED.latency_ms, ml.ml_models.latency_ms),
    request_body = COALESCE(EXCLUDED.request_body, ml.ml_models.request_body),
    prediction = COALESCE(EXCLUDED.prediction, ml.ml_models.prediction),
    error = COALESCE(EXCLUDED.error, ml.ml_models.error)
"""


def _connect() -> psycopg.Connection:
    return psycopg.connect(
        host=PGHOST,
        port=PGPORT,
        user=PGUSER,
        password=PGPASSWORD,
        dbname=PGDATABASE,
        connect_timeout=5,
    )


def _bind(row: dict[str, Any]) -> dict[str, Any]:
    bound = dict(row)
    for key in ("request_body", "prediction"):
        value = bound.get(key)
        bound[key] = Jsonb(value) if value is not None else None
    return bound


def write_row(row: dict[str, Any]) -> None:
    sql = UPSERT_SQL if row.get("request_id") else INSERT_SQL
    with _connect() as conn:
        conn.execute(sql, _bind(row))
        conn.commit()


@asynccontextmanager
async def lifespan(_app: FastAPI):
    yield


app = FastAPI(title="prediction-logger", lifespan=lifespan)


@app.get("/health")
def health() -> dict[str, str]:
    return {"status": "ok"}


@app.post("/v1/kong")
async def kong_log(request: Request) -> Response:
    payload = await request.json()
    row = parse_kong_log(payload if isinstance(payload, dict) else {})
    if row is None:
        return Response(status_code=204)
    write_row(row)
    return Response(status_code=204)


async def _handle_kserve(request: Request, model_name: str | None, model_type: str | None) -> Response:
    body = await request.body()
    headers = {k: v for k, v in request.headers.items()}
    query = dict(request.query_params)
    if model_name:
        query["model_name"] = model_name
    if model_type:
        query["model_type"] = model_type
    query.update(query_from_url(str(request.url)))
    row = parse_kserve_event(headers, body, query)
    if row is None:
        return Response(status_code=204)
    write_row(row)
    return Response(status_code=204)


@app.post("/v1/kserve")
async def kserve_log(
    request: Request,
    model_name: str | None = Query(default=None),
    model_type: str | None = Query(default=None),
) -> Response:
    return await _handle_kserve(request, model_name, model_type)


@app.post("/")
async def kserve_root(
    request: Request,
    model_name: str | None = Query(default=None),
    model_type: str | None = Query(default=None),
) -> Response:
    return await _handle_kserve(request, model_name, model_type)
