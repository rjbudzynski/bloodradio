# TODO — code review handoff (2026-12-29)

> **Paused checkpoint (2026-12-29, after P3 sweep commit `1f88c58`).**
> Development is paused with `main` clean and synchronized with origin.
> Resume by reading this file, `AGENTS.md`, and `docs/blood-notes.md`,
> then running the verification commands in §Verification protocol.
> Do not merge `spike/async-fetch` (`5f7ff08`, pushed for reference):
> it is a DO-NOT-MERGE prototype proving the async delivery plumbing while
> showing worker-thread HTTP hangs in Blood 0.0.26.
>
> Current verified baseline on `main` at the pause:
>
> - `blood check` — clean, all four members
> - `blood test core` — 24/24 pass
> - `blood build term.main` / `blood build gui.main` — both link
> - `blood lint` — exit 1, 11 findings (pre-existing classes; see
>   §Resume queue for the current list)
> - `scripts/bundle.sh` — builds and signs `dist/Bloodradio.app`
>
> First resume targets are listed in §Resume queue below.

Review of the whole project. Findings below are from inspection, cross-checked
with the toolchain. P1 = fix first, P2 = next, P3 = when convenient.
The original review baseline and findings are retained as history; items
completed since then are marked DONE and the current pause/resume state is in
§Resume queue.

## Baseline verified at review time

- `blood check` — clean, all four members
- `blood test core` — initially 9/9 pass; **24/24 pass at the pause checkpoint**
- `blood build term.main` / `blood build gui.main` — both link
- `blood lint` — exit 1 at both checkpoints. At the pause checkpoint it reports
  11 findings: `silent_catch` in `core/store.blood` (`ensure_dir`,
  `backup_corrupt`, two favourities writes, `save_state`), `silent_catch` in
  `core/browser.blood` (`get_ua`, documented fallback), needless clones in
  `core.m3u_text` and `gui.details`, `swappable_str_params` on
  `core.record_track`, and `unused_needs` on `term.tick_loop`.
- No live GUI/TUI run was done for the initial review; the subsequent
  implementation commits were verified per the protocol in `AGENTS.md` /
  `docs/blood-notes.md` (isolated `XDG_CONFIG_HOME`, pty for TUI,
  accessibility/state-file checks for GUI). GUI AX probing remains flaky for
  background-launched processes; prefer state-file evidence plus process
  liveness when AX window addressing is unreliable.

## What's good (keep doing this)

- `core.Player` service seam (`core/types.blood` → `av/av.blood` →
  `av/engine.m`) contains AVFoundation in the only FFI member.
- Defense in depth on ICY metadata: engine accepts only `StreamTitle`
  and drops `http(s)://` values (`av/engine.m`); core re-filters URLs
  and station banners (`core/history.blood`). Best tests live here.
- Atomic writes (`write_atomic`) for favorites/state/m3u.
- Byte-wise percent-encoding in `core/browser.blood` is correct for
  multibyte input and tested.
- TUI tick-task linear-handle choreography (`term/main.blood`) consumes
  `Sink`/`Channel`/`Task` on every path.

---

## P1 — state persistence is incomplete and lossy

### 1. GUI rarely persists tab / sort / query / selection; no quit flush

- `gui/app.blood` `persist()` writes volume, tab, query, sort, selected
  station, history — but only volume changes, favorite toggles, play,
  and new-track recording set `dirty`.
- `gui/main.blood` `.Tab`, `.CycleSort`, `.Select`, `.SearchNow`,
  `.ClearSearch` do not set `dirty`.
- `poll()` (`gui/app.blood`) only saves a pending `dirty` on the next
  400 ms tick, and `gui/main.blood` `main()` has no quit-time flush.
  Result: those settings survive only if an unrelated dirty event
  happens first; closing within 400 ms of a volume change loses it too.
- TUI: `q` persists (`term/main.blood`), but Ctrl-C exits via the
  runtime's `Action.None` handling without `persist`, and sort/tab/
  search changes never set `dirty` there either.

