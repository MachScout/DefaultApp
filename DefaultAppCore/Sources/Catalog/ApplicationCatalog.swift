import Foundation

/// A usable catalog that may still lack the dynamic types found only in the slow
/// Launch Services dump. Call `loadDynamicTypes()` to complete it.
public struct BaseCatalog: Sendable {
    public let snapshot: CatalogSnapshot
    public let needsDynamicTypes: Bool

    public init(snapshot: CatalogSnapshot, needsDynamicTypes: Bool) {
        self.snapshot = snapshot
        self.needsDynamicTypes = needsDynamicTypes
    }
}

public protocol ApplicationCatalogProviding: Sendable {
    func loadBaseCatalog(forceRefresh: Bool) async throws -> BaseCatalog
    /// Runs the slow discovery without touching the catalog, so other work can proceed.
    func discoverDynamicTypes() async -> DynamicTypeDiscoveryResult
    func applyDynamicTypes(_ result: DynamicTypeDiscoveryResult) async throws -> CatalogSnapshot
    func loadCatalog(forceRefresh: Bool) async throws -> CatalogSnapshot
    func invalidate() async
    func refreshApplication(at url: URL) async throws -> CatalogSnapshot
    func refreshContentType(_ identifier: String) async throws -> CatalogSnapshot
}

public extension ApplicationCatalogProviding {
    func loadBaseCatalog(forceRefresh: Bool) async throws -> BaseCatalog {
        BaseCatalog(snapshot: try await loadCatalog(forceRefresh: forceRefresh), needsDynamicTypes: false)
    }
    func discoverDynamicTypes() async -> DynamicTypeDiscoveryResult { DynamicTypeDiscoveryResult(types: [], warning: nil) }
    func applyDynamicTypes(_ result: DynamicTypeDiscoveryResult) async throws -> CatalogSnapshot { try await loadCatalog() }

    func refreshApplication(at url: URL) async throws -> CatalogSnapshot { try await loadCatalog() }
    func refreshContentType(_ identifier: String) async throws -> CatalogSnapshot { try await loadCatalog() }

    func loadCatalog() async throws -> CatalogSnapshot {
        try await loadCatalog(forceRefresh: false)
    }
}

