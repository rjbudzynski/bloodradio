# AGENTS.md — bloodradio

Instructions for coding agents working in this repository. Read this file, then the Blood
agent skill that ships with the installed toolchain.

## Read first

- **Blood agent skill** (syntax, `std` signatures, language rules) — installed with the compiler:
  `~/.blood/toolchains/v*/share/skill/SKILL.md` and its
  `references/{language,errors,traps,packages}.md`, plus `blood guide <topic>`
  (`packages`, `ffi`, `effects`, `concurrency`, `testing`, `ui`, `traps`, `upgrading`).
- **`docs/blood-notes.md`** (this repo) — the gap-fill: manifests, linear handles, `pkg/ui` and
  `pkg/tui` wiring, the AVFoundation engine, verification recipes. Written from building this app.
- **The compiler is the authority.** When a doc, the skill prose or this file disagrees with the
  toolchain, trust `blood show --sig <sym>` / `blood map --sig` and the diagnostics. The bundled
  skill text can lag the shipped package: v0.0.26 has `ui.run`, not `ui.app.run`.
- Blood is pre-alpha (v0.0.26): no back-compat between releases; syntax breaks across versions.

## Build, test, run

Needs macOS 15+ arm64, Xcode Command Line Tools, Blood 0.0.26 (`~/.blood/bin` on `PATH`).

```sh
blood check                              # type-check all four members
blood test core                          # 24 unit tests
blood build term.main -o bin/bloodradio  # terminal UI
blood build gui.main  -o bin/bloodradio-gui
scripts/bundle.sh                        # -> dist/Bloodradio.app (see docs/blood-notes.md)
```

`bin/` and `dist/` are gitignored build outputs. Never commit them.

## Repo map

| Member | What lives there |
|---|---|
| `core/` | `types.blood` (Station, Sort, Playback, `Player` service), `browser.blood` (radio-browser API), `paths.blood` (XDG paths), `store.blood` (favorites/state JSON, `radio.m3u`, `Shared` frontend state/helpers), `history.blood` (dedupe, banner + URL-title filtering). Has all 24 tests. |
| `av/` | The only FFI member. `engine.m` (AVFoundation `AVPlayer`, ICY titles), `av.blood` (`extern service Engine` + `layer Live: core.Player`). |
| `term/` | Terminal UI (`pkg/tui`): `app.blood` state + logic, `main.blood` view, keys, 250 ms tick task. |
| `gui/` | Native window (`pkg/ui`): `app.blood` state + logic, `main.blood` view + messages. |
| `scripts/` | `bundle.sh` assembles `dist/Bloodradio.app`; `make_icon.py` redraws `assets/appicon.png`. |

Shared behaviour goes in `core/` (both front-ends must behave the same); keep UI-only state in
`term`/`gui`. `gui` and `term` both read/write the same JSON files.

## Rules of the road

- **Do not touch the user's live app state.** `~/.config/radiogo/*` and `~/.config/mpv/radio.m3u`
  are real. Point any manual run or probe at an isolated dir: `XDG_CONFIG_HOME=$(mktemp -d)`.
- **Dependency / capability changes** happen in three places, then `blood pkg lock`:
  `Dep` in the member's `package.blood` (re-declares the target's full cap list), `Grant` only
  in root `workspace.blood`, and `blood pkg add NAME` prints the lines to paste (it doesn't edit).
- **Native code stays in `av/`.** `engine.m`, the `extern service Engine` and its symbol
  allowlist live only in `av/`. `term`/`gui` carry a bare `ffi: Ffi {}` (their `main` runs
  through `pkg/tui`/`pkg/ui` C entry points) — that is fine. Host services still come via
  bundles: never list `std.sys.Stdio` or `std.sys.Clock` in `provide`; `http.Client.Host`
  already includes `std.sys.Host` (listing both is `ambiguous_provider`).
- **Tests** live beside `core` code (inline `test` blocks in the same file): `provide { std.sys.MemFs,
  std.sys.Env.Test }` for files, `std.sys.Clock.Fixed` for time. Add a test for behaviour changes.
  All 24 tests are currently in `core`; see `TODO.md` §Test gaps for the remaining seams.
- No new dependencies for what `std`/first-party `pkg` already ship (http, json, tui, ui, flac).
- Prefer the compiler's hints: most diagnostics name the exact fix (`write { f => ... }`,
  `add needs { ... }`, `pass x.clone() here`). Read the first error only; cascades are noise.
- Comments and identifiers in English; no emoji in code.

## Verification protocol (what "done" means here)

1. `blood check` — all members clean.
2. `blood test core` — pass; new logic has a test.
3. `blood build term.main … && blood build gui.main …` — both link.
4. Behaviour you touched, exercised for real:
   - TUI: drive the binary under a pty with an isolated `XDG_CONFIG_HOME` (see
     `docs/blood-notes.md` §Verification for the script snippet).
   - GUI: run it with an isolated `XDG_CONFIG_HOME`, inspect the macOS accessibility tree and a
     screenshot; `AXPress` on buttons works, text fields need a real click. Seed
     `state.json` to test search without typing.
5. If you changed `av/engine.m`, rebuild both binaries (and `scripts/bundle.sh` if you touched
   `gui/`); the `.app` on disk is stale until then.
6. `git status` clean of build output; commit message says what and why (user-visible behaviour).

## Language and API gotchas

Full table in `docs/blood-notes.md`; the five that bite every time:

- `let` is mutable (no `let mut`); `_ = x` is illegal (`let _ = x`); no `b'a'` byte literals.
- Parameters are read borrows: to store/return an owned value, declare `move x: T` on the
  function and pass `move x` at the call site, or `.clone()` the value. `for x in move xs`
  needs an owned `Vec`.
- Closures are `{ x => ... }`; if the callee's parameter is declared `move`, write
  `{ move x => ... }` (interpolated strings must `clone`).
- Linear values (`Channel`, `Sink`, `Task`) must be consumed exactly once on every exit path;
  see the tick-task recipe in `docs/blood-notes.md`. Note the known resume item:
  `term.tick_loop` currently exits on any `try_send` error — distinguish
  `Full` (skip a cycle) from `Closed` (exit) when work resumes.
- Slicing `str` with `s[i..j]` traps on UTF-8 boundaries at runtime; iterate `.chars()` and
  `std.text.push_scalar`, or decode bytes with `std.text.from_utf8_slice(...) ?? ""`.

## Reference: current behaviour contract

- One stream at a time; `core.Player.play(url, volume)` replaces any stream.
- Favorites/state files are compatible with the Go radiogo app; history keeps 30 entries,
  newest first, skip duplicates and station-name banners, and never URL-looking titles.
- ICY title: only `icy/StreamTitle`; ignore `icy/StreamUrl` (often jpeg art) and any `http(s)://`
  title. Empty title is normal (many streams send none).
