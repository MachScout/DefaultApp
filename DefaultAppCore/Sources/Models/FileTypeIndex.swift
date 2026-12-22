import Foundation

public enum FileTypeCategory: String, CaseIterable, Identifiable, Sendable {
    case documents, images, audio, video, archives, code, other

    public var id: Self { self }

    public var title: String {
        switch self {
        case .documents: "Documents"
        case .images: "Images"
        case .audio: "Audio"
        case .video: "Video"
        case .archives: "Archives & Disk Images"
        case .code: "Code & Data"
        case .other: "Other"
        }
    }

    init(identifier: String, supertypes: [String]) {
        let types = Set(supertypes + [identifier])
        func conforms(_ candidates: String...) -> Bool { !types.isDisjoint(with: candidates) }
        // SVG is also XML and audio is also audiovisual content, so the order matters.
        if conforms("public.image") { self = .images }
        else if conforms("public.audio") { self = .audio }
        else if conforms("public.movie", "public.video", "public.audiovisual-content") { self = .video }
        else if conforms("public.archive", "public.disk-image") { self = .archives }
        else if conforms("public.source-code", "public.script", "public.json", "public.xml", "public.yaml",
                         "public.database", "com.apple.property-list") { self = .code }
        else if conforms("public.text", "public.composite-content", "public.presentation",
                         "public.spreadsheet") { self = .documents }
        else { self = .other }
    }
}

/// One content type that macOS prefers for one or more filename extensions.
public struct FileTypeRow: Identifiable, Hashable, Sendable {
    public let association: Association
    public let name: String
    public let filenameExtensions: [String]
    public let category: FileTypeCategory
    public let isCommon: Bool
    /// False when no declaration exists, so Content Types has nothing to show.
    public let isInCatalog: Bool
    public var defaultHandler: DefaultHandlerState = .notLoaded

    public var id: Association { association }
    public var filenameExtensionLabel: String { filenameExtensions.map { "." + $0 }.joined(separator: ", ") }
}

public struct FileTypeSection: Identifiable, Hashable, Sendable {
    public let category: FileTypeCategory
    public let rows: [FileTypeRow]
    public var id: FileTypeCategory { category }
}

/// Groups filename extensions by the content type macOS prefers for them. Competing
/// declarations of the same extension are left to the Content Types tab.
public struct FileTypeIndex: Sendable {
    private struct CommonFormat {
        let name: String
        let category: FileTypeCategory
        let extensions: [String]
    }

    private struct Entry: Sendable {
        let row: FileTypeRow
        let searchTerms: [String]
    }

    private let commonEntries: [Entry]
    private let allEntries: [Entry]

    public var count: Int { allEntries.count }

    /// Every extension that has to be resolved to build the index.
    public static func filenameExtensions(in snapshot: CatalogSnapshot) -> Set<String> {
        let declared = snapshot.contentTypes.flatMap { $0.tags["public.filename-extension"] ?? [] }
        let claimed = snapshot.applications.flatMap { $0.documentTypeClaims.flatMap(\.filenameExtensions) }
        return Set((declared + claimed).map { $0.lowercased() }.filter(isUsable))
            .union(commonFormats.flatMap(\.extensions))
    }

    /// - Parameter preferredTypes: the content type identifier macOS prefers for each extension.
    public init(snapshot: CatalogSnapshot, preferredTypes: [String: String]) {
        let records = Dictionary(snapshot.contentTypes.map { ($0.identifier.lowercased(), $0) },
                                 uniquingKeysWith: { first, _ in first })
        var extensionsByType: [String: [String]] = [:]
        for (filenameExtension, identifier) in preferredTypes {
            extensionsByType[identifier.lowercased(), default: []].append(filenameExtension)
        }

        var common: [Entry] = []
        var commonIdentifiers: Set<String> = []
        for format in Self.commonFormats {
            for filenameExtension in format.extensions {
                guard let identifier = preferredTypes[filenameExtension]?.lowercased(),
                      commonIdentifiers.insert(identifier).inserted,
                      let association = try? Association.contentType(identifier) else { continue }
                let extensions = extensionsByType[identifier] ?? []
                let leading = format.extensions.filter(extensions.contains)
                common.append(Self.entry(association, name: format.name, category: format.category,
                                         extensions: leading + extensions.filter { !leading.contains($0) }.sorted(),
                                         isCommon: true, record: records[identifier]))
            }
        }

        let others = extensionsByType.compactMap { identifier, extensions -> Entry? in
            let record = records[identifier]
            // Applications, frameworks and plug-ins are launched or loaded, not opened with an app.
            guard !commonIdentifiers.contains(identifier),
                  record?.isFileType != false,
                  record?.supertypes.contains("com.apple.bundle") != true,
                  let association = try? Association.contentType(identifier) else { return nil }
            let extensions = extensions.sorted()
            return Self.entry(association, name: Self.name(record, extensions: extensions, records: records),
                              category: FileTypeCategory(identifier: identifier, supertypes: record?.supertypes ?? []),
                              extensions: extensions, isCommon: false, record: record)
        }
        commonEntries = common
        allEntries = (common + others).sorted {
            let comparison = $0.row.name.localizedStandardCompare($1.row.name)
            return comparison == .orderedSame
                ? $0.row.association.identifier < $1.row.association.identifier : comparison == .orderedAscending
        }
    }

    public func associations(includingUncommon: Bool) -> [Association] {
        (includingUncommon ? allEntries : commonEntries).map(\.row.association)
    }

