@testable import LockIMEKit

@MainActor
final class MockBrowserURLProvider: BrowserURLProviding {
    var url: String?
    private(set) var readCount = 0
    /// Runs inside each read, so a test can make it take (fake) time.
    var onRead: (@MainActor () -> Void)?

    init(url: String? = nil) {
        self.url = url
    }

    func currentURL(forBundleID bundleID: String?) -> String? {
        readCount += 1
        onRead?()
        return url
    }
}
