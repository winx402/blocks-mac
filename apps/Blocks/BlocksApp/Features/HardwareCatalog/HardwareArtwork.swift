import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// Render on the user's Mac. No Apple artwork is copied into the catalog.
@MainActor
enum HardwareArtwork {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 48
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func finishes(for product: HardwareProduct) -> [(code: Int, key: String)] {
        guard product.brand == "Apple", product.category == .laptop || product.category == .desktop else { return [] }
        return [1,2,3,4,5,6,7,8,9].compactMap { code -> (Int,String)? in
            guard let type = HardwareCatalog.type(for: product.id + "@ECOLOR=\(code)") else { return nil }
            for key in ["space-black", "space-gray", "space-grey", "silver", "gold", "midnight", "starlight", "sky-blue"] {
                if type.identifier.hasSuffix("-" + key) { return (code,key == "space-grey" ? "space-gray" : key) }
            }
            return nil
        }
    }

    static func image(for choice: HardwareChoice?) -> NSImage? {
        guard let choice else { return nil }
        if choice.source == .image, let data = choice.png, data.count <= HardwareImageImport.limit {
            let key = Data(SHA256.hash(data: data)).base64EncodedString() as NSString
            if let image = cache.object(forKey: key) { return image }
            guard let image = NSImage(data: data) else { return nil }
            cache.setObject(image, forKey: key, cost: data.count * 4)
            return image
        }
        guard choice.source == .product || choice.source == .automatic, let code = choice.productID else { return nil }
        let tag = code + (choice.finish.map { "@ECOLOR=\($0)" } ?? "")
        if let image = cache.object(forKey: tag as NSString) { return image }
        guard let product = HardwareCatalog.shared.product(code), product.brand == "Apple",
              let type = HardwareCatalog.type(for: tag) ?? HardwareCatalog.type(for: product.id) else { return nil }
        let icon = NSWorkspace.shared.icon(for: type)
        let size = NSSize(width: 256, height: 256)
        let result = NSImage(size: size)
        result.lockFocus()
        icon.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        result.unlockFocus()
        cache.setObject(result, forKey: tag as NSString, cost: 512 * 512 * 4)
        return result
    }
}

/// Keep a bounded thumbnail, not a path, bookmark, EXIF metadata or the original photo.
enum HardwareImageImport {
    static let limit = 196_608

    static func thumbnail(from url: URL) -> Data? {
        guard url.isFileURL, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= 32 * 1024 * 1024,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        for pixels in [384,256,192] {
            let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                                          kCGImageSourceCreateThumbnailWithTransform:true,
                                          kCGImageSourceThumbnailMaxPixelSize:pixels]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination), data.length <= limit { return data as Data }
        }
        return nil
    }
}
