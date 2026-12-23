# Changelog

## [0.1.0]

- Antigravity's usage scan no longer loses conversation databases to leaked process pipes: every `sqlite3` pipe is closed before its run returns (timeouts and child lookups included), a pipe that cannot be created or read is an error instead of empty output, a database that fails or answers nothing is not cached as complete and is retried on the next refresh, the scan cache version is bumped so the wrong cached entries are read again, and a cold scan stops at its time budget to resume on a later refresh without losing or repeating rows.
- The Power screen shows what the Mac gives the devices on its USB-C ports as a branch of the flow diagram, one per device, named as USB reports it or "USB-C" when its port can't be matched, and leaves it out of the Mac's own use: the Mac's own use is what comes in, less the battery and the ports. It reads the SMC's port rails (`DnJV` × `DnJI`), falls back to the battery's `PowerOutDetails` only when no rail answers, leaves out idle ports under 0.20 W and the port the Mac charges from, and never reads the negotiated `PDPowermW`.
- The Power screen splits the Mac's own use into live CPU, GPU, Memory, optional ANE (spoken as Neural Engine) and Other readings from the M5's AppleCLPC IOReport counters. Unavailable, frozen and over-total readings are hidden or discarded; no estimates are shown.
- The Mac page shows its last readings as soon as it is reopened, for up to 30 seconds. Quick readings publish independently of disk space, network name and temperatures; CPU, disk, network and process rates restart from a fresh baseline after each visit, with the second reading 0.3 seconds after opening.
- Agents shows how many valid rate-limit resets a tool has under its quota rows: Claude and Codex from what they already report, Grok by asking grok.com while it is turned on; a count of zero shows nothing, and the known expiries are in its tooltip.
- Agents keeps counting a tool's finished days after the tool deletes its logs: each finished day's tokens and cost are saved in `~/Library/Application Support/Topdeck/usage-history.json`, merged with the fresh scan so a day counts once, and turning a provider off deletes its saved days.
- A click on Mac's Battery card opens a Power screen: a diagram of how the adapter's power is split between the Mac and the battery, or what the battery gives on its own, and the battery's power over the last minute.
- Mac's Battery card shows the battery's power as it charges ("+26 W") or drains ("−12 W"), and turns it amber when the adapter gives less than the Mac uses. A sensor that fails once is asked again, so the readings come back after the Mac wakes.
- Now's settings list the Mac's calendars by account, and you choose which ones Topdeck shows (holidays, birthdays and subscribed calendars can be left out); all show to begin with, and one added later shows too.
- Antigravity dates a generation from the step that owns it, skips rows that only count the system prompt, and keeps a local scan cache so a cancelled read can resume. A model with no known price still counts its tokens, with no cost.
- Antigravity shows both of its quota pools: with the `agy` CLI installed, Topdeck reads its read-only `/usage` report (accepted only when it shows no model ran), and otherwise asks Google for the quota summary before any partial per-model data.
- Agents shows every quota pool of a tool, not only the first 5h and week: Antigravity's Claude pool and Codex's Spark pool each get their own rows under their name.
- Now's weather column gives the place its own line, so a long name is no longer cut short; with nothing playing it fills the space under the hours with as many days as fit, and Apple's mark is a small footnote at the bottom right.
- The notch opens on Now every time, rather than on the space used last or the one an ongoing activity belongs to.
- Floating notes edit like a normal text editor: the text no longer jumps when the pointer enters, a save is not read back into the editor, and a note takes the keyboard only when you click into it or open it, not when the deck or the Command Bar closes.
- A space's name is no longer repeated under the navigation: pages with nothing of their own for the second row (an empty Shelf, Clipboard turned off, Tools, Mac) lose it, and pin and Settings move to the body's top right.
- Mac has a thermal strip with the system's state and the CPU, GPU, SSD and battery temperatures, six plainer tiles (with the battery's time left), the volume and brightness in one card, and a list of Sound, Displays, Network, Storage and System that shows where each stands. The busiest-processes table is gone from the page.
- Mac shows the GPU's temperature (from the SMC, read-only), leaves out a temperature the Mac does not give, and its System row shows what failed, what has updates or the busiest process instead of the macOS version. The System screen opens on the process table (sortable, with app icons and a CPU bar), then Services and Homebrew; it is there whenever Performance or System Admin is on.
- Tools is tidier: the capture tools are two toolbars, the recording options are three small toggles at the end of the second, recent captures are a grid without kind badges, and Timer, Keep Awake, Sleep Screen, Pick Colour and Shortcuts are one list with a pill on each row.
- An empty Shelf is a drop zone with an illustration and a Choose Files… button; with files, Add Files… is an icon in the second row, and dragging files over the tiles shows how many will be added.
- Recording stops only once on repeated clicks. Cancelling an export and retrying keeps the new task's state; exports use separate temporary files and replace an existing output without deleting it first.
- Topdeck starts from ILoveNotch 1.4.0, without Mirror, Android sharing, the App Store edition or Sparkle.
- A new deck: black at the notch, fading to a deep blue-grey, 700 by 430 to begin with, and a colour for each space. Six spaces sit in two wings beside the camera: Now, Shelf and Clipboard on the left, Tools, Agents and Mac on the right, with sub-tabs for Agents and Mac. Settings reorders and hides them. Now shows what's playing, the agent waiting, the day's events and notes, a month, the weather, the timer and Keep Awake. The Glass theme, the tab row and the app drawer are gone.
- Now's add field is an icon, the text and one style button: the icon shows whether the entry is an event or a note and switches it, and a note's colour and window are set in a small panel under the button.
- Notes live in Now: the add field takes a colour and a window, a click opens a note in a floating window, and a right-click colours, pins, shares, reveals or deletes it. Search is in the Command Bar.
- Settings has one page, Shortcuts & Windows, for Windows, Window Switcher, Command Bar and Input Sources.
- While music plays, four thin bars in the cover's colour move beside the camera.
- The closed notch shows what an activity is to the left of the camera and its state to the right, and a file dragged near becomes a drop target for the shelf.
- A new app icon and menu bar glyph.
- Windows: shortcuts for halves, thirds, quarters, almost maximize and the next display, drag to snap, and saved
  layouts.
- Clipboard pastes into the app in front, as plain text if you like, removes tracking from links, and skips apps you list.
- Agents: answer Claude Code and Codex permission requests and Claude's questions from the notch.
- Agents has three columns like Now: sessions (or the period's total, share and last 30 days) on the left, and a table with each tool's spend beside its quota on the right.
- Keep Awake: keep the screen on or let it sleep, and stay awake until a chosen time.
- Input Sources: each app gets its own keyboard input source when you switch to it, Chinese ones included.
- Storage: clean Xcode's DerivedData, device support, archives, and caches, and see what fills the home folder. Items go to the Trash after a review.
- Shelf: upload a file to your Cloudflare R2 bucket from its menu and copy its link. Keys stay in the keychain.
- Monitors: set external monitors' brightness and volume over DDC, dim the picture of one that doesn't answer, and put every display to sleep.
- System Admin: start, stop, load, disable, and remove your launch agents, and upgrade, uninstall, and check Homebrew packages, from the notch. Off by default.
- Window Switcher: Option-Tab (or your own shortcut) shows every window with a thumbnail; type to filter, let go to pick. Off by default.
- Record Window and Record Screen: a three-second countdown in the closed notch, then a red dot and the clock with Pause and Stop; system audio and the microphone are switches in a popover and off to begin with. A recording is an MP4 in the Captures folder and opens in a video editor (trim, zoom that follows the cursor, crop, speed, background, audio; MP4 and GIF export) whose edits are kept beside the video.
