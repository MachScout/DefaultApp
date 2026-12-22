import Foundation
import UniformTypeIdentifiers

/// The system's view of one content type, copied out of `UTType`.
struct SystemTypeMetadata: Sendable {
    let localizedDescription: String?
    let tags: [String: [String]]
    let supertypes: [String]
    let isFileType: Bool
    let isDynamic: Bool

    private init?(_ identifier: String) {
        guard let type = UTType(identifier) else { return nil }
        localizedDescription = type.localizedDescription
        tags = Dictionary(uniqueKeysWithValues: type.tags.map { ($0.key.rawValue, $0.value) })
        supertypes = type.supertypes.map(\.identifier)
        isFileType = type.conforms(to: .item)
        isDynamic = type.isDynamic
    }

    /// Must stay on the main actor. On any other thread `UTType(_:)` eagerly resolves every
    /// property of the type, including its icon, by opening the declaring bundles. For a full
    /// catalog that takes about 4 s instead of 0.1 s. Short batches keep the UI responsive.
    @MainActor
    static func load(_ identifiers: Set<String>) async -> [String: SystemTypeMetadata] {
        var result: [String: SystemTypeMetadata] = [:]
        result.reserveCapacity(identifiers.count)
        var batchStart = DispatchTime.now().uptimeNanoseconds
        for identifier in identifiers {
            if DispatchTime.now().uptimeNanoseconds - batchStart > 8_000_000 {
                await Task.yield()
                if Task.isCancelled { break }
                batchStart = DispatchTime.now().uptimeNanoseconds
            }
            result[identifier] = SystemTypeMetadata(identifier)
        }
        return result
    }
}
