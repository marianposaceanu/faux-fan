import AppKit

/// How a quit request ended, and which native confirmation it deserves. Kept out
/// of the app delegate so the decision and its safe default can be checked by
/// fixtures, without launching the app or touching a production core.
enum QuitDecision: Equatable {
    /// The core answered and confirmed it stopped and restored what it owned.
    case quit
    /// The core answered and refused, or is mid-operation: report its cause and keep running.
    case blocked
    /// The core could not be reached, so nothing can be claimed about restoration.
    case unreachable

    static func make(ready: Bool, connected: Bool) -> QuitDecision {
        if ready { return .quit }
        return connected ? .blocked : .unreachable
    }
}

enum QuitAlert {
    static func blocked(error: String?) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Faux Fan is still running"
        alert.informativeText = error ?? "Wait for the current operation to finish, then try quitting again."
        alert.addButton(withTitle: "OK")
        return alert
    }

    /// An IPC failure leaves shutdown unconfirmed. Offer an explicit choice
    /// instead of requiring Force Quit if reconnection keeps failing. Escape
    /// cancels; Return is not assigned to the destructive choice. The text never
    /// claims a restoration that could not be performed.
    static func unreachable(error: String?) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could not reach the Faux Fan core"
        alert.informativeText = (error.map { $0 + "\n\n" } ?? "")
            + "Quitting now cannot stop the core or restore power settings. The core may still be running, "
            + "and if it was cooling, Low Power Mode may still be on. Turn it off in System Settings → Battery, "
            + "or cancel and reopen the menu to reconnect and try again."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit anyway")
        for button in alert.buttons where button.keyEquivalent == "\r" { button.keyEquivalent = "" }
        return alert
    }

    /// Only the explicit second button quits. Escape, and any other dismissal,
    /// keep the UI running.
    static func quitsAnyway(_ response: NSApplication.ModalResponse) -> Bool {
        response == .alertSecondButtonReturn
    }
}
