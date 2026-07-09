# PulseBar

A tiny, native macOS **menu bar monitor** for CPU and RAM. No dependencies, no
background daemons, no Electron — just ~150 lines of Swift/AppKit reading
straight from the Mach kernel.

```
 cpu 12%   memory 61%
```

Click it for exact figures and a launch-at-login toggle.

<!-- Add a screenshot here: docs/screenshot.png -->

## Features

- Live **CPU %** and **RAM %** in the menu bar, refreshed every 2 seconds
- Dropdown with exact CPU load and RAM used / total (GB)
- **Launch at Login** toggle (uses `SMAppService`, macOS 13+)
- No Dock icon, negligible resource use
- Single self-contained `.app` — nothing to install system-wide

## Build

Requires the Swift toolchain from Xcode or the Command Line Tools
(`xcode-select --install`).

```sh
./build.sh
open build/PulseBar.app
```

That produces `build/PulseBar.app`. Drag it to `/Applications` if you want to
keep it, then use the **Launch at Login** menu item so it starts with your Mac.

## How it works

- **CPU** — samples `host_statistics(HOST_CPU_LOAD_INFO)` tick counters and
  reports the busy fraction *between* refreshes, so it reflects current load
  rather than uptime averages.
- **RAM** — reads `host_statistics64(HOST_VM_INFO64)` and reports
  `active + wired + compressed` pages as "used." This matches **Activity
  Monitor's "Memory Used"** figure.

  > macOS memory accounting has several valid interpretations. Tools like
  > `memory_pressure` report a more optimistic "free" number because they treat
  > reclaimable file-backed cache as available — so those figures won't be the
  > exact complement of PulseBar's. PulseBar deliberately follows the Activity
  > Monitor definition most people recognize.

## Uninstall

Quit from the menu (or the app), turn off Launch at Login first if you enabled
it, then delete `PulseBar.app`.

## License

MIT — see [LICENSE](LICENSE).
