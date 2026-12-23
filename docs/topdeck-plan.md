# Topdeck plan

Topdeck is Fred's macOS notch and utility app. The base is ILoveNotch (MIT). Features come from
OmniMac (MIT), Atoll (MIT) and MacTools (GPL-3.0-only).

## Source rules

- Reuse first. Before writing a feature, check the source listed for it, then GitHub for something
  better. Only write what no suitable project covers.
- Allowed licences: MIT, BSD, Apache-2.0, ISC, zlib. Read the licence file, not GitHub's label.
- Adapted code keeps its copyright notice, and the source goes in `THIRD_PARTY_NOTICES.md`.
- All names in the project use Topdeck: modules, types that carry a project name, bundle IDs, URL
  schemes, log subsystems, data folders, keychain labels. Rename adapted code on the way in. The only
  place an upstream name may appear is its credit and copyright notice.
- GPL and non-free projects are behaviour references only. Never copy, translate or closely paraphrase
  them, and do not open their source files: MacTools at any later revision, AltTab, Ice, boring.notch,
  DockDoor, macshot, InputSourcePro, Cork.
- One exception: MacTools at commit `9197035650b67f1c313960e8b1dded7a710264dd`, the last Apache-2.0
  revision before its GPL move. Plugins in `Plugins/` at that commit may be adapted. Read only that
  commit, never a newer file, and take no fixes from later history. Keep its copyright notice, mark
  the code as changed, and record the commit in `THIRD_PARTY_NOTICES.md`. Do not use the MacTools
  name or branding.
- Topdeck stays MIT.

## Reuse sources

| Branch | Start from |
|---|---|
| `agent-approvals` | Atoll `Features/Agents`, `Features/AgentsUI` (MIT) |
| `window-manager` | Rectangle (MIT), and KeyboardShortcuts (MIT) for the shortcut recorder |
| `clipboard-plus` | Maccy (MIT) for ignore rules and plain paste, on the existing Clipboard feature |
| `capture-tools` | capcap (MIT), then OmniMac `Features/Tools` (MIT) for what it lacks |
| `input-switch` | MacTools `AutoInput` at the Apache-2.0 commit, or TypeSwitch (MIT) |
| `display-controls` | MonitorControl (MIT), MacTools `DisplayBrightness` and `DisplaySleep` at the Apache-2.0 commit |
| `keep-awake-plus` | The existing Keep Awake, then MacTools `KeepAwake` at the Apache-2.0 commit, without closed-lid mode |
| `storage-tools` | MacTools `XcodeClean` at the Apache-2.0 commit; OpenDisk (MIT) as a candidate for the disk browser |
| `system-admin` | MacTools `LaunchControl` and `Homebrew` at the Apache-2.0 commit |
| `r2-upload` | MacTools `CloudflareR2` at the Apache-2.0 commit, or Soto S3 (Apache-2.0) |
| Batch 3 | OmniMac for the window switcher and command bar, Stats (MIT) for performance |

## Scope

Kept from the base: notch surface, no-notch display support, Media, Shelf with AirDrop, Calendar,
Notes, Shortcuts, Timer, Keep Awake, Sound, AI Usage, Agents, volume HUD, Show in Notch.
Network stays for now and gets a keep-or-cut decision later.

Removed: Mirror, Android Quick Share, App Store edition, Sparkle updates, equaliser, app cleaner,
DMG installer, closed-lid keep awake (it needs a passwordless sudoers rule), fan control, charge
limit, hide notch, plugin marketplace, themes, workflow automation.

## Batches

Each line is one branch.

Batch 1 (merged):

1. `sticky-notes`: pinned notes, design below.
2. `agent-approvals`: answer Claude Code and Codex permission requests and `AskUserQuestion` prompts
   from the notch. Adapt Atoll's blocking hook. Put the socket in the user's Application Support
   folder with `0600` set before listening, not in `/tmp`. If Topdeck is not running or does not
   answer, the agent's normal prompt must take over. Never approve by default.
3. `window-manager`: halves, thirds, quarters, almost-maximize, next display, drag-to-snap, saved
   layouts.
4. `clipboard-plus`: paste as plain text, strip link tracking parameters, app ignore list. Extend
   the existing Clipboard feature. Password manager content is never recorded.
