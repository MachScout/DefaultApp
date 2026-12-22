import XCTest
@testable import DefaultAppCore

final class FileTypeIndexTests: XCTestCase {
    private let preview = ApplicationRecord(url: URL(fileURLWithPath: "/Applications/Preview.app"),
                                            displayName: "Preview")

    private func type(_ identifier: String, _ description: String? = nil, extensions: [String] = [],
                      supertypes: [String] = [], isFileType: Bool? = true) -> ContentTypeRecord {
        ContentTypeRecord(identifier: identifier, localizedDescription: description,
                          tags: ["public.filename-extension": extensions], supertypes: supertypes,
                          isFileType: isFileType)
    }

    private func rows(_ index: FileTypeIndex, search: String = "", all: Bool = true,
                      defaults: [Association: DefaultHandlerState] = [:]) -> [FileTypeRow] {
        index.sections(defaults: defaults, search: search, includingUncommon: all).flatMap(\.rows)
    }

    func testExtensionsWithSamePreferredTypeShareOneRow() {
        let index = FileTypeIndex(snapshot: CatalogSnapshot(contentTypes: [type("public.jpeg")]),
                                  preferredTypes: ["jpeg": "public.jpeg", "jpg": "public.jpeg", "jpe": "public.jpeg"])
        XCTAssertEqual(rows(index).map(\.name), ["JPEG image"])
        XCTAssertEqual(rows(index).first?.filenameExtensions, ["jpg", "jpeg", "jpe"])
    }

    func testExtensionsWithDifferentPreferredTypesStaySeparate() {
        let index = FileTypeIndex(snapshot: CatalogSnapshot(),
                                  preferredTypes: ["md": "net.daringfireball.markdown", "markdown": "app.markdown"])
        XCTAssertEqual(Set(rows(index).map(\.association.identifier)),
                       ["net.daringfireball.markdown", "app.markdown"])
        XCTAssertEqual(Set(rows(index).flatMap(\.filenameExtensions)), ["md", "markdown"])
    }

    func testCompetingDeclarationIsNotListed() {
        let snapshot = CatalogSnapshot(contentTypes: [
            type("net.daringfireball.markdown", extensions: ["md"]), type("app.markedit.md", extensions: ["md"]),
        ])
        let index = FileTypeIndex(snapshot: snapshot, preferredTypes: ["md": "net.daringfireball.markdown"])
        XCTAssertEqual(rows(index).map(\.association.identifier), ["net.daringfireball.markdown"])
    }

    func testSearchCoversUncommonFormatsAndAcceptsLeadingDot() throws {
        let snapshot = CatalogSnapshot(contentTypes: [type("com.example.widget", "widget drawing", extensions: ["wdg"])])
        let index = FileTypeIndex(snapshot: snapshot, preferredTypes: ["pdf": "com.adobe.pdf", "wdg": "com.example.widget"])
        XCTAssertEqual(rows(index, all: false).map(\.name), ["PDF document"])
        for query in ["wdg", " .WDG ", "drawing"] {
            XCTAssertEqual(rows(index, search: query, all: false).map(\.name), ["Widget drawing"], query)
        }
        let defaults: [Association: DefaultHandlerState] = [try .contentType("com.adobe.pdf"): .application(preview)]
        XCTAssertEqual(rows(index, search: "preview", defaults: defaults).map(\.name), ["PDF document"])
    }

    func testVagueInheritedDescriptionFallsBackToExtension() {
        let snapshot = CatalogSnapshot(contentTypes: [
            type("public.data", "data"),
            type("com.example.blob", "data", extensions: ["blob"], supertypes: ["public.data"]),
        ])
        let index = FileTypeIndex(snapshot: snapshot, preferredTypes: ["blob": "com.example.blob", "zzz": "dyn.a"])
        XCTAssertEqual(rows(index).map(\.name), ["BLOB file", "ZZZ file"])
        XCTAssertEqual(rows(index).map(\.isInCatalog), [true, false])
    }

    func testBundlesAndAbstractTypesAreExcluded() {
        let snapshot = CatalogSnapshot(contentTypes: [
            type("com.apple.application-bundle", extensions: ["app"], supertypes: ["com.apple.bundle"]),
            type("com.example.abstract", extensions: ["abs"], isFileType: false),
        ])
        let index = FileTypeIndex(snapshot: snapshot, preferredTypes: [
            "app": "com.apple.application-bundle", "abs": "com.example.abstract",
        ])
        XCTAssertTrue(rows(index).isEmpty)
    }

    func testCategoriesFollowConformance() {
        let cases: [(FileTypeCategory, [String])] = [
            (.images, ["public.image", "public.xml", "public.text"]),
            (.audio, ["public.audio", "public.audiovisual-content"]),
            (.video, ["public.audiovisual-content"]), (.archives, ["public.disk-image"]),
            (.code, ["public.source-code", "public.text"]), (.documents, ["public.text"]), (.other, ["public.data"]),
        ]
        for (expected, supertypes) in cases {
            XCTAssertEqual(FileTypeCategory(identifier: "com.example", supertypes: supertypes), expected)
        }
    }

    func testExtensionsToResolveIncludeClaimsAndSkipWildcards() {
        let snapshot = CatalogSnapshot(contentTypes: [type("com.example.a", extensions: ["ABC", "*", ""])])
        let extensions = FileTypeIndex.filenameExtensions(in: snapshot)
        XCTAssertTrue(extensions.isSuperset(of: ["abc", "pdf"]))
        XCTAssertTrue(extensions.isDisjoint(with: ["*", "", "ABC"]))
    }

    @MainActor
    func testSystemResolverHandlesFlatAndPackageDocuments() async {
        let types = await SystemPreferredTypeResolver().preferredTypes(for: ["png", "rtfd"])
        XCTAssertEqual(types, ["png": "public.png", "rtfd": "com.apple.rtfd"])
    }
}
