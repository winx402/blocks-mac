import Foundation
import UniformTypeIdentifiers

enum HardwareCategory: String, Codable, CaseIterable, Sendable {
    case desktop, laptop, phone, tablet, watch, speaker, headphones, tv, monitor, router, nas, server
    var icon: String {
        switch self {
        case .desktop, .monitor: "desktopcomputer"
        case .laptop: "laptopcomputer"
        case .phone: "iphone"
        case .tablet: "ipad"
        case .watch: "applewatch"
        case .speaker: "hifispeaker"
        case .headphones: "headphones"
        case .tv: "tv"
        case .router: "wifi"
        case .nas, .server: "server.rack"
        }
    }
}

struct HardwareProduct: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let brand: String
    let family: String
    let name: String
    let category: HardwareCategory

    var displayName: String {
        brand == "Apple" || name.hasPrefix(brand) ? name : brand + " " + name
    }

    var icon: String {
        if ["Mac mini", "Mac Studio"].contains(family) { return "macmini" }
        return category.icon
    }

    var year: String? {
        guard let range = name.range(of: #"(?<!\d)(19|20)\d{2}(?!\d)"#, options: .regularExpression) else { return nil }
        return String(name[range])
    }

    var searchHints: String {
        switch brand {
        case "Synology": "群晖 群暉"
        case "QNAP": "威联通 威聯通"
        case "UGREEN": "绿联 綠聯"
        case "Apple": "苹果 蘋果"
        case "Xiaomi": "小米"
        case "ASUS": "华硕 華碩"
        case "Raspberry Pi": "树莓派 樹莓派"
        case "Sony": "索尼"
        case "Samsung": "三星"
        case "Microsoft": "微软 微軟"
        case "Dell": "戴尔 戴爾"
        default: ""
        }
    }

    var shortName: String {
        guard brand == "Apple", category == .desktop || category == .laptop else { return displayName }
        var terms = [family]
        if let range = name.range(of: #"\d+(?:\.\d+)?(?=-inch)"#, options: .regularExpression) {
            terms.append(String(name[range]) + "″")
        }
        if let year { terms.append(year) }
        return terms.joined(separator: " · ")
    }
}

/// A product identifies a model, not a physical device or an authorized connection.
struct HardwareCatalog: Sendable {
    struct Manifest: Decodable {
        let version: Int
        let products: [HardwareProduct]
        let systemIdentifiers: [String]
    }
    static let localModel: String = {
        var count = 0
        guard sysctlbyname("hw.model", nil, &count, nil, 0) == 0, count > 1 else { return "" }
        var bytes = [CChar](repeating: 0, count: count)
        guard sysctlbyname("hw.model", &bytes, &count, nil, 0) == 0 else { return "" }
        return String(cString: bytes)
    }()

    static let shared: Self = {
        guard let url = Bundle.main.url(forResource: "HardwareProducts", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data), manifest.version == 1 else {
            return Self(products: [])
        }
        return Self(products: manifest.products, codes: manifest.systemIdentifiers)
    }()

    private let exact: [String: HardwareProduct]
    private let aliases: [String: HardwareProduct]
    private let codes: [String]

