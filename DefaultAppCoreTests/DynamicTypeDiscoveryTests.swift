import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import DefaultAppCore

final class DynamicTypeDiscoveryTests: XCTestCase {
    func testParsesAllRegisteredDynamicIdentifiers() {
        let dump = """
        claimed UTIs: public.text, dyn.ah62d4rv4ge80425uqk (.mcpb), dyn.ah62d4rv4ge80e7dxr31086a
        claimed UTIs: dyn.ah62d4rv4ge80425uqk, public.data
        """
        XCTAssertEqual(DynamicTypeDiscovery.parse(dump), [
            DynamicTypePreference(identifier: "dyn.ah62d4rv4ge80425uqk", filenameExtension: nil),
            DynamicTypePreference(identifier: "dyn.ah62d4rv4ge80e7dxr31086a", filenameExtension: nil)
        ])
    }

    func testIgnoresBarePrefixAndToleratesInvalidUTF8() {
        var dump = Data("claimed UTIs: dyn., xdyn.a1-b, dyn".utf8)
        dump.append(contentsOf: [0xFF, 0x0A])
        dump.append(Data("name: dyn.zz9".utf8))
        XCTAssertEqual(DynamicTypeDiscovery.parse(dump).map(\.identifier), ["dyn.a1", "dyn.zz9"])
    }

    func testParsesExtensionPreferencesWithoutTreatingDeclaredTypesAsDynamic() throws {
        let dump = """
        handlerpref id:             machscouttestxyz123 (0x1eff48)
        extension:                  machscouttestxyz123
        all roles:                  com.machscout.utiregistrationtest
        mod date:                   2026-09-21 13:39

        --------------------------------------------------------------------------------
        handlerpref id:             public.plain-text (0x2)
        content type:               public.plain-text
        all roles:                  com.apple.TextEdit

        --------------------------------------------------------------------------------
        handlerpref id:             mailto (0x3)
        URL scheme:                 mailto
        all roles:                  com.apple.mail
        """
        let result = DynamicTypeDiscovery.parse(dump)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.filenameExtension, "machscouttestxyz123")
        XCTAssertTrue(result.first?.identifier.hasPrefix("dyn.") == true)
    }

    func testIgnoresExtensionPreferencesWithoutAHandler() {
        let dump = """
        handlerpref id:             orphan (0x4)
        extension:                  orphan
        mod date:                   2026-09-21 13:39
        """
        XCTAssertTrue(DynamicTypeDiscovery.parse(dump).isEmpty)
    }

    func testDoesNotMixPreferenceWithLaterDumpSections() {
        let dump = """
        handlerpref id:             mailto (0x1)
        URL scheme:                 mailto
        all roles:                  com.apple.mail

        --------------------------------------------------------------------------------
        extension:                  defaultappunrelatedxyz123
        """
        XCTAssertTrue(DynamicTypeDiscovery.parse(dump).isEmpty)
    }

    func testParsesRoleSpecificPreference() {
        let dump = """
        handlerpref id:             defaultapprolexyz123 (0x8)
        extension:                  defaultapprolexyz123
        viewer roles:               com.example.reader
        """
        XCTAssertEqual(DynamicTypeDiscovery.parse(dump).first?.filenameExtension,
                       "defaultapprolexyz123")
    }

    private func claim(_ bindings: String, flags: String = "doc-type (0000000000000020)",
                       roles: String = "Viewer (0000000000000002)") -> String {
        """
        --------------------------------------------------------------------------------
        claim id:                   Example (0x1)
        flags:                      \(flags)
        roles:                      \(roles)
        bindings:                   \(bindings)

        """
    }

    func testTableParserSynthesizesTypesFromClaimTags() throws {
        let result = try XCTUnwrap(DynamicTypeDiscovery.parseTables(claim(".defaultappclaimxyz123")))
        let expected = try XCTUnwrap(UTType(filenameExtension: "defaultappclaimxyz123", conformingTo: .data))
        XCTAssertEqual(result.map(\.identifier), [expected.identifier])
    }

    func testTableParserUsesPackageConformance() throws {
        let result = try XCTUnwrap(DynamicTypeDiscovery.parseTables(
            claim(".defaultappclaimxyz123", flags: "package  doc-type (0000000000000028)")))
        let expected = try XCTUnwrap(UTType(filenameExtension: "defaultappclaimxyz123", conformingTo: .package))
        XCTAssertEqual(result.map(\.identifier), [expected.identifier])
    }

    func testTableParserSkipsClaimsLaunchServicesDoesNotSynthesize() throws {
        let dump = claim(".defaultappclaimxyz123", flags: "legacy-wildcard  doc-type (0000000000000030)")
            + claim(".defaultappclaimxyz123", roles: "None (0000000000000001)")
            + claim("public.text, .defaultappclaimxyz123")
            + claim(".*, '****'")
        XCTAssertEqual(DynamicTypeDiscovery.parseTables(dump), [])
    }

    func testTableParserRejectsUnrecognizedOutput() {
        XCTAssertNil(DynamicTypeDiscovery.parseTables("unexpected output"))
    }

    /// The table rules are inferred, so compare them with the complete dump on this machine.
    func testTableDiscoveryMatchesFullDump() throws {
        guard #available(macOS 27, *) else { throw XCTSkip("Table filtering is used on macOS 27 and later.") }
        let tables = try XCTUnwrap(DynamicTypeDiscovery.parseTables(
            String(decoding: DynamicTypeDiscovery.display(tables: ["Claim", "HandlerPref"]), as: UTF8.self)))
        let full = DynamicTypeDiscovery.parse(try DynamicTypeDiscovery.display(tables: nil))
        XCTAssertEqual(Set(tables), Set(full))
    }
}