5. `capture-tools`: area screenshot with annotation, pin an image on screen, OCR, QR recognition,
   colour picker, scrolling capture.

Batch 2 (merged):

6. `input-switch`: remember and switch the input source per app.
7. `display-controls`: per-display brightness and volume for external monitors over DDC, plus an
   action that sleeps all displays at once. Unsupported monitors show as unavailable.
8. `keep-awake-plus`: extend the existing Keep Awake with a keep-screen-on choice and timed or
   until-a-time sessions. No closed-lid mode.
9. `storage-tools`: Xcode clean by category (DerivedData, device support, archives, caches) and a
   disk usage browser. Scanning reads metadata only. Deletion goes to the Trash after a review list,
   and never follows symlinks.
10. `system-admin`: view and manage launchctl items in the user's domain, and a Homebrew package
    list with upgrade, uninstall and doctor. No privileged helper. Destructive actions confirm first.
11. `r2-upload`: upload files from the Shelf to Cloudflare R2. Keys live in the Keychain through the
    existing `APIKeyVault` and are never logged.

Batch 3 (merged): window switcher by windows, performance and battery health, command bar. Menu bar icon
hiding was part of it and was removed in round 3.

## Pinned notes

A note has three states: in the notch (default), pinned to the desktop, always on top.

- Desktop: borderless panel at `kCGDesktopIconWindowLevel + 1`, with
  `[.canJoinAllSpaces, .stationary, .ignoresCycle]`. Above the icons, below normal windows.
- On top: `.floating` level, plus `.fullScreenAuxiliary` so it shows over full-screen apps.
- Switching: from the note's row in the notch and from buttons shown on hover in the window. The
  window has no title bar.
- The window edits the same `NotesFeature` store as the notch. It must become key for typing, and
  Chinese input composition must work; do not intercept Escape during marked text.
- Saved state: `window: desktop|top` and a stable `topdeck-id:` in the note's front matter (plain
  `id:` belongs to other Markdown apps). Today a note
  named after its title gets a new ID on every launch, so window state cannot key on it.
- Frames: UserDefaults, keyed by note ID and display, so dragging does not rewrite the file.
- Unplugged display: move the window onto a visible screen and keep the saved frame for its return.
- Lifecycle: `FeatureHost` stops features while the notch is hidden or suspended. Pinned windows must
  keep loading and saving in that phase.
- Deleting a note closes its window. Restart restores all pinned windows.

Logic goes in testable code with no AppKit: front matter parsing, the frame store, screen placement.

Needs a real Mac: both levels with Spaces, full-screen apps, Stage Manager, Show Desktop, Chinese
input, and unplugging the external display.

## How work flows

All work is local. Each feature gets a branch, implemented by a Sonnet or Haiku subagent in the
feature's folder, touching shared files only to register the feature. Logic goes in AppKit-free,
tested code, and warnings are errors. The primary session builds the branch on Xcode 27.1, reviews it,
waits for CI, and merges it to `main`. Nothing merges to `main` before review. Fred checks behaviour on
the Mac.

## Not yet verified on a Mac

- Agent approvals in the notch.
- R2 uploads against a real bucket.
- DDC on a real monitor.
- Scrolling capture.
- Window switcher.
- Command bar with Chinese input.
- Temperature and disk readings, the SMC's GPU temperature on other chips than the M5, and the process table's icons.
- Synced lyrics (`lyrics-lrclib`, LRCLIB) in the Now card with a real player.

The window switcher defaults to Option-Tab because Command-Tab needs an event tap.

## Now space

Now is rebuilt to the NowToday, NowPlaying, NowAlert, NowAdd, NowFree and NowMin boards. The Plan space and
the Reminders feature (Tasks, due alerts, time blocking, the Reminders permission) are removed; the
owner's Apple Reminders data is untouched. Calendar lives in Now, and Weather is new: Core Location
once (reduced accuracy), Apple's geocoder for the place name, and Apple's WeatherKit for the forecast
(no air quality), with coordinates rounded to two decimals. WeatherKit is a restricted entitlement, so
`scripts/sign-weather.sh` embeds a provisioning profile and signs with `App/Topdeck.weather.entitlements`
when one is installed; to get weather in your own build, make a profile with WeatherKit for your own App ID.

