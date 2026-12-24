# mailin 5.0 — plan and tracker

Owner decision 2026-12-24: 5.0 = **(1) 4.0 carry-overs, (2) BYOK AI switched on, (3) measured performance.**

**Scope cut (owner 2026-12-24, "leave the ai"):** BYOK AI (C-03…C-09) and multiple windows (A-03) move to **5.1**. AI stays off exactly as in 4.0; the 5.0 AI code (C-01 org hard-off, C-02 transport) stays dormant — `AIConnectivity` is not in the library product, so no app build links it. 5.0 ships the December Apple-standards pass + A-01 + A-02.
Branch `v5` (from v3-architecture c17771b). Current build settings: 4.0.1 (1004).
Every CLAUDE.md rule still applies (offline-first, new engines default OFF, 10 languages, test per change,
five-jobs + touched-class tests only, no hand pbxproj edits).

State: `not started → in progress → implemented → verified` (verified = named test ran on the candidate).

## Stage 0 — facts and owner decisions (before code)

| ID | Item | State | Notes |
|---|---|---|---|
| V5-00 | Version 5.0 / build number chosen | done 2026-12-24: 5.0 (1005), all four configurations (UpdateTargetBuildSetting); Enterprise not moved | Owner: build number and whether Enterprise gets 5.0 at the same time. Set with UpdateTargetBuildSetting, not by hand. |
| V5-01 | Published speed claims | closed 2026-12-24: keep — both are measured | Correction: the claims are NOT unbacked. `docs/index.html:474` (213 MB / 56,699 in ~30 s) = FAST-06, Release, quiet Mac, 29.7 s (`FIVE_JOBS_TRACKER.md:411`); `:847` (ms page latency at 1M) = `V2_SCALE_RESULTS.md:145` (first page 43.2 ms, deep 36.8 ms, synthetic, v2 engine). PERF-05's "no speed-up" was about the overlap change only. P-05 re-measures both on the 5.0 candidate. |
| V5-02 | BYOK data rule | decided 2026-12-24: imported files only; connected-account mail never goes to an AI provider; Anthropic + OpenAI | Owner: which archive data may go to a cloud provider (file imports only? connected Gmail too? `gmailRouteApproved=false` today), plus which providers and models. |
| V5-03 | Hardware for 10M | decided 2026-12-24: stays waived; 5.0 states 10M was not measured | The 10M run was waived 2026-10-11 ("does not fit this laptop"). Owner: an external disk or a bigger machine, or keep it waived. |

## Stage A — 4.0 carry-overs

| ID | Item | State | Test / evidence |
|---|---|---|---|
| A-01 | Relationship graph: every node is an accessibility element (232de91 follow-up) | implemented — VoiceOver listen-through owed in A-04 | `RelationshipGraphAccessibilityTests` 2/2 + V3LintTests 4/4; existing translated strings reused (no new keys) |
| A-02 | Edit ▸ Find / Spelling: restore the system groups without a second ⌘F (archive search keeps ⌘F; ⌥⌘F is Live Mail Forward) | implemented (Mac) — click-through owed in A-04 | `TextServicesCommandsTests` 3/3, V3Lint 4/4, InterfaceLocalization 8/8; Spelling and Grammar (⌘: ⌘;), Substitutions, Transformations, Speech via responder-chain actions; system Find submenu stays out (its ⌘F). 12 keys × 10 languages (`~/mailin-loc-work/keys-a02.py`). |
| A-03 | Multiple windows: split app-wide `AppStateManager` sheet/panel state into per-window state, then enable it | moved to 5.1 | Two-window test: a sheet in window 1 doesn't appear in window 2 |
| A-04 | Real-device check (Mac, iPhone, iPad) of the 2026-12-18…20 Apple-standards fixes | not started | Owner-present walk, results written here |
| A-05 | Gmail OAuth: re-apply 03530d1 (sign-in mode `oauth`) | blocked — owner | Google verification hasn't been applied for (console says Testing). Owner follows `docs/V4_PROVIDER_REGISTRATION.md` §1.5–1.7. Re-apply only after approval, then do the live sign-in and run T47. |

