# Blood notes — what the bundled skill doesn't tell you

Field notes from building bloodradio on Blood 0.0.26 (macOS arm64). The compiler's own
`share/skill/SKILL.md` covers syntax and `std`; this file covers the things that cost
compile-error round-trips or silent bugs here. When in doubt, `blood show --sig <sym>` wins.

**Pause checkpoint (2026-12-29):** `main` is clean and synchronized with origin at
`1f88c58`. `blood check` is clean, `blood test core` passes 24/24, both front-ends
build, and `scripts/bundle.sh` builds the `.app`. `blood lint` still exits 1 with
11 known findings (see `TODO.md` §Resume queue). The do-not-merge
`spike/async-fetch` branch (`5f7ff08`, pushed for reference) contains the async
fetch prototype and the worker-HTTP hang evidence summarized below.

## 1. Workspace and manifests

- `workspace.blood` lists members and holds **all** `Grant`s. A member's `package.blood` may
  not carry `grants` (`grants are approved only in the root workspace.blood or package.blood`).
- Every workspace member needs a `package.blood` *and* at least one `.blood` file.
- Every `Dep` re-declares its target's full cap set. `core` depends on `http`, so the `http`
  caps (`Clock, Fs, Net, Process, Random, Scheduler`) appear on `core`'s own `Dep { http }` and
  again on every `Dep { name: "core" }` in `term`/`gui`. Same for `av` (`allow_ffi: true` too).
- `blood pkg add NAME` never edits files; it prints the `Dep { … }` line to paste and the
  `Grant { via: […], caps: […] }` line for `workspace.blood`; then `blood pkg lock`.
- A `Dep` naming a package you import (e.g. `terminal`, `ui.tokens`) must be a **direct** dep of
  the member that names it (`undeclared_dep`), even when another dep already pulls it in.
- Every member's entry file must declare `namespace <package-name>` (`namespace gui` in
  `gui/main.blood`), or `blood build gui.main` says `expected exactly one build entry`.
- `av` is the only member with `c_sources`/`symbols` (the Objective-C engine and its `extern
  service`). `term` and `gui` declare a bare `ffi: Ffi {}` because their `main` runs on
  `pkg/tui`/`pkg/ui` C entry points; their `main`s provide bundles (`http.Client.Host`, …)
  normally. What is not allowed is listing host services (`std.sys.Stdio`, `std.sys.Clock`) by
  hand in `provide` — see §2.

## 2. Services and `provide`

- `std.sys.Host` is the bundle of all host layers. `http.Client.Host` is a bundle that
  *includes* `std.sys.Host`, `std.tasks.PoolTasks` and `http.DnsLookup`. Do not list members of
  a bundle beside it: `provide { std.sys.Host, http.Client.Host }` → `ambiguous_provider`.
- `provide { std.sys.Stdio }` or `{ std.sys.Clock }` in `main` is `unsupported construct`
  (host services come in through `std.sys.Host` or `http.Client.Host`, or `std.sys.Host` in tests).
- Tests: `provide { std.sys.MemFs, std.sys.Env.Test }`; `std.sys.Env.Test.set("XDG_CONFIG_HOME",
  "/cfg")`; `std.sys.Clock.Fixed`; `http.Client.Stub(...)`.
- Inside a `layer`, sibling ops are not in scope bare: call them qualified
  (`Engine.status()`, not `status()`).
- `provide { av.Live, av.Engine }` wires the `core.Player` service to the FFI engine; with
  `http.Client.Host` it becomes
  `provide { http.Client.Host, ui.WindowHost, av.Live, av.Engine }` (GUI) or
  `provide { http.Client.Host, std.os.Libc, std.os.ExitCleanup, terminal.HostSys,
  terminal.TermWakeCtlSys, terminal.TermWakeSys, av.Live, av.Engine }` (TUI).

## 3. Owned values, parameters, linear handles

- Parameters are read borrows. Taking an owned `Vec<T>`: declare `move xs: Vec<T>` and pass
  `move xs` at the call site. Building a new list from an old one:
  `let out: Vec<T> = []; out.push(move first); for x in move old { out.push(move x) }`.
- Callees that only read must not be called with `move` (`convention_mismatch`); a field you
  want to read after moving it must be `.clone()`d.
- `Vec` has no `insert`/`remove`; rebuild (`push` into a fresh Vec) or `pop`/`push`.
- Moving a value out of a struct field: `std.mem.take(mut s.field)` (needs `T: Default`);
  assign back with `std.mem.replace(mut place, value)`.
