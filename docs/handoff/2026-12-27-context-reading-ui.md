# Shared contextual reading UI (2026-12-27)

Dependency / integration order:
- Stacked on evidence PR #3 (`ca32463dd89985ea4a68add87d10445f2913621f`); generic reading mark joins its transactional evidence implementation. Do not merge this draft into the evidence branch blindly or test it as a standalone main PR.
- Pin Core and migration from PR #6 (`150c742d001087b82cb20406c0582e5981a55727`) are required for build and tests. No copied Pin implementation in this branch. #5 may merge independently; this branch avoids modifying GenerateViewModel.swift or Rewrite files changed by #5.
- Integration should include #3/#5/#6, then this reading delta; rebase the review onto main when dependencies are present.

## User flow

The existing Finder-style horizontal scrolling columns and vertically scrolling contents remain. History is optional; selecting an entry closes the overlay and scrolls to the article. The generation process column is optional (hidden by default), with an article-header toggle and own close control. Generation still shows status/stop in the article area regardless of the process column.

Generated / RSS text uses one literal attributed string, preserving original paragraph whitespace, punctuation, inflected surface spellings and unique occurrence links. Default prose emphasizes target words only; status coloration is optional. Click any word: existing glossary definition or the on-device dictionary, plus the actual sentence around that occurrence. Reading and streaming text do not execute arbitrary URLs; only locally generated word occurrence links are handled. Streaming words cannot be interacted with before generation completes.

Lookup is read-only. Explicit "认识" / "不认识" records self-reported knowledge, not unprompted quiz evidence. The generic reading mark reuses the atomic evidence transaction from #3, including unknown lemma creation. No cards are created. Pin/unpin uses #6 and does not record learning. The user can choose Pin words individually in the original generator selector, or explicitly add all; actual lemma IDs go to pickedLemmaIds, not re-normalized display text. No automatic review or generation is started.

Known boundaries: the generated region key remains the existing body identity (same body text does not create artificial diverse contexts); live model quality and dictionary sense matching are not assessed. The app must not claim that looking up a definition means the learner understands the sentence. Native link styling, hit targets, selection/hover behavior and scroll/overlay transitions require Mac acceptance.

## Focused native acceptance after integrating dependencies

`swift test --filter 'ContextReadingTextTests|GenerateArticleWordsTests|RegionRecorderTests|RSSViewModelTests|WordPinTests'`

- Empty user data; load a generated passage and an RSS article. Click repeated inflected words and compare actual sentence/lemma. Toggle state view, test multiline space and punctuation, target highlights. Check one article selected from history remains readable; process/history toggles preserve horizontal column structure.
- Without clicking explicit buttons, inspect test DB: no mastery/feedback/card writes from lookup. Then mark either source, inspect markKnown/markUnknown (no quiz). Inject evidence write failure and confirm rollback. Pin/unpin and add a Pin target; no due or learning mutation from pin/selection. 
- Confirm real macOS link clicks are intercepted locally (no external URL), prose default does not render every word as a blue underlined link, text selection remains usable, and system dictionary absence shows an honest fallback.
- Mac unavailable for this change; no Swift compile/XCTest or rendered screenshot claimed. Current proof is source-level checks, isolated branch readback and written focused regressions.
