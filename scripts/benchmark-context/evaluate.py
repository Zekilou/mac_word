#!/usr/bin/env python3
"""Offline scorer for the fixed WIC corpus. Standard library; never calls a model."""
from __future__ import annotations
import argparse
import collections
import hashlib
import json
import math
import random
import re
import statistics
import unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parent
WORD = re.compile(r"[A-Za-z]+(?:['’\-][A-Za-z]+)*")
BOUNDARY = r"\w'’\-"


def load_corpus(path: Path):
    raw = path.read_bytes()
    corpus = json.loads(raw)
    assert corpus["schema_version"] == 1
    groups = corpus["groups"]
    assert len(groups) == 12 and len({g["id"] for g in groups}) == 12
    assert collections.Counter(g["category"] for g in groups) == collections.Counter(
        {"common": 3, "rare": 3, "polysemous": 3, "multiword": 3})
    seen = set()
    for g in groups:
        assert len(g["targets"]) == 3 and len(g["required_facts"]) >= 4
        assert len(set(g["required_facts"])) == len(g["required_facts"])
        assert g["topic"] and g["source_text"] and 0 < g["max_words"]
        for t in g["targets"]:
            assert t["id"] not in seen and t["surface"] in t["forms"] and t["sense"]
            assert len(set(t["forms"])) == len(t["forms"])
            seen.add(t["id"])
    cases = {f"{g['id']}/{mode}": (g, mode) for g in groups for mode in ("generate", "rewrite")}
    supplemental = corpus["supplemental"]
    assert len(supplemental) == 1 and len(supplemental[0]["source_text"].split()) > 400
    for g in supplemental:
        assert g["category"] == "context-stress" and len(g["targets"]) == 3
        for t in g["targets"]:
            assert t["id"] not in seen and t["surface"] in t["forms"] and t["sense"]
            seen.add(t["id"])
        cases[f"{g['id']}/rewrite"] = g, "rewrite"
    return corpus, cases, hashlib.sha256(raw).hexdigest()


def canonical(text):
    return " ".join(unicodedata.normalize("NFC", text).casefold().split())


def target_ranges(body, forms):
    # Approve only explicitly enumerated inflections/phrase forms, never arbitrary suffix matches.
    alternatives = sorted(forms, key=len, reverse=True)
    atoms = [r"\s+".join(re.escape(piece) for piece in f.split()) for f in alternatives]
    pattern = re.compile(rf"(?<![{BOUNDARY}])(?:{'|'.join(atoms)})(?![{BOUNDARY}])", re.IGNORECASE)
    return [(m.start(), m.end()) for m in pattern.finditer(body)]


def load_frequencies(path):
    if not path:
        return None, None
    raw = Path(path).read_bytes()
    doc = json.loads(raw)
    bands = {}
    for f in doc["families"]:
        for member in f["members"]:
            key = canonical(member)
            bands[key] = min(bands.get(key, 99), f["band"])
    return bands, {"source": doc.get("source"), "sha256": hashlib.sha256(raw).hexdigest()}


def read_jsonl(path):
    rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]
    if not rows:
        raise ValueError("empty JSONL: " + str(path))
    return rows


def load_run(path, cases, corpus_hash):
    rows = read_jsonl(Path(path))
    header = rows[0]
    if header.get("type") != "run" or header.get("schemaVersion") != 1:
        raise ValueError("invalid run header: " + str(path))
    if header.get("corpusSHA256") != corpus_hash:
        raise ValueError("corpus SHA-256 mismatch: " + str(path))
    if header.get("pipeline") not in ("wic-native-pipeline", "provider-direct-smoke"):
        raise ValueError("unknown pipeline; do not conflate direct and native runs")
    n = header.get("repeats")
    selection = header.get("caseIDs")
    if not isinstance(n, int) or not 1 <= n <= 5 or not isinstance(selection, list) or not selection \
            or len(set(selection)) != len(selection) or any(c not in cases for c in selection):
        raise ValueError("invalid run selection")
    expected = {(case, repeat) for case in selection for repeat in range(n)}
    indexed = {}
    for r in rows[1:]:
        key = (r.get("caseID"), r.get("repeatIndex"))
        if r.get("type") != "case" or r.get("runID") != header.get("runID") or key not in expected \
                or key in indexed:
            raise ValueError(f"unexpected or duplicated case: {key}")
        if r.get("terminal") not in ("completed", "failed", "cancelled"):
            raise ValueError(f"invalid terminal: {key}")
        if r["terminal"] == "completed" and not isinstance(r.get("body"), str):
            raise ValueError(f"successful case has no body: {key}")
        if r["terminal"] == "completed" and not r["body"].strip():
            raise ValueError(f"successful case has empty body: {key}")
        for field in ("elapsedMs", "firstVisibleMs", "processHighWaterRSSBytes"):
            value = r.get(field)
            if value is not None and (not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0):
                raise ValueError(f"invalid measurement {field}: {key}")
        indexed[key] = r
    return header, indexed, sorted(expected - set(indexed))


