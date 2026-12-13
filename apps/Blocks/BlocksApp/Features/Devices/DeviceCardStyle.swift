import SwiftUI

enum DeviceCardStyle {
    enum Surface {
        case card
        case panel
    }

    static let icons = ["macmini", "tv", "laptopcomputer", "externaldrive", "server.rack", "wifi",
                        "hifispeaker", "projector", "iphone", "desktopcomputer", "ipad"]
    static let palette = ["#187B70", "#4C6BB0", "#AB6041", "#865D97", "#B17B24", "#52616D", "#B94C71"]

    static func detected(_ entries: [DeviceServiceEntry]) -> HardwareProduct? {
        HardwareCatalog.shared.match(entries.compactMap { $0.observation.model })
    }

    static func appearance(for profile: DeviceProfile, entries: [DeviceServiceEntry]) -> DeviceAppearance {
        let index = Int(profile.id.uuid.0)
        let product = detected(entries)
        var result = profile.appearance ?? DeviceAppearance(icon: fallback(entries.map(\.observation)),
                                                             colorHex: palette[index % palette.count])
        if product == nil && result.hardware?.source == .automatic {
            result.icon = fallback(entries.map(\.observation))
        }
        let replacesOldTV = result.icon == "tv" && product?.brand == "Apple" &&
            (product?.category == .desktop || product?.category == .laptop || product?.category == .tablet || product?.category == .phone)
        return resolve(result, product: product, legacyDefault: profile.appearance == nil || replacesOldTV)
    }

    static func product(_ appearance: DeviceAppearance) -> HardwareProduct? {
        guard let choice = appearance.hardware, choice.source == .automatic || choice.source == .product else { return nil }
        return HardwareCatalog.shared.product(choice.productID)
    }

    static func resolve(_ saved: DeviceAppearance, product: HardwareProduct?, legacyDefault: Bool) -> DeviceAppearance {
        var result = saved
        // Old releases saved the inferred TV glyph when changing only the card tint.
        // A deliberate selection in the new editor always carries an explicit source.
        let choice = saved.hardware ?? HardwareChoice(source: saved.emoji == nil && legacyDefault ? .automatic : .symbol)
        let resolved = choice.resolved(with: product)
        result.hardware = resolved
        if let selected = HardwareCatalog.shared.product(resolved.productID), resolved.source != .symbol {
            result.icon = selected.icon
        }
        return result
    }

    static func fallback(_ observations: [DeviceObservation]) -> String {
        let models = observations.compactMap { $0.model?.lowercased() }
        if models.contains(where: { $0.hasPrefix("macmini") }) { return "macmini" }
        if models.contains(where: { $0.hasPrefix("macbook") }) { return "laptopcomputer" }
        if models.contains(where: { $0.hasPrefix("appletv") || $0.hasPrefix("tv") }) { return "tv" }
        return "network"
    }

    static func color(hex: String) -> Color {
        let value = rgbValue(hex: hex)
        return Color(.sRGB, red: Double(value >> 16 & 255) / 255,
                     green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }

    static func foreground(hex: String) -> Color {
        let rgb = rgbValue(hex: hex)
        func linear(_ byte: Int) -> Double {
            let value = Double(byte & 255) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(rgb >> 16) + 0.7152 * linear(rgb >> 8) + 0.0722 * linear(rgb)
        return luminance > 0.179 ? .black : .white
    }

    static func gradient(hex: String, surface: Surface, scheme: ColorScheme) -> LinearGradient {
        let strengths: (start: Double, end: Double) = switch (surface, scheme) {
        case (.card, .dark): (0.36, 0.18)
        case (.card, _): (0.24, 0.11)
        case (.panel, .dark): (0.28, 0.12)
        case (.panel, _): (0.19, 0.08)
        }
        let tint = color(hex: hex)
        return LinearGradient(
            colors: [tint.opacity(strengths.start), tint.opacity(strengths.end)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private static func rgbValue(hex: String) -> Int {
        Int(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x52616D
    }
}

struct DeviceCardEmblem: View {
    let appearance: DeviceAppearance
    let size: CGFloat

    var body: some View {
        DeviceIllustration(appearance: appearance)
            .frame(width: size * 1.24, height: size)
    }
}