    init(products: [HardwareProduct], codes: [String] = []) {
        self.codes = codes
        exact = Dictionary(products.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let keys = products.flatMap { product in
            [product.name, product.displayName, product.family + " " + product.name,
             product.brand + " " + product.family + " " + product.name].map { ($0.lowercased(), product) }
        }
        aliases = Dictionary(grouping: keys, by: \.0).compactMapValues { values in
            let hits = Set(values.map(\.1))
            return hits.count == 1 ? hits.first : nil
        }
    }

    // Resolve localized mobile-device names only when browsing the library.
    static let available: [HardwareProduct] = {
        let db = shared
        return (Array(db.exact.values) + db.codes.compactMap(systemProduct)).sorted {
            if $0.brand != $1.brand { return $0.brand == "Apple" || ($1.brand != "Apple" && $0.brand < $1.brand) }
            if $0.family != $1.family { return $0.family < $1.family }
            if $0.year != $1.year { return ($0.year ?? "") > ($1.year ?? "") }
            return $0.id.localizedStandardCompare($1.id) == .orderedDescending
        }
    }()

    static func type(for model: String) -> UTType? {
        guard let type = UTType(tag: model, tagClass: UTTagClass(rawValue: "com.apple.device-model-code"),
                                conformingTo: nil), type.isDeclared, !type.isDynamic,
              type.identifier.hasPrefix("com.apple.") else { return nil }
        return type
    }

    private static func systemProduct(_ id: String) -> HardwareProduct? {
        guard id.range(of: #"^[A-Za-z]+\d{1,3},\d{1,3}$"#, options: .regularExpression) != nil,
              let name = type(for: id)?.localizedDescription else { return nil }
        let family: String
        let category: HardwareCategory
        switch id.lowercased() {
        case let s where s.hasPrefix("iphone"): (family, category) = ("iPhone", .phone)
        case let s where s.hasPrefix("ipad"): (family, category) = ("iPad", .tablet)
        case let s where s.hasPrefix("watch"): (family, category) = ("Apple Watch", .watch)
        case let s where s.hasPrefix("appletv"): (family, category) = ("Apple TV", .tv)
        case let s where s.hasPrefix("audioaccessory"): (family, category) = ("HomePod", .speaker)
        case let s where s.hasPrefix("airpods"): (family, category) = ("AirPods", .headphones)
        case let s where s.hasPrefix("mac") || s.hasPrefix("imac"):
            (family, category) = (name, name.lowercased().contains("book") ? .laptop : .desktop)
        default: return nil
        }
        return HardwareProduct(id: id, brand: "Apple", family: family, name: name, category: category)
    }

    func product(_ raw: String?) -> HardwareProduct? {
        guard let raw else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.count <= 128 else { return nil }
        let lower = key.lowercased()
        if let match = exact[lower] ?? aliases[lower] { return match }
        let canonical = codes.first { $0.caseInsensitiveCompare(key) == .orderedSame } ?? key
        return Self.systemProduct(canonical)
    }

    func match(_ reports: [String]) -> HardwareProduct? {
        let values = Set(reports.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let matches = Set(values.compactMap(product))
        guard matches.count == 1, let result = matches.first else { return nil }
        return values.allSatisfy { product($0) == result || $0 == result.family.lowercased() } ? result : nil
    }

    static func prioritize(_ products: [HardwareProduct], selectedID: String?) -> [HardwareProduct] {
        guard let match = products.first(where: { $0.id == selectedID }) else { return products }
        let family = products.filter { $0.brand == match.brand && $0.family == match.family && $0.id != match.id }
        let rest = products.filter { $0.brand != match.brand || $0.family != match.family }
        return [match] + family + rest
    }

    static func search(_ products: [HardwareProduct], query: String, brand: String?, family: String?,
                       category: HardwareCategory?) -> [HardwareProduct] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return products.filter { product in
            guard brand == nil || brand == product.brand,
                  category == nil || category == product.category,
                  family == nil || family == product.family else { return false }
            if terms.isEmpty { return true }
            let values = [product.id, product.name, product.brand, product.family, product.searchHints,
                          product.category.rawValue].joined(separator: " ")
            return terms.allSatisfy { values.localizedCaseInsensitiveContains(String($0)) }
        }
    }
}

struct HardwareChoice: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable { case automatic, product, symbol, image }
    var source: Source
    var productID: String?
    var finish: Int?
    var png: Data?

    func resolved(with match: HardwareProduct?) -> Self {
        guard source == .automatic else { return self }
        return Self(source: .automatic, productID: match?.id, finish: productID == match?.id ? finish : nil)
    }
}
