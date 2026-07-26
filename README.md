# LayerLens (worldnine fork)

*English / [日本語](./README.ja.md)*

> **This is a modified fork of [FireBall1725/LayerLens](https://github.com/FireBall1725/LayerLens).**
> It is not the official release and is not endorsed by the upstream author.
> See [Changes in this fork](#changes-in-this-fork) for what differs, and
> [Scope of testing](#scope-of-testing) before relying on any of it — the
> keyboard-facing additions were built against exactly one keyboard.
>
> For the original, unmodified project, go upstream.

A native macOS overlay that mirrors the active layers of your QMK / Vial keyboard in real time.

LayerLens is a Swift rewrite of [KeyPeek](https://github.com/srwi/keypeek) (Rust + egui), targeting macOS exclusively for tighter integration with AppKit, IOKit/IOHIDManager, and SwiftUI.

![LayerLens overlay floating over a desktop, showing a keyboard layout with the active layer highlighted](docs/assets/screenshots/main-overlay.png)

## Changes in this fork

### Layer tracking without a firmware module

Upstream mirrors layers by way of the bundled
[`layerlens_notify`](./firmware/layerlens_notify) QMK module, which reports
the firmware's layer state directly. Keyboards that can't run it — anything
not on QMK — have no way to report layers at all.

This fork adds a fallback that works out the layer state host-side. VIA's
`id_switch_matrix_state` reports which physical switches are held; the keymap
says which positions are layer keys; from those two, QMK's `layer_state` can
be reconstructed without the firmware reporting anything about layers.

It comes with real limits:

- **Only hold-type layer keys.** `MO`, `LT` and `LM` are active exactly while
  held, so a snapshot recovers them. `TG`, `TO`, `DF`, `OSL` and `TT` change
  state on the press and outlive it, which no snapshot can express. Those are
  detected and reported rather than silently mis-handled.
- **Base-layer keys only.** A layer key that exists solely on a non-base layer
  isn't recognised.
- **Short layer visits are missed.** The matrix is polled, and a round-trip
  costs anywhere from 30ms to ~470ms depending on the keyboard. Anything
  briefer than that never appears. Tapping into a layer to fire one key and
  leaving again will usually not register at all.
- **Tap and hold are indistinguishable.** `LT(1, Esc)` sends Esc when tapped
  and holds layer 1 when held, and the firmware decides which by its own
  tapping term. That decision isn't reported, and all the host sees is a
  switch being down — so a tap caught by a poll briefly shows as a layer
  change that never happened.
- **Combos, tap dance and macros that switch layers don't work.** They look
  like ordinary keys being held.
- **Vial has to be unlocked**, and an unlocked keyboard reports held keys to
  any process that asks, with no macOS permission prompt in the way. Off by
  default; see Settings → Privacy.

Reconstructing layer state from outside the firmware is a workaround, not an
equivalent. Where the [`layerlens_notify`](./firmware/layerlens_notify) module
can be used, it reports what the firmware actually did and none of the above
applies.

### Unlocking Vial from the app

Because the above needs an unlocked keyboard, the fork can drive Vial's unlock
handshake itself instead of sending you to vial.rocks each time the keyboard
loses power. It reads the required key combination from the firmware and shows
it by name, takes keyboard focus while you hold the keys so they aren't typed
into whatever app was in front, warns in the menu bar while a keyboard is
unlocked, and re-locks on quit.

### A global hotkey

`⌃⌘L` toggles the overlay from any app. Option is deliberately not part of the
combination — tiling window managers conventionally claim the whole `alt-`
space.

### Fixes that also apply upstream

- **Resource bundles in the packaged `.app`.** `Tools/build_app.sh` assumed a
  flat SPM resource-bundle layout; current toolchains use the standard macOS
  one, so resources landed one directory too deep and the app crashed on
  connecting a keyboard. Submitted upstream as
  [PR #5](https://github.com/FireBall1725/LayerLens/pull/5).
- **Send timeouts never fired.** `VIAClient.send` runs each command in an
  unstructured `Task` and awaited it without forwarding cancellation, so
  `sendWithTimeout` could not stop it and the caller hung forever against
  firmware that ignores an opcode. Every connect issues exactly such a request
  — the `0xF1` probe for the notify module.
- **The cached Vial layout was written but never read**, so every connect
  re-fetched the definition 32 bytes at a time. Now gated on the firmware's
  keyboard UID, which changes when the definition does.

## Scope of testing

The layer-inference and Vial-unlock work was developed and verified against a
single keyboard: a **Cornix** (Vial, `E118:0001`, RMK firmware, protocol v9,
nRF52840 wireless split). Nothing else has been tried.

What that means in practice:

- The unlock combination is read from the firmware rather than assumed, and the
  parser is covered by tests for one, two and four keys, for no combination at
  all, and for combinations containing row 0 / column 0. Only the two-key case
  has been seen on real hardware.
- Round-trip latency on that keyboard ranged from 30ms to ~470ms depending on
  its radio state, which sets how quickly the overlay can follow.
- Everything here is `swift test`-covered where it can be, but the
  hardware-facing paths are only as trustworthy as one keyboard makes them.

## Features

- Live layer overlay (HUD-style transparent panel) that flashes on layer change
- Multi-keyboard support with per-device auto-connect
- VIA Raw HID protocol: keymap viewer, custom labels, lighting controls (modern + legacy)
- Layout auto-resolution from the [VIA keyboards repo](https://github.com/the-via/keyboards) by VID:PID
- Per-keyboard Configure window (Keymap, Lighting, Connection tabs)
- All the programmer favourites — Dracula, Tokyo Night, Solarized, Nord, Monokai, Gruvbox, One Dark — built in. Each colour role (regular, modifier, layer, special, label) is independently editable.
- Custom font + size for overlay labels
- Live preview of overlay placement / theme / font from Settings

![Per-keyboard Configure window showing the keymap viewer with custom labels](docs/assets/screenshots/keyboard-configuration.png)

## Requirements

**Your Mac**
- Apple Silicon or Intel
- macOS 15 Sequoia or later
- ≈ 14 MB on disk

**Your keyboard**
- QMK or Vial firmware
- The bundled [`firmware/layerlens_notify`](./firmware/layerlens_notify) module compiled into the keyboard's firmware — required for live layer events. Static keymap viewing works without it. **Or**, on a Vial keyboard, the matrix inference this fork adds ([see above](#changes-in-this-fork)) — with the caveats listed there.
- USB or wireless connection with Raw HID exposed

**For development**
- Xcode 26 or newer (for the bundled Swift toolchain)

## Build (development)

```sh
swift build           # debug build
swift test            # run the core library tests
swift run LayerLens   # launch from the terminal
```

## Build a distributable `.app` + `.dmg`

```sh
Tools/build_app.sh 0.1.0           # produces dist/LayerLens.app
codesign --deep --force --sign -   dist/LayerLens.app   # ad-hoc, or use Developer ID
Tools/build_dmg.sh 0.1.0           # produces dist/LayerLens-0.1.0.dmg
```

The dmg contains `LayerLens.app` plus a `/Applications` symlink so users get
the standard drag-to-install experience when they open it.

## CI / Release

Three GitHub Actions workflows live in [`.github/workflows/`](./.github/workflows):

- **`ci.yml`**: `swift build` + `swift test` on push and PR.
- **`lint.yml`**: `swift format lint --strict` against `Sources/` and `Tests/`.
- **`release.yml`**: on a `v*` tag push, builds, signs, notarizes, and
  attaches the dmg to a GitHub Release.

The release workflow needs the following repository secrets to do real
signing + notarization. Without them it falls back to ad-hoc signing
(works for personal use; triggers Gatekeeper on other Macs).

| Secret | Source |
| --- | --- |
| `MACOS_CERT_BASE64` | A "Developer ID Application" cert exported as `.p12`, then `base64 -i cert.p12` |
| `MACOS_CERT_PASSWORD` | Password set when exporting the .p12 |
| `KEYCHAIN_PASSWORD` | Any string; gates the temporary CI keychain |
| `ASC_KEY_ID` | App Store Connect API key ID |
| `ASC_ISSUER_ID` | App Store Connect issuer UUID |
| `ASC_PRIVATE_KEY` | Contents of the App Store Connect `.p8` private key |

To cut a release locally:

```sh
git tag v0.1.0
git push origin v0.1.0
```

### Commit message style

Release notes are generated by `git-cliff` from git history (see
[`cliff.toml`](./cliff.toml)). It groups commits by
[Conventional Commits](https://www.conventionalcommits.org/) prefix:

| Prefix | Section |
| --- | --- |
| `feat:` | Features |
| `fix:` | Bug Fixes |
| `perf:` | Performance |
| `refactor:` | Refactor |
| `docs:` | Documentation |
| `test:` | Tests |
| `build:` / `ci:` / `chore:` | Build / CI / Chore |

Non-conforming commits still appear under "Other"; they just don't
land in a named section. `appcast:` and `Bump to v...` commits are
filtered out entirely (they're release-bot noise).

## Privacy

Anonymous usage telemetry is **off by default**. Opt in during onboarding
or via Settings → Privacy. The full data model (what's sent, what's
not, why) lives in [PRIVACY.md](./PRIVACY.md).

## License

GPL-3.0-only. See [LICENSE](./LICENSE).

This is a modified version of LayerLens. The changes are listed under
[Changes in this fork](#changes-in-this-fork) and carried in this repository's
git history; the licence and the original copyright notices are unchanged.

## Attribution

LayerLens is a derivative work of [KeyPeek](https://github.com/srwi/keypeek) by Stephan Rumswinkel, also licensed GPL-3.0-only. KeyPeek itself derives portions from [the VIA project](https://github.com/the-via/app).

This fork is a derivative work of [LayerLens](https://github.com/FireBall1725/LayerLens)
by FireBall1725 (Adaléa). The upstream project is the original; any defects in
the changes described above are this fork's, not theirs.
