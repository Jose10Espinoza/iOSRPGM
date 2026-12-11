# iOSRPGM for iOS

A minimal native iOS app written in **SwiftUI** that plays **RPG Maker MV
and MZ** games on iPhone. MV/MZ games are HTML5, so the app runs each game
locally in a `WKWebView` — no server, no account, no analytics, nothing
leaves your device.

**v1 scope: MV/MZ only.** RPG Maker XP / VX / VX Ace are Ruby games, not
web games, and need a different (native) engine. That is a later phase,
only if you need it — see "What it doesn't play" below.

## What you need

- An **iPhone** running **iOS 17 or newer**.
- A **Mac** with Xcode 16+ — or no Mac at all: use the GitHub Actions
  build below, which is how this project is meant to be built.
- A free **Apple ID** for sideloading (with a sideloading tool).
  Free Apple IDs expire after 7 days and need re-signing, same as any
  sideloaded app.

## Using it

### 1. Get a game ZIP

Download an MV/MZ game as a ZIP (from the Files app, Safari, or
wherever you keep it). The ZIP should hold the game itself — the
folder with `index.html` in it, or a `www/` folder with `index.html`
in it. Most "extract and run" downloads are exactly that.

### 2. Import

Open the app, tap **+**, pick the ZIP in the Files picker. The app
unpacks it into its own `Documents/Games/<Game Title>/` folder and
lists it in the library, with an MV or MZ badge (detected from the
game's own files: `js/rmmz_core.js` = MZ, `js/rpg_core.js` = MV).

Large archives work: the extractor streams the ZIP (including
Zip64 archives over 4 GB (tested with a ~9.3 GB archive) instead of loading
it into memory, and it reads the file in place rather than copying
it first. A ~9 GB game takes several minutes to unpack — the
spinner is normal, don't force-quit the app while it's importing.
If the phone doesn't have enough free space for the unpacked game,
the import refuses up front and tells you how much room it needs.

The title comes from the game's own `data/System.json` ("gameTitle"),
falling back to `package.json` ("name"), then the ZIP file name.

### 2b. The Files app — drop a game in by hand

The app's Documents folder is visible in the Files app, under
**On My iPhone → iOSRPGM**. (That is the display name —
the home-screen name and the Files folder name. The bundle id is
still `com.jose10espinoza.rpgmakerplayer`.) If the folder does not
appear, make sure you are on build 11 or later: earlier builds set
the file-sharing key in the project, but Xcode 26 stripped it from
the generated Info.plist, so build 11 injects it into the built
app with a build script — check the built Info.plist carries
`UIFileSharingEnabled` if it ever goes missing again.

Inside it you will find:

- `Games/` — one folder per game. Drop an already-extracted MV/MZ
  game folder in here: the folder with `index.html` in it, or with
  a `www/` folder holding `index.html`. The app picks it up the
  next time it comes to the foreground — no import step needed.
- `README.txt` — the same instructions, left in Documents so they
  are visible in Files.

You can also pick an extracted folder from inside the app: tap
**+ → Import Folder…** and choose it in the Files picker. That
copies it into `Games/` for you, and it bypasses ZIP unpacking
entirely — useful if a ZIP ever refuses to open.

Do not rename a game folder by hand: saves are tied to the folder
location, so renaming orphans them (see "Saves" below). Deleting a
folder in Files just removes that game from the library.

### 2c. Encrypted games — decrypted at import

Some MV/MZ games ship with encrypted assets (`.rpgmvp` / `.rpgmvo` /
`.rpgmvm` in MV, `.png_` / `.ogg_` / `.m4a_` in MZ). iOSRPGM
decrypts those at import time, so the web
view loads plain `.png` / `.ogg` / `.m4a` files.

How it works: each encrypted file has a 16-byte header starting
with "RPGMV", then its first 16 bytes XORed with a 16-byte key.
That key is the `encryptionKey` in the game's own
`data/System.json` — it is stored in cleartext in the game itself,
so no key needs to be supplied. The app reads the key, XORs the
first 16 bytes back, writes the plain file, and deletes the
encrypted original. PNGs are only replaced if the decrypted bytes
start with the PNG signature; anything that doesn't check out is
left encrypted and the import carries on. After decrypting, the
app sets `hasEncryptedImages` / `hasEncryptedAudio` to `false` in
`System.json` (only the ones that apply), so the engine loads the
plain files instead of trying to decrypt them a second time.

This is a no-op for unencrypted games — if there is no key or no
encrypted files, nothing changes. It runs for both **Import ZIP…**
and **Import Folder…**. It does *not* run for folders dropped
directly into `Games/` in Files: for an encrypted game, use
Import Folder instead (it decrypts before copying the folder in).
Decryption never fails an import — a bad file is left as-is and
the rest of the import continues.

### 3. Play

Tap a game and its detail page opens: big cover art, the engine
badge, a Save Profile card (which profile's saves the game will
load, how many, and when the newest was saved), and a big **Play**
button. Tap Play and it opens full-screen. Native touch works
as-is — MV/MZ games already accept touch input, so tapping the
screen walks, talks, and picks menu items.

The only UI over the game is a small floating ball (top-left,
draggable to any screen edge). Tap it for the menu: Gamepad,
Keyboard, Trainer, Keybinds, Edit Controls, Settings, View Logs,
Reload, Exit. There is no top bar any more — everything it did
lives in the ball menu.

### Controls

- **Touch:** works directly, as in the PC version.
- **On-screen gamepad:** tap the floating ball in-game and choose
  **Gamepad**. D-pad (move) + **Enter** (confirm) + **X** (cancel) +
  menu button, plus a button for each custom key you show on the
  pad. Buttons are press-and-hold: holding a direction keeps
  walking, lifting off stops. Turn it off the same way when you
  want the full screen back. Buttons show the key they send.
- **Keybinds (list editor):** Settings → Controls → Keybinds, or
  ball menu → **Keybinds** mid-game. Every action (directions,
  confirm, cancel, menu, dash, page up/down, plus custom letter
  keys like A/W/P/T) can be bound to a keyboard key and/or a
  controller button — tap an action, then press the key or button.
  Applies live mid-game, or next launch from Settings.
- **Visual controller editor:** ball menu → **Edit Controls**.
  Every control gets a dashed outline and drags to any position;
  tap one to edit it — colour, shape (circle/square), 3D effect,
  size, and which key it sends (letters A–Z, numbers 0–9, Enter,
  Escape, Shift, Space, Tab, Scroll Up/Down). The green **+**
  adds a button, the orange **Reset** restores the default layout,
  **Done** exits. Positions and looks are saved per game. The
  visual editor and the list editor share the same keybinds, so a
  button mapped to "S" here appears as custom key S there, and
  deleting a custom key there removes its pad buttons here.
- **On-screen keyboard:** ball menu → **Keyboard** brings up the
  iOS keyboard; what you type is sent to the game as key presses
  (for name entry and other text prompts). The bar above the
  keyboard echoes the last characters sent.
- **Physical controller:** pair an Xbox / PS5 / MFi controller in
  iOS Settings → Bluetooth, then just play. Mapping:

  | Controller | Does |
  |---|---|
  | D-pad / left stick | Move |
  | A | Confirm (OK) |
  | B | Cancel |
  | X | Dash (Shift) |
  | Menu / Start | Menu (Esc) |
  | L1 / R1 | Page up / page down |

  The controller's name shows in the ball menu while one is
  connected.

### Trainer

Ball menu → **Trainer** is a cheat panel with five tabs, all
driven by the game's own data (it only works once you're past
the title screen — before that it says the game isn't loaded
yet):

- **Gold** — current gold, Quick Add +1K/+10K/+100K, Set Gold.
- **Battle** — Full Heal, Instant Win, Instant Defeat, 1 HP
  Mode. The battle actions are only enabled while a battle is
  actually running.
- **Special** — movement speed 1x/2x/3x/4x (4x caps at the
  engine's maximum speed), Map X/Y + Teleport, Save Pos / Load
  Pos (remembers where you are and teleports you back).
- **Items** — the party's items, weapons and armor with
  quantities; add +1 or +10 of any of them.
- **Vars** — the game's variables (first 300 that are set), tap
  one to change its value.

There is deliberately no God Mode or No Encounters toggle:
vanilla MV/MZ have no flag for either, so those would be dead
toggles.

### Saves

Saves work the way they do on PC: use the game's own save points /
save menu. They are stored as **real files** — one JSON file per
save slot — under Files → iOSRPGM → Saves → `<game>` →
`profiles` → `Profile 1` (plus the game's own extra keys, like
`drill_global`). The game itself still reads them through the
player's localStorage while it runs; the app syncs the files in
when a game launches and writes them back out when you leave,
so the files are the source of truth and localStorage is only a
cache of the active profile. Nothing in this app ever clears
that storage — that is deliberate, and the one thing to never
\"fix\" later.

Two consequences worth knowing:

- Deleting a game from the library removes its folder, but **not**
  its save files. Re-importing the same game later picks those
  old saves back up.
- Saves belong to the game folder's location, so renaming a game in
  Files would orphan its saves. Don't rename game folders by hand.

**Save Profiles:** each game has profiles (default "Profile 1").
A new profile starts empty — the game loads with no saves until
you save in it. Switch profiles from the detail page or from
Manage Saves; switching never deletes anything.

**Manage Saves** (detail page → Manage Saves, or long-press a
game → Manage Saves) lists the save files in the active profile
with date and size, newest first. From there you can Backup
(the profile's saves as a zip, in Files → Saves → `<game>` →
`backups`), Import (a `.json` / `.rpgsave` save file, a bare-named
save like `file5` / `global` / `drill_global`, or a `.zip` of saves
from Files — including an `autobackup.zip` and its dated
`…saves.zip` full backups, whose entries sit in subfolders; bare
names are mapped to the localStorage keys the game actually uses,
and plain-JSON values are LZString-compressed so the engine can
read them), Share (send selected saves), or Delete selected saves.
Backup All Saves in the library ⋯ menu zips every game's saves
into one file in Files → iOSRPGM. If an import finds nothing, the
debug log lists everything that was in the file, and the message
says how many entries it had.

### Plugins — turn them off per game

Long-press a game in the library and choose **Plugins & Settings**.
The Plugins tab lists every plugin in that game's `js/plugins.js`
with an on/off toggle, and a search bar at the top that filters by
plugin name or description (case-insensitive, live). The Settings
tab shows the game info, a button to restore `plugins.js` from
backup, and a button to view the debug log.

- A change takes effect the next time you open the game.
- Turning a plugin off removes its menus and features — they only
  come back if the plugin is turned on again.

### Plugin compatibility — checked automatically at import

When a game is imported, every plugin is scanned for desktop-only
code that cannot run in the web view on iOS, and the ones that
can't run are turned off — with the reason shown, never silently.
The import finishes with a short summary ("2 plugins turned off
(incompatible with iOS): …") and an **Open Plugins** button that
goes straight to the reasons. The same check is available any time
from long-press → Plugins & Settings → Settings tab →
**Check plugin compatibility**.

What the scan flags (auto-off), each with its specific reason:
Node.js `require()` (including `require('fs')`, `require('nw.gui')`,
`require('greenworks')`, `require('discord-rpc')`, and native
`.node` modules), `window.require`, the Node `process` global,
the NW.js `nw.*` API, Greenworks/Steamworks, Discord Rich
Presence, Node `child_process`, `fs.*` / `os.*` / `path.*` /
`Buffer` / `__dirname` / `__filename`. Comments and help text are
ignored — a plugin that only *mentions* `require('fs')` is not
flagged — and a plugin that defines its own `require()` is not
flagged either. Anything uncertain is a **Review** finding instead:
shown under the plugin, left on (an external web address a plugin
contacts, `window.open`).

If a plugin's file throws an error while the game is loading, it
is turned off when you leave the game, and the record keeps the
**real error text** ("crashed at load: …") — a broken plugin
config is never labelled "incompatible with iOS". (The four
plugins turned off by hand in build 14 throw JSON Parse errors
because they JSON.parse plain text — dead on PC too — so if one
is ever turned back on, the runtime check will catch the same
error and turn it off again with that error shown.)

Turning any auto-off plugin back on is always your call: the
check marks it "you turned it back on" and will never turn it
off again. Restoring `plugins.js` from backup clears all the
compatibility records for that game.
- Only the one `"status"` value changes — every other plugin, its
  parameters, and the file's order are left exactly as they were.
  Turning off a plugin that other plugins depend on can break the
  game; if it does, restore the backup.
- If a game has no `plugins.js`, or it can't be read, the sheet
  says "No plugins found for this game" and changes nothing.

### Audio — .ogg files play through a built-in decoder

MV/MZ games ship `.ogg` audio only, and WebKit on iOS cannot
decode Vorbis, so before build 15 every track was silent (the
engine asked for `.m4a`, which does not exist). Build 15 vendors
a WASM Vorbis decoder (`@wasm-audio-decoders/ogg-vorbis` 0.1.19,
MIT, `RPGMakerPlayer/OggVorbis/ogg-vorbis-decoder.min.js`) and
injects a shim (`GameAudio.swift`) that makes the engine request
`.ogg` and decodes it to PCM in `decodeAudioData`. Real `.m4a`
files, if a game ships them, still play natively. The decoder was
verified on the VM against a real Vorbis file (correct PCM,
reusable, and it does nothing at all when absent) — whether it
actually plays sound inside WKWebView on a phone is still
unproven until someone hears it. If audio is still silent, the
debug log will have an `ogg …` line saying whether the shim
installed, decoded, or failed.

Build 16 adds import-time conversion on top of that: when a game is imported, every `.ogg` under
`audio/` is decoded and encoded to AAC (`.m4a`) next to the
original, so the game plays audio natively. The local server
serves a converted `.m4a` in place of a `.ogg` request (the engine
still asks for `.ogg` because of the shim, and `decodeAudioData`
decodes AAC natively). The original `.ogg` files are kept, and
the runtime shim stays as the fallback for anything unconverted.
A game imported before build 16 can be converted afterwards:
long-press it → Plugins & Settings → Settings tab →
**Convert media**. One bad file never fails an import or
a conversion — it is logged and skipped. Conversion is on by
default; turn it off in Settings → Import & Backup.

Build 25 adds the same treatment for video: when a game is
imported, every `.webm` under `movies/` is transcoded to H.264
`.mp4` next to the original (AVAssetExportSession), so title and
event movies play — WebKit on iOS cannot decode WebM/VP8/VP9, and
before build 25 the title movie never played (the game's own
inline-video library failed with an unhandled promise rejection
every session). The local server serves a converted `.mp4` in
place of a `.webm` request. A game imported before build 25 can
be converted afterwards: long-press it → Plugins & Settings →
Settings tab → **Convert media**. One bad file never fails an
import or a conversion — it is logged and skipped.
Conversion is on by default; turn it off in Settings → Import &
Backup ("Convert media at import"). Honest limit:
AVFoundation cannot READ a WebM/VP8/VP9 file at all on iOS, so a
`.webm` it can't read is logged with its real container/codec
(probed from the file header — the player-creation log has a
`movies inventory:` line per movie file) and left as-is; convert
it on a PC with `ffmpeg -i in.webm -c:v libx264 -pix_fmt yuv420p
-c:a aac out.mp4` and drop the `.mp4` next to the `.webm`, and the
game will play that instead.

Build 29 removes that limit and unifies the two converters:
the audio converter and the video converter are now one
`MediaConverter` — one pass at import, one progress indicator,
one settings toggle ("Convert media at import"), one summary
log line. VP8 movies now decode on the phone: vendored libvpx
1.15.0 (VP8 decoder only, pure C) + libnestegg (WebM demuxer)
decode the `.webm` to I420 frames, which are encoded to H.264
and muxed to `.mp4` with AVAssetWriter; a Vorbis audio track in
the `.webm` is decoded with the vendored libvorbis and muxed in
as AAC, so the `.mp4` keeps its sound. VP9 still needs the PC
ffmpeg step above — libvpx's VP9 decoder was not vendored (the
real file is VP8). The old `AudioConverter.swift` /
`VideoConverter.swift` are deleted; see `VP8/README.md` for the
vendored decoder's provenance and verification.

Build 20: the converter normalizes every track to 44.1 kHz
stereo in code before encoding (low-rate tracks — 22050 Hz mono,
11025 Hz stereo — used to fail because the encoder's own
resampler rejected them), and files that are not Vorbis at all
are retried through AVFoundation, which reads MP3/AAC/WAV/CAF
natively.

Build 18 changed HOW the conversion decodes. Builds 16–17 used
the vendored WASM decoder in a hidden WKWebView, one file at a
time, with a base64 round-trip through JS for every track — it
worked, but it was slow. Build 18 vendors libvorbis 1.3.7 +
libogg 1.3.5 as C sources (`RPGMakerPlayer/Vorbis/`, BSD-style
license) and decodes natively, streaming int16 PCM straight into
the AAC encoder — no JS bridge, no base64, no temp WAV file, and
4 files convert in parallel. On the VM the native decoder ran
at ~550–1000x realtime against real ffmpeg-encoded Vorbis files
(PCM matching ffmpeg's own decode within 1 LSB, identical output
across 4 parallel decodes, corrupt files rejected cleanly).
Progress shows live files/s and an ETA. The AAC encode step is
standard AVFoundation and is unproven on a device until a
converted game is heard.

### Settings

Tap the **⋯ menu at the top-right of the library → Settings**.
Every setting is wired to something real — there are no dead
toggles.

- **Appearance:** Dark mode (the dark grey theme; off follows
  the system appearance), library layout Grid / List.
- **Controls:** virtual gamepad size (0.8x–1.4x) and opacity
  (30–100%), auto-activate gamepad, haptics on pad press, touch
  the game while the pad is open.
- **Gameplay:** auto-rotate in games (off locks games to
  landscape), screen scaling Fit (letterboxed, as before) or Fill
  (zooms the game's canvas to cover the screen, cropping the
  edges — the zoom is measured from the game's own canvas size).
- **Import & Backup:** convert OGG audio at import (on by
  default), auto backup saves (on by default — a copy of the save
  data is written to Files → iOSRPGM → Saves every time a game
  starts).
- **About:** app name, Build 16, platform, and Reset to Defaults.

### Library — grid, search, Continue Playing, Storage Manager

The library is a grid of game cards with cover art (see "Cover
images" below), a search bar, a **Continue Playing** row at the
top for the most recently played game with its accumulated play
time, and a prominent dark grey **Add Game** button. The ⋯ menu holds Settings, **Storage Manager**
(each game with its on-disk size and a Delete option), and
**Backup All Saves** (writes one zip of every game's save
files to Files → iOSRPGM). Long-press a game still opens
Plugins & Settings (and now also Manage Saves), and
swipe-to-delete still works.

### Cover images — auto-detected icon, or a custom pick

A game's cover is resolved in this order, first match wins:

1. **Custom** — an image you picked for that game (see below),
   stored as a copy in Files → iOSRPGM → Covers, so it survives
   re-importing the game and is deleted with the game.
2. **Icon** — the game's own icon, auto-detected with no picking
   needed: `icon/icon.png`, `icon.png`, `www/icon/icon.png`,
   `www/icon.png`, then any `.png` inside an `icon` folder. This
   is how a game's chibi pixel-art icon becomes its cover.
3. **Default** — the game's title image from `img/titles1`,
   `img/titles2`, or `img/pictures`, else a placeholder with the
   game's initials.

Long-press a game → Plugins & Settings → Settings tab → **Cover
Image** to see the current cover and where it came from (Custom /
Icon / Default), and to change it: **From Files** (any PNG/JPG on
the device), **From Gallery** (one photo, no library permission
needed), **From Game Folder** (an in-app browser of the game's own
folder — tap a folder to go in, tap an image to preview it with
its filename and size, then "Set as Cover"), or **Default** (forget
the custom pick and go back to the icon, or the title image when
there is no icon). The library card and the Continue Playing row
both update immediately, and the pick survives app restarts.

### If a game crashes on boot

Do not guess — send the debug log. The app writes a small log to
**Documents/iOSRPGM-debug.log** (in the Files app, next to the
`Games/` folder) with timestamps for: app launched, opening a game,
player created, http server started, load started, load finished,
load failed, and the web content process stopping. It keeps only
the last ~200 lines. The log is created on app launch, so it exists
even if a game crashes before the player starts — and you can also
read it inside the app: tap the **doc.text button at the top-left
of the library** to open it, with a Copy button. If the sheet says
"No log file yet", the app hasn't written one.

Build 13 also captures what the game itself throws: its JavaScript
errors and `console.error` / `console.warn` output are forwarded
into the log as `js error: …` lines (with the script file and line
number when known), capped at 50 per session. Build 31 adds the
full stack trace (up to 8 frames) to those lines, plus every
failed resource load (`resource failed to load: IMG …`) and every
failed XHR/fetch (`load failed: GET … -> HTTP 404`), so a missing
data file or image shows up even when the server log can't say
why. Repeated identical
404s and JS errors are logged once per session, with a single
"(xN total — repeats suppressed)" summary line when the game
closes, so a typewriter sound effect 404ing once per character
no longer drowns the log. A missing file on
the local server is logged as `http 404` with the raw
percent-encoded request path and whether the same name exists on
disk under another extension (`.ogg`, `.rpgmvm`, `.m4a_`); the
player also logs a one-line `audio inventory` on boot saying
which extensions the two known-missing audio files actually exist
as, and how many files their folders hold.

Build 31 also watches the boot itself: `js boot: …` lines log the
engine (MV/MZ), every scene change (`Boot -> Title`), and once
per second what the boot is waiting on — database loaded, images
ready, and the not-ready bitmaps/audio buffers by name — plus a
"still waiting" line every 10 s while stuck in the boot scene.
At import, a boot check warns (in the import summary and the
log) when the game is missing the files it needs to show its
title: the 4 system sounds, `img/system/Window.png`, the title
images, or `data/System.json`. The import log also says how many
encrypted files the decrypter found and decrypted.

If a game stops when you tap it, send:

- **When it stops** — immediately on tap, a black screen, or
  after the title screen appears.
- **The debug log** — open `iOSRPGM-debug.log` in Files and send
  it (or a screenshot of its last lines).

If the web content process stopped, the app shows "The game
process stopped — this usually means it ran out of memory" with a
Try Again button instead of a blank screen. That usually means
the game (or a heavy plugin) used too much memory on boot — the
log's last lines say how far it got.

### Leaving a game

Tap the floating ball in-game and choose **Exit**. Leaving is
always safe — the game only writes saves when you save in-game,
and leaving exports the session's saves to the active profile's
files, so nothing is lost.

## No Mac? Build it free on GitHub

Xcode only runs on macOS, so this project builds on GitHub's Mac
runners and you install the result by sideloading it.

The workflow (`.github/workflows/build-ipa.yml`) runs **only when
you start it by hand** — there is no automatic trigger, so commits
never burn build minutes by accident. One build takes ~10–15 minutes
of macOS runner time (macOS bills 10x against the 2,000 min/month
quota, so roughly 100–150 quota-minutes per build). Build only when
the app actually changed.

1. **Create a repo** (private is fine) and push this project to it.
2. In the repo, go to the **Actions** tab → **Build unsigned IPA** →
   **Run workflow**. Wait for it to finish (~10–15 min).
3. Download the `RPGMakerPlayer-unsigned-ipa` artifact and unzip it.
4. **Sideload** (with a sideloading tool, or from a PC): drag the
   `.ipa` onto it, sign with a free Apple ID, then on the iPhone:
   **Settings → General → VPN & Device Management** → trust your
   Apple ID.
5. **Re-sign every 7 days** with a free Apple ID (a sideloading tool can
   automate this over Wi-Fi).

## Build & install (on a Mac)

1. Double-click `RPGMakerPlayer.xcodeproj`.
2. Change the bundle ID `com.jose10espinoza.rpgmakerplayer` to
   something unique to you if you ever ship a second copy.
3. Pick your Apple ID under Signing & Capabilities, connect your
   iPhone, press **Run**.

## How it works (for the next person who opens this code)

- `RPGMakerPlayerApp.swift` — app entry point.
- `ContentView.swift` — hosts the library.
- `LibraryView.swift` — game library: grid of cover-art cards
  (or list, from Settings), search, Continue Playing row with play
  time, prominent Add Game button, ⋯ menu (Settings, Storage
  Manager, Backup All Saves). ZIP and folder import pickers,
  swipe-to-delete. Import failures now show the underlying error
  (domain/code) plus what the file looked like (size, ZIP magic,
  iCloud download state), instead of a bare "couldn't be opened".
  Import progress (phase / file / x of N) is shown live, including
  during audio conversion.
- `AppSettings.swift` — all user settings in UserDefaults, plus
  per-game play-time tracking (see `SettingsView`).
- `SettingsView.swift` — the Settings screen (Appearance,
  Controls, Gameplay, Import & Backup, About). Every control is
  wired to a real behaviour; there are no dead toggles.
- `SaveBackupManager.swift` — save-data backups: zips the save
  files (see SaveStore) to Documents/Saves/\<game\>/backups/
  (per game, when a game starts) or Documents/Saves-All-\<stamp\>.zip
  (all games, on demand from the library ⋯ menu).
- `SaveStore.swift` — saves as real files (build 23): per-game
  profiles under Documents/Saves/\<game\>/profiles/\<profile\>/,
  one `<key>.json` per save slot; sync into/out of the web view's
  localStorage via a blank preload page from the same origin, with
  migration of pre-build-23 saves and a guard so one game's saves
  can never be migrated into another game's profile. Also the
  backup/import zips and the Trainer's saved position.
- `ManageSavesView.swift` — the Manage Saves screen (build 23):
  save files with date/size, profile picker, Backup / Import /
  Share / Delete, Select mode.
- `GameDetailView.swift` — the game detail page (build 23): cover,
  engine badge, Save Profile card, New Profile, Play, Manage
  Saves / Plugins & Settings.
- `TrainerView.swift` — the Trainer cheat panel (build 23): Gold,
  Battle, Special, Items, Vars tabs, all via evaluateJavaScript
  against the game's own globals, guarded to no-op politely when
  the game isn't loaded.
- `PlayerOverlay.swift` — the in-game floating ball menu (build
  23): draggable ball + vertical pill of actions, and the
  on-screen keyboard bridge (`window.__rpgKey`).
- `MediaConverter.swift` — the one import-time media converter
  (build 29; replaces `AudioConverter.swift` and
  `VideoConverter.swift`, both deleted): ogg→m4a audio and
  webm→mp4 video in a single pass with one progress stream and
  one summary log line. Audio decodes natively with vendored
  libvorbis (`Vorbis/VorbisDecode.c`), streams PCM straight into
  the AAC encoder, 4 files in parallel; video decodes VP8
  on-device with vendored libvpx + libnestegg
  (`VP8/WebmVpxDecode.c` — see `VP8/README.md`), encodes H.264
  and muxes `.mp4` with AVAssetWriter, Vorbis audio track in the
  `.webm` included as AAC. Never fails an import; one bad file
  is logged and skipped.
- `GameLibrary.swift` — scans `Documents/Games/`; title and
  MV/MZ detection from the game's own files. Creates Documents/
  Games/ on launch and leaves a README.txt in Documents, so the
  app's folder shows up in the Files app even before any import.
  Accepts a game folder with index.html at its root or in www/,
  and re-scans when the app returns to the foreground. Also
  computes on-disk folder sizes for Storage Manager.
- `GameImporter.swift` — ZIP → game folder. Handles the game at the
  archive root, in a `www/` subfolder, or one folder deep. Calls
  the decrypter (below) for both ZIP and folder imports, then the
  audio converter when the setting is on.
- `AssetDecrypter.swift` — decrypts MV/MZ encrypted assets at
  import (`.rpgmvp/.rpgmvo/.rpgmvm`, `.png_/.ogg_/.m4a_` → plain
  `.png/.ogg/.m4a`) using the `encryptionKey` from the game's own
  `data/System.json`, then clears the matching
  `hasEncryptedImages` / `hasEncryptedAudio` flags. Never fails
  an import; a no-op for unencrypted games. Does not run for
  folders dropped directly into `Games/` in Files.
- `ZipExtractor.swift` — thin wrapper around ZIPFoundation
  (weichsel/ZIPFoundation 0.9.19, MIT, vendored under
  `RPGMakerPlayer/ZIPFoundation/` — no SPM, so nothing has to
  resolve on the Actions runner). The library streams each entry
  out of the archive, handles Zip64, and CRC-checks every file,
  so a ~9 GB game ZIP imports without loading the archive into
  memory. The wrapper adds the free-space guard (total unpacked
  size vs free space, up front), skips directories / `__MACOSX` /
  `.DS_Store` / symlinks, and rejects path traversal. No RAR.
  History: two custom inflates were written first
  (in-memory, then streaming) and both failed on real data — the
  last one returned COMPRESSION_STATUS_ERROR on a large real-world
  archive — so the custom code was deleted, not patched a third
  time.
- `SevenZipExtractor.swift` + `RPGMakerPlayer/SevenZip/` (build
  41) — 7z import. The LZMA SDK C sources (7-Zip 25.01, public
  domain, vendored in-project — no SPM, nothing to resolve on the
  Actions runner) are driven by a custom streaming folder decoder
  (`SevenZipExtract.c`), which decodes each solid block in 1 MB
  chunks straight into its files: a ~9 GB game archive extracts
  with a few tens of MB of live memory, and a 600 MB single-block
  file was proven at 18.7 MB peak RSS. Supported: Copy, LZMA,
  LZMA2, PPMd, with an optional BCJ-x86 or Delta filter.
  Password-protected (AES) archives fail with a clear named
  error (no password prompt); BZip2, BCJ2 and Zstandard are not
  supported. Same free-space guard, CRC32 check, symlink skip
  and path-traversal rejection as the ZIP path.
- `ApkGameExtractor.swift` (build 41) — APK import. An APK is a
  ZIP: it is opened with the existing ZIPFoundation path, the
  RPG Maker game root is found inside it (a directory holding
  index.html + js/rpg_core.js or js/rmmz_core.js +
  data/System.json — tried in order: assets/www/, assets/,
  the archive root, then a general search, shallowest first),
  and only that subtree is extracted into the library. If no
  game root is found the import fails with a clear named error.
  Same free-space guard (counting the selected subtree only),
  CRC32 check, symlink skip and path-traversal rejection as the
  ZIP path.
- `PlayerView.swift` — the full-screen `WKWebView` player. The
  game is served over http://127.0.0.1 by `LocalGameServer` (see
  below), persistent data store (saves), no-scroll/no-bounce,
  media autoplay without a tap. If the web content process
  dies (usually out of memory on a heavy game), it shows a clear
  error with Try Again instead of a blank screen. A `DebugLog`
  helper in the same file writes timestamped player events to
  Documents/iOSRPGM-debug.log (last ~200 lines) for diagnosing
  boot crashes — see "If a game crashes on boot" above. The log
  is created on app launch (`GameLibrary.ensureDocuments`) and
  before the player is created, so a crash in player setup still
  leaves a log. Build 11 also injects `UIFileSharingEnabled` into
  the built Info.plist with a Run Script build phase, because
  Xcode 26 strips that key from the generated Info.plist.
- `LocalGameServer.swift` — minimal localhost HTTP server (Network
  framework, loopback only, fixed port 8123 so saves stay on one
  origin) serving one game folder: GET/HEAD, Range requests for
  audio/video seeking, correct Content-Types, path-traversal
  rejection, 64 KiB chunked streaming. Build 12 replaced
  `loadFileURL` with this: the old player enabled file:// XHR
  with two undocumented KVC calls on WKPreferences
  (`allowFileAccessFromFileURLs` /
  `allowUniversalAccessFromFileURLs`), which can throw
  NSUnknownKeyException on iOS 27 and crash the whole app the
  moment a game is tapped — before any log line. `loadFileURL`
  remains only as a fallback if the server fails to start. Build
  16: a `.ogg` request with a converted `.m4a` sibling is served
  the `.m4a` instead, so converted audio plays natively.
- `GameInput.swift` — the one shared button vocabulary. The
  injected `window.__rpgInput(name, down)` sends a synthetic
  keyboard event *and* writes `Input._currentState`, because neither
  channel alone is reliable for every MV/MZ build. Build 23 adds
  `window.__rpgKey(code, down)` in the same script: raw keystrokes
  from the on-screen keyboard (letters/digits/space/backspace/
  return), keydown + keyup 100 ms apart.
  `GameConsole` in the same file: a document-start script that
  forwards the game's JS errors (and `console.error`/`console.warn`)
  to Swift via a `rpgConsole` message handler, logged as `js …`
  lines (capped at 50 per session), plus the `audio inventory`
  log line in `PlayerView` and the 404 sibling/raw-path note in
  `LocalGameServer` — all so the next debug log can say what the
  game itself is throwing and which audio files it really ships.
- `GameBootDiagnostics.swift` — boot diagnostics (build 31). A
  game can black-screen on boot with no JS error and no further
  requests, which the old logging could not see. The shim logs
  the engine, scene transitions, and once per second what the
  boot is waiting on (database loaded, images ready, not-ready
  bitmaps and pending audio buffers by name), plus a "still
  waiting" line every 10 s while stuck in the boot scene.
- `GameBootCheck.swift` — import-time boot check (build 31).
  Lists the files a game needs to show its title that are
  missing (4 system sounds, `img/system/Window.png`, title
  images, `data/System.json`), in the import summary and the
  debug log. Never fails an import.
- `GameChoiceFallback.swift` — the Drill choice watchdog (build
  30). Some games replace the standard text choice window with
  Drill image buttons (`img/Menu__ui_messageBtn/`); on this phone
  those buttons can be created and tappable but never render, so
  the player guesses where to tap. The shim logs every choice
  (options, Drill style, each button's position/visibility/
  opacity/bitmap state, Graphics vs canvas size) and, when the
  buttons are not visibly rendering after a settle window, hides
  the Drill group and shows the standard MV text choice window
  for that choice, restoring Drill when the choice closes. It
  never touches the standard window when Drill is disabled, and
  never changes a game whose Drill buttons render fine.
- `GamepadOverlay.swift` — the on-screen pad (press-and-hold
  buttons, never tap-only, so directions can't stick). Build 28
  renders it from a per-game `PadLayout` (positions + looks)
  instead of the fixed HStack.
- `PadLayout.swift` — the visual pad layout model + per-game
  store (positions as screen fractions, per-button colour /
  shape / 3D / size), the default layout, the free-spot finder,
  and the sync with the keybinds.
- `PadEditorView.swift` — the visual controller editor (build
  28): the edit-mode overlay (drag buttons, dashed outlines,
  Done / Reset / + toolbar), the Edit Button sheet (appearance
  + key mapping + delete), and the key picker (letters, numbers,
  special keys, Scroll Up/Down).
- `GameControllerManager.swift` — GameController framework wiring
  for Xbox / PS5 / MFi controllers, same input channel as the pad.

## What it doesn't play (known limits)

- **XP / VX / VX Ace:** not web games. Needs a native engine — a later
  phase, not this app.
- **RAR / 7z archives:** ZIP only in v1. If a game only comes as
  RAR/7z, extract it on a PC first and re-zip it, or wait for a
  later version. (Deliberately not half-added: a broken extractor
  is worse than a clear "ZIP only" message.)
- **Encrypted ZIPs:** rejected with an error, not silently
  mis-unpacked — ZIPFoundation drops encrypted entries from the
  listing, so an archive with no readable entries is reported as
  damaged/possibly encrypted. Zip64 archives are supported
  (streaming, via ZIPFoundation).
  (Encrypted *assets* inside a game are different — those are
  decrypted at import, see "Encrypted games" above.)
- **Games that need a plugin's external service** (e.g. a plugin
  that phones home to a server): the game runs locally, so anything
  requiring its own server won't work — same as playing the HTML5
  deploy offline on PC.
- **Plugins that assume a keyboard:** most work through the pad /
  controller (they see the same key presses), but a plugin with its
  own custom key bindings may need keys this pad doesn't send.
- **Performance:** the game runs in a web view, so a very heavy
  MZ game with lots of parallel events / big maps will run about
  like the same game in mobile Safari — fine for most games, not
  magic.

## Project layout

```
rpgmaker-player-ios/
├── RPGMakerPlayer.xcodeproj/        # double-click to open in Xcode
│   ├── project.pbxproj
│   └── xcshareddata/xcschemes/      # shared build scheme
├── RPGMakerPlayer/
│   ├── RPGMakerPlayerApp.swift      # app entry point
│   ├── ContentView.swift             # hosts the library
│   ├── LibraryView.swift             # game list, import, delete
│   ├── GameLibrary.swift             # Documents/Games scan, titles, MV/MZ detect
│   ├── GameImporter.swift            # ZIP -> game folder (root / www / one-deep)
│   ├── AssetDecrypter.swift           # MV/MZ encrypted assets -> plain, at import
│   ├── ZipExtractor.swift            # ZIP extraction via vendored ZIPFoundation
│   ├── ZIPFoundation/                # ZIPFoundation 0.9.19 (MIT), vendored sources
│   ├── PlayerView.swift              # fullscreen WKWebView player, saves, debug log
│   ├── LocalGameServer.swift         # localhost HTTP server for the game folder
│   ├── GameInput.swift               # shared button -> JS input bridge
│   ├── GameChoiceFallback.swift      # Drill choice watchdog + standard-window fallback
│   ├── GameBootDiagnostics.swift     # boot watchdog: scene/db/images/audio state
│   ├── GameBootCheck.swift           # import-time boot file check
│   ├── PluginManager.swift           # js/plugins.js on/off toggles
│   ├── GameOptionsSheet.swift        # per-game Plugins & Settings sheet
│   ├── PluginCompatibility.swift     # import-time compat scan + load-crash auto-off
│   ├── GamepadOverlay.swift          # on-screen pad, renders from PadLayout
│   ├── PadLayout.swift               # visual pad layout model + per-game store
│   ├── PadEditorView.swift           # visual controller editor + key picker
│   ├── GameControllerManager.swift   # Xbox / PS5 / MFi controller support
│   ├── SaveStore.swift               # saves as files + profiles + sync
│   ├── ManageSavesView.swift         # Manage Saves screen
│   ├── GameDetailView.swift          # game detail page
│   ├── TrainerView.swift             # Trainer cheat panel
│   ├── PlayerOverlay.swift           # floating ball menu + keyboard bridge
│   └── Assets.xcassets/              # app icon + accent color
├── .github/workflows/build-ipa.yml    # manual unsigned-IPA build
├── .gitignore
└── README.md
```

## First test

To test with a game: import its ZIP, tap it (detail page), tap Play, and check in order:

1. The title screen appears (proves `index.html` + data files load).
2. A new game starts and the opening map renders.
3. Touch movement works; then the on-screen pad; then a controller
   if one is paired.
4. Save at a save point, quit to the library, reopen — the save is
   still there (proves persistent storage).

If it stalls on a black screen, the first suspects are a plugin
that needs a real keyboard event the bridge doesn't send, or a
`www/` layout the importer didn't flatten — check the game folder
in Files (it is visible under "On My iPhone → iOSRPGM →
Games") and confirm `index.html` sits at the folder root.

## Open source libraries

iOSRPGM is original code written for this app, plus the open-source
libraries below, used under their licenses. The full list — versions,
licenses, upstream URLs, and where each license text lives in this
repo — is in [`ATTRIBUTIONS.md`](ATTRIBUTIONS.md).

| Library | Version | License | Used for |
|---|---|---|---|
| ZIPFoundation | 0.9.19 | MIT | ZIP extraction for game imports |
| libogg | 1.3.5 | BSD | Native Vorbis decoder (with libvorbis) |
| libvorbis | 1.3.7 | BSD | Native Vorbis decoder — converts `.ogg` to `.m4a` at import |
| libvpx | 1.15.0 | BSD | VP8 decoder — title movie to `.mp4` at import |
| libnestegg | Mozilla mozilla-central | ISC | WebM demuxer for the VP8 decoder |
| BZip2 (libbzip2) | 1.0.8 | BSD-style | 7z extractor codec |
| Zstd | 1.5.6 | BSD | 7z extractor codec |
| LZMA SDK (7-Zip) | 25.01 | Public domain | 7z extractor core |
| ogg-vorbis-decoder | 0.1.19 | MIT | JavaScript Vorbis decoder, fallback in the audio shim |
| lz-string | 1.5.0 | MIT | Save-format compression (`LZString.swift`) |
