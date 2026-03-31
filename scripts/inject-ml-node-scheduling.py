#!/usr/bin/env python3
"""Pin workload pod templates to the ML worker (orate.ai/workload=ml).

Reads JSON (List or single object) or multi-doc YAML from stdin and writes the
same format back.
"""
import json
import sys

NODE_SELECTOR = {"orate.ai/workload": "ml"}
TOLERATION = {
    "key": "orate.ai/workload",
    "operator": "Equal",
    "value": "ml",
    "effect": "NoSchedule",
}


def pin(spec):
    merged = dict(spec.get("nodeSelector") or {})
    merged.update(NODE_SELECTOR)
    spec["nodeSelector"] = merged
    tols = list(spec.get("tolerations") or [])
    if not any(
        t.get("key") == TOLERATION["key"] and t.get("value") == TOLERATION["value"]
        for t in tols
        if isinstance(t, dict)
    ):
        tols.append(dict(TOLERATION))
    spec["tolerations"] = tols


def pin_argo_workflow_defaults(obj):
    """KFP 2.17 uses split ConfigMap keys, not data.config (Argo v3 style)."""
    import yaml

    if obj.get("kind") != "ConfigMap":
        return obj
    if (obj.get("metadata") or {}).get("name") != "workflow-controller-configmap":
        return obj
    data = obj.setdefault("data", {})
    data.pop("config", None)
    raw = data.get("workflowDefaults") or ""
    defaults = yaml.safe_load(raw) if str(raw).strip() else {}
    if not isinstance(defaults, dict):
        defaults = {}
    spec = defaults.setdefault("spec", {})
    pin(spec)
    data["workflowDefaults"] = yaml.safe_dump(defaults, sort_keys=False)
    return obj


def handle(obj):
    if not isinstance(obj, dict):
        return obj
    kind = obj.get("kind")
    if kind in ("Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job"):
        pin(obj.setdefault("spec", {}).setdefault("template", {}).setdefault("spec", {}))
    elif kind == "CronJob":
        pin(
            obj.setdefault("spec", {})
            .setdefault("jobTemplate", {})
            .setdefault("spec", {})
            .setdefault("template", {})
            .setdefault("spec", {})
        )
    elif kind == "Pod":
        pin(obj.setdefault("spec", {}))
    elif kind == "ConfigMap":
        pin_argo_workflow_defaults(obj)
    return obj


def emit_json(doc):
    if doc.get("kind") == "List":
        doc["items"] = [handle(item) for item in (doc.get("items") or [])]
        json.dump(doc, sys.stdout)
    else:
        json.dump(handle(doc), sys.stdout)


def emit_yaml(raw):
    import yaml

    docs = list(yaml.safe_load_all(raw))
    pinned = [handle(doc) for doc in docs if doc]
    yaml.safe_dump_all(pinned, sys.stdout, default_flow_style=False, sort_keys=False)


def main():
    raw = sys.stdin.read()
    stripped = raw.lstrip()
    if stripped.startswith("{") or stripped.startswith("["):
        emit_json(json.loads(raw))
        return
    emit_yaml(raw)


if __name__ == "__main__":
    main()
