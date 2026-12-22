"""Fixed local acceptance diagnostics; no hosts/files/actions taken from replies."""
from __future__ import annotations

import json
from pathlib import Path

MODEL_SHOW_URL = "http://127.0.0.1:11434/api/show"
META_LIMIT = 262144
PROBE_SSE_LIMIT = 16384
PREFIX_COMPONENTS = ("manifests", "registry.ollama.ai", "library", "qwen3-vl")


class Refused(Exception):
    """Only fixed reasons or allowlisted numeric/header buckets are logged."""


def need(ok, stage) -> None:
    if not ok:
        raise Refused(stage)


def strict_json(raw):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            need(key not in result, "duplicate response field")
            result[key] = value
        return result
    try:
        return json.loads(raw, object_pairs_hook=unique)
    except (ValueError, UnicodeError) as error:
        raise Refused("malformed model response") from error


def classify_header(headers, name, known, default=""):
    found = headers.get(name, default).split(";")[0].lower() if name == "content-type" else headers.get(name, default).lower()
    return found if found in known else "other" if found else "missing"


def response_summary(response) -> str:
    status = response.status_code
    mime = classify_header(
        response.headers, "content-type", {"text/event-stream", "application/json", "application/x-ndjson"},
    )
    encoding = classify_header(
        response.headers, "content-encoding", {"identity", "gzip", "deflate", "br", "zstd"}, "identity",
    )
    code = str(status) if type(status) is int and 100 <= status <= 599 else "invalid"
    return "HTTP=" + code + " mime=" + mime + " encoding=" + encoding


def require_response(response, expected_mime, stage):
    # Strictly preserve the chat gate: 200, expected type and identity only.
    if (response.status_code != 200
            or response.headers.get("content-type", "").split(";")[0].lower() != expected_mime
            or response.headers.get("content-encoding", "identity").lower() != "identity"):
        raise Refused(stage + " " + response_summary(response))


def require_exact_directory(folder: Path, names: set[str], reason: str) -> None:
    need(folder.is_dir() and not folder.is_symlink(), reason)
    need({item.name for item in folder.iterdir()} == names, reason)


def precreate_v2_root(models: Path) -> None:
    # v0.40.22 resolves this root before it can fall back to the pinned legacy
    # manifest. Do it in preparation, never in the read-only inference phase.
    (models / "manifests-v2").mkdir(mode=0o755)


def require_layout(models: Path, expected_blob_digests: set[str]) -> None:
    require_exact_directory(models, {"manifests", "manifests-v2", "blobs"}, "unexpected model store layout")
    require_exact_directory(models / "manifests-v2", set(), "missing or shadowed read-only manifests-v2 root")
    names = {digest.replace(":", "-", 1) for digest in expected_blob_digests}
    blob_dir = models / "blobs"
    require_exact_directory(blob_dir, names, "unexpected blobs or stale split directories")
    for name in names:
        blob = blob_dir / name
        need(blob.is_file() and not blob.is_symlink(), "unexpected blob file type")

    parent = models
    for child, only_child in zip(PREFIX_COMPONENTS, (*PREFIX_COMPONENTS[1:], "2b")):
        parent = parent / child
        require_exact_directory(parent, {only_child}, "unexpected legacy model namespace or alias")
    tag = parent / "2b"
    need(tag.is_file() and not tag.is_symlink(), "wrong legacy local model manifest type")


async def verify_local_capabilities(client, model: str) -> None:
    # The official Show endpoint inspects installed local metadata, not an
    # inference request. The image request has not been built or submitted.
    need(model == "qwen3-vl:2b", "unexpected local model name")
    async with client.stream("POST", MODEL_SHOW_URL, json={"model": model, "verbose": False}) as response:
        require_response(response, "application/json", "show-refused")
        body = bytearray()
        async for chunk in response.aiter_bytes():
            need(len(body) + len(chunk) <= META_LIMIT, "show-metadata exceeds budget")
            body.extend(chunk)
    report = strict_json(body)
    need(isinstance(report, dict), "invalid show metadata shape")
    need(not report.get("remote_model") and not report.get("remote_host"), "remote model metadata refused")
    caps = report.get("capabilities")
    need(isinstance(caps, list) and 0 < len(caps) <= 32 and all(isinstance(cap, str) for cap in caps),
         "no valid declared local capabilities")
    need({"vision", "completion"} <= set(caps), "local model lacks declared vision or completion")


