import SwiftUI

enum HardwareText {
    static func label(_ key: String) -> String { L10n.string("devices.hardware." + key) }
}

struct HardwareThumbnail: View {
    let product: HardwareProduct
    let size: CGFloat
    var body: some View {
        let choice = HardwareChoice(source: .product, productID: product.id)
        DeviceIllustration(appearance: .init(icon: product.icon, colorHex: "#64748B", hardware: choice))
            .frame(width: size * 1.18, height: size)
    }
}

struct HardwareProductPicker: View {
    let selectedID: String?
    let color: Color
    let cancel: () -> Void
    let choose: (HardwareProduct) -> Void

    @State private var query = ""
    @State private var brand: String?
    @State private var family: String?
    @State private var category: HardwareCategory?
    @FocusState private var searching: Bool

    var body: some View {
        let products = HardwareCatalog.prioritize(HardwareCatalog.available, selectedID: selectedID)
        let brands = Set(products.map(\.brand)).sorted()
        let families = Set(products.filter { (brand == nil || brand == $0.brand) &&
            (category == nil || category == $0.category) }.map(\.family)).sorted()
        let results = HardwareCatalog.search(products, query: query, brand: brand, family: family, category: category)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: cancel) { Image(systemName: "chevron.backward").frame(width: 22, height: 22) }
                    .buttonStyle(.bordered).controlSize(.large).accessibilityLabel(L10n.string("common.back"))
                    .accessibilityIdentifier("hardware.back")
                Text(HardwareText.label("catalog")).font(.title2.weight(.semibold))
                Spacer()
                Text(results.count, format: .number).foregroundStyle(.secondary)
                    .monospacedDigit().accessibilityIdentifier("hardware.results")
            }.padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            VStack(spacing: 12) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(HardwareText.label("search"), text: $query)
                        .textFieldStyle(.plain).focused($searching)
                        .accessibilityIdentifier("hardware.search")
                    if !query.isEmpty {
                        Button { query = ""; searching = true } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel(HardwareText.label("clear"))
                    }
                }.padding(9).blocksSurface(.section)
                HStack {
                    Picker(HardwareText.label("brand"), selection: $brand) {
                        Text(HardwareText.label("brands")).tag(String?.none)
                        ForEach(brands, id: \.self) { Text(verbatim: $0).tag(Optional($0)) }
                    }.accessibilityIdentifier("hardware.brand")
                    Picker(HardwareText.label("category"), selection: $category) {
                        Text(HardwareText.label("categories")).tag(HardwareCategory?.none)
                        ForEach(HardwareCategory.allCases, id: \.self) { item in
                            Text(HardwareText.label(item.rawValue)).tag(Optional(item))
                        }
                    }.accessibilityIdentifier("hardware.category")
                    Picker(HardwareText.label("family"), selection: $family) {
                        Text(HardwareText.label("families")).tag(String?.none)
                        ForEach(families, id: \.self) { Text(verbatim: $0).tag(Optional($0)) }
                    }.accessibilityIdentifier("hardware.family")
                    Button(HardwareText.label("reset")) { query = ""; family = nil; brand = nil; category = nil }
                        .disabled(query.isEmpty && brand == nil && family == nil && category == nil)
                }.labelsHidden()
                .onChange(of: brand) { _, _ in family = nil }
                .onChange(of: category) { _, _ in family = nil }
            }.padding(.horizontal, 20).padding(.vertical, 14)
            if results.isEmpty {
                ContentUnavailableView(HardwareText.label("empty"), systemImage: "magnifyingglass")
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 163),spacing: 12)],spacing: 12) {
                        ForEach(results) { product in card(product) }
                    }.padding(.horizontal,20).padding(.bottom,18)
                }.id(results.first?.id)
            }
        }
        .background(color.opacity(0.05)).blocksBackground(.content)
        .task { searching = true }
    }

    private func card(_ product: HardwareProduct) -> some View {
        let selected = product.id == selectedID
        let systemImage = product.brand == "Apple" && HardwareCatalog.type(for: product.id) != nil
        return Button { choose(product) } label: {
            VStack(spacing: 4) {
                HardwareThumbnail(product: product, size: 75)
                Text(verbatim: product.displayName).font(.callout.weight(.medium))
                    .multilineTextAlignment(.center).lineLimit(2,reservesSpace: true)
                Text(verbatim: systemImage ? product.id : HardwareText.label("illustration"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity).padding(10)
            .blocksSurface(.section, cornerRadius: 13)
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(selected ? Color.accentColor : .clear, lineWidth: 2))
            .overlay(alignment: .topTrailing) {
                if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint).padding(7) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(product.displayName + " · " + product.id)
        .accessibilityLabel(product.displayName + " · " + product.id)
        .accessibilityIdentifier("hardware.product." + product.id)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
