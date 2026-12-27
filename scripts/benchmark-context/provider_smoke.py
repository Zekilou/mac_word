#!/usr/bin/env python3
"""Small, opt-in provider-only smoke. It is not the Swift/WIC generation pipeline."""
from __future__ import annotations
import argparse
import json
import platform
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path
from evaluate import load_corpus, ROOT

BASE = "http://127.0.0.1:11434"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise urllib.error.HTTPError(req.full_url, code, "redirect refused", headers, fp)


# Never use user proxies/credentials or a supplied remote host.
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())


def local_get(path):
    with OPENER.open(BASE + path, timeout=3) as response:
        return json.load(response)


def require_idle(previous_model=None):
    # Ollama keep_alive=0 unload is asynchronous. Wait at most 8s for the model
    # from our immediately preceding case; never stop it or another task's model.
    deadline = time.monotonic() + 8
    while True:
        models = local_get("/api/ps").get("models", [])
        if not models:
            return
        names = [m.get("name", m.get("model")) for m in models]
        if previous_model is None or any(n != previous_model for n in names) or time.monotonic() >= deadline:
            raise RuntimeError("Ollama already has loaded models; refusing to compete with other work.")
        time.sleep(0.25)


def request_prompt(group, mode):
    terms = "\n".join(f"- {t['surface']}: {t['sense']}" for t in group["targets"])
    constraints = (f"Write clear, natural intermediate English, at most {group['max_words']} words. "
                   "Use the target words in the indicated sense naturally; do not force unnatural usage. "
                   "Return only the finished English passage.\nTarget words:\n" + terms)
    if mode == "generate":
        return f"Write a short English passage about this topic: {group['topic']}\n{constraints}"
    return ("Rewrite the source passage without changing its facts, numbers, negations, dates, or sequence. "
            "Do not add unsupported claims.\n" + constraints + "\nSource:\n" + group["source_text"])


def one_case(group, mode, model, context, limit, temperature, thinking):
    prompt = request_prompt(group, mode)
    request = urllib.request.Request(
        BASE + "/api/chat", method="POST", headers={"Content-Type": "application/json"},
        data=json.dumps({"model": model, "messages": [{"role": "user", "content": prompt}],
                         "stream": True, "think": thinking, "keep_alive": 0,
                         "options": {"num_ctx": context, "num_predict": limit,
                                     "temperature": temperature}}).encode())
    chunks = []
    start = time.perf_counter()
    first = None
    terminal, error_kind, final = "failed", "missing_terminal", {}
    try:
        with OPENER.open(request, timeout=120) as response:
            for line in response:
                item = json.loads(line)
                if item.get("error"):
                    error_kind = "provider_error"
                    break
                text = item.get("message", {}).get("content", "")
                if text:
                    if first is None and text.strip():
                        first = (time.perf_counter() - start) * 1000
                    chunks.append(text)
                if item.get("done"):
                    final = item
                    reason = item.get("done_reason")
                    if reason == "stop" and "".join(chunks).strip():
                        terminal, error_kind = "completed", None
                    else:
                        error_kind = "incomplete_" + str(reason or "unknown")
                    break
    except urllib.error.HTTPError as e:
        error_kind = "http_" + str(e.code)
    except (urllib.error.URLError, TimeoutError, ConnectionError):
        error_kind = "connection_or_timeout"
    except (ValueError, OSError):
        error_kind = "decode_or_io_error"
    elapsed = (time.perf_counter() - start) * 1000
    observed = {k: final[k] for k in ("prompt_eval_count", "eval_count", "prompt_eval_duration",
                                    "eval_duration", "total_duration", "load_duration")
                if isinstance(final.get(k), int)}
    return {"terminal": terminal, "errorKind": error_kind,
            "body": "".join(chunks) if terminal == "completed" else None,
            "strategy": None, "spans": [], "skipped": [], "elapsedMs": elapsed,
            "firstVisibleMs": first, "processHighWaterRSSBytes": None,
            "engineTokenObservations": observed or None,
            "calls": [{"kind": "ollama-direct", "promptCharacters": len(prompt),
                       "requestedOutputTokens": limit, "elapsedMs": elapsed,
                       "succeeded": terminal == "completed"}]}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--run-local-smoke", action="store_true", required=True)
    p.add_argument("--model", required=True, help="Exact installed Ollama tag; no pulling")
    p.add_argument("--revision", required=True, help="Exact git revision containing the benchmark")
    p.add_argument("--cases", required=True, help="Comma-separated case IDs; at most 4 for direct smoke")
    p.add_argument("--corpus", type=Path, default=ROOT / "corpus-v1.json")
    p.add_argument("--output", type=Path, required=True)
    p.add_argument("--context", type=int, default=2048)
    p.add_argument("--output-tokens", type=int, default=400)
    p.add_argument("--temperature", type=float, default=.2)
    p.add_argument("--thinking", action="store_true")
    a = p.parse_args()
    import re
    if not re.fullmatch(r"[a-fA-F0-9]{40}", a.revision):
        raise ValueError("exact 40-character commit SHA required")
    if not (1024 <= a.context <= 8192 and 128 <= a.output_tokens <= 1024
            and a.output_tokens <= a.context * .75 and 0 <= a.temperature <= 1.5):
        raise ValueError("invalid bounded smoke budget")
    _, cases, digest = load_corpus(a.corpus)
    ids = a.cases.split(",")
    if not 1 <= len(ids) <= 4 or len(set(ids)) != len(ids) or any(c not in cases for c in ids):
        raise ValueError("select 1–4 distinct known fixture cases")
    catalog = local_get("/api/tags").get("models", [])
    model = next((m for m in catalog if m.get("name") == a.model), None)
    if not model or not model.get("digest"):
        raise RuntimeError("Exact model is not installed. Refusing to start service or pull a model.")
    require_idle()
    run_id = uuid.uuid4().hex
    header = {"type": "run", "schemaVersion": 1, "runID": run_id, "revision": a.revision,
              "profile": "direct-single-prompt", "pipeline": "provider-direct-smoke", "engine": "ollama",
              "model": a.model, "modelDigest": model["digest"], "corpusSHA256": digest,
              "pipelineContextWindow": None, "engineContextWindow": a.context,
              "engineContextWindowInterpretation": "requested, not independently verified",
              "maxOutputTokens": a.output_tokens, "temperature": a.temperature,
              "verification": None, "thinking": a.thinking, "threads": None, "repeats": 1,
              "caseIDs": ids, "os": platform.platform(), "embeddingProvider": "none"}
    with a.output.open("x", encoding="utf-8") as out:
        out.write(json.dumps(header, ensure_ascii=False) + "\n")
        out.flush()
        for index, case_id in enumerate(ids):
            # keep_alive=0 releases only our own request after completion; if another
            # process has loaded a model, don't try to clear or stop it.
            require_idle(a.model if index else None)
            group, mode = cases[case_id]
            result = one_case(group, mode, a.model, a.context, a.output_tokens, a.temperature, a.thinking)
            result.update(type="case", runID=run_id, caseID=case_id, repeatIndex=0)
            out.write(json.dumps(result, ensure_ascii=False) + "\n")
            out.flush()
            print(case_id, result["terminal"], round(result["elapsedMs"]))
            # Avoid aggressive retries after an unavailable/blocked local request.
            if result["terminal"] != "completed":
                break


if __name__ == "__main__":
    main()