Fix: set `dirty = true` on every state-changing message in GUI
(`Tab`, `CycleSort`, `Select`, `SearchNow`, `ClearSearch`, `Volume`)
and on sort/tab/search-commit in TUI; flush `persist` on GUI quit if
the framework offers a close hook, otherwise rely on the tick but note
the ≤400 ms window. Add a regression test at the pure-logic level if
the persist mapping moves to `core` (see P2 #7).

### 2. Corrupt store files are silently destroyed; save errors swallowed

- `core/store.blood` `load_favorites`: read/decode failure → `[]`. The
  next favorite toggle then overwrites a recoverable `favorites.json`
  with a one-element list. Same pattern in `load_state` → `State.new()`.
- `save_favorites` / `save_state` catch-all arms return `false`
  (5× lint `silent_catch`, incl. `ensure_dir` and `core/browser.blood`
  `get_ua`); callers discard even that (`let _ = core.save_favorites(...)`
  in both front-ends). `radio.m3u` is written *before* `favorites.json`,
  so the two can diverge with no signal to the user.

Fix: on undecodable existing file, rename/backup it (e.g.
`favorites.json.bak`) before any overwrite, and surface save failure in
the existing UI `message` field instead of `let _ =`. Consider writing
`favorites.json` first, then the m3u.

---

## P2 — correctness and UX risks

### 3. All directory traffic is synchronous on the UI thread

- `core.refresh()` equivalents in `term/app.blood` / `gui/app.blood`
  call `core.search` inline from `init` (before `tui.run` / `ui.run`
  even start) and from every key/message handler.
- 15 s timeout in `core/browser.blood` `api_get`. A slow/dead directory
  freezes the UI up to 15 s; in the TUI it also starves the
  `av_pump_ms` tick that delivers ICY metadata.

Fix (structural): async fetch with a loading state — dispatch the HTTP
request off the event thread and deliver results as a message. This
one change fixes startup, sort, search, and reload freezes together.
Until then, at minimum don't block `init` before the first frame.

**Status (2026-12-29): DEFERRED — spiked, blocked on toolchain.**
Branch `spike/async-fetch` (kept for reference) prototyped the TUI half:
fork a `PoolTasks` worker → `core.fetch_outcome` → send `Msg.Results(gen)`
into the existing inbox `Sink` + `terminal.Waker` wake (same pattern as
`tick_loop`); `init` no longer blocks and the first frame renders with a
`loading…` state. The delivery plumbing works (diagnostic message arrived
at ~0.3 s). **But the HTTP exchange never completes from a worker thread
with either client**: `http.Client.Live` connects (ESTABLISHED :443) and
parks in `__ulock_wait2` inside the client; `http.Client.Reactor`
resolves/connects (91.98.4.78:443) but both pool threads sit in sync-waits
with no leader polling. The same call on the main thread returns in
~0.2–2 s. Decision: keep the synchronous fetch (option #1) and revisit
when the toolchain's worker HTTP/poller story matures — possibly file
upstream with the `sample` evidence. Fallback if wanted: defer the first
fetch to the first Tick/poll (still synchronous, but after first paint).

### 4. An unplayable station is recorded as played

- `play_selected` (both front-ends) accepts any `url_resolved`.
- `av/av.blood` `Live.play` never returns its declared
  `core.PlaybackError`; an invalid URL makes `NSURL` nil and
  `av/engine.m` returns silently after `stop`, leaving status `Idle` —
  but the caller already set `now_station` and prepended a history row.

Fix: validate non-empty/parseable URL in the `av.Live.play` layer and
`fails { PlaybackError }` before touching history; only record the
station-switch row after a successful start.

### 5. Persisted `volume` / `active_tab` trusted raw; `selected_station` never restored

- Both `init`s assign `saved.volume` and `saved.active_tab` unclamped.
  `volume: 200` displays as 200 (engine clamps, but `> i32::MAX` wraps
  in `to_i32()` in `av/av.blood`). `active_tab: 99` puts the GUI tabs
  widget out of range; the TUI renders Help and recovers only on Tab.
  `browse_sort` is validated via `sort_from_name` — do the same here:
  clamp volume to 0–100, tab to the valid range, in `core.load_state`
  so both front-ends inherit it.
- `selected_station` is written by both `persist`s but never read:
  `init` resets `sel = 0` after refresh. Either restore selection by
  uuid/url after the first successful fetch, or document that the
  field is radiogo-compat write-only.

### 6. mpv playlist escapes XDG isolation

- `core/paths.blood` `mpv_playlist_path` always targets
  `$HOME/.config/mpv/radio.m3u`, ignoring `XDG_CONFIG_HOME` that
  `config_dir()` honours.
- `AGENTS.md` tells developers to probe with a scratch
  `XDG_CONFIG_HOME` to protect live state — but toggling a favorite in
  such a probe still overwrites the real `~/.config/mpv/radio.m3u`
  (`core/store.blood` `save_favorites`).

Fix: honour `XDG_CONFIG_HOME` when set (default behaviour unchanged).
Update the paths test and the README "Files" table accordingly.

### 7. Front-end duplication already diverging — move shared logic to core

- `refresh`, `play_selected`, `bump_volume`, `persist`, `init`,
  `status_label` are copy-pasted between `term/app.blood` and
  `gui/app.blood`, against the "shared behaviour goes in core" rule.
- Visible divergence: TUI `history_label` parses RFC3339 and localizes
  (`term/app.blood`), while GUI's and the TUI's own `row_label` slice
  `[11..16]` from the stored string (`gui/app.blood`,
  `term/main.blood`) — same history shows different times.
- GUI target inconsistency: Play acts on the *selected* station but
  Favorite acts on the *panel* (playing) station
  (`gui/app.blood` `play_selected` vs `toggle_favorite`/`panel_station`).
  Decide one target rule and document it (README currently describes
  the panel/Favorite half only).

Fix: extract pure shared logic into `core` (volume clamp, state
mapping for persist, poll→history recording, one `history_label`),
leave only UI state in `term`/`gui`. Add tests beside the extracted
code — this is also where P1 #1 and P2 #5 regression tests belong.

### 8. Stale ICY titles can land on the wrong station

- `av/engine.m` metadata delegate ignores which output delivered the
  group (`(void)output`); callbacks arrive on a serial queue. A group
  from the previous stream delivered after a switch/clear can
  repopulate the title buffer, and the poll then records it under the
  new `now_station` (history pollution).

Fix: tag title writes with a generation counter (incremented on
play/stop, checked under `gTitleLock`), or have the delegate verify
`output == engine.meta` via a back-reference to the engine.

### 9. GUI "debounce" fires once per keystroke

- Every `.Search` schedules `SearchNow` 600 ms out with no generation
  token (`gui/main.blood`). Results stay correct (each timer reads
  current `s.query`), but typing "jazz" issues up to four fetches and
  repeatedly resets selection.

Fix: `search_gen: u64` in GUI state; increment per keystroke, ignore
stale `SearchNow` generations.

---

## P3 — smaller issues and dead code

Status (2026-12-29): all items below resolved in the P3 sweep commit —
TUI search accepts any printable scalar with radiogo-style prefill/Esc
semantics; `clean_history` caps at 30; `record_track` guards empty
titles; `[11..16]` slicing removed from `history_label`; `fold()`
comment corrected; name sort is ascending like radiogo
(`browseSortNameAsc`); `m3u_text` flattens CR/LF; engine title
truncation backs off to a UTF-8 boundary; `get_ua` fallback documented;
dead code deleted (`categories`/`search_category`/`search_name`/`top`
+ `Category`/`CategoryKind`, `Player.stop`, `Engine.debug`/`av_debug`,
GUI `VolumeUp`/`VolumeDown` + orphaned `gui.bump_volume`); bundle.sh
builds Info.plist via `plutil` (no heredoc interpolation). Three of
the four test-gap suggestions landed (clean_history cap, clamp-on-load
already in P1, pure-logic tests in P2 #7); remaining suggestion:
`http.Client.Stub` request test for `core.search`.

- [x] **TUI search is ASCII-only** (`term/main.blood` accepts codes
      32–126): can't type "nowy świat" in the TUI though core encodes
      it. `/` also clears the query immediately, so Esc "cancel" can't
      restore it.
- [x] **History times sliced, not validated**: `entry.time[11..16]` in
      three places assumes ASCII RFC3339; a corrupt multibyte `time`
      in `state.json` can trap (`utf8_boundary`, see
      `docs/blood-notes.md`). `clean_history` also doesn't cap length —
      the 30-entry limit applies only on prepend, so an oversized
      loaded history is re-saved verbatim. Validate + truncate in
      `clean_history`; add the missing empty-title guard to
      `record_track` itself (`core/history.blood`) instead of relying
      on callers.
- [x] **`fold()` comment overclaims** (`core/history.blood`): non-ASCII
      scalars pass through, so `Ś ≠ ś ≠ S`; the banner test passes via
      the 60% common-prefix heuristic, not folding. Fix comment or fold.
- [x] **Name sort is Z→A**: both front-ends hardcode `reverse: true`
      with `order=name`. Confirm inherited radiogo intent; if not,
      `reverse = sort != .Name`.
- [x] **`m3u_text` newline injection** (`core/store.blood`): station
      names/URLs from the API aren't sanitized; embedded `\n` corrupts
      or spoofs playlist entries.
- [x] **512-byte title truncation can split UTF-8** (`av/engine.m`),
      and Blood then drops the whole title (`from_utf8_slice ?? ""` in
      `av/av.blood`). Truncate on a scalar boundary.
- [x] **`get_ua` silent catch** drops the User-Agent header on failure
      (`core/browser.blood`); the directory may rate-limit UA-less
      clients. At least lint-allow with a comment.
- [x] **Dead code** (delete or wire up):
  - `core.categories()` / `search_category()` — no callers; country/
    language paths ignore `limit` while tag/codec honour it
    (`core/browser.blood`).
  - `search_name()` / `top()` — unused by front-ends (they call
    `core.search` directly).
  - `core.Player.stop()` — never called; no stop control in either UI.
  - `av.Engine.debug()` / `av_debug` — diagnostic only, unused.
  - GUI `VolumeUp` / `VolumeDown` message variants — slider only.
  - TUI `history_label` (`term/app.blood`) — superseded by `row_label`.
- [x] **`scripts/bundle.sh` nits** (dev-only, low priority): env
      `VERSION`/`BUNDLE_ID` interpolated unescaped into the Info.plist
      heredoc (`plutil -lint` catches malformed XML, not semantics);
      `SIGN_ID=""` falls into the Developer ID branch and fails.

## Test gaps (cross-cutting)

At the pause checkpoint, all 24 tests live in `core`. Covered now: volume/tab
clamping on load, corrupt-file backup, clean-history cap, empty-title guard,
`m3u_text` sanitization, shared pure logic extracted under P2 #7, path
resolution, and history rules. Still useful to add, cheapest first:

1. `http.Client.Stub` test that `core.search` builds the expected request and
   handles representative success/failure responses.
2. Front-end pure-transition tests if logic is moved behind testable seams:
   GUI debounce generation and TUI edit-buffer/Esc/Unicode behavior.
3. AV-layer/engine tests where a Blood-side seam exists; keep native engine
   verification as a manual isolated-config smoke test unless a stable test
   harness is available.

## Suggested order of work

Items 1–4 and 6–7 are done on `main` at the pause checkpoint. Item 5 is
deferred as described above.

1. ~~P1 #1 + P2 #5 — dirty flags / quit flush / load clamping~~ DONE
2. ~~P1 #2 — corrupt-file backup + surface save failures~~ DONE
3. ~~P2 #4 + P2 #6 — URL validation before history; XDG for mpv playlist~~ DONE
4. ~~P2 #7 — deduplicate front-end logic into `core`~~ DONE
5. ~~P2 #3 — async directory fetches~~ DEFERRED (spiked 2026-12-29 on
   `spike/async-fetch`: worker HTTP hangs with both `http.Client.Live`
   and `http.Client.Reactor` in Blood 0.0.26; delivery plumbing proven.
   Keep synchronous fetch; revisit when the toolchain matures.)
6. ~~P2 #8, P2 #9 — engine title generation, GUI search generation~~ DONE
7. ~~P3 sweep + test-gap additions~~ DONE except the optional stubbed-HTTP
   test noted under Test gaps.

## Resume queue (post-pause review, 2026-12-29)

These were identified in the end-of-session review and are **not yet fixed**.
Start here on resume, treating each as a separate change with its own test:

1. **TUI tick loop dies on `Full`.** `term/main.blood` `tick_loop` returns on
   any `try_send` error; distinguish `Full` (skip/retry next cycle) from
   `Closed` (exit). A ≤15 s synchronous search can fill the 16-slot inbox and
   permanently stop engine pumping/status/title updates while keys still work.
2. **History-at-cap may not persist.** `core.record_new_track` reports change
   by length; at 30 entries a prepend+drop leaves length unchanged, so polls
   do not mark dirty. Detect by newest-row identity/content instead.
3. **URL validation is prefix-only.** `core.playable_url` accepts
   `https://` with no host and other malformed values; `av.Live.play` then
   reports success even if `NSURL` creation fails in `engine.m`. Require a
   parseable URL with a host, and make the engine boundary fail before
   `note_station_switch` when construction fails.
4. **Read failures bypass corrupt backup.** `load_favorites`/`load_state`
   treat `exists`/`read_text` failures (including invalid UTF-8) as
   missing/empty, so no `.bak` is made before a later save overwrites the file.
   Back up any existing-but-unreadable store file when possible.
5. **Poll-time persist failure loses retry intent.** Both poll loops clear
   `dirty` regardless of `persist` result. Clear only on success (or keep a
   retry flag), and consider distinguishing partial `save_favorites` success
   (`favorites.json` written, `radio.m3u` failed) in the user message.
6. **External display text is unsanitized.** API/stream strings (names, tags,
   URLs, titles) flow into both UIs' text leaves. Decide on control-character
   stripping/escaping at the core boundary or use framework untrusted-text
   leaves where available; do not assume a proven exploit without tracing the
   leaves.
7. **Test seams.** Add the `http.Client.Stub` search test; add front-end
   transition tests if seams are introduced. There is still no CI.
8. **Lint debt (11 findings at pause).** `silent_catch` in
   `core/store.blood`/`core/browser.blood` (several are intentional bool
   fallbacks — name expected failures or document), needless clones in
   `core.m3u_text` and `gui.details`, `swappable_str_params` on
   `core.record_track`, `unused_needs` on `term.tick_loop`.
9. **FFI contract note.** `av.Engine` is declared `shareable` while
   `engine.m` is main-thread affine with an unsynchronized lazy singleton.
   Current callers are UI-thread only; document that constraint or narrow the
   service contract if the toolchain allows.
10. **Accepted product limits.** Synchronous directory fetch (P2 #3 deferred),
    AVFoundation codec limits (Ogg/live FLAC), no category browser, no
    Linux/Windows backend, manual signing/notarization, no CI.

## Verification protocol for whoever picks this up

Per `AGENTS.md`: `blood check`, `blood test core`, build both
front-ends; TUI under a pty and GUI via accessibility tree + screenshot —
always with an isolated `XDG_CONFIG_HOME`, and unset `HOME` for destructive
probes (the real `std.sys.Env` layer may ignore a harness `HOME` override;
see `docs/blood-notes.md`). The mpv playlist now honours XDG too. Rebuild the
`.app` via `scripts/bundle.sh` if `gui/` or `av/engine.m` changes. At the pause
checkpoint the expected results are: check clean, **24/24 tests pass**, both
builds link, lint exit 1 with the 11 findings listed in §Resume queue.