def evaluate_case(row, group, mode, pipeline, frequencies=None):
    body = row["body"]
    targets = {t["id"]: t for t in group["targets"]}
    matches = {key: target_ranges(body, t["forms"]) for key, t in targets.items()}
    surface_hits = sorted(key for key, ranges in matches.items() if ranges)
    mapped_hits, invalid, used = set(), 0, set()
    if pipeline == "wic-native-pipeline":
        # Swift validates grapheme-index bounds and serializes the actual fragment. Do not
        # slice Swift Character offsets as Python code-point offsets for Unicode strings.
        for span in row.get("spans", []):
            if not span.get("isTarget"):
                continue
            key = span.get("targetID")
            start, end = span.get("start"), span.get("end")
            actual = span.get("actualSurface")
            marker = (key, start, end)
            if marker in used:
                continue
            used.add(marker)
            if key not in targets or span.get("rangeValid") is not True or span.get("boundaryValid") is not True \
                    or not isinstance(start, int) or not isinstance(end, int) or not 0 <= start < end or not isinstance(actual, str) \
                    or canonical(actual) != canonical(span.get("declaredSurface", "")) \
                    or canonical(actual) not in {canonical(f) for f in targets[key]["forms"]} \
                    or not target_ranges(body, [actual]):
                invalid += 1
                continue
            mapped_hits.add(key)
    word_matches = list(WORD.finditer(body))
    words = [m.group().lower() for m in word_matches]
    sentences = [s for s in re.split(r"[.!?]+", body) if WORD.search(s)]
    all_ranges = [p for ranges in matches.values() for p in ranges]
    # Exclude the target phrases' own tokens before estimating the surrounding vocabulary.
    non_target_words = [m.group().lower() for m in word_matches if not any(
        a < m.end() and b > m.start() for a, b in all_ranges)]
    difficulty = {"word_count": len(words), "sentence_count_proxy": len(sentences),
                  "words_per_sentence_proxy": round(len(words) / max(1, len(sentences)), 2),
                  "non_target_word_count": len(non_target_words),
                  "non_target_long_word_fraction": round(sum(len(w) >= 9 for w in non_target_words)
                                                          / max(1, len(non_target_words)), 4)}
    if frequencies is not None:
        known = [frequencies.get(canonical(w)) for w in non_target_words]
        difficulty.update(non_target_high_frequency_count=sum(b is not None and b <= 3 for b in known),
                          non_target_out_of_list_count=sum(b is None for b in known))
    calls = row.get("calls") or []
    return {"requested": len(targets), "surface_hits": surface_hits,
            "mapped_hits": sorted(mapped_hits) if pipeline == "wic-native-pipeline" else None,
            "invalid_mapped_spans": invalid if pipeline == "wic-native-pipeline" else None,
            "difficulty_proxies": difficulty, "llm_calls_observed": len(calls),
            "failed_llm_calls": sum(not c.get("succeeded") for c in calls),
            "max_prompt_characters": max((c.get("promptCharacters", 0) for c in calls), default=None),
            "max_requested_output_tokens": max((c.get("requestedOutputTokens", 0) for c in calls), default=None),
            "elapsed_ms": row.get("elapsedMs"), "first_visible_ms": row.get("firstVisibleMs"),
            "process_high_water_rss_bytes": row.get("processHighWaterRSSBytes"),
            "engine_token_observations": row.get("engineTokenObservations"),
            "human_quality": None}


def distribution(values):
    values = sorted(v for v in values if v is not None)
    if not values:
        return None
    return {"n": len(values), "median": statistics.median(values),
            "p95_nearest_rank": values[math.ceil(.95 * len(values)) - 1], "max": values[-1]}


