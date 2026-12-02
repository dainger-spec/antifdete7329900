import AppKit
import BrowserCore
import MachineCover
import Foundation

/// Lumen's desktop picture for a virtual machine: the eclipse — a dark disc rising from the foot
/// of the screen with light breaking out along its edge (LumenHorizon, the launch screen's too) —
/// and the word under it. Drawn here for the machine's own screen, pixel for pixel (no image is
/// carried in the app), and handed to the guest through the folder it shares with the app, where
/// the boot script sets it (Resources/VMGuest/lumen-guest.sh).
enum VMWallpaper {
    /// The picture as a PNG, `pixelsWide` × `pixelsHigh`; nil where a picture cannot be made.
    static func png(pixelsWide: Int, pixelsHigh: Int) -> Data? {
        guard (640...8192).contains(pixelsWide), (400...8192).contains(pixelsHigh),
              let image = MachineHorizon.picture(size: CGSize(width: pixelsWide, height: pixelsHigh), scale: 1) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    /// Puts the picture for `display` into `share`, as the guest's boot script looks for it — once:
    /// a picture already there for that screen is left. Returns whether one is there.
    ///
    /// The share is written by the guest too: the marker is read as a file of the guest's
    /// with a small read limit. Both files are published atomically. Not for the main thread.
    @discardableResult
    static func place(for display: VMHelperRequest.Display, in files: VMLibrary.MachineFiles) -> Bool {
        let share = files.share
        let picture = share.appendingPathComponent(VMGuestSettings.wallpaperFileName)
        let marker = share.appendingPathComponent(".lumen-wallpaper-size")
        let wanted = "\(display.pixelsWide)x\(display.pixelsHigh)"
        if VMShareFile.isRegularFile(picture), (try? VMShareFile.read(marker, maximumBytes: 64).get()) == wanted {
            return true
        }
        guard let data = png(pixelsWide: display.pixelsWide, pixelsHigh: display.pixelsHigh),
              (try? VMShareFile.write(data, to: picture, stagingIn: files.directory)) != nil else { return false }
        try? VMShareFile.write(Data(wanted.utf8), to: marker, stagingIn: files.directory)
        return true
    }
}
