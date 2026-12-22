import AppKit
import SwiftUI

/// AppKit images stay in the UI layer and are cached by installation path.
@MainActor
struct AppIconView: View {
    @State private var icon: NSImage?
    private static let cache = NSCache<NSString, NSImage>()
    let url: URL
    var size: CGFloat = 32

    var body: some View {
        Group {
            if let icon {
                Image(nsImage: icon).resizable().interpolation(.high)
            } else {
                Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary)
            }
        }
        .aspectRatio(contentMode: .fit)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: url) {
            icon = Self.icon(for: url)
        }
    }

    private static func icon(for url: URL) -> NSImage {
        let key = url.standardizedFileURL.path as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let loaded = NSWorkspace.shared.icon(forFile: url.path)
        cache.setObject(loaded, forKey: key)
        return loaded
    }

    /// Menu items ignore SwiftUI frames, so the image itself has to be small.
    static func menuIcon(for url: URL) -> NSImage {
        let image = icon(for: url).copy() as! NSImage
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}
