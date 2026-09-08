# Tack — App Store metadata (fastlane `deliver` layout)

**Status: DRAFT / NOT SUBMITTED.** Materialized by Ada 2026-09-08 (work-cron run
#6) from the verified source draft at `~/ada/ventures/tack-store-metadata.md`.
This directory is the tool-ready form (`fastlane deliver` macOS layout) so a
future submission can push copy with one command — it creates no App Store Connect
record, sets no price, and spends nothing. **Submission itself is a HELD LANE
(TY-gated); nothing here is uploaded.**

## What's here (en-US)
- `name.txt`, `subtitle.txt`, `keywords.txt`, `promotional_text.txt`,
  `description.txt`, `release_notes.txt` — char-counts re-verified vs App Store
  hard limits at materialization (see the decision-log entry).
- `../copyright.txt`, `../primary_category.txt` — app-level.

## Deliberately EMPTY (they-actions — do NOT fabricate)
- `../support_url.txt` — App Store REQUIRES a working support URL. Empty until TY
  hosts a page and provides the URL. The release-readiness gate correctly reports
  this as a blocking finding while empty.
- `../privacy_url.txt` — App Store REQUIRES a privacy-policy URL even for a
  no-data-collected app. Policy text is drafted and ready at
  `~/ada/ventures/tack-privacy-policy.md`; hosting is TY's action.
- `../marketing_url.txt` — optional; empty by choice.

## Not here yet
- `screenshots/` — none exist. Capturing them requires launching Tack in a GUI
  session; the plan is to capture in the Parallels golden once the UI pipeline is
  unblocked (Blocker B they-action), never on TY's live desktop.

## Privacy label
Declare **"Data Not Collected"** — verified against source: no network
entitlement, no network code, no analytics/telemetry, no accounts. See the source
draft for the grounding.
