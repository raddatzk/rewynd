/// Decides whether a QR code the camera sees starts pairing.
///
/// The scanner reports a code with nearly every camera frame while it is in view. Only the first
/// report of a code counts, only while nothing else is going on, and a code that was refused is
/// not tried again.
public struct ScannedCodeFilter: Sendable {
    private var lastAccepted: String?
    private var refused: Set<String> = []

    public init() {}

    /// The code to pair with, or nil to ignore this report.
    /// - Parameter isIdle: No link, no search and no confirmation in progress.
    public mutating func accept(_ text: String, isIdle: Bool) -> PairingCode? {
        guard isIdle, let code = PairingCode(text: text) else { return nil }
        let key = code.text
        guard key != lastAccepted, !refused.contains(key) else { return nil }
        lastAccepted = key
        return code
    }

    /// The monitor refused this code (expired or used): ignore it from now on.
    public mutating func refuse(_ code: PairingCode) {
        refused.insert(code.text)
    }

    /// The user cancelled or disconnected: the same code may be scanned again.
    public mutating func reset() {
        lastAccepted = nil
    }
}
