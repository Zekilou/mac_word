# Word in Context — fixed local generation benchmark v1

This benchmark is a local, repeatable **quality experiment**, not a grading system for the user or a synthetic claim that an article was correct. It runs on #20's actual integration candidate, with no production source changes, no app preferences, no account/Keychain access, and one fresh in-memory database per native case. Never point it at a real user database.

## Corpus
`corpus-v1.json` is self-written and frozen. It contains **12 groups × generate/rewrite = 24 cases** (common, rare, polysemous, multiword, three groups each) plus a 531-word contextual-stress rewrite case. Each group has three explicitly listed intended senses and admissible forms; rewrite tasks include a fixed factual checklist with numbers, negation and ordering. Topic-based generation does not receive expected rewrite facts. Each case has a target length and an accessible intermediate reading goal, not a claimed CEFR level.

The corpus SHA-256 is checked by the scorer. Changing a target, definition, accepted form, topic or source creates a new comparison corpus. No personal vocabulary, real reading history, copyrighted passages or secrets are included.

## Native app-core benchmark (preferred; requires macOS Swift build)
Run the structural fixture test once:

```sh
swift test --filter FixedCorpusBenchmarkTests/testFixedCorpusContract
```

Then run an explicit pre-existing local model. Example using a selected GGUF file, with a report file that does not yet exist:

```sh
RUN_WIC_CONTEXT_BENCHMARK=1 \
WIC_BENCH_ENGINE=gguf \
WIC_BENCH_MODEL=qwen-example-1.5b \
WIC_BENCH_GGUF=/absolute/path/to/already-available-model.gguf \
WIC_BENCH_REVISION="$(git rev-parse HEAD)" \
WIC_BENCH_PROFILE=local-2048-standard \
WIC_BENCH_CASES='g08-water/rewrite,g11-club/generate' \
WIC_BENCH_CONTEXT=2048 WIC_BENCH_OUTPUT_TOKENS=400 \
WIC_BENCH_TEMPERATURE=0.2 WIC_BENCH_VERIFICATION=standard \
WIC_BENCH_REPEATS=1 WIC_BENCH_OUTPUT=/tmp/wic-native-001.jsonl \
swift test --filter FixedCorpusBenchmarkTests/testRunFixedCorpusAgainstExplicitLocalEngine
```

Use a clean tested revision; record the actual integration/feature commit. The runner does not assume that an arbitrary supplied revision string proves a clean tree. For existing local Ollama use `WIC_BENCH_ENGINE=ollama` and an exact installed tag such as `WIC_BENCH_MODEL=qwen2.5:1.5b`; omit the GGUF path. The native benchmark uses only `127.0.0.1:11434`, without keys or redirect following, checks the installed model catalog, and skips if the existing service/model is absent. It does not discover the user's model directory or run/pull/stop a service. Choose an idle machine; native Ollama lifecycle/memory is controlled by that existing server.

- Select `WIC_BENCH_CASES=core` for 24 ordinary cases; `all` adds the stress rewrite; or explicit case IDs as above. Native repeats 1–5, with alternate order. Keep all non-varied settings matched. Compare light/standard verification on the same model and same cases before deciding default; also try 2048/4096 context on the stress case with the same sufficient output budget (e.g. 1000, within pipeline cap).
- The local GGUF model digest is SHA-256 of the explicit file; Ollama uses its installed catalog digest. Label and digest recorded, not local path. The native harness routes through actual `LocalLLMGenerator`, seeds target definitions via the existing core interface, records strategy, final target spans and skipped words, and never writes learning evidence or production history.
- It records generation wall time, first non-whitespace visible pipeline token event, stage-request call durations, failures, prompt Character length and requested token budgets. The shared native `LLMClient` API does **not** expose actual consumed tokens, so don't mistake budgets for usage. Native process high-water RSS (Darwin bytes, process lifetime) is **not** per-request model memory or external Ollama RSS; measure externally only when separately authorized. The configured pipeline context is recorded; Ollama actual server context is unknown in the native wrapper.
- Each completed/failed/cancelled attempt is written as a JSONL record. Missing case rows are explicitly reported (e.g. run crashes or user interrupts); failures do not become successful articles. Do not regard XCTest success as proof of model quality.

## Provider-only local smoke (cross-platform; not native WIC)
If Swift/macOS is unavailable, `provider_smoke.py` tests an existing idle localhost Ollama with one simple explicit target prompt, not the full WIC generator or its stage/embedding/semantic logic. This is a different `pipeline`; it is useful to diagnose the baseline, not to claim in-app results. Use 1–4 cases per run, no automatic retries, no starting/downloading services or models, no API keys or remote URL. It requests `keep_alive=0` for each own generated request, checks loaded models before each attempt, and waits at most 8 seconds for the immediately preceding model's asynchronous unload; it never forces a stop if something is busy.

```sh
python3 scripts/benchmark-context/provider_smoke.py --run-local-smoke \
  --model qwen2.5:1.5b --revision "$(git rev-parse HEAD)" \
  --cases 'g08-water/rewrite' --output /tmp/wic-direct-001.jsonl
```

The provider emits actual reported token count/eval timings when available. It does not measure model memory or WIC mapped spans; those are null. A request ending due to length/unknown reason is failed, not a completed article. Bounded smoke output remains synthetic.

## Offline scoring and blind review