## Round 3

New colours (the black deck fades to `#10131B`, each space has an accent), a new app icon, and six spaces:
Now, Shelf and Clipboard in the left wing, Tools, Agents and Mac in the right. Stash is gone. Shelf (large thumbnail tiles and four
drop targets) and Clipboard (filters, search, list and a large preview) follow the `Shelf3` and `Clipboard3`
boards; every screenshot Topdeck takes goes into Clipboard's history. The old Media tab is gone, and with it
the waveform that listened to the system audio: the Sound tab keeps the audio permission for per-app volumes. There is no Notes tab: notes are in
Now (add field with colour and window, a list with a click-to-open window and a context menu), the folder and
sort order are in Settings, and search is in the Command Bar. The menu bar hider is removed along with its
Settings page. Settings gets one page, Shortcuts & Windows, for Windows, Window Switcher, Command Bar and
Input Sources. The bars in the closed notch while music plays move to a made-up pattern and capture no audio.
Wings: Now, Shelf, Clipboard; Tools, Agents, Mac.

Batch 3 of round 3 rebuilds Tools, Agents and Mac to the `Tools3`, `Agents3` and `Mac3` boards, and the
sub-tabs are gone: Mac's old tabs are screens that slide over its page. Recording and the video editor are batch 4 (below). Cost and tokens use one path: the log scanners and `ModelPricingStore`
the app already had, read back as far as the logs go ("All"), with prices fetched once a day from the same
three public lists. Cline is a provider: tokens and cost from `~/.cline/data/sessions`, read as a stream so no
conversation is held in memory, and its plan limits from Cline's own endpoint with the CLI's access token.
The owner's earlier usage readers (price feed, aggregator, Cline, Codex and Grok history) were compared with
these and not copied where the app already had the same thing.

