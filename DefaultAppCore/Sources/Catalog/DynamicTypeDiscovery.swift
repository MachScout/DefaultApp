import CoreServices
import Darwin
import Foundation
import UniformTypeIdentifiers

private typealias LSDisplayDataFunction = @convention(c) (
    UnsafeMutablePointer<FILE>?, UnsafeRawPointer?, UnsafeRawPointer?, UnsafeRawPointer?,
    UnsafeRawPointer?, UnsafeRawPointer?, UnsafeRawPointer?, UnsafeRawPointer?
) -> Int32

public struct DynamicTypePreference: Hashable, Sendable {
    public let identifier: String
    public let filenameExtension: String?

    public init(identifier: String, filenameExtension: String?) {
        self.identifier = identifier
        self.filenameExtension = filenameExtension
    }
}

public struct DynamicTypeDiscoveryResult: Sendable {
    public let types: [DynamicTypePreference]
    /// Set when discovery failed and `types` is therefore not authoritative.
    public let warning: String?

    public init(types: [DynamicTypePreference], warning: String?) {
        self.types = types
        self.warning = warning
    }
}

public protocol DynamicTypeDiscovering: Sendable {
    func discover() throws -> [DynamicTypePreference]
}

/// The public Launch Services APIs query one identifier at a time. The diagnostic
/// dump exposes all registered dynamic identifiers and extension preferences.
public struct DynamicTypeDiscovery: DynamicTypeDiscovering {
    public init() {}

    public func discover() throws -> [DynamicTypePreference] {
        // Formatting the whole database takes seconds; these two tables hold everything needed.
        // The table argument is private and verified on macOS 27 only, so older systems,
        // and any output without the expected records, use the full dump.
        if #available(macOS 27, *),
           let dump = try? Self.display(tables: ["Claim", "HandlerPref"]),
           let preferences = Self.parseTables(String(decoding: dump, as: UTF8.self)) {
            return preferences
        }
        let dump = try Self.display(tables: nil)
        guard dump.range(of: Data("claimed UTIs:".utf8)) != nil else { throw DynamicTypeDiscoveryError.incompleteDump }
        return Self.parse(dump)
    }

    static func display(tables: [String]?) throws -> Data {
        guard let framework = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_NOW) else {
            throw DynamicTypeDiscoveryError.displayUnavailable
        }
        defer { dlclose(framework) }
        guard let symbol = dlsym(framework, "_LSDisplayData"), let output = tmpfile() else {
            throw DynamicTypeDiscoveryError.displayUnavailable
        }
        defer { fclose(output) }