## Stage P — performance, measured before anything is claimed

| ID | Item | State | Test / evidence |
|---|---|---|---|
| P-01 | Finish PERF-05: 1 GiB rows before/after, attachment-heavy, OST, existing-archive (`~/mailin-perf/perf05/run-all.sh` steps 4–6). Use `.noindex` paths and stop Spotlight first. | not started | Logs + SCALE_RESULTS.md |
| P-02 | `RealCorpusDuplicateTests` on the after head + 8-worker benchmark | not started | Test run |
| P-03 | 10M tier (`MAILIN_SCALE_TIER=10m`) | waived (V5-03) | SCALE_RESULTS.md |
| P-04 | Fix any regressions P-01…03 find | not started | Per-defect tests |
| P-05 | Re-measure the two website claims (FAST-06 213 MB import; 1M page latency on the current engine) on the 5.0 candidate; text changes only if the numbers do | not started | Owner signs off the text |

## Stage C — BYOK AI (follows `docs/V4_ONLINE_IMPLEMENTATION.md:254-300`)

Today: an old `CloudAIManager` (`CloudAIProvider.swift`, compiled out by `MAILIN_CLOUD_AI`) does real
OpenAI/Anthropic calls, but it sends email excerpts and has the model find the patterns, which breaks
"counts in code, model narrates". The new `ArchiveCore/AIScaffold` (policy, consent, budget, Keychain profiles)
has no transport (`liveInferenceShipped = false`).

| ID | Item | State | Test / evidence |
|---|---|---|---|
| C-01 | `AIPolicy` reads MDM `disableCloudAI` (today only the old path does) | implemented | `testC01_organizationHardOff_…` (package, 15/15) + `AIScaffoldTests.testC01_managedDisableCloudAI_…` (app, 6/6) |
| C-02 | Real transport per provider, with streaming, errors and cancel | implemented — not yet wired (production transport stays `Unavailable` until C-05…C-07) | New package target `AIConnectivity` (the only AI networking; AIScaffold stays network-free per SCAF-02): `HTTPAITransport` (Anthropic Messages, OpenAI Chat Completions; SSE; redirects refused; ephemeral session; key in header only) + `AIPromptPayload` (what the consent sheet shows = what is sent). `HTTPAITransportTests` 11/11 (stub URLProtocol, incl. coordinator end-to-end and org hard-off), AIScaffoldContractTests 15/15, app build green. |
| C-03 | One coordinator: every AI caller goes through AIScaffold; the old `CloudAIManager` is switched off, not deleted (rule 14) | moved to 5.1 | Lint: no `URLSession` AI calls outside the transport |
| C-04 | Payload = counts/facts computed in code + cited snippets from the full index (no 500/2,000-char cuts or 20-email limit); the model only narrates | moved to 5.1 | AI answer-quality tests (counts in the answer = counts in code) |
| C-05 | Settings: key profiles in the Keychain (this device only), migration of old `cloudAI_*` keys | moved to 5.1 | Key never appears in logs/text (SCAF-03) |
| C-06 | Consent sheet shows provider, model, exact payload, counts and estimated cost; budget and usage ledger | moved to 5.1 | Consent-refusal tests |
| C-07 | Online toggle OFF by default; `maturity: .preview` capability; crash trips it off | moved to 5.1 | Default-off test |
| C-08 | Privacy page, App Privacy answers, store text, NETWORK_AND_PRIVACY_MATRIX; 10 languages | moved to 5.1 | Loc check |
| C-09 | Paid live test with an owner-authorised key; rerun B01–B06 on the candidate | moved to 5.1 | Owner provides the key |

## Order of work

