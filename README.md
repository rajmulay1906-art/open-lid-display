# openlid — Disable MacBook Built-In Display (Lid Open)

A free, open-source macOS Swift CLI and `launchd` daemon that disconnects the MacBook's built-in display while keeping the lid open and an external monitor active.

## How it works

1. **Tier 1 (Primary — true GPU disconnect):** Uses SkyLight/CoreGraphics private transaction APIs (`SLSBeginDisplayConfiguration` → `SLSConfigureDisplayEnabled(cfg, builtinID, false)` → `SLSCompleteDisplayConfiguration(cfg, .forSession)`), removing the built-in panel from the active display list while keeping the keyboard and trackpad working.
2. **Tier 2 (Secondary):** Attempts `SLSDisplayControlClient` clamshell state request if authorized in the current environment.
3. **Tier 3 (Fallback):** Sets built-in display brightness to `0` via `DisplayServicesSetBrightness` / `SLSSetDisplayBrightness` / `CoreDisplay_Display_SetUserBrightness` and prints an explicit warning that backlight-only mode saves no GPU power.

## Safety guarantees

- Never disables the built-in display unless at least one eligible active external display is confirmed.
- Automatically restores the built-in display when the last external monitor is unplugged (`CGDisplayRegisterReconfigurationCallback`).
- Watchdog checks every 1.5s and restores the built-in display if no eligible external display is present.
- Restores the built-in display on `SIGINT`, `SIGTERM`, `SIGHUP`, `SIGQUIT`, and daemon shutdown.
- Global toggle & restore hotkey (`Ctrl + Option + Cmd + R`) toggles the built-in display off/on when an external monitor is connected (and always restores if the built-in display is off) while the daemon is running.
- Emergency CLI command `openlid restore` / `openlid --restore` restores directly in-process even if the daemon is unresponsive.
- Reconciles after sleep/wake (`NSWorkspace.didWakeNotification` / `screensDidWakeNotification`) with a 5-second external link-training grace window.

## Requirements

- Apple silicon MacBook running macOS 14+ (tested on MacBook Pro 14" M4 Pro, macOS 27.0.1)
- Swift 6 / Xcode Command Line Tools

## Build & Install

```bash
git clone https://github.com/rajmulay1906-art/open-lid-display.git
cd open-lid-display
swift build -c release
"$(swift build -c release --show-bin-path)/openlid" install
```

Or run manually in the foreground:

```bash
"$(swift build -c release --show-bin-path)/openlid" daemon
```

## CLI Usage

```bash
openlid on          # Disable built-in display when an eligible external monitor is active
openlid off         # Re-enable built-in display and turn mode off
openlid toggle      # Toggle built-in display off/on safely
openlid status      # Show displays, daemon status, and private API availability
openlid restore     # Emergency restore (--restore also accepted)
openlid install     # Install & start ~/Library/LaunchAgents/com.openlid.daemon.plist
openlid uninstall   # Stop & remove LaunchAgent and restore built-in display
```

## License

MIT License — see [LICENSE](LICENSE).
