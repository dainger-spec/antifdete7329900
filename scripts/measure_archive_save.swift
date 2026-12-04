// Run after a local release build on macOS.
// xcrun swiftc -O -I .build/release scripts/measure_archive_save.swift .build/release/BrowserCore.o -o /tmp/measure-save
// /tmp/measure-save
import BrowserCore
import CryptoKit
import Foundation

let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("lumen-measure-\(UUID())")
try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
defer { try? fm.removeItem(at: base) }
let input = base.appendingPathComponent("fixture")
try fm.createDirectory(at: input, withIntermediateDirectories: false)
let id = UUID()
let archive = base.appendingPathComponent(id.uuidString).appendingPathComponent("safarihome.pbsa")
let key = SymmetricKey(size: .bits256)
let block = Data(repeating: 65, count: 1 << 20)
let sample = input.appendingPathComponent("note")
print("MiB,round,journal,ms")
for size in [1, 64, 256] {
    try Data().write(to: sample)
    let handle = try FileHandle(forWritingTo: sample)
    for _ in 0..<size { try handle.write(contentsOf: block) }
    try handle.synchronize()
    try handle.close()
    // Discard the warm-up pair and alternate which path runs first.
    for round in 0...6 {
        for recording in [round.isMultiple(of: 2), !round.isMultiple(of: 2)] {
            let start = DispatchTime.now().uptimeNanoseconds
            let stats: EncryptedDirectoryArchive.Stats
            if recording {
                stats = try EncryptedDirectoryArchive.sealRecording(roots: ["data": input], to: archive, key: key, profile: id)
            } else {
                stats = try EncryptedDirectoryArchive.seal(roots: ["data": input], to: archive, key: key)
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            precondition(stats.bytes == UInt64(size << 20))
            if round > 0 { print("\(size),\(round),\(recording),\(elapsed)") }
        }
    }
    let output = base.appendingPathComponent("restored-\(size)")
    try EncryptedDirectoryArchive.unseal(from: archive, key: key, destinations: ["data": output])
    precondition(fm.contentsEqual(atPath: sample.path, andPath: output.appendingPathComponent("note").path))
    try fm.removeItem(at: output)
}