        let display = unsafeBitCast(symbol, to: LSDisplayDataFunction.self)
        // Current macOS returns 1 even after writing a complete dump.
        // The fourth argument is an optional array of table names, as in `lsregister -dump <table>`.
        let tableNames = tables.map { $0 as NSArray }
        withExtendedLifetime(tableNames) {
            _ = display(output, nil, nil, tableNames.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) },
                        nil, nil, nil, nil)
        }
        guard fflush(output) == 0, fseek(output, 0, SEEK_END) == 0 else {
            throw DynamicTypeDiscoveryError.dumpUnreadable
        }
        let length = ftell(output)
        guard length > 0, fseek(output, 0, SEEK_SET) == 0 else {
            throw DynamicTypeDiscoveryError.dumpUnreadable
        }
        var data = Data(count: Int(length))
        let bytesRead = data.withUnsafeMutableBytes { bytes in
            fread(bytes.baseAddress, 1, Int(length), output)
        }
        guard bytesRead == Int(length) else { throw DynamicTypeDiscoveryError.dumpUnreadable }
        return data
    }

    /// Rebuilds the full dump's "claimed UTIs" from the much smaller Claim table.
    /// Returns nil when the expected records are absent, so the caller can use the full dump.
    static func parseTables(_ dump: String) -> [DynamicTypePreference]? {
        var identifiers: Set<String> = []
        var foundClaim = false
        var fields: [Substring: String] = [:]

        func finish() {
            defer { fields = [:] }
            guard fields["claim id"] != nil, let bindings = fields["bindings"] else { return }
            foundClaim = true
            identifiers.formUnion(dynamicIdentifiers(bindings: bindings, flags: fields["flags"] ?? "",
                                                     roles: fields["roles"] ?? ""))
        }

        for line in dump.split(separator: "\n") {
            if line.hasPrefix("--------") { finish(); continue }
            for key in ["claim id", "flags", "roles", "bindings"] as [Substring]
            where line.hasPrefix(key) && line.dropFirst(key.count).first == ":" {
                fields[key] = line.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
            }
        }
        finish()
        guard foundClaim else { return nil }

        let preferences = parse(dump)
        let represented = Set(preferences.map(\.identifier))
        return sorted(preferences + identifiers.subtracting(represented).map {
            DynamicTypePreference(identifier: $0, filenameExtension: nil)
        })
    }

    /// Launch Services synthesizes types from a claim's tags only when the claim names no
    /// content type, has a role, and is not a legacy wildcard.
    private static func dynamicIdentifiers(bindings: String, flags: String, roles: String) -> [String] {
        let tokens = bindings.components(separatedBy: ", ")
        func isTag(_ token: String) -> Bool {
            token.isEmpty || token.hasPrefix(".") || token.hasPrefix("'") || token.contains("/") || token.hasSuffix(":")
        }
        let flags = flags.split(separator: " ")
        guard tokens.allSatisfy(isTag), !flags.contains("legacy-wildcard"),
              !roles.isEmpty, !roles.hasPrefix("None") else { return [] }

        let supertype = flags.contains("package") ? UTType.package.identifier : UTType.data.identifier
        return tokens.compactMap { token in
            let tag: String
            let tagClass: String
            if token.hasPrefix(".") {
                tag = String(token.dropFirst())
                tagClass = UTTagClass.filenameExtension.rawValue
                if tag == "*" { return nil }
            } else if token.hasPrefix("'") {
                let code = token.filter { $0 != "'" && $0 != "\0" }
                if code == "****" || code == "????" { return nil }
                // The dump drops the NUL padding of short type codes; an empty code has none.
                tag = code.isEmpty ? code : code + String(repeating: "\0", count: max(0, 4 - code.utf8.count))
                tagClass = "com.apple.ostype"
            } else if token.contains("/") {
                tag = token
                tagClass = UTTagClass.mimeType.rawValue
            } else {
                return nil
            }
            // UTType would load every property of each declared match just to read its identifier.
            let identifier = UTTypeCreatePreferredIdentifierForTag(tagClass as CFString, tag as CFString, supertype as CFString)?
                .takeRetainedValue() as String?
            return identifier?.hasPrefix("dyn.") == true ? identifier : nil
        }
    }

    private static func sorted(_ preferences: some Sequence<DynamicTypePreference>) -> [DynamicTypePreference] {
        preferences.sorted { $0.identifier == $1.identifier
            ? ($0.filenameExtension ?? "") < ($1.filenameExtension ?? "")
            : $0.identifier < $1.identifier }
    }


    static func parse(_ dump: String) -> [DynamicTypePreference] { parse(Data(dump.utf8)) }

    /// The dump is tens of megabytes, so only handler preference sections are decoded into strings.
    static func parse(_ dump: Data) -> [DynamicTypePreference] {
        var result: Set<DynamicTypePreference> = []
        var fields: [String: String] = [:]

        func finish() {
            guard fields["handlerpref id"] != nil else { return }
            guard fields.keys.contains(where: {
                ["all roles", "viewer roles", "editor roles", "shell roles"].contains($0)
            }) else { return }
            if let extensionTag = fields["extension"],
               let type = UTType(filenameExtension: extensionTag), type.isDynamic {
                result.insert(DynamicTypePreference(identifier: type.identifier, filenameExtension: extensionTag))
            } else if let identifier = fields["content type"],
                      let type = UTType(identifier), type.isDynamic {
                result.insert(DynamicTypePreference(identifier: type.identifier,
                                                    filenameExtension: type.preferredFilenameExtension))
            }
        }

        dump.withUnsafeBytes { bytes in
            let separator = Array("--------".utf8)
            let sectionKey = Array("handlerpref id".utf8)
            var inSection = false
            var start = 0
            while start < bytes.count {
                let end = Self.index(of: UInt8(ascii: "\n"), in: bytes, from: start) ?? bytes.count
                defer { start = end + 1 }
                if Self.matches(separator, in: bytes, at: start) {
                    finish()
                    fields = [:]
                    inSection = false
                    continue
                }
                var keyStart = start
                while keyStart < end, bytes[keyStart] == UInt8(ascii: " ") || bytes[keyStart] == UInt8(ascii: "\t") {
                    keyStart += 1
                }
                let startsSection = Self.matches(sectionKey, in: bytes, at: keyStart)
                guard inSection || startsSection else { continue }
                let line = String(decoding: bytes[start..<end], as: UTF8.self)
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if key == "handlerpref id" {
                    finish()
                    fields = [:]
                    inSection = true
                }
                if ["handlerpref id", "extension", "content type", "all roles", "viewer roles", "editor roles", "shell roles"].contains(key) {
                    fields[key] = value
                }
            }
        }
        finish()

        let represented = Set(result.map(\.identifier))
        for identifier in Self.dynamicIdentifiers(in: dump) where !represented.contains(identifier) {
            result.insert(DynamicTypePreference(identifier: identifier, filenameExtension: nil))
        }
        return sorted(result)
    }

    /// Every occurrence of `dyn.` followed by at least one of `[a-z0-9]`.
    private static func dynamicIdentifiers(in dump: Data) -> Set<String> {
        let prefix = Array("dyn.".utf8)
        var identifiers: Set<String> = []
        dump.withUnsafeBytes { bytes in
            var position = 0
            while let dot = index(of: UInt8(ascii: "."), in: bytes, from: position) {
                position = dot + 1
                guard dot >= 3, matches(prefix, in: bytes, at: dot - 3) else { continue }
                var end = position
                while end < bytes.count,
                      (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(bytes[end])
                        || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[end]) { end += 1 }
                if end > position { identifiers.insert(String(decoding: bytes[(dot - 3)..<end], as: UTF8.self)) }
                position = end
            }
        }
        return identifiers
    }

    private static func index(of byte: UInt8, in bytes: UnsafeRawBufferPointer, from start: Int) -> Int? {
        guard start < bytes.count, let base = bytes.baseAddress,
              let found = memchr(base + start, Int32(byte), bytes.count - start) else { return nil }
        return UnsafeRawPointer(found) - base
    }

    private static func matches(_ pattern: [UInt8], in bytes: UnsafeRawBufferPointer, at offset: Int) -> Bool {
        guard offset + pattern.count <= bytes.count, let base = bytes.baseAddress else { return false }
        return memcmp(base + offset, pattern, pattern.count) == 0
    }
}

public enum DynamicTypeDiscoveryError: Error, LocalizedError, Sendable {
    case displayUnavailable
    case dumpUnreadable
    case incompleteDump

    public var errorDescription: String? {
        switch self {
        case .displayUnavailable: "_LSDisplayData is unavailable."
        case .dumpUnreadable: "Launch Services display data could not be read."
        case .incompleteDump: "Launch Services display data contains no claimed content types."
        }
    }
}