V5-00…03 decisions → C-01 (small, safety) → A-01 → A-02 → P-01/P-02 (they run unattended while code work goes on)
→ C-02…C-08 → A-03 → P-04/P-05 → A-04, C-09, A-05 (owner-present) → release candidate.

## Release candidate 5.0 (1005) — 2026-12-24

What's New 5.0 (5 notes, 10 languages, `WhatsNewGateTests` 6/6): Larger Text + contrast, VoiceOver/Voice Control
(+ graph, Reduce Motion), Undo a move to Trash, the full Edit menu (Mac) / three columns on iPad (iOS).

Gate run on the candidate (Debug-Connected, My Mac): WhatsNewGate, InterfaceLocalization, AIScaffold, V3Lint,
RelationshipGraphAccessibility, TextServicesCommands, V2Cutover, ConnectedFiveJobs, ConnectedFiveJobsFixPass —
250 run, 248 passed, 1 owner-bound skip (COMP14 S/MIME keychain), **1 open: `testOPEN02_pstStreams…`**.

**OPEN-02 finding and fix (2026-12-24, owner "fix and ship"):** the app test measures the process-wide heap
inside the app test host, and the host was working on the owner's real archive (138,109 emails) during the run:
launch jobs (store ↔ index reconcile, attachment text, fidelity repair — 484 FTS shard opens), the daily AI Insights
background analysis, the window's archive load, and the attachment-text kicks from capability arming. Three runs
gave max live +51 / +391 / +457 MB. The same stream with no host (`PSTStreamMemoryTests`, package, new) holds
17 MB flat. **Fix:** `LaunchJobs.runsAtLaunch(environment:arguments:)` — false only in the unit-test host (XCTest
variable present, not a `--uitest` launch); it gates the launch jobs, the background-analysis schedule, the window's
`FourPageShell` (an empty view in that host; every launch modifier still runs) and `CapabilityWiring.kickAttachmentIndexSoon`.
Real launches and UI-test launches are unchanged. The PST test's "kept growing" check now reads the level of the last
three batches (a one-batch spike that is freed again is not retention; a leak still ends highest). After: live heap
16–29 MB flat. `ProfessionalGatingTests/testLaunchJobsSkipOnlyTheUnitTestHost` (only this method of that class run).

**Gate on the candidate (Debug-Connected, My Mac, 2026-12-24 16:59):** WhatsNewGate, InterfaceLocalization,
AIScaffold, V3Lint, RelationshipGraphAccessibility, TextServicesCommands, V2Cutover, ConnectedFiveJobs,
ConnectedFiveJobsFixPass, CapabilityMatrix, V2Search, V3Compatibility + the LaunchJobs test — **356 run, 354 passed,
0 failed, 2 owner-bound skips** (COMP14 S/MIME keychain; Release preflight). OPEN-02 PST/NSF also pass alone (2 of
3 runs; the third failed only on the one-batch spike fixed above). Note: their footprint checks are process-wide and
can still be disturbed by memory freed by earlier tests in a batch run (seen once: footprint −82…+92 MB). Mac + iOS
builds green, no new warnings.

### Owner steps before submission
1. Real-device walk: Mac, iPhone, iPad — Larger Text, VoiceOver on the graph, Reduce Motion, Edit ▸ Undo after
   moving to Trash, the Mac Edit menu's four submenus, iPad three columns (A-04).
2. (done) OPEN-02: fixed — owner chose "fix and ship" 2026-12-24.
3. Archive Release + Release-Connected in Organizer; run `Scripts/verify-no-network.sh` on the offline build and
   `Scripts/check-connected-release.sh` on the connected one; upload 1005.
4. App Store Connect: What's New text (same five notes), screenshots unchanged unless the iPad three-column layout
   should be shown; submit.
5. Optional, quiet Mac overnight: P-01/P-02 performance runs (not required — no speed claim changes in 5.0).
