<p align="center">
  <img src="logo-text.png" alt="AceOfSpades" width="280">
</p>

A macOS menu-bar app. Open it → the AceStream engine starts. Click an
`acestream://<hash>` link in your browser → it plays in your chosen player
(IINA / VLC / mpv). Quit the app → the engine shuts down so it stops using
resources.

`AceOfSpades.app` registers the `acestream://` URL scheme. A bare CLI binary
**cannot** do this — macOS only delivers URL-scheme events to a registered
`.app` bundle — so the Swift binary lives inside the bundle.

## Lifecycle

| You do | Result |
|---|---|
| Open `AceOfSpades.app` | Engine container starts; menu-bar icon goes live |
| Click an `acestream://…` link | Engine ensured, stream opens in selected player (works even on cold launch) |
| Quit the app | Engine container stops — no background resource use |

Nothing runs in the background while the app is closed.

## UI

A window **dashboard** (dock icon) plus a **menu-bar** item. Closing the window keeps
the app alive in the menu bar; quitting stops the engine.

Dashboard sections:
- **Engine** — green = running on :6878, red = stopped. `Start` / `Restart`. A banner
  appears if Apple `container` isn't installed.
- **Disk** (Settings) — how much disk the engine container is holding, plus `Clean`.
  See [Disk usage](#disk-usage).
- **Player** — pick IINA, VLC, or mpv (shown with their app icons). Installed ones show
  ✓; missing ones get an **Install** button (Homebrew via a Terminal window, or the
  download site). Selection is remembered.
- **Recent** — history of opened links from a SQLite DB, with a re-open ↻ button and
  Clear. DB lives at `~/Library/Application Support/AceOfSpades/aceofspades.db`
  (`history` table).
- **Test / Logs / Quit** footer.

Menu-bar item: status line, Open AceOfSpades…, Start/Restart, Quit.

QuickTime is intentionally not offered — it can't play raw MPEG-TS over HTTP.

## The engine

The AceStream engine is a closed-source **x86_64 Linux** binary (Python 3.8) — no
macOS-native, no arm64 build. So it runs in a Linux container, always `linux/amd64`,
via Rosetta on Apple Silicon. `engine/Dockerfile` builds a slim engine-only image
(based on [blaise-io/acelink](https://github.com/blaise-io/acelink), stripped to the
engine + `acestream.conf`).

Backend is **Apple `container`** — first-party, one micro-VM per container, no Docker
Desktop / OrbStack. (There is no truly-native option; the engine is Linux-only.)

## Disk usage

The engine caches every live stream to disk inside the container and never deletes the
files a finished session leaves behind. Left alone, the container's rootfs image grows
without bound — 36 GB was observed after a few weeks of use.

The app keeps that in check by itself, in two steps, because the rootfs is a sparse
ext4 image that only ever grows: `fstrim` inside the guest is denied by the VM, so
deleting a file in there never returns the blocks to macOS.

1. On engine stop (quit / restart) the stale cache files are deleted, which keeps the
   filesystem's logical usage flat so the image stops inflating.
2. Once the image passes `ENGINE_DISK_LIMIT` (8 GB), the next engine start deletes and
   recreates the container, which is what actually gives the space back. Recreating is
   cheap (~2 s) and loses nothing: history lives in the host SQLite DB, and the engine
   regenerates its own state on first run.

**Settings → Streaming engine** shows the current size with a `Clean` button that does
step 2 on demand. To reclaim by hand:

```sh
container stop aceofspades-engine && container delete aceofspades-engine
container builder delete          # BuildKit's ~1 GB helper container, if present
du -sh ~/Library/"Application Support"/com.apple.container
```

The ~1.6 GB left after that is the engine image itself — needed to recreate the
container without a full rebuild.

## Install (from Releases)

No build needed — for yourself or friends:

1. **Apple `container`** (one time): open the latest
   [apple/container release](https://github.com/apple/container/releases/latest) and,
   under **Assets**, download the **signed** installer —
   `container-<version>-installer-signed.pkg` (the one ending `-signed.pkg`, ~85 MB;
   *not* `-unsigned.pkg` or `-dSYM.zip`). Double-click it and follow the installer
   (enter your admin password). No need to run anything else — AceOfSpades starts the
   container service for you.
2. Grab `AceOfSpades-vX.Y.Z.zip` from the
   [Releases](https://github.com/meerzulee/AceOfSpades/releases) page and unzip it.
3. Move `AceOfSpades.app` to `/Applications`.
4. The app is ad-hoc signed (not notarized), so clear the download quarantine once:
   ```sh
   xattr -dr com.apple.quarantine /Applications/AceOfSpades.app
   ```
   (or right-click the app → **Open** → **Open** the first time).
5. Launch it. First run installs the container kernel and builds the engine image
   automatically (a few minutes); after that it lives in your menu bar.

Then click any `acestream://` link in your browser.

## Requirements

- **macOS 26+ on Apple Silicon** (required by Apple `container`).
- A player: IINA / VLC / mpv (the app can install these for you via Homebrew).
- Apple `container`: the **signed** installer (`container-<version>-installer-signed.pkg`)
  from the [latest release](https://github.com/apple/container/releases/latest). The app
  handles the container service, kernel setup, and engine image build itself.

## Setup

```sh
./build.sh            # compile AceOfSpades.app, sign, register the acestream:// scheme
open AceOfSpades.app    # launch
```

**First launch is hands-off.** The engine build context is bundled inside the app, so
on first run it automatically:
1. `container system start --enable-kernel-install` — installs the default Linux kernel.
2. `container build` — builds `aceofspades-engine:latest` (~a few minutes; downloads the
   base image + AceStream; progress shown in the Engine card).
3. `container run` — starts the engine on :6878.

Subsequent launches just start the existing container (fast). Quit → engine stops.

> Optional: run `./build-engine.sh` beforehand to pre-build the image and skip the
> first-launch wait. Re-run `build.sh` after editing `AceOfSpades.swift`; re-run
> `build-engine.sh` (or just relaunch) after editing anything under `engine/`.

### Test from terminal (same path as a browser click)

```sh
open "acestream://4b7c5f21b435d79c823e47572655a9c157a3ba12"
```

## Config

Constants at the top of `AceOfSpades.swift` (`ENGINE_PORT`, `CONTAINER`, `PLAYERS`, …);
engine flags in `engine/acestream.conf`. Rebuild after changes.

> Note: `sh.mrz.aceofspades.plist` (LaunchAgent) would auto-start the
> app at login — i.e. keep the engine always-on. That is the **opposite** of the
> open-to-run / quit-to-stop model above. Only install it if you want the engine
> running all the time.

## Files

| File | Purpose |
|---|---|
| `AceOfSpades.swift` | Menu-bar app: UI, engine lifecycle, URL handling, player launch |
| `Info.plist` | Bundle + `acestream://` scheme registration (`LSUIElement`) |
| `build.sh` | Compile + sign + `lsregister` the app |
| `engine/Dockerfile` | Slim engine-only image (amd64) |
| `engine/acestream.conf` | Engine flags (`--bind-all` etc.) |
| `build-engine.sh` | Build the engine image with `container build` |
| `sh.mrz.aceofspades.plist` | Optional login auto-start (always-on) |
