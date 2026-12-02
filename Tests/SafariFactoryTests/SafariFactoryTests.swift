import Foundation
import ObjCExceptions
import XCTest

private final class FactoryFixture: NSObject {
    @objc class func makeWindow() -> NSObject? { nil }
    @objc func visit(_ url: NSURL) {}
    @objc class func content(_ mode: UInt, profile: NSObject?, session: NSObject?) -> NSObject? { nil }
    @objc class func jit(_ mode: UInt, profile: NSObject?, enabled: ObjCBool) -> NSObject? { nil }
    @objc class func changedReturn(_ mode: UInt, profile: NSObject?, session: NSObject?) -> Bool { false }
    @objc class func changedMode(_ mode: Double, profile: NSObject?, session: NSObject?) -> NSObject? { nil }
    @objc class func changedProfile(_ mode: UInt, profile: UInt, session: NSObject?) -> NSObject? { nil }
    @objc class func changedArity(_ mode: UInt, profile: NSObject?) -> NSObject? { nil }
}

final class SafariFactoryTests: XCTestCase {
    func testStructuralMethodsRequireTheExpectedArgumentsAndResult() throws {
        let window = try XCTUnwrap(class_getClassMethod(FactoryFixture.self, #selector(FactoryFixture.makeWindow)))
        let load = try XCTUnwrap(class_getInstanceMethod(FactoryFixture.self, #selector(FactoryFixture.visit(_:))))
        XCTAssertTrue(PBMatchesObjectMethod(window, true, 0))
        XCTAssertFalse(PBMatchesObjectMethod(window, false, 0))
        XCTAssertTrue(PBMatchesObjectMethod(load, false, 1))
        XCTAssertFalse(PBMatchesObjectMethod(load, false, 0))
        let mode = try XCTUnwrap(class_getClassMethod(FactoryFixture.self, #selector(FactoryFixture.content)))
        XCTAssertFalse(PBMatchesObjectMethod(mode, true, 3))
    }

    func testKnownFactoriesUseDifferentCallingConventions() throws {
        let content = try XCTUnwrap(class_getClassMethod(FactoryFixture.self, #selector(FactoryFixture.content)))
        let jit = try XCTUnwrap(class_getClassMethod(FactoryFixture.self, #selector(FactoryFixture.jit)))
        XCTAssertTrue(PBMatchesSafariFactory(content, false))
        XCTAssertTrue(PBMatchesSafariFactory(jit, true))
        XCTAssertFalse(PBMatchesSafariFactory(content, true))
        XCTAssertFalse(PBMatchesSafariFactory(jit, false))
    }

    func testChangedSignaturesAreRejectedBeforeCallingTheImplementation() throws {
        for selector in [#selector(FactoryFixture.changedReturn), #selector(FactoryFixture.changedMode),
                         #selector(FactoryFixture.changedProfile), #selector(FactoryFixture.changedArity)] {
            let method = try XCTUnwrap(class_getClassMethod(FactoryFixture.self, selector))
            XCTAssertFalse(PBMatchesSafariFactory(method, false), NSStringFromSelector(selector))
        }
    }
}