- Prepend to history with a fresh Vec, capped by rebuilding (see `core/history.blood`).
- **Linear values** (`std.sync.Channel`, `Sink`, `std.tasks.Task`, open files) must be consumed
  exactly once on **every** exit path. The app's 250 ms tick task (from `term/main.blood`):

```blood
pub fn tick_loop(move sink: std.sync.Sink<Msg>, waker: terminal.Waker)
    needs { std.tasks.Tasks, std.sys.Clock, terminal.TermWakeSys } {
    defer std.sync.Sink.release(move sink)   // consumed on return/early exit
    while true {
        std.tasks.sleep(std.time.millis(250)) ?? ()
        match sink.try_send(.Tick) {
            .Ok(()) => { let _ = waker.wake() },
            .Err(_) => return,
        }
    }
}
// in main:
let wake = terminal.WakeChannel.open()
defer terminal.WakeChannel.close(move wake)
let inbox = std.sync.Channel.new<Msg>(16)
let waker = wake.waker()
let sink = inbox.sink()
let status = scope {
    let task = fork { tick_loop(move sink.share(), waker) }   // share() INSIDE fork
    let code = tui.run(mut rt, mut state, config, wake, inbox, { mut s, mut v => draw(s, mut v) },
                        update, on_event)
    std.sync.Channel.close(inbox)
    let _ = std.tasks.Task.join(move task)
    std.sync.Sink.close(sink)
    std.sync.Sink.release(move sink)
    std.sync.Channel.release(move inbox)
    code
}
```

- A linear local cannot be moved into `fork { … }`: call `x.share()` inside the fork (for
  `Sink`) or wrap state in `std.sync.Shared` (`x.share()` inside the fork).
- **Known resume defect in the recipe below:** `tick_loop` currently returns on
  *any* `try_send` error. `Full` (inbox saturated during a long synchronous
  search) must be distinguished from `Closed` — skip/retry the cycle on
  `Full`, exit only on `Closed`. Tracked as resume item 1 in `TODO.md`.

## 4. Strings, JSON, errors

- `str` slicing `s[i..j]` traps at runtime (`utf8_boundary`) if i/j split a scalar: iterate
  `for c in s.chars()` + `std.text.push_scalar(mut out, c)`; bytes → text via
  `std.text.from_utf8_slice(b[0..n]) ?? ""`.
- No `b'a'` byte literals — compare numeric bytes (or `std.text.ascii_lower(b)`).
- `@derive(std.Json)`: missing keys take the field defaults, unknown keys are ignored, no
  `omit_empty` needed unless you want shorter files. `std.json.decode<T>(text) ?? default`.
  Types auto-clone; do not `@derive(std.Clone)` (rejected: "implement Clone automatically").
  `@derive(Copy)` only for copy-only types.
- `try { f()? }` is required inside `try` (a bare `f()` is not caught); catch arms are
  exhaustive or `_ => …`. `??` defaults both `Option` and failure results.
- `if x is .Some(v)` / `let .Some(v) = x else { return }` beat two-arm `match`.

## 5. `pkg/ui` (v0.0.26: `ui.run`, not `ui.app.run`)

```blood
pub fn main() -> u8 {
    provide { http.Client.Host, ui.WindowHost, av.Live, av.Engine } {
        ui.run("bloodradio", 960.0, 640.0, state, draw, on)   // draw: |S, mut View<Msg>|, on: |mut S, move Msg, move ui.Cmds<Msg>| -> ui.Cmds<Msg>
    }
}
```

- **No initial `ui.Cmds`.** `let c = ui.Cmds.new(); c.after(…, .Tick)` in `main` is discarded.
  Arm timers from the first message in `on`:

```blood
if !s.ticking { s.ticking = true; cmds.after(std.time.millis(400), .Tick) }
match msg { .Tick => { poll(mut s); cmds.after(std.time.millis(400), .Tick) } … }
```

  Symptom of a dead chain: a status field only `.Tick` would refresh stays at its initial value
  (header stuck on `[loading]` while audio plays).
- **Window chrome**: full-size content + transparent title bar → content starts under the
  traffic lights. Root style pad: `ui.Insets { left: 16.0, top: 46.0, right: 16.0, bottom: 14.0,
  specified: true }`. `ui.Theme.dark()` gives `bg, surface, border, text, muted, subtle, accent`.
