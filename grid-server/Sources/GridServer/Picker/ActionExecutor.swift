//
// ActionExecutor.swift
// GridServer
//
// Stateless executor that routes and performs picker actions.
// Hides subprocess mechanics: clean env, tmux session creation,
// Chrome profile args, process spawning.
//

import AppKit

/// Routes and executes picker actions by type.
/// All methods are static -- no state needed.
struct ActionExecutor {

    /// Execute the given picker action.
    /// onPID is called with the launched app's PID for .openApp and .openDir actions.
    /// onLaunchFail is called when a launch could not start (unresolvable bundle
    /// id, or NSWorkspace error) so the caller can clear an armed pending target
    /// instead of leaving it to hijack the next unrelated window (#31).
    /// Chrome and exec paths have no phantom problem and do not need PID tracking.
    static func execute(
        _ action: PickerAction,
        onPID: ((pid_t) -> Void)? = nil,
        onLaunchFail: ((String) -> Void)? = nil
    ) {
        switch action {
        case .focusWindow(let pid, let windowID):
            guard pid > 0, windowID != 0 else {
                jlog("pick.focus", data: [
                    "pid": "\(pid)",
                    "wid": "\(windowID)",
                    "ok": "false"
                ])
                return
            }
            let connectionID = SLSMainConnectionID()
            let manipulator = WindowManipulator(connectionID: connectionID)
            let success = manipulator.focusWindow(pid: pid, windowID: windowID)
            jlog("pick.focus", data: [
                "pid": "\(pid)",
                "wid": "\(windowID)",
                "ok": "\(success)"
            ])

        case .openApp(let bundleID):
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                jlog("pick.err.open", data: ["bundle": bundleID, "err": "no_url"])
                onLaunchFail?("no_url")
                return
            }
            NSWorkspace.shared.openApplication(
                at: url,
                configuration: NSWorkspace.OpenConfiguration()
            ) { app, error in
                if let error = error {
                    jlog("pick.err.open", data: ["bundle": bundleID, "err": "\(error)"])
                    onLaunchFail?("open_error")
                    return
                }
                if let app {
                    onPID?(app.processIdentifier)
                }
            }

        case .openChromeProfile(let profileDir):
            // Chrome profiles have no phantom AX window problem; no PID needed
            spawnDetached("/usr/bin/open", args: [
                "-na", "Google Chrome", "--args",
                "--profile-directory=" + profileDir
            ], cleanEnv: true)

        case .exec(let command):
            // Run command via user's shell with clean environment
            let shell = userShell()
            spawnDetached(shell, args: ["-c", command], cleanEnv: true)

        case .openDir(let dirPath):
            // Create or attach tmux session, open in Ghostty via NSWorkspace for PID capture
            // Must run async because tmux commands need to be awaited
            Task {
                await openDirInTmux(dirPath, onPID: onPID)
            }
        }
    }

    // MARK: - Private Helpers

    /// Open a directory in a tmux session via Ghostty
    private static func openDirInTmux(_ dirPath: String, onPID: ((pid_t) -> Void)? = nil) async {
        let sessionName = sanitizeTmuxName((dirPath as NSString).lastPathComponent)
        let tmuxPath = findTmux()

        // Boost zoxide frecency (best-effort, fire-and-forget)
        if let zoxide = findZoxideBinary() {
            _ = await runProcess(zoxide, args: ["add", dirPath])
        }

        // Check if session exists (await -- need exit status)
        let hasSession = await runProcess(tmuxPath, args: ["has-session", "-t", sessionName])

        if hasSession == nil {
            // Session doesn't exist -- create new detached session
            _ = await runProcess(tmuxPath, args: [
                "new-session", "-d", "-s", sessionName, "-c", dirPath
            ])
        }

        // Resolve the Ghostty app URL for NSWorkspace (prefer bundle lookup, fall back to path)
        let ghosttyURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: "com.mitchellh.ghostty"
        ) ?? URL(fileURLWithPath: "/Applications/Ghostty.app")

        let shell = userShell()
        let attachCmd = tmuxPath + " attach -t " + sessionName

        // Open Ghostty via NSWorkspace to capture the launched PID
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = [
            "--title=" + sessionName,
            "--command=" + shell + " -l -c '" + attachCmd + "'"
        ]
        config.createsNewApplicationInstance = true

        NSWorkspace.shared.openApplication(at: ghosttyURL, configuration: config) { app, error in
            if let error = error {
                jlog("pick.err.open", data: ["app": "Ghostty", "err": "\(error)"])
                return
            }
            if let app {
                onPID?(app.processIdentifier)
            }
        }
    }

    /// Get user's default shell
    private static func userShell() -> String {
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    /// Clean environment (strip TMUX vars to prevent inheriting session)
    private static func cleanEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "TMUX")
        env.removeValue(forKey: "TMUX_PANE")
        env.removeValue(forKey: "TMUX_PLUGIN_MANAGER_PATH")
        return env
    }

    /// Sanitize tmux session name (no dots or colons)
    private static func sanitizeTmuxName(_ name: String) -> String {
        return name
            .replacingOccurrences(of: ".", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }

    /// Find zoxide binary (same pattern as findTmux)
    private static func findZoxideBinary() -> String? {
        let home = NSHomeDirectory()
        let candidates = [
            home + "/.cargo/bin/zoxide",
            "/opt/homebrew/bin/zoxide",
            "/usr/local/bin/zoxide"
        ]
        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    /// Spawn a process detached, don't wait for result.
    /// Runs on DispatchQueue.global() to avoid blocking the main thread.
    private static func spawnDetached(_ exe: String, args: [String], cleanEnv: Bool = false) {
        DispatchQueue.global().async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: exe)
            process.arguments = args
            if cleanEnv {
                process.environment = cleanEnvironment()
            }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                // Don't waitUntilExit -- fire and forget
            } catch {
                jlog("pick.exec.err", data: ["exe": exe, "err": error.localizedDescription])
            }
        }
    }
}
