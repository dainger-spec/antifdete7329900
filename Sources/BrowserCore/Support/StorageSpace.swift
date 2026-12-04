import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// FileHandle, Foundation and POSIX report the same failed write in different ways.
public enum StorageSpace {
    public static func exhausted(by error: Error) -> Bool {
        // SecureFile.replace carries the failed rename's errno in CoreError.io.
        if case CoreError.io(let detail) = error,
           let suffix = detail.range(of: "failed: errno ", options: .backwards),
           let code = Int32(detail[suffix.upperBound...]), code == ENOSPC || code == EDQUOT {
            return true
        }
        var current: Error? = error
        // A third-party NSError can have a cyclic chain of underlying errors.
        for _ in 0..<8 {
            guard let error = current else { break }
            let item = error as NSError
            if item.domain == NSPOSIXErrorDomain && (item.code == Int(ENOSPC) || item.code == Int(EDQUOT)) { return true }
            if item.domain == NSCocoaErrorDomain && item.code == NSFileWriteOutOfSpaceError { return true }
            current = item.userInfo[NSUnderlyingErrorKey] as? Error
        }
        return false
    }
}