- **Bare leaves vs kit**: `v.button`, `v.text`, `v.field(…, FieldSpec {}, …)` draw as plain
  text. Use `ui.kit.button(v, key, label, ui.kit.ButtonStyle { kind: .Primary|.Secondary|.Ghost|.Danger, size: .Sm|.Md|.Lg, fill: bool }, ui.tokens.Theme.Dark, msg)`;
  `ui.kit.tabs(mut v, key, [str], active, .Pill, th, |i| Msg)`; `ui.kit.slider(mut v, key,
  label, value_f32, ui.kit.SliderSpec { max: 100.0, step: 1.0, width: 140.0 }, th, |f| Msg)`;
  `ui.kit.icon_button(mut v, key, label, "xmark", .Sm, .Ghost, th, msg)`. Kit widgets take
  `ui.tokens.Theme.Dark` (add `Dep { name: "ui.tokens", source: .Blood }`).
- Style a field with `ui.FieldSpec { style: field_st }` where `field_st = v.style(ui.Style {
  bg: .Some(t.surface), border_w: 1.0, border: .Some(t.border), radius: 7.0, pad: ui.Insets.xy(10.0, 6.0) })`.
  Text style: `v.style(ui.Style { font: ui.Font.sized(15.0, ui.FACE_SEMIBOLD), color: .Some(t.text) })`.
- **A control inside a field** (clear ✕) is a `v.stack` overlay:

```blood
v.stack("searchwrap", ui.Box { w: .Fill, h: .Fixed { pt: 34.0 } }) { mut v =>
    v.field("search", "Search", s.query.clone(), ui.FieldSpec { style: field_st, w: .Fill, h: .Fixed { pt: 34.0 } }, { move q => .Search(q) })
    if s.query.len() > 0 {
        v.row("clearwrap", ui.Box { w: .Fill, h: .Fill, justify: .End, align: .Center }, { mut v =>
            ui.kit.icon_button(mut v, "clear", "Clear search", "xmark", .Sm, .Ghost, th, .ClearSearch)
        })
    }
}
```

- `Msg` must be `Clone + Storable`; enums with `str` variants are fine, don't derive `Clone`.
  `send:` closures for `v.field` are `{ move q => Msg }`; `pick:`/`on_change:` closures are
  `{ i => Msg }`.
- `v.stack` is z-order overlay; `v.scroll(key, ui.Box { … }, body)` for lists; `v.field`'s
  displayed value is state-driven (pass `s.query`; cleared when it becomes `""`).

## 6. `pkg/tui`

- Manifests: `terms` needs `tui` (`caps: [.Env], allow_ffi: true`), `terminal` (`caps: [.Env],
  allow_ffi: true`, also a direct dep), `ui.tokens`; `ffi: Ffi {}` in the member; root
  `workspace.blood` has `Grant { via: ["tui", "terminal"], caps: [.Env], allow_ffi: true }`
  (drop that Grant once `terminal` is a direct dep — it becomes a conflict).
- Provide list: `http.Client.Host, std.os.Libc, std.os.ExitCleanup, terminal.HostSys,
  terminal.TermWakeCtlSys, terminal.TermWakeSys, av.Live, av.Engine` (see the exact main in
  `term/main.blood`).
- Callbacks (`update`, `on_event`) can be top-level fns with `needs { … }` and mutate the
  state directly. Keys: `match ev { .Key { code, mods, kind, .. } => … }`; ignore
  `terminal.KEY_RELEASE`; compare `code == 'q'` for typed chars, `terminal.KEY_ENTER` etc.
- Text input without a widget: handle printable `code` yourself (`std.text.push_scalar`) and
  redraw; a deferred pty test is the cheap way to verify.

## 7. AVFoundation engine (`av/engine.m`)

- **Main-thread affine.** Do not build a `pthread` + `CFRunLoopRun` engine — AVPlayer never
  reaches ReadyToPlay there. Create and mutate the `AVPlayer` on the caller's (main) thread.
- The native window runs a Cocoa run loop; the TUI does not, so its tick must call
  `av.Engine.pump(200)` (`CFRunLoopRunInMode(..., 0.2, false)`). 20 ms was too short; 120–200 ms
  per 250 ms tick works. Without pumping, metadata never arrives and status stays `Loading`.
- Status: `Failed` on `AVPlayerItemStatusFailed`; `Paused` when the pause flag is set;
  `Playing` when `player.timeControlStatus == Playing`; else `Loading`.
- Metadata: one group holds several items — take only `icy/StreamTitle` (`m.key == "StreamTitle"`
  or identifier ending `/StreamTitle`), skip `http(s)://` values. Live365 sends `icy/StreamUrl`
  alongside (cover art or `blankart.jpg` URL last).
- Titles can be banners ("Radio Nowy Świat - …"); `core/history.blood` filters those and
  URL-like titles; empty titles are normal (many mounts send none).
- Codec boundary: MP3/AAC/AAC+/HLS play; Ogg does not; FLAC only when the server supports byte
  ranges (a live chunked FLAC stream fails in ~1 s). No Blood stdlib audio output/codecs.
