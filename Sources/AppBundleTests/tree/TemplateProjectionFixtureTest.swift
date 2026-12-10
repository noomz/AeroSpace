@testable import AppBundle
import Common
import CryptoKit
import Foundation
import Testing

/// A byte-identical copy of aerospace-responsive tests/fixtures/template-projection.json, which its template.rs
/// tests also run. The pin fails when either copy changes without the other.
private let fixtureUrl = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "fixtures/template-projection.json")
private let fixtureSha256 = "afcf34f55d291c469042cd68433c05cc3ad894b9a92668cdce854f9a4f0d9812"

private struct Fixture: Decodable {
    let version: Int
    let cases: [Case]

    struct Case: Decodable {
        let name: String
        let template: TemplateSplit
        let windows: [Window]
        let expected: LayoutSplit
    }

    struct Window: Decodable {
        let id: UInt64
        let app: String
    }
}

@Suite
struct TemplateProjectionFixtureTest {
    @Test func everyCaseProjectsToItsCanonicalExpectedTree() throws {
        let data = try Data(contentsOf: fixtureUrl)
        let sha = SHA256.hash(data: data).map { unsafe String(format: "%02x", $0) }.joined()
        assertEquals(sha, fixtureSha256, additionalMsg: """
            \(fixtureUrl.path) is not the pinned copy of aerospace-responsive tests/fixtures/template-projection.json. \
            Change both copies together, then update the pin
            """)
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        assertEquals(fixture.version, 1)
        assertTrue(!fixture.cases.isEmpty)
        for c in fixture.cases {
            let tree = project(c.template, c.windows.map { TemplateWindow(id: OpaqueWindowId($0.id), appBundleId: $0.app) })
            assertEquals(tree, c.expected, additionalMsg: c.name)
            for flags in allNormalizationFlags {
                assertEquals(c.expected.canonical(flags), c.expected, additionalMsg: "\(c.name) \(flags)")
            }
        }
    }
}