    /// A search always covers every format, even when only common ones are listed.
    public func sections(defaults: [Association: DefaultHandlerState], search: String,
                         includingUncommon: Bool) -> [FileTypeSection] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = includingUncommon || !query.isEmpty ? allEntries : commonEntries
        var rows: [FileTypeCategory: [FileTypeRow]] = [:]
        for entry in entries {
            var row = entry.row
            row.defaultHandler = defaults[row.association] ?? .notLoaded
            if !query.isEmpty {
                guard entry.searchTerms.contains(where: { $0.localizedStandardContains(query) })
                    || row.defaultHandler.application?.displayName.localizedStandardContains(query) == true
                else { continue }
            }
            rows[row.category, default: []].append(row)
        }
        return FileTypeCategory.allCases.compactMap { category in
            rows[category].map { FileTypeSection(category: category, rows: $0) }
        }
    }

    private static func entry(_ association: Association, name: String, category: FileTypeCategory,
                              extensions: [String], isCommon: Bool, record: ContentTypeRecord?) -> Entry {
        Entry(row: FileTypeRow(association: association, name: name, filenameExtensions: extensions,
                               category: category, isCommon: isCommon, isInCatalog: record != nil),
              searchTerms: [name, record?.localizedDescription ?? ""] + extensions.map { "." + $0 })
    }

    private static func name(_ record: ContentTypeRecord?, extensions: [String],
                             records: [String: ContentTypeRecord]) -> String {
        let fallback = "\(extensions.first?.uppercased() ?? "Unknown") file"
        guard let description = record?.localizedDescription, !description.isEmpty else { return fallback }
        // A type without its own description inherits a vague one, such as "data" or "text".
        let isInherited = record?.supertypes.contains {
            records[$0.lowercased()]?.localizedDescription?.caseInsensitiveCompare(description) == .orderedSame
        } == true
        return isInherited ? fallback : description.prefix(1).uppercased() + description.dropFirst()
    }

    private static func isUsable(_ filenameExtension: String) -> Bool {
        !filenameExtension.isEmpty && !filenameExtension.contains { $0 == "*" || $0 == "/" || $0.isWhitespace }
    }

    // `.ts` is missing on purpose: macOS prefers MPEG-2 transport streams over TypeScript.
    private static let commonFormats: [CommonFormat] = {
        func format(_ category: FileTypeCategory, _ name: String, _ extensions: String...) -> CommonFormat {
            CommonFormat(name: name, category: category, extensions: extensions)
        }
        return [
            format(.documents, "PDF document", "pdf"),
            format(.documents, "Plain text", "txt"),
            format(.documents, "Rich text", "rtf"),
            format(.documents, "Rich text with attachments", "rtfd"),
            format(.documents, "Markdown", "md", "markdown"),
            format(.documents, "Word document", "docx"),
            format(.documents, "Word 97–2004 document", "doc"),
            format(.documents, "Excel spreadsheet", "xlsx"),
            format(.documents, "Excel 97–2004 spreadsheet", "xls"),
            format(.documents, "PowerPoint presentation", "pptx"),
            format(.documents, "PowerPoint 97–2004 presentation", "ppt"),
            format(.documents, "Pages document", "pages"),
            format(.documents, "Numbers spreadsheet", "numbers"),
            format(.documents, "Keynote presentation", "key"),
            format(.documents, "CSV table", "csv"),
            format(.documents, "EPUB book", "epub"),
            format(.images, "JPEG image", "jpg", "jpeg"),
            format(.images, "PNG image", "png"),
            format(.images, "HEIC image", "heic"),
            format(.images, "HEIF image", "heif"),
            format(.images, "GIF image", "gif"),
            format(.images, "WebP image", "webp"),
            format(.images, "SVG image", "svg"),
            format(.images, "TIFF image", "tiff", "tif"),
            format(.images, "Photoshop document", "psd"),
            format(.audio, "MP3 audio", "mp3"),
            format(.audio, "MPEG-4 audio", "m4a"),
            format(.audio, "WAV audio", "wav"),
            format(.audio, "FLAC audio", "flac"),
            format(.audio, "AIFF audio", "aiff", "aif"),
            format(.video, "MPEG-4 movie", "mp4"),
            format(.video, "QuickTime movie", "mov"),
            format(.video, "Matroska video", "mkv"),
            format(.video, "AVI movie", "avi"),
            format(.video, "WebM video", "webm"),
            format(.archives, "ZIP archive", "zip"),
            format(.archives, "RAR archive", "rar"),
            format(.archives, "7-Zip archive", "7z"),
            format(.archives, "TAR archive", "tar"),
            format(.archives, "GZip archive", "gz"),
            format(.archives, "Disk image", "dmg"),
            format(.archives, "ISO disk image", "iso"),
            format(.code, "HTML page", "html", "htm"),
            format(.code, "CSS style sheet", "css"),
            format(.code, "JavaScript", "js"),
            format(.code, "JSON", "json"),
            format(.code, "XML", "xml"),
            format(.code, "YAML", "yaml", "yml"),
            format(.code, "Swift source", "swift"),
            format(.code, "Python script", "py"),
            format(.code, "Shell script", "sh"),
            format(.code, "Log file", "log"),
            format(.other, "Calendar event", "ics"),
            format(.other, "Contact card", "vcf"),
            format(.other, "TrueType font", "ttf"),
            format(.other, "OpenType font", "otf"),
        ]
    }()
}
