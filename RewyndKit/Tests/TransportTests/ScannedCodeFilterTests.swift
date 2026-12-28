import Testing
@testable import Transport

@Suite("Scanned code filter")
struct ScannedCodeFilterTests {
    let code = PairingCode(monitorID: "m", monitorName: "Halle", key: PairingKeys.random())

    @Test func acceptsACodeOnceWhileItStaysInView() {
        var filter = ScannedCodeFilter()
        #expect(filter.accept(code.text, isIdle: true) == code)
        // The scanner keeps reporting it with every frame.
        for _ in 0..<100 {
            #expect(filter.accept(code.text, isIdle: true) == nil)
        }
    }

    @Test func ignoresCodesWhileBusy() {
        var filter = ScannedCodeFilter()
        let other = PairingCode(monitorID: "other", monitorName: "Halle rechts", key: PairingKeys.random())
        // Connecting, reconnecting or confirming: another monitor's code in view changes nothing.
        #expect(filter.accept(other.text, isIdle: false) == nil)
        #expect(filter.accept(other.text, isIdle: true) == other)
    }

    @Test func neverRetriesARefusedCode() {
        var filter = ScannedCodeFilter()
        #expect(filter.accept(code.text, isIdle: true) == code)
        filter.refuse(code)
        filter.reset()
        #expect(filter.accept(code.text, isIdle: true) == nil)
    }

    @Test func sameCodeAgainAfterTheUserCancelled() {
        var filter = ScannedCodeFilter()
        #expect(filter.accept(code.text, isIdle: true) == code)
        filter.reset()
        #expect(filter.accept(code.text, isIdle: true) == code)
    }

    @Test func ignoresForeignCodes() {
        var filter = ScannedCodeFilter()
        #expect(filter.accept("https://example.com", isIdle: true) == nil)
    }
}
