"""Parse Kong http-log and KServe CloudEvent payloads into ml.ml_models rows."""

from __future__ import annotations

import json
from typing import Any
from urllib.parse import parse_qs, urlparse


SKIP_PATH_MARKERS = ("/health", "/metrics", "/ready", "/live")
KSERVE_REQUEST = "org.kubeflow.serving.inference.request"
KSERVE_RESPONSE = "org.kubeflow.serving.inference.response"


def as_jsonb(value: Any) -> dict | list | None:
    if value is None or value == "":
        return None
    if isinstance(value, (dict, list)):
        return value
    if isinstance(value, (bytes, bytearray)):
        value = value.decode("utf-8", errors="replace")
    if isinstance(value, str):
        try:
            parsed = json.loads(value)
        except json.JSONDecodeError:
            return {"raw": value}
        if isinstance(parsed, (dict, list)):
            return parsed
        return {"value": parsed}
    return {"raw": str(value)}


def _header(headers: dict[str, str], name: str) -> str:
    lower = {str(k).lower(): str(v) for k, v in headers.items()}
    return lower.get(name.lower(), "")


def should_skip_path(path: str) -> bool:
    lowered = (path or "").lower()
    return any(marker in lowered for marker in SKIP_PATH_MARKERS)


def parse_kong_log(payload: dict[str, Any]) -> dict[str, Any] | None:
    request = payload.get("request") or {}
    response = payload.get("response") or {}
    method = str(request.get("method") or payload.get("http_method") or "").upper()
    path = str(request.get("uri") or request.get("url") or payload.get("http_path") or "")
    if method and method != "POST":
        return None
    if should_skip_path(path):
        return None

    latencies = payload.get("latencies") or {}
    latency = latencies.get("request")
    headers = request.get("headers") or {}
    request_id = (
        payload.get("request_id")
        or _header(headers, "x-kong-request-id")
        or _header(headers, "x-request-id")
    )
    status = response.get("status") or payload.get("http_status")
    return {
        "model_name": payload.get("model_name") or "unknown",
        "model_type": payload.get("model_type"),
        "model_version": payload.get("model_version"),
        "request_id": request_id or None,
        "http_path": path or None,
        "http_status": int(status) if status is not None else None,
        "latency_ms": int(latency) if latency is not None else None,
        "request_body": as_jsonb(payload.get("request_body") or request.get("body")),
        "prediction": as_jsonb(payload.get("response_body") or response.get("body")),
        "error": None,
    }


def parse_kserve_event(
    headers: dict[str, str],
    body: bytes,
    query: dict[str, str],
) -> dict[str, Any] | None:
    content_type = _header(headers, "content-type")
    ce_type = _header(headers, "ce-type")
    ce_id = _header(headers, "ce-id")
    inference_id = (
        _header(headers, "ce-inferenceid")
        or _header(headers, "inferenceid")
        or query.get("inference_id")
        or ce_id
    )
    data: Any = None

    raw = body.decode("utf-8", errors="replace").strip() if body else ""
    envelope: dict[str, Any] | None = None
    if raw.startswith("{") and (
        "cloudevents+json" in content_type or '"specversion"' in raw or '"spec_version"' in raw
    ):
        try:
            parsed = json.loads(raw)
        except json.JSONDecodeError:
            parsed = None
        if isinstance(parsed, dict) and (parsed.get("specversion") or parsed.get("type")):
            envelope = parsed
            ce_type = str(envelope.get("type") or ce_type)
            ce_id = str(envelope.get("id") or ce_id)
            inference_id = str(
                (envelope.get("extensions") or {}).get("inferenceid")
                or envelope.get("inferenceid")
                or inference_id
                or ce_id
            )
            data = envelope.get("data")
    if data is None:
        data = as_jsonb(raw) if raw else None

    model_name = query.get("model_name") or "unknown"
    model_type = query.get("model_type") or None
    source = _header(headers, "ce-source")
    if envelope:
        source = str(envelope.get("source") or source)

    row: dict[str, Any] = {
        "model_name": model_name,
        "model_type": model_type,
        "model_version": query.get("model_version") or source or None,
        "request_id": inference_id or None,
        "http_path": query.get("http_path") or source or None,
        "http_status": None,
        "latency_ms": None,
        "request_body": None,
        "prediction": None,
        "error": None,
    }
    if KSERVE_RESPONSE in ce_type:
        row["prediction"] = as_jsonb(data)
    else:
        row["request_body"] = as_jsonb(data)
        if ce_type and KSERVE_REQUEST not in ce_type and row["request_body"] is None:
            row["prediction"] = as_jsonb(data)
    return row


def query_from_url(url: str) -> dict[str, str]:
    parsed = urlparse(url)
    out: dict[str, str] = {}
    for key, values in parse_qs(parsed.query).items():
        if values:
            out[key] = values[0]
    return out
