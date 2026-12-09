import ArgusisCore
import CryptoKit
import Foundation
import Security

/// Settings for the Local Buffer.
enum StorageSettings {
    /// UserDefaults key for test mode: store segments without encryption. Read at Start.
    static let plainKey = "plainTestStorage"
    /// UserDefaults key for the loss check after each recording (APP-3). Read at Start.
    static let lossCheckKey = "lossCheckAfterRecording"
    /// UserDefaults key for raw capture: keep every notification as received (check 7). Read at Start.
    static let rawCaptureKey = "rawCapture"
}

/// The AES key that protects recordings, kept in the Keychain. It is created on first use and
/// is only available after the first unlock, so recording can continue with the phone locked.
enum KeychainKeyStore {
    private static let service = "com.briangreene.CapstoneApp.recordings"
    private static let account = "segment-key"

    enum KeychainError: LocalizedError {
        case status(OSStatus)

        var errorDescription: String? {
            switch self {
            case .status(let code): "Keychain error \(code)"
            }
        }
    }

    /// The key if it exists, without creating one.
    static func existingSegmentKey() throws -> SymmetricKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return SymmetricKey(data: data)
        }
        guard status != errSecItemNotFound else { return nil }
        throw KeychainError.status(status)
    }

    /// The key, created on first use.
    static func segmentKey() throws -> SymmetricKey {
        if let existing = try existingSegmentKey() { return existing }
        let key = SymmetricKey(size: .bits256)
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: key.withUnsafeBytes { Data($0) },
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw KeychainError.status(addStatus) }
        return key
    }
}

/// Writes segment files under Application Support, one folder per patch. Each file is protected
/// until the first unlock, and a `.sha256` file beside it holds the checksum for upload checks.
enum SegmentStore {
    /// Every segment file under Application Support, across all patches.
    static func segmentURLs() -> [URL] {
        segmentFolders().flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "seg" }
        }.sorted { $0.path < $1.path }
    }

    private static let protection: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    /// The patch's folder, created if needed.
    private static func folder(for patchID: String) throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let folder = base.appendingPathComponent("Segments", isDirectory: true)
            .appendingPathComponent(patchID, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func write(_ data: Data, patchID: String, name: String) throws {
        let folder = try folder(for: patchID)
        try data.write(to: folder.appendingPathComponent(name), options: protection)
        let checksum = Data(SegmentCodec.sha256Hex(data).utf8)
        try checksum.write(to: folder.appendingPathComponent(name + ".sha256"), options: protection)
    }

    /// One recording's segment files, in the order they were written.
    static func segmentURLs(patchID: String, session: String) -> [URL] {
        guard let folder = try? folder(for: patchID),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return [] }
        return files.filter { $0.pathExtension == "seg" && $0.lastPathComponent.hasPrefix(session + "-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Appends captured notifications to `<session>-raw.bin`, creating it with its header first.
    static func appendCapture(_ records: Data, patchID: String, session: String) throws {
        let url = try folder(for: patchID).appendingPathComponent(session + "-raw.bin")
        guard FileManager.default.fileExists(atPath: url.path) else {
            try (RawCaptureFormat.header + records).write(to: url, options: protection)
            return
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: records)
    }

    /// Writes a recording's loss report beside its segments, as `<session>-loss.json`.
    static func writeReport(_ report: LossReport, patchID: String, session: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: folder(for: patchID).appendingPathComponent(session + "-loss.json"),
                                         options: protection)
    }

    /// Every loss report, across all patches.
    static func reportURLs() -> [URL] {
        segmentFolders().flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasSuffix("-loss.json") }
        }.sorted { $0.path < $1.path }
    }

    private static func segmentFolders() -> [URL] {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: false) else { return [] }
        let root = base.appendingPathComponent("Segments", isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    }
}

/// What the buffer screen shows for one segment file: enough to check the Local Buffer tests.
struct SegmentRow: Identifiable {
    let id: URL
    let name: String
    let patchID: String
    /// "plain" or "encrypted", from the file header.
    let format: String
    /// Whether the checksum in the `.sha256` file matches the file's bytes.
    let checksumMatches: Bool
    /// Packets read back, or nil if the file did not decode.
    let packets: Int?
    /// Distinct stream and channel-count pairs, e.g. "eeg × 2 ch".
    let channels: [String]
    let decodeError: String?
}

enum SegmentInspector {
    static func rows() -> [SegmentRow] {
        SegmentStore.segmentURLs().map(row(for:))
    }

    private static func row(for url: URL) -> SegmentRow {
        let patchID = url.deletingLastPathComponent().lastPathComponent
        let data = (try? Data(contentsOf: url)) ?? Data()
        let format = SegmentCodec.format(of: data)
        let stored = (try? String(contentsOf: url.appendingPathExtension("sha256"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var decoded: [StoredPacket]?
        var decodeError: String?
        do {
            let key = format == .encrypted ? try KeychainKeyStore.existingSegmentKey() : nil
            decoded = try SegmentCodec.decode(data, key: key)
        } catch SegmentError.missingKey {
            decodeError = "no key in this phone's Keychain"
        } catch {
            decodeError = "does not decode"
        }

        let channels = Set((decoded ?? []).map { packet in
            let stream = Argusis.Stream(rawValue: packet.stream)?.name ?? "stream \(packet.stream)"
            return "\(stream) × \(packet.channels) ch"
        }).sorted()

        return SegmentRow(id: url, name: url.lastPathComponent, patchID: patchID,
                          format: format == .plain ? "plain" : "encrypted",
                          checksumMatches: stored == SegmentCodec.sha256Hex(data),
                          packets: decoded?.count, channels: channels, decodeError: decodeError)
    }
}
