import XCTest
@testable import BrowserCore

final class StorageSpaceTests: XCTestCase {
    func testRecognizesSpaceErrorsWithoutDependingOnSystemLanguage() {
        for code in [POSIXErrorCode.ENOSPC, .EDQUOT] {
            let failure = POSIXError(code)
            XCTAssertTrue(StorageSpace.exhausted(by: failure))
            let wrapper = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                                  userInfo: [NSUnderlyingErrorKey: failure])
            XCTAssertTrue(StorageSpace.exhausted(by: wrapper))
            XCTAssertTrue(StorageSpace.exhausted(by: CoreError.io("rename to settings failed: errno \(code.rawValue)")))
        }
        XCTAssertTrue(StorageSpace.exhausted(by: CocoaError(.fileWriteOutOfSpace)))
    }

    func testPermissionsAndSimilarMessagesAreNotDiskFull() {
        XCTAssertFalse(StorageSpace.exhausted(by: POSIXError(.EACCES)))
        XCTAssertFalse(StorageSpace.exhausted(by: CocoaError(.fileWriteNoPermission)))
        XCTAssertFalse(StorageSpace.exhausted(by: CoreError.io("rename failed: errno \(EIO)")))
        XCTAssertFalse(StorageSpace.exhausted(by: CoreError.io("read failed: errno \(ENOSPC)0")))
        XCTAssertFalse(StorageSpace.exhausted(by: NSError(domain: "unrelated", code: Int(ENOSPC))))
    }
}
