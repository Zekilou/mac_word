#!/usr/bin/env python3
import json
import tempfile
import unittest
from unittest.mock import patch
import provider_smoke
from pathlib import Path
from evaluate import (ROOT, evaluate_case, load_corpus, load_run, review_template,
                      summarize, target_ranges, validate_review, write_json)


class EvaluateTests(unittest.TestCase):
    def setUp(self):
        _, self.cases, self.digest = load_corpus(ROOT / "corpus-v1.json")
        self.group, self.mode = self.cases["g08-water/rewrite"]

    def test_fixed_fixture_balanced_and_context_case(self):
        self.assertEqual(len(self.cases), 25)
        self.assertIn("s01-long-rewrite/rewrite", self.cases)

    def test_exact_form_boundaries_and_contiguous_phrase(self):
        self.assertEqual(target_ranges("physics physic physics-teacher", ["physic"]), [(8, 14)])
        self.assertEqual(len(target_ranges("bankrupt bank BANK banks", ["bank", "banks"])), 3)
        self.assertEqual(len(target_ranges("Run into Sam; running into Lee; run far into a tree.",
                                           ["run into", "running into"])), 2)

    def test_literal_coverage_does_not_prove_meaning(self):
        row = {"body": "At the bank Mia opened a current account in spring.", "spans": []}
        result = evaluate_case(row, self.group, self.mode, "wic-native-pipeline")
        self.assertEqual(len(result["surface_hits"]), 3)
        self.assertEqual(result["mapped_hits"], [])
        self.assertIsNone(result["human_quality"])

    def test_mapped_span_validation_deduplicates_and_denies_stale(self):
        bank = self.group["targets"][1]["id"]
        row = {"body": "On the bank stood a tree.", "spans": [
            {"start": 7, "end": 11, "isTarget": True, "targetID": bank,
             "rangeValid": True, "boundaryValid": True, "actualSurface": "bank", "declaredSurface": "bank"},
            {"start": 7, "end": 11, "isTarget": True, "targetID": bank,
             "rangeValid": True, "boundaryValid": True, "actualSurface": "bank", "declaredSurface": "bank"},
            {"start": 12, "end": 17, "isTarget": True, "targetID": bank,
             "rangeValid": True, "boundaryValid": True, "actualSurface": "stood", "declaredSurface": "bank"},
            {"start": 99, "end": 101, "isTarget": True, "targetID": bank,
             "rangeValid": False, "boundaryValid": False, "declaredSurface": "bank"},
            {"start": 30, "end": 34, "isTarget": True, "targetID": bank,
             "rangeValid": True, "boundaryValid": False, "actualSurface": "bank", "declaredSurface": "bank"},
        ]}
        result = evaluate_case(row, self.group, self.mode, "wic-native-pipeline",
                               frequencies={"on": 1, "the": 1, "stood": 4, "a": 1, "tree": 2})
        self.assertEqual(result["mapped_hits"], [bank])
        self.assertEqual(result["invalid_mapped_spans"], 3)
        self.assertEqual(result["difficulty_proxies"]["non_target_word_count"], 5)
        self.assertEqual(result["difficulty_proxies"]["non_target_high_frequency_count"], 4)

    def test_direct_smoke_cannot_claim_wic_mapping_or_memory(self):
        row = {"body": "The bank had a spring.", "spans": []}
        result = evaluate_case(row, self.group, self.mode, "provider-direct-smoke")
        self.assertIsNone(result["mapped_hits"])
        self.assertIsNone(result["invalid_mapped_spans"])
        self.assertIsNone(result["process_high_water_rss_bytes"])

    def test_report_missing_failures_and_duplicate_rejection(self):
        header = {"type": "run", "schemaVersion": 1, "runID": "fixture",
                  "pipeline": "wic-native-pipeline", "corpusSHA256": self.digest, "repeats": 2,
                  "caseIDs": ["g08-water/rewrite"]}
        failed = {"type": "case", "runID": "fixture", "caseID": "g08-water/rewrite",
                  "repeatIndex": 0, "terminal": "failed", "elapsedMs": 100}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "cases.jsonl"
            path.write_text(json.dumps(header) + "\n" + json.dumps(failed) + "\n")
            h, indexed, missing = load_run(path, self.cases, self.digest)
            self.assertEqual(missing, [("g08-water/rewrite", 1)])
            report = summarize(h, [{"terminal": "failed"}], missing)
            self.assertEqual(report["attempted"], 1)
            self.assertEqual(report["completed"], 0)
            self.assertEqual(report["failed_or_cancelled"], 1)
            self.assertEqual(report["completed_target_denominator"], 0)
            self.assertIsNone(report["human_review"])
            path.write_text(json.dumps(header) + "\n" + json.dumps(failed) + "\n" + json.dumps(failed))
            with self.assertRaises(ValueError):
                load_run(path, self.cases, self.digest)
            with self.assertRaises(ValueError):
                load_run(path, self.cases, "bad")

    def test_blind_rubric_keeps_unknowns_and_fact_distortion_separate(self):
        review = review_template("r1", self.group, self.mode, "The bank had a spring.")
        review["target_senses"][0]["assessment"] = "wrong"
        review["facts"][0]["assessment"] = "distorted"
        review["naturalness_1_to_5"] = 3
        result = validate_review(review, self.group, self.mode)
        self.assertEqual(result["sense"], {"wrong": 1, "None": 2})
        self.assertEqual(result["facts"]["distorted"], 1)
        self.assertEqual(result["naturalness"], 3)
        self.assertIsNone(result["difficulty"])
        review["target_senses"].pop()
        with self.assertRaises(ValueError):
            validate_review(review, self.group, self.mode)

    def test_existing_unrelated_model_blocks_smoke(self):
        with patch.object(provider_smoke, "local_get", return_value={"models": [{"name": "other:latest"}]}):
            with self.assertRaises(RuntimeError):
                provider_smoke.require_idle("own:latest")

    def test_own_previous_model_can_finish_async_unload(self):
        with patch.object(provider_smoke, "local_get", side_effect=[
            {"models": [{"name": "own:latest"}]}, {"models": []}]), patch.object(provider_smoke.time, "sleep"):
            provider_smoke.require_idle("own:latest")

    def test_reports_refuse_overwrite(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "out.json"
            write_json(path, {"first": True})
            with self.assertRaises(FileExistsError):
                write_json(path, {"second": True})


if __name__ == "__main__":
    unittest.main()
