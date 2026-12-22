import Foundation
import UniformTypeIdentifiers

public protocol PreferredTypeResolving: Sendable {
    /// Maps filename extensions to the content type macOS uses for such files.
    @MainActor func preferredTypes(for filenameExtensions: Set<String>) async -> [String: String]
}

public struct SystemPreferredTypeResolver: PreferredTypeResolving {
    public init() {}

    /// Runs in short main-actor batches for the reason given in `SystemTypeMetadata.load`.
    @MainActor
    public func preferredTypes(for filenameExtensions: Set<String>) async -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(filenameExtensions.count)
        var batchStart = DispatchTime.now().uptimeNanoseconds
        for filenameExtension in filenameExtensions {
            if DispatchTime.now().uptimeNanoseconds - batchStart > 8_000_000 {
                await Task.yield()
                if Task.isCancelled { break }
                batchStart = DispatchTime.now().uptimeNanoseconds
            }
            result[filenameExtension] = Self.preferredType(for: filenameExtension)
        }
        return result
    }

    @MainActor
    private static func preferredType(for filenameExtension: String) -> String? {
        let type = UTType(filenameExtension: filenameExtension)
        // Folder-based documents, such as .rtfd, resolve only when a package is requested.
        if type?.isDynamic != false,
           let package = UTType(filenameExtension: filenameExtension, conformingTo: .package), !package.isDynamic {
            return package.identifier
        }
        return type?.identifier
    }
}