```sh
python3 scripts/benchmark-context/evaluate.py validate
python3 scripts/benchmark-context/test_evaluate.py
python3 scripts/benchmark-context/evaluate.py score /tmp/wic-native-001.jsonl /tmp/wic-native-002.jsonl \
  --families Sources/WordRecitingCore/Resources/word_families.json --output /tmp/wic-score.json
python3 scripts/benchmark-context/evaluate.py blind /tmp/wic-native-001.jsonl /tmp/wic-native-002.jsonl \
  --output /tmp/wic-blinded-review.json --map-out /tmp/wic-blind-map.json
# Human edits only the assessment fields in the blinded review; keep mapping separate and private.
python3 scripts/benchmark-context/evaluate.py score /tmp/wic-native-001.jsonl /tmp/wic-native-002.jsonl \
  --reviews /tmp/wic-blinded-review.json --blind-map /tmp/wic-blind-map.json --output /tmp/wic-reviewed-score.json
```

The evaluator refuses overwrite and mismatched corpus digests, duplicate case keys and fictitious complete empty records. It reports missed attempts separately. Literal coverage uses exact enumerated word/phrase forms on whole boundaries, not arbitrary suffix guesses: e.g. `currently` does not satisfy `current` as a water-flow noun. Native mapped coverage additionally requires the requested target ID, valid **Swift Character** span, valid whole-surface boundaries, exact recorded-vs-actual fragment and allowed form. A matching surface/ID still does not establish its sense. Phrase tokens and overlapping duplicate spans cannot silently inflate target coverage. Direct-provider mapped coverage is null.

Difficulty proxies are word count, sentence-length proxy, long non-target-word fraction, and (if the bundled word-family resource is supplied) high-frequency non-target token count and out-of-list count. These proxies are neither a CEFR score nor proof of reading comprehension. The scorer does not download frequency data or pretend OOV means difficult.

### Human evaluation (blinded, explicitly separate from automatic counts)
The shuffled review packet hides engine/model/config metadata, keeps fixed source text/target senses and facts. Retain the map separately until evaluations are complete. Record an excerpt where helpful. Never fill a rating automatically.

- **Intended sense:** correct / wrong / ambiguous / absent / uncertain, one per target.
- **Naturalness:** 1 unusable or pervasive errors; 2 forced/awkward; 3 understandable with several issues; 4 mostly natural; 5 idiomatic, coherent, unobtrusive.
- **Topic relevance:** 1 off-topic; 3 partly relevant; 5 directly useful and cohesive.
- **Difficulty fit:** too_easy / suitable / too_hard / uncertain, judging the stated reading goal and surrounding language.
- **Rewrite facts:** preserved / distorted / omitted / uncertain, one for every required fact; separately mark whether new unsupported or contradictory claims appear (present/absent/uncertain). Keep omissions distinct from false assertions.
- Leave unreviewed items null. Human quality is separate and nullable; empty assessments do not earn points. No composite learning/retention score.

Compare profiles only on paired cases/repeats/settings within the same pipeline and corpus. Report failure rate plus coverage among successful cases with numerator/denominator, latency median/nearest-rank tail with n, and independent human review coverage. For a fast first pass use the two smoke cases, then run all ordinary cases for finalists plus stress before selecting a native default. Repeats and controlled temperature reduce variance, but don't guarantee determinism.

## Actual 2026-12-27 evidence

On the user's home Windows PC (Node not needed; Python 3.13.5), the frozen 25-case corpus validated, final scorer/provider safety tests **10/10 passed**, and the four Python/corpus blobs matched the published branch. No Mac native Swift compilation/XCTest/model run was possible. The same local provider smoke revision `aa932d14d2aa9132c2f3998e64e242b1d75f8fa5` produced the two real outputs under `results/`; subsequent scorer hardening and bounded async-unload wait do not change these recorded outputs. Both used an already-installed model, requested 2048 context, max 400 tokens, temperature 0.2 and thinking off.

| Same case: g08-water/rewrite | qwen2.5:1.5b | qwen3:0.6b |
|---|---:|---:|
| Completed direct single prompt | yes | yes |
| Requested literal target coverage | **0/3** | **0/3** |
| Wall time | 2.979 s | 2.607 s |
| First visible content | 2.712 s | 2.429 s |
| Reported output tokens | 87 | 82 |
| Reported load time | 2.628 s | 2.292 s |

Unblinded descriptive observation: both passages preserve source facts in this one example; qwen3 essentially repeats the original; qwen2.5 paraphrases and uses “currently”, which is not the required water-flow sense/form of “current”. Neither used current/bank/spring in the required literal forms. This is why a fluent response alone is not a quality pass and why the existing WIC embedding/validation pipeline needs its own benchmark. No human blinded ratings, memory readings, native mapped spans, or broad model ranking can be inferred from these two direct results (n=1 each; cold load dominated timings). The first qwen2.5 run requested a second generate case but safely stopped before it because the previous model was still unloading; the report retains that case as **missing**, not failed or completed. No force unload or retry.

**Stop condition for the implementation:** fixed reproducible corpus, offline metrics and safety tests pass, explicit native and bounded direct runners plus documented evidence. **Remaining empirical gate:** native macOS compilation, matched full WIC runs for candidate models, blinded review and representative context stress before choosing a default. Historical benchmark outputs and UI work are not substitutes.
