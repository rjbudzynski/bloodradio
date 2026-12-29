# bloodradio

A radio player for macOS written in [Blood](https://blood-lang.org), with the playback engine
built on AVFoundation instead of mpv. Functionally it follows
[radiogo](https://github.com/rjbudzynski/radiogo): browse the radio-browser.info directory,
search by name, save favorites, drive playback (play, pause, volume), and keep a recently-played
history — with two front-ends (a terminal UI and a native window) sharing one core.

## Requirements

- Blood 0.0.26 (`curl -fsSL https://blood-lang.org/install.sh | sh`, then `~/.blood/bin` on `PATH`)
- macOS 15+ on Apple Silicon with Xcode Command Line Tools (AVFoundation + AppKit are system frameworks)
- Network access to `all.api.radio-browser.info`

## Build and run

```sh
cd ~/github.com/bloodradio
blood build term.main -o bin/bloodradio            # terminal UI
blood build gui.main  -o bin/bloodradio-gui         # desktop window
./bin/bloodradio
./bin/bloodradio-gui
```

`blood test core` runs the unit tests. `blood check` (workspace root) type-checks every member.

## Layout

| Member | Role |
|---|---|
| `core` | Station/category types, radio-browser client (`pkg/http` + `@derive(std.Json)`), XDG paths, favorites + state JSON (atomic writes, `radio.m3u`), history rules (banner detection, dedupe, 30 entries), and the `Player` service interface |
| `av` | The macOS playback backend: `engine.m` (AVFoundation `AVPlayer`, ICY titles via `AVPlayerItemMetadataOutput`), `extern service Engine`, and `layer Live: core.Player` |
| `term` | Terminal UI on `pkg/tui` (browse / favorites / help tabs, search, sort, volume, history pane) |
| `gui` | Native window on `pkg/ui` (search field, sort, tabs, station list, details, play/pause, volume, favorite toggle, history) |

`workspace.blood` holds the shared capability grants; each member's `package.blood` declares its
dependencies.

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

Type in **Search** (searches after a short debounce), click a station in the list, then
**Play** / **Pause**, **Vol +** / **Vol −**, **☆ Favorite**; **Sort** cycles the order and the
**Browse** / **Favorites** buttons switch the list. Recently played entries appear under the
controls.

## Files

Both front-ends read and write the same files the Go radiogo app uses, so state is shared:

| File | Purpose |
|---|---|
| `$XDG_CONFIG_HOME/radiogo/favorites.json` | saved favorites |
| `$XDG_CONFIG_HOME/radiogo/state.json` | volume, active tab, search query, sort, selected station, history |
| `~/.config/mpv/radio.m3u` | compat playlist, rewritten on every favorites save |

(`$XDG_CONFIG_HOME` defaults to `~/.config`.)

## Playback engine notes

- `av/engine.m` is main-thread affine: `AVPlayer` is created and driven on the app's main thread.
  The native window runs a Cocoa run loop, so it needs nothing extra; the terminal UI calls
  `av_pump_ms` in its 250 ms tick so AVFoundation's run-loop callbacks are delivered while the
  TUI owns the main thread.
- Status is read live from `AVPlayerItem` / `AVPlayer`; the current ICY `StreamTitle` comes from
  an `AVPlayerItemMetadataOutput` delegate writing a mutex-protected buffer.
- Pause is `AVPlayer pause` (live stream buffering resumes on play); volume maps 0–100 to
  `AVPlayer.volume`.

## Known gaps compared with radiogo

- **Codec coverage**: AVFoundation plays MP3, AAC/AAC+ and HLS streams (~99% of the
  radio-browser directory); Ogg Vorbis stations (~0.7%) do not play. mpv played everything.
- **No category browser** (radiogo's `c` for tags/countries/languages/codecs).
- **No Linux/Windows backend**: `av` is AVFoundation only.
- **No `.app` bundle**: `blood build` emits a bare Mach-O; Info.plist, icon, codesign and
  notarization are not automated. Run the binary from the terminal (or wrap it yourself).
- **GUI niceties**: the volume control is buttons rather than a slider, and no URL/hyperlink
  widget (homepage is shown as text).
- Status can read `loading` for a while on slow streams before it flips to `playing`.
- Blood is pre-alpha: expect API changes between compiler releases.