def summarize(header, details, missing):
    completed = [d for d in details if d["terminal"] == "completed"]
    metrics = [d["metrics"] for d in completed]
    targets = sum(m["requested"] for m in metrics)
    mapped = [m for m in metrics if m["mapped_hits"] is not None]
    reviewed = [m["human_quality"] for m in metrics if m["human_quality"] is not None]
    senses, facts = collections.Counter(), collections.Counter()
    for review in reviewed:
        senses.update(review["sense"])
        facts.update(review["facts"])
    human = {"records": len(reviewed), "sense_counts": dict(senses), "fact_counts": dict(facts),
             "naturalness": distribution([r["naturalness"] for r in reviewed]),
             "topic_relevance": distribution([r["topic_relevance"] for r in reviewed]),
             "difficulty_counts": dict(collections.Counter(str(r["difficulty"]) for r in reviewed)),
             "contradiction_counts": dict(collections.Counter(str(r["new_unsupported_or_contradictory_claims"]) for r in reviewed))} if reviewed else None
    return {"header": header, "attempted": len(details), "missing": missing,
            "completed": len(completed), "failed_or_cancelled": len(details) - len(completed),
            "surface_hits": sum(len(m["surface_hits"]) for m in metrics), "completed_target_denominator": targets,
            "mapped_hits": sum(len(m["mapped_hits"]) for m in mapped) if mapped else None,
            "mapped_target_denominator": sum(m["requested"] for m in mapped) if mapped else None,
            "invalid_mapped_spans": sum(m["invalid_mapped_spans"] for m in mapped) if mapped else None,
            "elapsed_ms_completed": distribution([m["elapsed_ms"] for m in metrics]),
            "first_visible_ms_completed": distribution([m["first_visible_ms"] for m in metrics]),
            "process_high_water_rss_bytes": distribution([m["process_high_water_rss_bytes"] for m in metrics]),
            "human_review": human,
            "note": "No CEFR, knowledge, retention, or independent semantic score inferred. "
                    "Elapsed timing is for the recorded pipeline only; process high-water RSS is not model RSS.",
            "cases": details}


def write_json(path, obj):
    # Exclusive create: avoid accidentally replacing prior reports or user files.
    with Path(path).open("x", encoding="utf-8") as out:
        json.dump(obj, out, ensure_ascii=False, indent=2, sort_keys=True)
        out.write("\n")


def review_template(blind_id, group, mode, body):
    return {"blind_id": blind_id, "mode": mode, "topic": group["topic"], "body": body,
            "source": group["source_text"] if mode == "rewrite" else None,
            "target_senses": [{"id": t["id"], "surface": t["surface"], "sense": t["sense"],
                               "assessment": None, "evidence_excerpt": None} for t in group["targets"]],
            "difficulty_goal": group["difficulty_goal"], "difficulty_fit": None,
            "naturalness_1_to_5": None, "topic_relevance_1_to_5": None,
            "facts": [{"fact": f, "assessment": None} for f in group["required_facts"]] if mode == "rewrite" else [],
            "new_unsupported_or_contradictory_claims": None, "notes": None}