# Fixed Ollama v0.40.22 OpenAI adapter summary schema. No CLI/model actions.
TIMING_KEYS = {
    "prompt_n", "prompt_ms", "prompt_per_token_ms", "prompt_per_second",
    "predicted_n", "predicted_ms", "predicted_per_token_ms", "predicted_per_second",
}


def require_usage_summary(event):
    usage = event.get("usage")
    required = {"prompt_tokens", "completion_tokens", "total_tokens"}
    need(isinstance(usage, dict) and required <= set(usage)
         and set(usage) <= required | {"prompt_tokens_details"}, "unexpected usage fields")
    need(all(type(usage[key]) is int and 0 <= usage[key] <= 1_000_000 for key in required)
         and usage["total_tokens"] == usage["prompt_tokens"] + usage["completion_tokens"],
         "invalid usage counters")
    if "prompt_tokens_details" in usage:
        details = usage["prompt_tokens_details"]
        need(isinstance(details, dict) and set(details) == {"cached_tokens"}
             and type(details["cached_tokens"]) is int
             and 0 <= details["cached_tokens"] <= usage["prompt_tokens"], "invalid token cache counter")
    if "timings" in event:
        timings = event["timings"]
        need(isinstance(timings, dict) and set(timings) == TIMING_KEYS, "unexpected timing fields")
        # A finite bounded test rejects NaN/inf without accepting bool as an int.
        need(all(type(num) in (int, float) and 0 <= num <= 1_000_000_000 for num in timings.values()),
             "invalid timing counters")
        need(type(timings["prompt_n"]) is type(timings["predicted_n"]) is int
             and timings["prompt_n"] == usage["prompt_tokens"]
             and timings["predicted_n"] == usage["completion_tokens"], "wrong timing counters")


def verify_ollama_sse(raw, local_model):
    need(len(raw) <= PROBE_SSE_LIMIT, "response exceeded its byte budget")
    events = raw.replace(b"\r\n", b"\n").split(b"\n\n")
    body = events[:-2]
    need(len(events) >= 5 and events[-2:] == [b"data: [DONE]", b""], "missing final SSE termination")
    stopped = False
    summarized = False
    saw_text = False
    for index, part in enumerate(body):
        need(part.startswith(b"data: ") and b"\n" not in part and part != b"data: [DONE]",
             "unexpected SSE framing")
        value = strict_json(part[6:])
        allowed = {"id", "object", "created", "model", "choices", "system_fingerprint"}
        if stopped:
            allowed |= {"usage", "timings"}
        need(isinstance(value, dict) and set(value) <= allowed and value.get("model") == local_model,
             "unexpected response or model identity")
        choices = value.get("choices")
        if stopped:
            need(not summarized and choices == [] and index == len(body) - 1,
                 "unexpected data or repeated summary after stop")
            require_usage_summary(value)
            summarized = True
            continue
        need(isinstance(choices, list) and len(choices) == 1, "unexpected stream choices")
        choice = choices[0]
        need(isinstance(choice, dict) and set(choice) <= {"index", "delta", "finish_reason", "logprobs"}
             and type(choice.get("index")) is int and choice["index"] == 0
             and choice.get("logprobs") is None, "unexpected choice")
        delta = choice.get("delta")
        need(isinstance(delta, dict) and set(delta) <= {"role", "content"}
             and delta.get("role") in (None, "assistant") and isinstance(delta.get("content", ""), str),
             "tools, mixed fields or reasoning are disallowed")
        reason = choice.get("finish_reason")
        need(reason in (None, "stop"), "truncated or nontext result")
        if reason == "stop":
            need(not delta, "stop choice must carry an empty delta")
            stopped = True
        else:
            saw_text = saw_text or bool(delta.get("content", ""))
    need(stopped and saw_text and summarized, "no complete text and usage summary")
