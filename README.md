# bloodradio

A radio player for macOS written in [Blood](https://blood-lang.org), with the playback engine
built on AVFoundation instead of mpv. Functionally it follows
[radiogo](https://github.com/rjbudzynski/radiogo): browse the radio-browser.info directory,
search by name, save favorites, drive playback (play, pause, volume), and keep a recently-played
history — with two front-ends (a terminal UI and a native window) sharing one core.

![the desktop window](docs/gui.png)

**Status: usable MVP, development paused (2026-12-29).** Both front-ends play real stations, share `favorites.json`/`state.json`
with the Go radiogo app, and build as a double-clickable `.app`. It is a port onto a pre-alpha
compiler, so expect rough edges; see [Known gaps](#known-gaps-compared-with-radiogo) and
`TODO.md` §Resume queue for the paused-work handoff.

For coding agents: read [AGENTS.md](AGENTS.md) (repo rules and the Blood skill pointer) and
[docs/blood-notes.md](docs/blood-notes.md) (the gotchas this app cost us).

## Requirements

- Blood 0.0.26 (`curl -fsSL https://blood-lang.org/install.sh | sh`, then `~/.blood/bin` on `PATH`)
- macOS 15+ on Apple Silicon with Xcode Command Line Tools (AVFoundation + AppKit are system
  frameworks; no other packages needed)
- Network access to `all.api.radio-browser.info`
- `python3` only if you want to redraw the icon (`assets/appicon.png` is committed)

## Build and run

```sh
git clone https://github.com/rjbudzynski/bloodradio && cd bloodradio
blood build term.main -o bin/bloodradio            # terminal UI
blood build gui.main  -o bin/bloodradio-gui         # desktop window
./bin/bloodradio
./bin/bloodradio-gui
```

`blood check` (workspace root) type-checks every member; `blood test core` runs the unit tests
(24 tests: radio-browser query encoding, history banner/dedupe/URL rules, favorites + `radio.m3u`
round-trip, state round-trip with partial JSON, XDG path resolution, corrupt-file
backups, load clamping, shared-front-end state logic, search options, and `radio.m3u`
newline sanitization).

### A double-clickable `.app`

Blood emits a bare Mach-O, so the bundle is assembled by `scripts/bundle.sh` (Info.plist,
icon, ad-hoc signature):

```sh
scripts/bundle.sh                       # -> dist/Bloodradio.app
open dist/Bloodradio.app                # or double-click it in Finder
```

The script writes `Contents/Info.plist` (bundle id, version, `LSMinimumSystemVersion`,
`NSHighResolutionCapable`, and `NSAppTransportSecurity → NSAllowsArbitraryLoadsForMedia`, which
lets AVPlayer open the many plain `http://` radio streams — a bundle is subject to ATS, a bare
binary is not), copies `bin/bloodradio-gui` to `Contents/MacOS/Bloodradio`, builds
`Contents/Resources/AppIcon.icns` from `assets/appicon.png` with `sips` + `iconutil`
(`scripts/make_icon.py` redraws that PNG with no dependencies), and signs.

For distribution, give it a Developer ID and notarize:

```sh
SIGN_ID="Developer ID Application: Your Name (TEAMID)" scripts/bundle.sh
ditto -c -k --keepParent dist/Bloodradio.app dist/Bloodradio.zip
xcrun notarytool submit dist/Bloodradio.zip --keychain-profile <profile> --wait
xcrun stapler staple dist/Bloodradio.app
```

## Layout

| Member | Role |
|---|---|
| `core` | `types.blood` (Station, Sort, Playback, shared playability/volume helpers, the `Player` service), `browser.blood` (radio-browser search on `pkg/http`), `paths.blood` (XDG paths), `store.blood` (favorites + state JSON, atomic writes, `radio.m3u`, `core.Shared` frontend state and helpers), `history.blood` (station-banner detection, dedupe, 30-entry cap, URL-like-title filtering) |
| `av` | The macOS playback backend: `engine.m` (AVFoundation `AVPlayer`, ICY titles via `AVPlayerItemMetadataOutput`, live status), `av.blood` (`extern service Engine` + `layer Live: core.Player`) |
| `term` | Terminal UI on `pkg/tui`: browse / favorites / help tabs, search, sort, volume, pause, history pane |
| `gui` | Native window on `pkg/ui`: search field with clear button, sort, pill tabs, station list, now-playing / selected card, play/pause, volume slider, favorite toggle, history |
| `scripts/` | `bundle.sh` (assembles `dist/Bloodradio.app`) and `make_icon.py` (draws `assets/appicon.png`) |

`workspace.blood` holds the shared capability grants; each member's `package.blood` declares its
dependencies, pinned in `package.lock`.

## Usage

### Terminal UI keys

| Key | Action |
|---|---|
| `Tab` | cycle Browse → Favorites → Help |
| `j`/`k` or `↑`/`↓` | move selection |
| `Enter` | play the selected station |
| `p` | pause / resume |
| `+` / `-` (`=`, `_`) | volume up / down 5% |
| `/` | search by name (Enter to search, Esc to cancel, empty Enter returns to top stations) |
| `s` | cycle sort: votes → bitrate → name |
| `f` | toggle favorite on the selected station |
| `r` | reload the list |
| `q` | quit (Ctrl-C also quits) |

### Desktop window

Type in the **Search** field (searches after a short debounce; a small **✕** at its right edge
clears the query and reloads the top stations), click a station in the list (the selected row is
filled with the accent colour), then use **Play**, **Pause/Resume**, **☆/★ Favorite** and the
volume slider; **Sort** cycles the order and the **Browse** / **Favorites** pill tabs switch the
list. Recently played entries appear under the controls. All controls are `ui.kit` widgets
(themed buttons, pill tabs, slider) rather than bare text; the window leaves 46 pt above the
header for the traffic lights.

The panel on the right describes the station **currently playing** (heading `Now playing: …`);
before playback starts it shows the station selected in the list (heading `Selected: …`).
**Play** and **☆/★ Favorite** both act on the station **selected in the list** (the same target
rule as the terminal UI's Enter/`f`) — the panel is display-only. The header reflects the
player's state (`idle` / `loading` / `playing` / `paused` / `failed`) plus the current ICY
title; a 400 ms `ui.Cmds.after` poll chain starts with the first UI message and repolls the
player, records new tracks and saves state.

## Files

Both front-ends read and write the same files the Go radiogo app uses, so state is shared:

| File | Purpose |
|---|---|
| `$XDG_CONFIG_HOME/radiogo/favorites.json` | saved favorites |
| `$XDG_CONFIG_HOME/radiogo/state.json` | volume, active tab, search query, sort, selected station, history |
| `$XDG_CONFIG_HOME/mpv/radio.m3u` (default `~/.config/mpv/radio.m3u`) | compat playlist, rewritten on every favorites save |

(`$XDG_CONFIG_HOME` defaults to `~/.config`.)

## Playback engine notes

- `av/engine.m` is main-thread affine: `AVPlayer` is created and driven on the app's main thread.
  The native window runs a Cocoa run loop, so it needs nothing extra; the terminal UI calls
  `av_pump_ms` in its 250 ms tick so AVFoundation's run-loop callbacks are delivered while the
  TUI owns the main thread.
- Status is read live from `AVPlayerItem` / `AVPlayer`; the current ICY `StreamTitle` comes from
  an `AVPlayerItemMetadataOutput` delegate writing a mutex-protected buffer. Only
  `icy/StreamTitle` items count — ICY streams also send `icy/StreamUrl` in the same group, and
  some broadcasters put an image or home-page URL there (Live365 sends a cover-art or
  `blankart.jpg` URL on every stream; about 8% of a random station sample had any URL in
  `StreamUrl`, ~75% had a usable `StreamTitle`). URL-looking titles are dropped in `core` as
  well, so a station's blank-art link can never land in the history.
- Pause is `AVPlayer pause` (live stream buffering resumes on play); volume maps 0–100 to
  `AVPlayer.volume`.

## Known gaps compared with radiogo

- **Synchronous directory traffic**: startup, sort, reload, and committed
  searches block the UI thread (up to the 15 s request timeout). Async fetch
  via worker threads is deferred — see TODO.md §3 / `spike/async-fetch` for the
  Blood 0.0.26 evidence.

- **Codec coverage**: AVFoundation plays MP3, AAC/AAC+ and HLS streams (~99% of the
  radio-browser directory); Ogg Vorbis stations (~0.7%) do not play. mpv played everything.
- **FLAC is partial**: `AVPlayer` plays a seekable FLAC file over HTTP (e.g. Radio Paradise
  Serenity: `item.status == ReadyToPlay`, playing) but fails on a live, non-seekable FLAC
  stream (e.g. `https://iradio.fi/klasu.flac`, chunked with no Range support: status Failed).
  There are only ~6 FLAC stations in the directory (0.008%). A real fix is a second playback
  path: `pkg/flac` has a frame-level streaming decoder (`flac.Decoder.from_stream_header` +
  `decode_frame_into`) and `pkg/http` has a streaming client (`HttpStream.next_chunk`), so a
  Blood-side pump could feed PCM to a native AudioQueue sink in `av/engine.m`; the current
  `Player` service is AVFoundation-only.
- **No category browser** (radiogo's `c` for tags/countries/languages/codecs).
- **No Linux/Windows backend**: `av` is AVFoundation only.
- **`.app` bundling is not built into Blood**: `scripts/bundle.sh` in this repo does it for
  macOS (Info.plist, icon, ad-hoc or Developer ID signature); notarization is the manual
  `notarytool` step above, and there is no DMG/installer tooling.
- **GUI niceties**: no URL/hyperlink widget (the homepage is shown as text); the station list
  is centred `ui.kit` buttons; no artwork/favicon display (the directory has a `favicon` for
  ~60% of stations and Live365 streams carry cover-art URLs, both unused).
- Status can read `loading` for a while on slow streams before it flips to `playing`.
- Blood is pre-alpha: expect API changes between compiler releases (this targets v0.0.26).

## License

MIT — see [LICENSE](LICENSE).