public actor ApplicationCatalog: ApplicationCatalogProviding {
    private let spi: any PrivateLaunchServicesProviding
    private let dynamicTypeDiscovery: any DynamicTypeDiscovering
    private let parser: BundleDeclarationParser
    private let infoDictionary: @Sendable (URL) throws -> [String: Any]
    private var cachedSnapshot: CatalogSnapshot?
    private struct Fingerprint: Equatable, Sendable {
        let modified: Date
        let created: Date
        let size: UInt64
        let inode: UInt64
    }
    private struct CachedBundle: Sendable {
        let fingerprint: Fingerprint
        let record: ApplicationRecord
    }
    private struct Registrations {
        let applications: [URL]
        let schemes: [(scheme: String, handlerURL: URL)]
        let types: [String]
    }
    private var bundleCache: [String: CachedBundle] = [:]
    private var registrations: Registrations?
    /// The last completed dump, reused while a refresh runs a new one. nil until the first completes.
    private var dynamicTypes: DynamicTypeDiscoveryResult?
    private var systemTypes: [String: SystemTypeMetadata] = [:]
    /// Loads suspend while reading type metadata; only the newest one may publish.
    private var loadGeneration: UInt = 0

    public init(
        spi: any PrivateLaunchServicesProviding = SilgenLaunchServicesSPI(),
        dynamicTypeDiscovery: any DynamicTypeDiscovering = DynamicTypeDiscovery(),
        parser: BundleDeclarationParser = BundleDeclarationParser(),
        infoDictionary: @escaping @Sendable (URL) throws -> [String: Any] = { url in
            let plistURL = url.appendingPathComponent("Contents/Info.plist")
            guard let data = try? Data(contentsOf: plistURL) else {
                throw DefaultAppError.unreadableBundleMetadata(url: url)
            }
            guard let dictionary = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                throw DefaultAppError.malformedBundleMetadata(url: url, reason: "Info.plist is not a dictionary.")
            }
            return dictionary
        }
    ) {
        self.spi = spi
        self.dynamicTypeDiscovery = dynamicTypeDiscovery
        self.parser = parser
        self.infoDictionary = infoDictionary
    }

    public func invalidate() {
        loadGeneration &+= 1
        cachedSnapshot = nil
        bundleCache.removeAll()
        registrations = nil
        dynamicTypes = nil
        systemTypes.removeAll()
    }

    public func loadCatalog(forceRefresh: Bool = false) async throws -> CatalogSnapshot {
        if !forceRefresh, let cachedSnapshot, dynamicTypes != nil { return cachedSnapshot }
        // Read the registrations first: their failure must not wait for the dump.
        let registrations = try readRegistrations()
        async let discovered = discoverDynamicTypes()
        let applications = readApplications(in: registrations)
        return try await load(registrations, applications: applications, dynamicTypes: discovered)
    }

    public func loadBaseCatalog(forceRefresh: Bool) async throws -> BaseCatalog {
        if !forceRefresh, let cachedSnapshot {
            return BaseCatalog(snapshot: cachedSnapshot, needsDynamicTypes: dynamicTypes == nil)
        }
        let registrations = try readRegistrations()
        let snapshot = try await load(registrations, applications: readApplications(in: registrations),
                                      dynamicTypes: dynamicTypes)
        return BaseCatalog(snapshot: snapshot, needsDynamicTypes: true)
    }

    public nonisolated func discoverDynamicTypes() async -> DynamicTypeDiscoveryResult {
        let discovery = dynamicTypeDiscovery
        // The dump blocks for seconds, so keep it off the cooperative thread pool.
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: DynamicTypeDiscoveryResult(types: try discovery.discover(), warning: nil))
                } catch {
                    continuation.resume(returning: DynamicTypeDiscoveryResult(
                        types: [],
                        warning: "Dynamic type preferences could not be read: \(error.localizedDescription)"
                    ))
                }
            }
        }
    }

    public func applyDynamicTypes(_ result: DynamicTypeDiscoveryResult) async throws -> CatalogSnapshot {
        let registrations = try self.registrations ?? readRegistrations()
        // Unchanged bundles come from the cache, with the claims a pending discovery had hidden.
        return try await load(registrations, applications: readApplications(in: registrations), dynamicTypes: result)
    }

    private func readRegistrations() throws -> Registrations {
        Registrations(applications: try spi.applicationURLs(), schemes: try spi.schemesAndHandlerURLs(),
                      types: try spi.declaredTypeIdentifiers())
    }

    private func readApplications(in registrations: Registrations) -> [ApplicationRecord] {
        var urlsByIdentity: [String: URL] = [:]
        for url in registrations.applications + registrations.schemes.map(\.handlerURL) {
            let identity = canonicalApplicationURLIdentity(url)
            urlsByIdentity[identity] = urlsByIdentity[identity] ?? url.standardizedFileURL
        }
        let bundles = urlsByIdentity.map { (id: $0.key, url: $0.value, cached: bundleCache[$0.key]) }
        let results = BundleReadResults(count: bundles.count)
        let parser = parser
        let infoDictionary = infoDictionary
        DispatchQueue.concurrentPerform(iterations: bundles.count) { index in
            let bundle = bundles[index]
            results.set(Self.readBundle(at: bundle.url, cached: bundle.cached, parser: parser,
                                        infoDictionary: infoDictionary), at: index)
        }
        var cache: [String: CachedBundle] = [:]
        var applications: [ApplicationRecord] = []
        for (bundle, result) in zip(bundles, results.values) {
            guard let result else { continue }
            applications.append(result.record)
            cache[bundle.id] = result.cached
        }
        bundleCache = cache
        return applications
    }

    private func load(_ registrations: Registrations, applications: [ApplicationRecord],
                      dynamicTypes: DynamicTypeDiscoveryResult?) async throws -> CatalogSnapshot {
        try Task.checkCancellation()
        loadGeneration &+= 1
        let generation = loadGeneration
        let applications = applications
            .map { Self.filterDynamicClaims($0, registeredTypes: Self.registeredTypes(dynamicTypes)) }
            .sorted(by: Self.applicationOrder)
        let identifiers = try Self.typeIdentifiers(applications: applications, rawTypes: registrations.types,
                                                   dynamicTypes: dynamicTypes?.types ?? [])
        let metadata = await SystemTypeMetadata.load(identifiers)
        try Task.checkCancellation()
        let snapshot = try makeSnapshot(applications: applications, registrations: registrations,
                                        dynamicTypes: dynamicTypes, systemTypes: metadata)
        // A newer load or an invalidation owns the cache now.
        guard generation == loadGeneration else { return snapshot }
        self.registrations = registrations
        self.dynamicTypes = dynamicTypes
        systemTypes = metadata
        cachedSnapshot = snapshot
        return snapshot
    }

    /// Until discovery completes, unconfirmed dynamic claims stay hidden rather than appearing and vanishing.
    /// After a failed discovery nothing can be confirmed, so every claim is shown.
    private static func registeredTypes(_ result: DynamicTypeDiscoveryResult?) -> Set<String>? {
        guard let result else { return [] }
        return result.warning == nil ? Set(result.types.map(\.identifier)) : nil
    }

    public func refreshApplication(at url: URL) async throws -> CatalogSnapshot {
        guard let snapshot = cachedSnapshot, let registrations else { return try await loadCatalog() }
        try Task.checkCancellation()
        let id = canonicalApplicationURLIdentity(url)
        guard let old = snapshot.applications.first(where: { $0.id == id }) else { return snapshot }
        let result = Self.readBundle(at: url, cached: bundleCache[id], parser: parser, infoDictionary: infoDictionary)
        bundleCache[id] = result.cached
        let updated = Self.filterDynamicClaims(result.record, registeredTypes: Self.registeredTypes(dynamicTypes))
        guard old != updated else { return snapshot }
        let applications = snapshot.applications.map { $0.id == id ? updated : $0 }.sorted(by: Self.applicationOrder)
        let changedTypes = Set((old.exportedTypeDeclarations + old.importedTypeDeclarations
                               + updated.exportedTypeDeclarations + updated.importedTypeDeclarations).map(\.identifier)
                              + (old.documentTypeClaims + updated.documentTypeClaims).flatMap(\.contentTypeIdentifiers))
        return try await refresh(changedTypes, applications: applications, registrations: registrations)
    }

    public func refreshContentType(_ identifier: String) async throws -> CatalogSnapshot {
        guard let snapshot = cachedSnapshot, registrations != nil else { return try await loadCatalog() }
        try Task.checkCancellation()
        if let url = snapshot.contentTypes.first(where: { $0.identifier == identifier })?.declaringApplication?.url {
            _ = try await refreshApplication(at: url)
        }
        guard let current = cachedSnapshot, let registrations else { return try await loadCatalog() }
        return try await refresh([identifier], applications: current.applications, registrations: registrations)
    }

    private func refresh(_ identifiers: Set<String>, applications: [ApplicationRecord],
                         registrations: Registrations) async throws -> CatalogSnapshot {
        loadGeneration &+= 1
        let generation = loadGeneration
        let refreshed = await SystemTypeMetadata.load(identifiers)
        try Task.checkCancellation()
        var metadata = systemTypes
        for identifier in identifiers { metadata[identifier] = refreshed[identifier] }
        let snapshot = try makeSnapshot(applications: applications, registrations: registrations,
                                        dynamicTypes: dynamicTypes, systemTypes: metadata)
        guard generation == loadGeneration else { return cachedSnapshot ?? snapshot }
        systemTypes = metadata
        cachedSnapshot = snapshot
        return snapshot
    }

    /// Returns no cache entry for a failure or a file that changed while it was being read.
    private static func readBundle(
        at url: URL, cached: CachedBundle?, parser: BundleDeclarationParser,
        infoDictionary: @Sendable (URL) throws -> [String: Any]
    ) -> (record: ApplicationRecord, cached: CachedBundle?) {
        let before = fingerprint(at: url)
        if let before, let cached, cached.fingerprint == before { return (cached.record, cached) }
        do {
            let record = try parser.parse(applicationURL: url, infoDictionary: infoDictionary(url))
            guard let before, before == fingerprint(at: url) else { return (record, nil) }
            return (record, CachedBundle(fingerprint: before, record: record))
        } catch {
            return (ApplicationRecord(url: url, displayName: url.deletingPathExtension().lastPathComponent,
                                      warnings: [error.localizedDescription]), nil)
        }
    }

    /// Each parallel iteration stores its own slot; the lock only guards the shared array.
    private final class BundleReadResults: @unchecked Sendable {
        typealias Result = (record: ApplicationRecord, cached: CachedBundle?)
        private let lock = NSLock()
        private var storage: [Result?]

        init(count: Int) { storage = Array(repeating: nil, count: count) }

        var values: [Result?] { lock.lock(); defer { lock.unlock() }; return storage }
        func set(_ result: Result, at index: Int) { lock.lock(); defer { lock.unlock() }; storage[index] = result }
    }

    private static func fingerprint(at url: URL) -> Fingerprint? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.appendingPathComponent("Contents/Info.plist").path),
              let modified = attributes[.modificationDate] as? Date,
              let created = attributes[.creationDate] as? Date,
              let size = attributes[.size] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
        return Fingerprint(modified: modified, created: created, size: size.uint64Value, inode: inode.uint64Value)
    }

    private static func applicationOrder(_ lhs: ApplicationRecord, _ rhs: ApplicationRecord) -> Bool {
        if lhs.displayName != rhs.displayName { return ordered(lhs.displayName, rhs.displayName) }
        return lhs.id < rhs.id
    }

    private static func filterDynamicClaims(_ application: ApplicationRecord,
                                            registeredTypes: Set<String>?) -> ApplicationRecord {
        guard let registeredTypes else { return application }
        let claims = application.documentTypeClaims.map { claim in
            DocumentTypeClaim(
                name: claim.name,
                contentTypeIdentifiers: claim.contentTypeIdentifiers.filter {
                    !$0.hasPrefix("dyn.") || registeredTypes.contains($0)
                },
                filenameExtensions: claim.filenameExtensions,
                mimeTypes: claim.mimeTypes,
                rank: claim.rank,
                role: claim.role
            )
        }
        return ApplicationRecord(
            url: application.url, bundleIdentifier: application.bundleIdentifier,
            displayName: application.displayName, bundleVersion: application.bundleVersion,
            shortVersion: application.shortVersion, urlSchemes: application.urlSchemes,
            documentTypeClaims: claims, exportedTypeDeclarations: application.exportedTypeDeclarations,
            importedTypeDeclarations: application.importedTypeDeclarations, warnings: application.warnings
        )
    }

    private static func typeIdentifiers(applications: [ApplicationRecord], rawTypes: [String],
                                        dynamicTypes: [DynamicTypePreference]) throws -> Set<String> {
        var identifiers = Set(try rawTypes.map { try Association.contentType($0).identifier })
        identifiers.formUnion(dynamicTypes.map(\.identifier))
        for application in applications {
            for claim in application.documentTypeClaims { identifiers.formUnion(claim.contentTypeIdentifiers) }
            for declaration in application.exportedTypeDeclarations + application.importedTypeDeclarations {
                identifiers.insert(declaration.identifier)
            }
        }
        return identifiers
    }

    private func makeSnapshot(applications: [ApplicationRecord], registrations: Registrations,
                              dynamicTypes: DynamicTypeDiscoveryResult?,
                              systemTypes: [String: SystemTypeMetadata]) throws -> CatalogSnapshot {
        let rawSchemes = registrations.schemes
        let dynamicPreferences = dynamicTypes?.types ?? []
        var warnings: [String] = []
        if let warning = dynamicTypes?.warning { warnings.append(warning) }
        for application in applications {
            warnings.append(contentsOf: application.warnings.map { "\(application.url.path): \($0)" })
        }
        let references = Dictionary(uniqueKeysWithValues: applications.map { ($0.id, $0.reference) })
        var handlers: [String: Set<ApplicationReference>] = [:]
        var declarers: [String: Set<ApplicationReference>] = [:]
        for pair in rawSchemes {
            if pair.scheme == "*" {
                warnings.append("LaunchServices wildcard registration at \(pair.handlerURL.path) is not a concrete URL scheme.")
                continue
            }
            let identifier = try Association.urlScheme(pair.scheme).identifier
            if let reference = references[canonicalApplicationURLIdentity(pair.handlerURL)] {
                handlers[identifier, default: []].insert(reference)
            }
        }
        for application in applications {
            for declaration in application.urlSchemes {
                declarers[declaration.scheme, default: []].insert(application.reference)
            }
        }
        let schemes = Set(handlers.keys).union(declarers.keys).sorted(by: Self.ordered).map { identifier in
            URLSchemeRecord(
                identifier: identifier,
                handlerApplications: (handlers[identifier] ?? []).sorted { $0.id < $1.id },
                declaringApplications: (declarers[identifier] ?? []).sorted { $0.id < $1.id }
            )
        }

        let identifiers = try Self.typeIdentifiers(applications: applications, rawTypes: registrations.types,
                                                   dynamicTypes: dynamicPreferences)
        let dynamicExtensions = Dictionary(grouping: dynamicPreferences, by: \.identifier)
        var declarations: [String: (ContentTypeDeclaration, ApplicationReference)] = [:]
        for application in applications {
            for declaration in application.exportedTypeDeclarations + application.importedTypeDeclarations {
                // Prefer an exporting bundle; the sorted application order resolves equal provenance.
                if declarations[declaration.identifier] == nil ||
                    (declarations[declaration.identifier]?.0.provenance == .imported && declaration.provenance == .exported) {
                    declarations[declaration.identifier] = (declaration, application.reference)
                }
            }
        }
        let types = identifiers.sorted(by: Self.ordered).map { identifier in
            let systemType = systemTypes[identifier]
            let declaration = declarations[identifier]
            var tags = declaration?.0.tags ?? [:]
            let extensions = dynamicExtensions[identifier]?.compactMap(\.filenameExtension) ?? []
            if !extensions.isEmpty {
                tags["public.filename-extension"] = Set((tags["public.filename-extension"] ?? []) + extensions).sorted(by: Self.ordered)
            }
            for (tagClass, values) in systemType?.tags ?? [:] {
                tags[tagClass] = Set((tags[tagClass] ?? []) + values).sorted(by: Self.ordered)
            }
            return ContentTypeRecord(
                identifier: identifier,
                localizedDescription: systemType?.localizedDescription ?? declaration?.0.typeDescription,
                tags: tags,
                supertypes: Set((systemType?.supertypes ?? []) + (declaration?.0.conformanceIdentifiers ?? [])).sorted(by: Self.ordered),
                declaringApplication: declaration?.1,
                isFileType: identifier.hasPrefix("dyn.") || (systemType?.isFileType ?? false),
                isDynamic: identifier.hasPrefix("dyn.") || (systemType?.isDynamic ?? false)
            )
        }
        return CatalogSnapshot(
            applications: applications, urlSchemes: schemes, contentTypes: types,
            diagnostics: SPIDiagnostics(
                applicationCallStatus: 0, schemeCallStatus: 0,
                applicationCount: registrations.applications.count, schemeCount: rawSchemes.count,
                contentTypeCount: registrations.types.count, warnings: warnings,
                expectedSymbolNames: SilgenLaunchServicesSPI.expectedSymbolNames
            )
        )
    }

    private static func ordered(_ lhs: String, _ rhs: String) -> Bool {
        let comparison = lhs.localizedStandardCompare(rhs)
        return comparison == .orderedSame ? lhs < rhs : comparison == .orderedAscending
    }
}
