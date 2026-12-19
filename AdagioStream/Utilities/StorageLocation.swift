import Foundation

/// Where the app keeps its data. A test run gets places of its own, so tests on a
/// device can't replace or delete the user's data (beads_mobilemusic-m4bn).
enum StorageLocation {
    /// The single place that decides whether this process is a test run.
    static let isTestRun = detectTestRun(
        environment: ProcessInfo.processInfo.environment,
        hasXCTest: NSClassFromString("XCTestCase") != nil
    )

    /// Xcode starts the app with these variables before it loads the tests, so the
    /// app's own startup code is covered too.
    static func detectTestRun(environment: [String: String], hasXCTest: Bool) -> Bool {
        let keys = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
        return hasXCTest || keys.contains { environment[$0] != nil }
    }

    static let applicationSupport = directory(.applicationSupportDirectory)
    static let documents = directory(.documentDirectory)

    private static func directory(_ kind: FileManager.SearchPathDirectory) -> URL {
        let url = FileManager.default.urls(for: kind, in: .userDomainMask).first!
        guard isTestRun else { return url }
        let testURL = url.appendingPathComponent("AdagioStreamTests", isDirectory: true)
        try? FileManager.default.createDirectory(at: testURL, withIntermediateDirectories: true)
        return testURL
    }
}
