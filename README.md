# Gauge

[![build](https://github.com/amargupta0428/Gauge/actions/workflows/build.yml/badge.svg)](https://github.com/amargupta0428/Gauge/actions/workflows/build.yml)

A small native macOS menu bar monitor for CPU and RAM. It's around 450 lines of
Swift/AppKit that read straight from the Mach kernel, with no dependencies and
no Electron.

<p align="center">
  <img src="docs/menubar.png" alt="Gauge in the menu bar showing CPU and RAM percentages" width="300">
</p>

It sits in your menu bar. Click it for a full breakdown and the top apps using
your machine:

<p align="center">
  <img src="docs/screenshot.png" alt="Gauge dropdown showing CPU, RAM breakdown, memory pressure, and top processes" width="380">
</p>

## Features

- Live CPU % and RAM % in the menu bar, updated every 2 seconds
- A memory breakdown that accounts for every byte: App, Wired, and Compressed
  (which add up to "used"), plus Cached and Swap
- Top apps by CPU and by memory, grouped per app so a browser or several CLI
  sessions show up as one row
- Launch at Login toggle (uses `SMAppService`, macOS 13+)
- No Dock icon, and very low overhead
- A single self-contained `.app` with nothing to install system-wide

## Build

You need the Swift toolchain from Xcode or the Command Line Tools
(`xcode-select --install`).

```sh
./build.sh
open build/Gauge.app
```

This produces `build/Gauge.app`. Drag it to `/Applications` to keep it, then use
the Launch at Login menu item so it starts with your Mac.

## How it works

CPU usage comes from the `host_statistics(HOST_CPU_LOAD_INFO)` tick counters.
Gauge reports the busy fraction between refreshes as a share of the whole
machine, where 100% means every core is saturated. The per-app list is
normalized to that same scale so it lines up with the headline number.

RAM comes from `host_statistics64(HOST_VM_INFO64)`. Gauge reports
`App + Wired + Compressed` as "used," which matches the "Memory Used" figure in
Activity Monitor.

### A note on "used" memory

macOS memory accounting has a few valid interpretations, so Gauge shows the
breakdown instead of one opaque number.

App, Wired, and Compressed add up to "used." Wired is kernel and driver memory
that no app owns. Compressed is data macOS squeezed to save room. Cached is file
data kept in RAM for speed; it's reclaimable on demand, so it counts as
available even though it isn't "free." That's why "used" is not `total - free`,
and why a per-process list can never add up to "used": a lot of it is kernel and
cache rather than any single app.

## Glossary

What each term in the dropdown means:

| Term | Meaning |
|------|---------|
| Load | How many threads want the CPU (running plus waiting), averaged over the last 1, 5, and 15 minutes. Compare it to the core count; above that, tasks are queuing. |
| Thermal | How hot the Mac is. `Serious` or `Critical` means macOS is throttling the CPU. |
| App | RAM that apps are actively using for their working data. |
| Wired | Locked memory the kernel and drivers can't page out. |
| Compressed | Inactive data macOS zipped in place to save room. |
| Cached | Disk files kept in RAM for speed. Reclaimable, so it counts as available. |
| Swap | Data pushed out to disk when RAM ran out. It's slow, so high swap means real pressure. |
| Memory pressure | The kernel's own verdict on memory strain. `Elevated` or `Critical` means the system is struggling. |

## Uninstall

Quit from the menu (turn off Launch at Login first if you enabled it), then
delete `Gauge.app`.

## License

MIT. See [LICENSE](LICENSE).

*AI involvement: this project was built with heavy use of Claude (Anthropic) for code and analysis; all results were verified by the author.*
