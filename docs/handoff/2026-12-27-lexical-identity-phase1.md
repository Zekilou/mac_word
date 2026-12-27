# Lexical identity: Phase 1 (non-destructive)
 
## Motivation
The former suffix heuristic serves two incompatible purposes: matching text candidates, and determining durable learning identity. For example, physics -> physic and making -> mak. Candidate equivalence is not evidence of lexical or sense equivalence. The present database cannot reconstruct which literal produced every historical collapsed record; no automatic splitting/migration of existing user evidence is attempted.
 
## This patch
- `surfaceKey` is conservative case-insensitive literal identity, with clearly marked phonetic/POS annotations stripped. It does not stem. `normalize` remains a legacy approximate candidate matcher in generation, not a new durable ID.
- Newly created headwords, unverified reading/init/RSS marks and imports use literal identity. Same literal still reuses its existing ID; old stable card edges are retained when an established deck is reimported. Historical IDs, definitions, evidence and schedules are not rewritten. No schema migration.
- Proven-in-context target spans may retain their existing lemma ID; exact boundaries and reported surface must agree. Multiword targets become one reading interaction; partial/stale spans cannot assert lexical identity.
- Display preserves phrases instead of truncating at the first space.
 
## Intentional trade-off
Without a trustworthy inflection/sense resource or explicit per-context disambiguation, distinct forms (including battle/battles) are temporarily separate learned literals. This may add rows/observations; frequency family aggregation (#13) must deduplicate by family for analytics. Separate uncertainty is safer than false mastery. No claim that the phase establishes make/making equivalence or distinguishes homographs like draft (written draft/air current). Case-insensitive homographs remain unresolved. Historical stems cannot be reversed reliably without original inputs.
 
## Integration gates
This branch is stacked on #8 (itself atop #3, with #6 dependency). #5, #6 and #7 were still draft when this branch started.
- #5 `ManualTargetResolver.swift`: replace preliminary `WordNormalizer.normalize(input)` with `surfaceKey` before ensuring a literal headword; preserve invalid-input validation and transactional registration.
- #6 `WordPin.swift`: lookup exactly by surfaceKey; remove suffix fallback. Preserve direct pinned lemma ID where it is already known. #7 uses that pin service. These independent branches are not copied into this PR and must be adapted in integration; otherwise pins/manual targets can still conflate identities.
- #14 generation manifest: validate that stored spans retain literal text + exact ID and source hash when using the new reader.
- Article/RSS source identity and navigation reviews may touch adjacent UI code. Tokenization and evidence source changes should remain independent.
 
## Phase 2, future additive schema (no destructive migration)
1. Persist literal surface records independently from lexeme nodes. A lexeme has language, stable ID and dictionary/source version. Model forms as explicit typed edges (inflection, orthographic variant, derivation, ambiguous candidate) backed by source, confidence and context. A word family coordinate is for analytics only, not proof of inflection.
2. SenseRef identity must include source namespace and stable source sense identifier; link POS/definition variants without merging lexeme mastery across polysemy. Unattested sense is nil, not a fabricated first dictionary meaning.
3. Evidence scope records literal + optional validated lexeme + optional validated sense + task/hint/response type and original context. Legacy lemma evidence remains a coarse, unresolved observation; do not clone it to each sense. Separate state for form recognition, prompted recognition and context-specific recall.
4. A dictionary-backed resolver may propose make/making, run/ran. Commit relation only with explicit lexical evidence; independent sense verification for draft. Existing user data should only be upgraded by a reversible attribution operation or stronger evidence. Keep source IDs and old projections until verified.
5. Acceptance: minimal-pair physics/physic, make/making, homographs draft (written/air), phrase take up, mixed case, ambiguous POS, typographic apostrophes; migration fixtures with historic conflated events should preserve all original rows/card references and never create fabricated knowledge. Benchmark larger word lists before rollout.
