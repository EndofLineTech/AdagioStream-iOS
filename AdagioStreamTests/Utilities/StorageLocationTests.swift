import XCTest
@testable import AdagioStream

/// beads_mobilemusic-m4bn: a test run keeps its Keychain items and files apart from
/// the user's. No test here touches the Keychain.
final class StorageLocationTests: XCTestCase {
    func testServiceNameDependsOnlyOnTheTestRun() {
        XCTAssertEqual(KeychainService.serviceName(isTestRun: false), "com.adagiostream.app")
        XCTAssertNotEqual(KeychainService.serviceName(isTestRun: true), "com.adagiostream.app")
        XCTAssertNotEqual(KeychainService.service, KeychainService.productionService)
    }

    func testTestRunIsRecognizedFromItsEnvironment() {
        let normal: [String: String] = ["HOME": "/var/mobile"]
        let hosted: [String: String] = ["XCTestSessionIdentifier": "1"]
        XCTAssertFalse(StorageLocation.detectTestRun(environment: normal, hasXCTest: false))
        XCTAssertTrue(StorageLocation.detectTestRun(environment: hosted, hasXCTest: false))
        XCTAssertTrue(StorageLocation.detectTestRun(environment: normal, hasXCTest: true))
    }

    func testOnlyTheAppsOwnItemsSync() {
        XCTAssertTrue(KeychainService.syncs(service: KeychainService.productionService))
        XCTAssertFalse(KeychainService.syncs(service: KeychainService.service))
        XCTAssertFalse(KeychainService.syncs(service: "com.adagiostream.app.tests"))
    }

    func testTestRunUsesItsOwnFolders() {
        XCTAssertEqual(StorageLocation.applicationSupport.lastPathComponent, "AdagioStreamTests")
        XCTAssertEqual(StorageLocation.documents.lastPathComponent, "AdagioStreamTests")
    }
}
