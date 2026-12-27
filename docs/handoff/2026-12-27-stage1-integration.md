# Word in Context stage 1 integration — 2026-12-27

Integration candidate only. Base main `9dc8cc5cef6b892d5d09743b470376af5e9bd5ed`. All source PRs remain drafts; no main merge, production deployment, user vocabulary read/write, or package-lock change.

## Frozen inputs

| PR | Head | Base |
|---|---|---|
| #2 | `3d8ddce6c50ab9101633b2e5c251b6f61a9cbf8e` | `9dc8cc5cef6b892d5d09743b470376af5e9bd5ed` |
| #3 | `ca32463dd89985ea4a68add87d10445f2913621f` | `9dc8cc5cef6b892d5d09743b470376af5e9bd5ed` |
| #4 | `44c570be6a7ffa2b4d631e5e9753b711abfcd2a2` | `9dc8cc5cef6b892d5d09743b470376af5e9bd5ed` |
| #5 | `81bab7c58486e7b58cd8af5e389c159d8e30e94d` | `9dc8cc5cef6b892d5d09743b470376af5e9bd5ed` |
| #6 | `150c742d001087b82cb20406c0582e5981a55727` | `9dc8cc5cef6b892d5d09743b470376af5e9bd5ed` |
| #7 | `e114f8290b73b878090b8afc1b2a6dca681ccd2a` | `44c570be6a7ffa2b4d631e5e9753b711abfcd2a2` |
| #8 | `2713cb1af68e4a0ab82a7564c9a70e93d475ae03` | `ca32463dd89985ea4a68add87d10445f2913621f` |
| #9 | `6d04c17791a328f3cdbea90dca9c304ae0a752ac` | `ca32463dd89985ea4a68add87d10445f2913621f` |
| #10 | `fd33e66ab639266506417309f13f6aa3c6926005` | `9dc8cc5cef6b892d5d09743b470376af5e9bd5ed` |
| #11 | `27a22ad0c8165860e698322e174a6020af8bf6c6` | `9dc8cc5cef6b892d5d09743b470376af5e9bd5ed` |
| #12 | `93c7766a67b94c82dd5b58f2cca46e9cca3530b4` | `ca32463dd89985ea4a68add87d10445f2913621f` |
| #13 | `8411bf18e09f22e04543ce841c25e10a92516d05` | `ca32463dd89985ea4a68add87d10445f2913621f` |
| #14 | `0d913fa2b55d95206f7e49d1ebe86b804c72432c` | `150c742d001087b82cb20406c0582e5981a55727` |
| #15 | `a189916dcc58bb95c0803f8fbe71c5f39329330f` | `9dc8cc5cef6b892d5d09743b470376af5e9bd5ed` |
| #16 | `630679bff40134aa2c9a04bb2a4c00bbd6c39ad3` | `44c570be6a7ffa2b4d631e5e9753b711abfcd2a2` |
| #17 | `f085dec02f457daa0295cd8f68afe1fc143f0167` | `2713cb1af68e4a0ab82a7564c9a70e93d475ae03` |
| #18 | `79e6a9c5701af8125118f44a8509279095c118cc` | `2713cb1af68e4a0ab82a7564c9a70e93d475ae03` |
| #19 | `fb1ee97147e467bac0e2037d3b3b6269970edc8e` | `2713cb1af68e4a0ab82a7564c9a70e93d475ae03` |

Dependency ordering: #2 → #3 → #4 → #5 → #6 → #10 → #11 → #15 → #9 → #12 → #13 → #8 → #7 → #16 → #14 → #17 → #18 → #19. Each delta was computed against its actual base tree, not the cumulative PR history. The branch contains the actual source and tests of all 18 inputs, using exact existing Git blob objects for non-overlapping files. All conflict resolutions reviewed against both versions; no conflict markers left.

## Cross-PR resolutions

- #3/#6: preserve derived component delete and append Pin enum/table mapping without changing legacy raw values.
- #15/#16: keep Today lightweight (no daily-history rebuild); Progress reads fresh analytics and reports replay failures. Startup gate throws before exposing stale evidence-derived state.
- #14/#19/#5/#10: save with one ContentGenContext including requestedModel + preallocated articleID; retain cancellation check, manifest creation and source routing.
- #18/#19: preserve literal/phrase tokenization and persisted article selection UUID/region guards.
- #18/#5/#6: manual targets and Pin use literal surfaceKey; no suffix-guess alias. Update existing variant/append-only schema fixtures.
- #9/#12: historical cards with no lemma edge remain due-eligible and score/undo schedule+review+audit atomically; no fabricated word-level evidence. Linked cards retain full transaction semantics. Update obsolete quiz labels/fixtures and review-queue help.
- #18/#14: shared complete-word/phrase geometry check prevents partial target spans in manifest, persisted highlights, and reading UI. Add regression; correct old incorrect character-offset test fixtures.
- #17: old wiring tests now select article through source-aware API (not private setter).

## Validation performed

- Compared every input tree and exact changed paths, composed only overlapping/handoff corrections; package lock stays identical; no deleted tracked files or conflict markers.
- Static cross-branch review of affected contracts (schema append/migrations, source identity, save context, read/undo, literal word identity). Updated failing obsolete contract fixtures rather than silently drop them. Review new integration assertions with focused test suite.
- Native macOS/Swift build, XCTest, actual shortcut/clipboard/panel flow, migration on a copied real-like database, LLM device/provider and packaging smoke **not executed** in this pass. Do not call this release-ready. Stage 2 needs the actual Mac and an isolated fixture.
- Suggested focused suites: schema/migration/data reliability; RegionWiring/StudyActionSystem/StudyViewModel/GraphQueriesStudyBelief; ManualTarget/WordPin/WordNormalizer/ImportSystem; RSSViewModel/ContextReadingText/GeneratedArticleIdentity; ContentGenSystem/GenerationManifest/AgenticEmbedding/termination; Analytics/MaintenanceProjection/Navigation/QuickLookup. Then one integrated full swift test + .app launch, not repeated per feature.
- Stage 3: product-level real-device acceptance and remediation before merging. Existing limitations remain: lexical sense ontology/retention calibration not inferred, analytics coarse invalidation until benchmark, historical unscoped regions untouched.
