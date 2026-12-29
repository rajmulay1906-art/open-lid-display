import Foundation
import OpenLidCore

/// Installs and removes a per-user launchd LaunchAgent for `openlid daemon`.
enum LaunchAgentManager {
    static let label = "com.openlid.daemon"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var logDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/OpenLidDisplay", isDirectory: true)
    }

    static func install(binaryPath: String) throws -> String {
        let resolvedBinary = URL(fileURLWithPath: binaryPath).resolvingSymlinksInPath().path
        guard FileManager.default.isExecutableFile(atPath: resolvedBinary) else {
            throw NSError(domain: "OpenLid", code: 1, userInfo: [NSLocalizedDescriptionKey: "Binary not executable at \(resolvedBinary)"])
        }

        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logDirectoryURL, withIntermediateDirectories: true)

        let stdoutPath = logDirectoryURL.appendingPathComponent("daemon.out.log").path
        let stderrPath = logDirectoryURL.appendingPathComponent("daemon.err.log").path

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [resolvedBinary, "daemon"],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            "StandardOutPath": stdoutPath,
            "StandardErrorPath": stderrPath,
        ]

        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)

        let uid = getuid()
        let bootoutRes = runLaunchctl(["bootout", "gui/\(uid)/\(label)"])
        if bootoutRes.status == 0 {
            // launchctl bootout tears down asynchronously; wait until the service slot clears.
            for _ in 0..<20 {
                let probe = runLaunchctl(["print", "gui/\(uid)/\(label)"])
                if probe.status != 0 { break }
                usleep(100_000)
            }
        }

        var res = runLaunchctl(["bootstrap", "gui/\(uid)", plistURL.path])
        if res.status != 0 {
            // One short retry in case teardown was still settling.
            usleep(500_000)
            res = runLaunchctl(["bootstrap", "gui/\(uid)", plistURL.path])
        }
        if res.status != 0 {
            throw NSError(domain: "OpenLid", code: Int(res.status), userInfo: [
                NSLocalizedDescriptionKey: "launchctl bootstrap failed: \(res.output)"
            ])
        }

        // Wait briefly for the LaunchAgent IPC socket to become ready.
        for _ in 0..<30 {
            if let pong = DaemonIPC.sendCommand("ping", timeoutSeconds: 0.5),
               pong.trimmingCharacters(in: .whitespacesAndNewlines) == "pong" {
                break
            }
            usleep(100_000)
        }
        return "Installed and started LaunchAgent \(label) at \(plistURL.path)"
    }

    static func uninstall() -> String {
        let uid = getuid()
        _ = runLaunchctl(["bootout", "gui/\(uid)/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
        return "Uninstalled LaunchAgent \(label)"
    }

    private static func runLaunchctl(_ args: [String]) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = args
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
            task.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8) ?? ""
            return (task.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}
