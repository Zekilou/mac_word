# Generation integrity: 2026-12-27

Baseline: `9dc8cc5cef6b892d5d09743b470376af5e9bd5ed`. This is a focused correctness patch, not a claim that generated articles are pedagogically effective.

## Source-level witnesses

1. Generate and Rewrite previously resolved manual entries only with `findLemmaId`; a typed word absent from the database disappeared. The new shared resolver uses one ECS transaction and the existing LemmaSystem. Bare Lemma metadata is not a card, belief, knowledge mark, or exposure. It remains if model configuration or generation fails; a separate, real reading interaction must produce learning evidence. Rewrite reports actual omitted terms from returned target spans.
2. Standard verification previously set a shared `semanticChecked` flag even when the first candidate was rejected. The next distinct candidate could pass on token presence alone. Now each viable candidate, in standard and strict, must receive explicit affirmative verification. Rejected/ambiguous/unavailable responses are not success. Light remains the explicit no-semantic-verification option; ordinary successful first attempts still use one verification.
3. Alternate-anchor success previously returned only text. The caller wrote the sentence into the original anchor even if the semantic check used another sentence. Now the actual accepted index is returned, used for replacement and reserved against later words.
4. The reported skipped terms for the generate-rewrite path are reconciled against final target spans after polish and rule fallback; they cannot falsely report a word as omitted if fallback inserted it. This is a structural target-presence check, not a claim of semantic correctness.

## Focused native regression targets

Run on supported macOS with Swift 6, after PR review:
```sh
swift test --filter GenerateViewModelTests
swift test --filter RewriteViewModelTests
swift test --filter AgenticPromptsTests
swift test --filter AgenticEmbeddingTests
```
These cover mixed known/unseen words, deduplication, invalid batch rejection, failed generation with no exposure, no replacement in a rule-only mock, explicit affirmative/negative/ambiguous verifier replies, rejected candidates and changed anchor. Existing mocks that had encoded the bypass now include the second confirmation. The new pipeline regression uses a scripted fake LLM, not a live model.

## Next independent quality benchmark (proposal, not executed)

Freeze a small set of themes, source passages, and target word lists including existing and previously unseen terms. Cross difficulty/frequency, overloaded and unrelated lists, phrasal/multi-sense words, rare forms and constrained rewrite. Compare the same fixed inputs and seeds where supported across configured local models.

Record requested target count, final whole-word/span agreement, contextual sense correctness (human or independent blind rubric), topic/fact preservation, grammar/naturalness, actual reading difficulty and percentage of unexplained words. Report omission reasons rather than force terms into prose. Require that safety checks do not convert uncertain inference into a claim of learning or truth. Report time-to-first-token, total time and number of model calls separately. Distinguish structural/semantic proxy measurements from an actual delayed meaning-recall test with the learner.

This round did not run native Swift tests, launch the real app, or run a live LLM: Mac unavailable, inherited executor restrictions prevented cloud attachment in earlier review. The resulting PR is draft until native focused tests and user-flow validation.