Mac temperatures and System (`system-and-gpu`) use one approved private API: the Mac page reads temperatures from the
SMC (the `AppleSMC` user client, through IOKit's `IOConnectCallStructMethod`). It is read-only and never writes a key,
needs no root, and fails soft: if the service cannot be opened the page falls back to the IOHID sensors alone. The GPU's
temperature comes from the SMC, from a flat list of its keys across Apple silicon generations (key names as listed by
the Stats project, MIT; no code copied); the others come from IOHID, with the SMC only as a fallback where IOHID gives
none (the battery; the CPU has no reliable cross-generation key list, so none). Quick performance readings publish
independently of disk space, the network name and temperatures. The last values stay visible for up to 30 seconds
between visits, and rates restart from a fresh baseline with the second quick reading 0.3 seconds after opening. The
System row on the Mac page shows a summary (what failed, what has updates, else the busiest process), and the System
screen opens on the process table (Processes, Services, Homebrew); it exists whenever Performance or System Admin is on.

## Power

Fred approved read-only SMC power reads (2026-12-23): adapter watts (`PDTR`), battery voltage and current (`B0AV`,
`B0AC`), and USB-C port rails (`DnJV`, `DnJI`). Nothing is written and charging is not controlled. The battery's
registry entry is the fallback and can be up to a minute old. The Power screen shows how the adapter's power is split,
then what the Mac itself uses, by measured CPU, GPU, memory and the rest.

The Mac's own use is the adapter's power less the battery and USB-C output, not the SMC's system total (`PSTR`), which
is about a second behind. In 20-second medians with a device charging from a port, PSTR / Mac figure was 24.23 / 15.86 W
at rest and 22.86 / 14.65 W under GPU load. With idle ports, the values were 19.38 / 19.28 W at rest and 25.56 / 25.42 W
under CPU load; PSTR was within 0.2 W of the Mac figure. It includes port output when a device is powered, so it is a
comparison and not the denominator. On the Mac17,3 (M5, AppleT8142CLPC), read-only AppleCLPC energy counters from
`/usr/lib/libIOReport.dylib` distinguish CPU, GPU, ANE and DRAM. The library and symbols are loaded dynamically; the
split is hidden if they are unavailable, the chip or OS is unknown, or no valid parts are read. A frozen counter is
left out while the live parts remain visible.
The verified IDs are for macOS 27; GPU and ANE IDs differ on macOS 26. Counters report nJ, converted to watts from
successive readings. Only advancing counters appear. Neural Engine appears from 0.1 W; below that its share stays in
Other. Other is the Mac figure less the visible measured parts, so the rows add up. A sample whose parts exceed the Mac
figure is ignored and the last valid split stays visible. Display backlight is not a row: `PBwo` and `PDBR` are absent,
and `PBLR` reads about 0.01 W. No per-app watts.

On this Mac, CPU measured 0.3–0.7 W in a quiet window, 13.5 W with `yes` x4, then 8.4 W with other work running.
GPU moved 0 → 4.43 → 0 W under a GPU load and ANE 0 → 1.12 → 0 W under an OCR load. DRAM moved 0.89 → 1.78 → 0.63 W. The parts
stayed below the Mac figure except for two one-second samples while load changed; those samples are discarded.

What goes out to the devices on the USB-C ports is taken off as well: the Mac's own use is what comes in, less the
battery's charge and less the ports' output, on the adapter and on the battery. The live reading is the SMC's port
rails, `DnJV` (volts) × `DnJI` (amps), `flt ` each, for channels 1...4 (key names, the 0.20 W idle floor and the
channel order from lingyired/status-trio, Apache-2.0, pull requests #206 and #306, and k06a/macpow, MIT; no code
copied). Channels number the USB-C ports in `PortNumber` order; MagSafe, HDMI and the card slot take none. An M5
MacBook Pro (Mac17,3) answers D1–D3, D4 is absent, and all three read 0 with nothing attached. When none of those keys
answer, the battery entry's `PowerOutDetails` ports stand in, their `Watts` in milliwatts and about a minute old;
`PDPowermW` is the power a port negotiated, not what it draws, and is never read. Outputs under 0.20 W and values that
cannot be one port's are left out, and so is the port the Mac itself charges from: the `IOPortFeaturePowerSource` with
a `WinningPowerSourceOption` sits under that port's `Port-USB-C@n`. Each powered port is a branch of the diagram,
named from the `IOUSBHostDevice` on it (`USB Product Name`; hubs and billboards left out; "iPhone +1" when a port
carries more than one), or "USB-C" when its port cannot be matched to a device. The registry is read only when a port
has output and never on its own; everything is read only while the Mac page is on screen, like the rest of the page.
Figures that cannot be of one moment (a port output more than the adapter gives, or more than the battery gives when
it is the only source) give no flow, and the tracker rides them out as it does the others.

Confirmed on 2026-12-23 with an iPad on port 1: D1JV read 5.115 V and D1JI read 2.099 A, or 10.74 W, against
10736 mW in `PowerOutDetails`. Remaining real-Mac checks: which channel owns each port beyond the observed D1/D2
mapping (this Mac has three answering channels but only @1 and @2 mappings, so the third displays as "USB-C"), and
fallback behavior when no SMC rail answers.

Needs a real Mac: the IOReport mapping on other chips and OS versions, figures after the cable goes in and out, an
adapter that is too small, and waking with the notch pinned open.

Batch 4 of round 3 (`round3-record`) adds window and screen recording and the video editor (`Editor3`), adapted from Snapzy
(BSD-3-Clause, commit `77d3d3feb7f4`; the clone is deleted when the batch is done). Recording is ScreenCaptureKit into
`AVAssetWriter`: H.264 MP4 at the display's scale and 60 fps, written in fragments so a recording cut short still plays,
with the system audio and the microphone as two tracks. The countdown, clock, Pause and Stop live in the closed notch as an
ongoing activity of Capture. A recording that ends by itself is closed, kept and announced once. The editor is a normal window
(Trim, Zoom, Crop, Speed, Background, Audio; undo and redo; MP4 and GIF export) whose edits are a JSON sidecar beside the
video; the edit model, timeline maths and export settings are AppKit-free and tested, and export runs off the main thread.

Needs a real Mac: recording a window and a screen, the Screen Recording and microphone prompts, system audio, a revoked
permission mid-recording, a closed window, a full disk, the notch states on a notch and a notchless display, and the editor
against a real recording.
