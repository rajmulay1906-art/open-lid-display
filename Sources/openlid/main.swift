import Darwin
import Foundation
import OpenLidCore

enum StatusFormatter {
    static func format(backend: LiveDisplayBackend, engine: DisplayPolicyEngine, daemonRunning: Bool) -> String {
        let snap = backend.snapshot()
        let caps = backend.capabilities()
        var lines: [String] = []
        lines.append("OpenLid Display Status")
        lines.append("  Daemon:          \(daemonRunning ? "running" : "not running (one-shot mode)")")
        lines.append("  Mode:            \(engine.isModeEnabled ? "ON (disable built-in when external active)" : "OFF")")
        lines.append("  Active method:   \(engine.currentMethod?.humanDescription ?? "none")")
        lines.append("  Safety hotkey:   Ctrl+Option+Cmd+R (active while daemon is running; toggles/restores)")
        lines.append("  API support:")
        lines.append("    SLSConfigureDisplayEnabled: \(caps.hasSLSConfigureDisplayEnabled)")
        lines.append("    SLSDisplayConfig txns:      \(caps.hasSLSBeginCompleteDisplayConfig)")
        lines.append("    SLSGetDisplayList:          \(caps.hasSLSGetDisplayList)")
        lines.append("    SLSDisplayControl clamshell:\(caps.hasClamshellRequestAPI)")
        lines.append("    Backlight fallback:         \(caps.hasBacklightAPI)")
        lines.append("  Displays (\(snap.displays.count)):")
        for d in snap.displays {
            let role = d.isBuiltin ? "built-in" : (d.isEligibleExternal ? "external-eligible" : "external-inactive")
            lines.append("    [\(d.id)] \(d.name) | \(role) | active=\(d.isActive) online=\(d.isOnline) asleep=\(d.isAsleep) | \(d.pixelWidth)x\(d.pixelHeight) (bounds \(Int(d.boundsWidth))x\(Int(d.boundsHeight)))")
        }
        return lines.joined(separator: "\n")
    }
}

let usageText = """
openlid — Fully disable the MacBook built-in display while the lid is open.

Usage:
  openlid on          Disable built-in display whenever an eligible external monitor is active
  openlid off         Re-enable built-in display and turn mode off
  openlid toggle      Toggle built-in display off/on safely when external monitor is active
  openlid status      Show current display topology, daemon status, and API capabilities
  openlid restore     Emergency restore: immediately re-enable built-in display and turn mode off
  openlid --restore   Alias for `openlid restore`
  openlid daemon      Run foreground monitoring daemon (for launchd)
  openlid install     Install and start per-user LaunchAgent (~Library/LaunchAgents/com.openlid.daemon.plist)
  openlid uninstall   Stop and remove the LaunchAgent, restoring the built-in display

Safety nets:
  - Never disables the built-in display unless an eligible external display is active.
  - Automatically restores the built-in display when the last external monitor disconnects.
  - Watchdog checks every 1.5s and restores on missing external display, SIGINT/SIGTERM, or Ctrl+Opt+Cmd+R.
"""

signal(SIGPIPE, SIG_IGN)
let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "status"

let backend = LiveDisplayBackend()
let store = StateStore()
let engine = DisplayPolicyEngine(backend: backend, stateStore: store)

switch command {
case "-h", "--help", "help":
    print(usageText)

case "daemon":
    MainActor.assumeIsolated {
        let runner = DaemonRunner(backend: backend, engine: engine)
        runner.run()
    }

case "on":
    if let reply = DaemonIPC.sendCommand("on") {
        print(reply)
    } else {
        let outcome = engine.enableMode()
        switch outcome {
        case .disabled(let method, let warning):
            print("Built-in display disabled via \(method.humanDescription).")
            if let warning {
                fputs("WARNING: \(warning)\n", stderr)
            }
            print("Note: Daemon is not running. Run `openlid install` (or `openlid daemon`) for unplug/wake auto-restore and hotkey support.")
        case .alreadyDisabled:
            print("Built-in display is already disabled.")
        case .skippedNoEligibleExternal:
            print("Mode set to ON, but no eligible external display is active. Built-in display kept active for safety.")
        case .skippedNoBuiltinDisplay:
            fputs("Error: no built-in display detected.\n", stderr)
            exit(1)
        case .failed(let reason):
            fputs("Error: \(reason)\n", stderr)
            exit(1)
        }
    }

case "off":
    if let reply = DaemonIPC.sendCommand("off") {
        print(reply)
    } else {
        let outcome = engine.disableModeAndRestore()
        print("Mode set to OFF. Restore result: \(outcome)")
    }

case "toggle":
    if let reply = DaemonIPC.sendCommand("toggle") {
        print(reply)
    } else {
        let outcome = engine.toggleMode()
        print("Toggle result: \(outcome)")
    }

case "restore", "--restore":
    // Notify the running daemon first so it updates in-memory modeEnabled=false atomically.
    // Only perform a direct in-process restore if the daemon is unreachable or failed to restore.
    if let daemonReply = DaemonIPC.sendCommand("restore") {
        let trimmed = daemonReply.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("OK:") {
            print("Daemon: \(trimmed)")
        } else {
            let directOutcome = engine.emergencyRestore()
            print("Daemon: \(trimmed) | Direct restore: \(directOutcome)")
        }
    } else {
        let directOutcome = engine.emergencyRestore()
        print("Direct restore: \(directOutcome)")
    }

case "status":
    if let reply = DaemonIPC.sendCommand("status") {
        print(reply)
    } else {
        print(StatusFormatter.format(backend: backend, engine: engine, daemonRunning: false))
    }

case "install":
    do {
        let msg = try LaunchAgentManager.install(binaryPath: CommandLine.arguments[0])
        print(msg)
    } catch {
        fputs("Install failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "uninstall":
    let msg = LaunchAgentManager.uninstall()
    let restoreOutcome = engine.disableModeAndRestore()
    print("\(msg). Built-in display restore: \(restoreOutcome)")

default:
    fputs("Unknown command '\(command)'.\n\n\(usageText)\n", stderr)
    exit(2)
}