def validate_review(record, group, mode):
    expected = {t["id"] for t in group["targets"]}
    targets = record.get("target_senses", [])
    if {t["id"] for t in targets} != expected or len(targets) != len(expected):
        raise ValueError("review target identities mismatch")
    sense = collections.Counter(t["assessment"] for t in targets)
    if any(a not in ("correct", "wrong", "ambiguous", "absent", "uncertain", None) for a in sense):
        raise ValueError("bad sense rating")
    rating = record.get("naturalness_1_to_5")
    relevance = record.get("topic_relevance_1_to_5")
    if any(v is not None and (type(v) is not int or not 1 <= v <= 5) for v in [rating, relevance]):
        raise ValueError("rating must be 1-5 or null")
    difficulty = record.get("difficulty_fit")
    if difficulty not in ("too_easy", "suitable", "too_hard", "uncertain", None):
        raise ValueError("invalid difficulty rating")
    facts = record.get("facts", [])
    expected_facts = group["required_facts"] if mode == "rewrite" else []
    if [f["fact"] for f in facts] != expected_facts:
        raise ValueError("review fact list mismatch")
    fact = collections.Counter(f["assessment"] for f in facts)
    if any(a not in ("preserved", "distorted", "omitted", "uncertain", None) for a in fact):
        raise ValueError("bad fact rating")
    contradiction = record.get("new_unsupported_or_contradictory_claims")
    if contradiction not in ("present", "absent", "uncertain", None):
        raise ValueError("bad contradiction rating")
    return {"sense": {str(k): v for k, v in sense.items()}, "facts": {str(k): v for k, v in fact.items()},
            "naturalness": rating, "topic_relevance": relevance, "difficulty": difficulty,
            "new_unsupported_or_contradictory_claims": contradiction}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--corpus", type=Path, default=ROOT / "corpus-v1.json")
    sub = p.add_subparsers(dest="command", required=True)
    sub.add_parser("validate")
    score = sub.add_parser("score")
    score.add_argument("runs", nargs="+", type=Path)
    score.add_argument("--output", required=True)
    score.add_argument("--families", type=Path)
    score.add_argument("--reviews", type=Path)
    score.add_argument("--blind-map", type=Path)
    blind = sub.add_parser("blind")
    blind.add_argument("runs", nargs="+", type=Path)
    blind.add_argument("--output", required=True)
    blind.add_argument("--map-out", required=True)
    blind.add_argument("--seed", type=int, default=2712)
    args = p.parse_args()
    corpus, cases, digest = load_corpus(args.corpus)
    if args.command == "validate":
        print(f"{corpus['corpus_id']}: {len(cases)} cases, SHA256={digest}")
        return
    runs = [load_run(path, cases, digest) for path in args.runs]
    if len({h["runID"] for h, _, _ in runs}) != len(runs):
        raise ValueError("duplicate run ID")
    if args.command == "blind":
        candidates = [(h["runID"], key, row) for h, idx, _ in runs for key, row in idx.items()
                      if row["terminal"] == "completed"]
        random.Random(args.seed).shuffle(candidates)
        payload, mapping = [], {}
        for i, (run_id, (case, repeat), row) in enumerate(candidates, 1):
            blind_id = f"review-{i:04d}"
            group, mode = cases[case]
            mapping[blind_id] = {"runID": run_id, "caseID": case, "repeatIndex": repeat}
            payload.append(review_template(blind_id, group, mode, row["body"]))
        write_json(args.output, payload)
        write_json(args.map_out, {"corpusSHA256": digest, "mapping": mapping})
        return
    freq, freq_meta = load_frequencies(args.families)
    annotations = {}
    if bool(args.reviews) != bool(args.blind_map):
        raise ValueError("reviews and blind map must be provided together")
    if args.reviews:
        mapping = json.loads(args.blind_map.read_text(encoding="utf-8"))
        if mapping.get("corpusSHA256") != digest:
            raise ValueError("blind map corpus mismatch")
        annotations_by_id = set()
        for record in json.loads(args.reviews.read_text(encoding="utf-8")):
            blind_id = record["blind_id"]
            if blind_id in annotations_by_id:
                raise ValueError("duplicate review ID")
            annotations_by_id.add(blind_id)
            key = mapping["mapping"][blind_id]
            group, mode = cases[key["caseID"]]
            annotations[(key["runID"], key["caseID"], key["repeatIndex"])] = validate_review(record, group, mode)
    reports = []
    for header, indexed, missing in runs:
        details = []
        for (case, repeat), row in indexed.items():
            detail = {"case_id": case, "repeat_index": repeat, "terminal": row["terminal"],
                      "error_kind": row.get("errorKind"), "elapsed_ms": row.get("elapsedMs")}
            if row["terminal"] == "completed":
                group, mode = cases[case]
                detail["metrics"] = evaluate_case(row, group, mode, header["pipeline"], freq)
                detail["metrics"]["human_quality"] = annotations.get((header["runID"], case, repeat))
            details.append(detail)
        reports.append(summarize(header, details, missing))
    write_json(args.output, {"corpus": corpus["corpus_id"], "corpus_sha256": digest,
                             "frequency_resource": freq_meta, "runs": reports,
                             "comparison_rule": "Compare matched cases, repeats, settings and pipeline only. "
                                                "Direct prompt smoke is NOT the native WIC pipeline."})


if __name__ == "__main__":
    main()
