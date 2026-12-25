import Foundation
import Testing

/// Guards for sheets, whose failures only show up at runtime and only on some
/// macOS versions.
@Suite("Sheet guards")
struct SheetGuardTests {
    private static let appSources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // LockIMEKitTests/
        .deletingLastPathComponent() // Tests/
        .deletingLastPathComponent()
        .appending(path: "Sources/LockIME")

    @Test("no view uses .searchable")
    func noSearchable() throws {
        // On macOS 15 a sheet holding both a `.searchable` toolbar field and
        // another text field throws while it opens and leaves the settings
        // window blocked by a sheet that never appears (issue #81). Newer
        // systems don't reproduce it, so nothing else here would catch it
        // coming back. The app's only search field lives in such a sheet, so
        // the modifier is banned everywhere rather than only inside sheets,
        // which a line scan can't tell apart.
        let enumerator = try #require(
            FileManager.default.enumerator(at: Self.appSources, includingPropertiesForKeys: nil)
        )
        var scanned = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                // Comments explain the trap by name; only flag code.
                let code = line.prefix(upTo: line.firstRange(of: "//")?.lowerBound ?? line.endIndex)
                guard code.contains(".searchable(") else { continue }
                Issue.record(
                    "\(url.lastPathComponent):\(index + 1) uses .searchable — put a plain TextField in the content instead (see AppPickerSheet)"
                )
            }
        }
        #expect(scanned > 0, "no Swift sources found under \(Self.appSources.path)")
    }
}
