import Foundation
import Security
import Synchronization

/// What the monitor's QR code carries: who the monitor is and the key for this pairing session.
///
/// Text form: `rewynd:1:<monitor ID>:<key, base64url>:<name, percent-encoded>`.
public struct PairingCode: Hashable, Sendable {
    public var monitorID: String
    public var monitorName: String
    public var key: Data

    public init(monitorID: String, monitorName: String, key: Data) {
        self.monitorID = monitorID
        self.monitorName = monitorName
        self.key = key
    }

    static let prefix = "rewynd:1:"

    public var text: String {
        let name = monitorName.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return Self.prefix + monitorID + ":" + key.base64URLEncoded() + ":" + name
    }

    public init?(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(Self.prefix) else { return nil }
        let parts = trimmed.dropFirst(Self.prefix.count).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty,
              let key = Data(base64URLEncoded: String(parts[1])), key.count == PairingKeys.keyLength else { return nil }
        monitorID = String(parts[0])
        self.key = key
        monitorName = String(parts[2]).removingPercentEncoding ?? ""
    }
}

public enum PairingKeys {
    public static let keyLength = 32
    /// TLS identity of a camera that pairs with the session key.
    static let pairingIdentity = "pair"

    static func cameraIdentity(_ cameraID: String) -> String { "cam:" + cameraID }

    public static func random() -> Data {
        var bytes = Data(count: keyLength)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, keyLength, $0.baseAddress!) }
        precondition(status == errSecSuccess, "No random bytes")
        return bytes
    }
}

/// A camera the monitor has paired with.
public struct KnownCamera: Hashable, Sendable {
    public var cameraID: String
    public var name: String
    public var key: Data

    public init(cameraID: String, name: String, key: Data) {
        self.cameraID = cameraID
        self.name = name
        self.key = key
    }
}

/// A monitor this camera has paired with.
public struct KnownMonitor: Hashable, Sendable {
    public var monitorID: String
    public var name: String
    /// The ID the monitor gave this camera; part of its TLS identity.
    public var cameraID: String
    /// The key the monitor issued to this camera.
    public var key: Data

    public init(monitorID: String, name: String, cameraID: String, key: Data) {
        self.monitorID = monitorID
        self.name = name
        self.cameraID = cameraID
        self.key = key
    }
}

/// Where pairing keys are kept. The app uses the Keychain, tests use memory.
public protocol PairingStore: Sendable {
    func knownCameras() -> [KnownCamera]
    func save(_ camera: KnownCamera)
    func forgetAllCameras()
    func forgetCamera(_ cameraID: String)

    func knownMonitors() -> [KnownMonitor]
    func save(_ monitor: KnownMonitor)
    func forgetMonitor(_ monitorID: String)
}

public final class InMemoryPairingStore: PairingStore {
    private let cameras = Mutex<[String: KnownCamera]>([:])
    private let monitors = Mutex<[String: KnownMonitor]>([:])

    public init() {}

    public func knownCameras() -> [KnownCamera] { cameras.withLock { Array($0.values) } }
    public func save(_ camera: KnownCamera) { cameras.withLock { $0[camera.cameraID] = camera } }
    public func forgetAllCameras() { cameras.withLock { $0.removeAll() } }
    public func forgetCamera(_ cameraID: String) { cameras.withLock { $0[cameraID] = nil } }

    public func knownMonitors() -> [KnownMonitor] { monitors.withLock { Array($0.values) } }
    public func save(_ monitor: KnownMonitor) { monitors.withLock { $0[monitor.monitorID] = monitor } }
    public func forgetMonitor(_ monitorID: String) { monitors.withLock { $0[monitorID] = nil } }
}

/// Keeps pairing keys in the Keychain, readable only on this device.
public final class KeychainPairingStore: PairingStore {
    private let cameraService: String
    private let monitorService: String

    public init(service: String = "me.raddatz.rewynd") {
        cameraService = service + ".cameras"
        monitorService = service + ".monitors"
    }

    private struct Entry: Codable {
        var name: String
        var key: Data
        /// Only for monitors: the ID the monitor gave this camera.
        var cameraID: String?
    }

    public func knownCameras() -> [KnownCamera] {
        entries(service: cameraService).map { KnownCamera(cameraID: $0.account, name: $0.entry.name, key: $0.entry.key) }
    }

    public func save(_ camera: KnownCamera) {
        store(Entry(name: camera.name, key: camera.key), service: cameraService, account: camera.cameraID)
    }

    public func forgetAllCameras() {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: cameraService] as CFDictionary)
    }

    public func forgetCamera(_ cameraID: String) {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: cameraService,
                       kSecAttrAccount: cameraID] as CFDictionary)
    }

    public func knownMonitors() -> [KnownMonitor] {
        entries(service: monitorService).compactMap { item in
            // Entries from before monitors issued camera IDs cannot authenticate any more.
            guard let cameraID = item.entry.cameraID else { return nil }
            return KnownMonitor(monitorID: item.account, name: item.entry.name, cameraID: cameraID, key: item.entry.key)
        }
    }

    public func save(_ monitor: KnownMonitor) {
        store(Entry(name: monitor.name, key: monitor.key, cameraID: monitor.cameraID), service: monitorService,
              account: monitor.monitorID)
    }

    public func forgetMonitor(_ monitorID: String) {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: monitorService,
                       kSecAttrAccount: monitorID] as CFDictionary)
    }

    private func store(_ entry: Entry, service: String, account: String) {
        guard let data = try? JSONEncoder().encode(entry) else { return }
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData] = data
        attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }

    private func entries(service: String) -> [(account: String, entry: Entry)] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecMatchLimit: kSecMatchLimitAll,
            kSecReturnAttributes: true,
            kSecReturnData: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[CFString: Any]] else { return [] }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount] as? String, let data = item[kSecValueData] as? Data,
                  let entry = try? JSONDecoder().decode(Entry.self, from: data) else { return nil }
            return (account, entry)
        }
    }
}

/// A stable ID for this installation, so the other side can recognise it.
public enum DeviceIdentity {
    public static func id(defaults: UserDefaults = .standard) -> String {
        let key = "rewynd.deviceID"
        if let existing = defaults.string(forKey: key) { return existing }
        let new = UUID().uuidString
        defaults.set(new, forKey: key)
        return new
    }
}

extension Data {
    func base64URLEncoded() -> String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded text: String) {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}