- Clang compiles `engine.m` with `-fobjc-arc`; link `AVFoundation`, `Foundation`, `CoreMedia`.
- `av/engine.m` is an Objective-C shim inside a Blood FFI package: `extern service Engine`
  in `av.blood` maps `[u8]` to `(ptr, size_t)`; `layer Live: core.Player` wraps it so the app
  depends on `core.Player`, not on the FFI.

## 8. Verification recipes

- **TUI under a pty** (isolated config; sends keys, prints the screen with ANSI stripped):

```python
# python3: pty.openpty, TIOCSWINSZ 40x110, env TERM=xterm-256color, XDG_CONFIG_HOME=scratch
# fork/exec bin/bloodradio, pump output with select, write keys b"jj\r", wait, read text
```

  Delete the config dir between runs — state persists the last tab/selection/history.
- **GUI**: launch `XDG_CONFIG_HOME=<scratch> bin/bloodradio-gui`, then inspect through macOS
  accessibility: `computer_use capture` gives the element list (buttons by label/index,
  `AXPress` works on `AXButton`s); *text fields don't take AXPress focus and background typing
  is refused* — to test search without typing, seed `state.json` with
  `{"volume":70,"search_query":"jazz"}` (init refreshes with the query) and click the ✕.
- **ATS check for a bundle**: a bare Mach-O is not under ATS; the `.app` is — it needs
  `NSAppTransportSecurity → NSAllowsArbitraryLoadsForMedia` in `Info.plist` or plain-http
  stations fail. `log show --last 4m --predicate 'eventMessage CONTAINS[c] "transport security"'`
  shows denials; none means the exception works.
- **Bundle**: `scripts/bundle.sh` (Info.plist, `AppIcon.icns` from `assets/appicon.png` via
  `sips`+`iconutil`, `codesign --force --sign -`; `SIGN_ID=…` for Developer ID + notarize
  commands in README). `open -n dist/Bloodradio.app --env XDG_CONFIG_HOME=…` passes env.
- **Rebuild outputs**: `bin/` and `dist/` are gitignored; a rebuilt binary does not update a
  running `.app` — quit and relaunch.

## 10. Async directory fetch — do not retry blindly (spike verdict, 2026-12-29)

The delivery plumbing for async fetch **works**: fork a `PoolTasks` worker,
run the search, send a generation-tagged outcome into the existing inbox
`Sink`, and wake the runtime with `terminal.Waker` (same pattern as the tick
loop). `init` then renders immediately with a loading state.

The HTTP exchange itself **hangs from a worker thread in Blood 0.0.26 with
both clients**: `http.Client.Live` connects (ESTABLISHED :443) and parks in
`__ulock_wait2` inside the client; `http.Client.Reactor` resolves/connects but
its leader/follower threads sit in sync-waits with no leader polling. The same
call on the main thread returns in ~0.2–2 s. Evidence, prototype, and the
`Msg.Debug` diagnostic ladder are preserved on branch `spike/async-fetch`
(commit `5f7ff08`, pushed, DO NOT MERGE). Decision: keep fetches synchronous
on the UI thread; re-spike on toolchain upgrades before redesigning. If the
Reactor is retried, note that swapping `http.Client.Host` for
`Client.Reactor(...)` in `provide` collides (`ambiguous_provider`) — list the
Reactor's providers by hand instead (Poll/TlsRoots/Clock/Random/Net/Dns
layers, `http.DnsLookup`, `std.tasks.PoolTasks`, `std.sys.SystemEnv`,
`std.sys.SystemFs`) and let the checker name each missing one.

## 11. Debugging checklist

- A `[loading]` that never flips: is a tick actually running (see §5)? In the TUI, is
  `av.Engine.pump` called? Is `status()` reading `timeControlStatus` on the main thread?
- `[failed]`: check `item.status`; usually a dead mount, a codec AVFoundation lacks (Ogg, live
  FLAC) or ATS in a bundle.
- Wrong text in history: enum of known bad ICY keys (`StreamUrl`, `StreamJson`, …) — see §7.
- `ambiguous_provider`: two bundles include the same service (`std.sys.Host` inside
  `http.Client.Host`; `std.os.Libc` listed beside a bundle). Provide the bundle only.
- `linear_not_consumed`: a `Sink`/`Channel`/`Task` path misses `release(move …)`/`join(move …)`
  or a `fork` capture; consume with `defer release(move x)` in helpers.
- `convention_mismatch`: callee declares `move`/`mut` and you passed bare (or vice versa) —
  change the declaration or drop `move`/`mut`/`for x in move` at the call site.
