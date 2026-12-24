//
// PickerFocusRoute.swift
// GridServer
//
// How a window chosen in the picker gets focused (#55): as an ordinary
// `@focus window` command on the serial command path, so it runs inside
// executeAction { GridFocus } like every other focus command. The picker must
// not call WindowManipulator itself -- that skipped the state record, the
// cross-display handling, the border sync and the mouse warp.
//

import Foundation

enum PickerFocusRoute {

    // The command the picker submits for a chosen window.
    static func command(windowID: UInt32, warpMouse: Bool) -> String {
        let base = "@focus window \(windowID)"
        return warpMouse ? base + " --mouse" : base
    }

    // Focus the chosen window, then end the picker's suppression session.
    //
    // submit: the serial command path (CommandExecutor.submit). nil means it
    //   was never wired; the pick is refused rather than focused another way.
    // onRefused: runs when the window could not be focused, while the picker's
    //   session is still open, so the picker can put focus back.
    // endSession: ends the suppression session the picker opened before it hid.
    @discardableResult
    static func run(
        windowID: UInt32,
        warpMouse: Bool,
        submit: ((String) async -> CommandResult)?,
        onRefused: () async -> Void,
        endSession: () -> Void
    ) async -> CommandResult {
        let result: CommandResult
        if let submit {
            result = await submit(command(windowID: windowID, warpMouse: warpMouse))
        } else {
            result = .error("picker has no command path")
        }

        jlog("pick.focus", data: [
            "wid": "\(windowID)",
            "ok": "\(result.success)",
            "msg": result.message,
        ])

        if !result.success {
            await onRefused()
        }
        endSession()
        return result
    }
}
