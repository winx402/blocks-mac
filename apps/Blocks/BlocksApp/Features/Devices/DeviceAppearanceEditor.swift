import SwiftUI
import UniformTypeIdentifiers

struct DeviceProfileBanner: View {
    let name: String
    let appearance: DeviceAppearance

    var body: some View {
        HStack(spacing: 16) {
            DeviceCardEmblem(appearance: appearance, size: 64)
            Text(name)
                .font(.title2.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .blocksSurface(.section, cornerRadius: BlocksVisualTokens.CornerRadius.large)
        .accessibilityElement(children: .combine)
    }
}

struct DeviceAppearanceEditor: View {
    let name: String
    let canSave: Bool
    let onCancel: () -> Void
    let onSave: (DeviceAppearance, String) throws -> Void
    let isLocal: Bool
    private let original: DeviceAppearance
    let fallbackIcon: String
    let detected: HardwareProduct?
    @Binding var pickingProduct: Bool
    @State private var selection: HardwareChoice
    @State private var importing = false
    @State private var readingImage = false
    @State private var choosingIcon = false
    @State private var displayName: String

    @State private var icon: String
    @State private var emoji: String
    @State private var colorHex: String
    @State private var errorMessage: String?

    init(
        name: String,
        appearance: DeviceAppearance,
        canSave: Bool,
        onCancel: @escaping () -> Void,
        isLocal: Bool = false,
        fallbackIcon: String = "desktopcomputer",
        detected: HardwareProduct?,
        pickingProduct: Binding<Bool>,
        onSave: @escaping (DeviceAppearance, String) throws -> Void
    ) {
        self.name = name
        self.isLocal = isLocal
        original = appearance
        self.fallbackIcon = fallbackIcon
        self.detected = detected
        _pickingProduct = pickingProduct
        let initial = appearance.hardware ?? HardwareChoice(source: .symbol)
        _selection = State(initialValue: initial)
        _choosingIcon = State(initialValue: initial.source == .symbol)
        _displayName = State(initialValue: name)
        self.canSave = canSave
        self.onCancel = onCancel
        self.onSave = onSave
        _icon = State(initialValue: appearance.icon)
        _emoji = State(initialValue: appearance.emoji ?? "")
        _colorHex = State(initialValue: appearance.colorHex)
    }

    private var trimmedEmoji: String { emoji.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasValidEmoji: Bool { DeviceAppearance.isValidCustomGlyph(emoji) }
    private var resolved: HardwareChoice { selection.resolved(with: detected) }
    private var selectedProduct: HardwareProduct? { HardwareCatalog.shared.product(resolved.productID) }
    private var appearance: DeviceAppearance {
        DeviceAppearance(
            icon: selectedProduct?.icon ?? (selection.source == .automatic ? fallbackIcon : icon), colorHex: colorHex,
            emoji: selection.source == .symbol && hasValidEmoji && !trimmedEmoji.isEmpty ? trimmedEmoji : nil,
            hardware: resolved
        )
    }

    var body: some View {
        content.protectsSheetWork(
            readingImage || displayName != name || colorHex != original.colorHex ||
            selection != (original.hardware ?? HardwareChoice(source: .symbol)) ||
            (selection.source == .symbol && (icon != original.icon || emoji != (original.emoji ?? "")))
        )
    }

    @ViewBuilder private var content: some View {
        if pickingProduct {
            HardwareProductPicker(selectedID: selectedProduct?.id, color: DeviceCardStyle.color(hex: colorHex),
                                  cancel: { pickingProduct = false }) { product in
                choose(.init(source: .product, productID: product.id))
                pickingProduct = false
            }
        } else {
            editor
        }
    }

    private func choose(_ choice: HardwareChoice) {
        selection = choice
        choosingIcon = choice.source == .symbol
        emoji = ""
        errorMessage = nil
    }

    private var editor: some View {
        DeviceProfilePage(
            title: GraphText.get(isLocal ? "editLocal" : "editPeer"),
            colorHex: colorHex,
            navigation: .back(onCancel)
        ) {
            EmptyView()
        } content: {
            HStack(spacing: 20) {
                DeviceIllustration(appearance: appearance).frame(width: 121, height: 94)
                VStack(alignment: .leading, spacing: 5) {
                    Text(displayName).font(.title2.weight(.semibold)).lineLimit(1)
                    if let product = selectedProduct {
                        Text(verbatim: product.displayName).font(.callout).lineLimit(2)
                        let exactImage = product.brand == "Apple" && HardwareCatalog.type(for: product.id) != nil
                        Text(verbatim: exactImage ? product.id : HardwareText.label("illustration"))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(HardwareText.label(selection.source == .image ? "image" :
                            selection.source == .automatic ? "unmatched" : "custom"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }.padding(13).blocksSurface(.section, cornerRadius: 14)
            productControls
            if isLocal {
                TextField(GraphText.get("localName"), text: $displayName)
                    .textFieldStyle(.roundedBorder).accessibilityIdentifier("devices.local.name")
                Text(GraphText.get("localHint")).font(.caption).foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button { importing = true } label: { Label(HardwareText.label("image"), systemImage: "photo") }
                    .disabled(readingImage).accessibilityIdentifier("hardware.import")
                Button { choosingIcon.toggle() } label: {
                    Label(HardwareText.label("custom"), systemImage: "square.grid.3x3")
                }.accessibilityIdentifier("hardware.icons")
                if readingImage { ProgressView().controlSize(.small) }
            }
            if choosingIcon {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.string("devices.profile.appearance.icon"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 40, maximum: 46), spacing: 8)], spacing: 8) {
                        ForEach(DeviceCardStyle.icons, id: \.self) { glyph in
                            iconButton(glyph)
                        }
                    }

                    HStack(spacing: 8) {
                        Text(L10n.string("devices.profile.appearance.customIcon"))
                        TextField(
                            L10n.string("devices.profile.appearance.customIcon"),
                            text: Binding(get: { emoji }, set: {
                                emoji = $0
                                selection = .init(source: .symbol)
                            }),
                            prompt: Text(L10n.string("devices.profile.appearance.emojiPrompt"))
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 136)
                        .accessibilityIdentifier("devices.appearance.emoji")
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(HardwareText.label("cardColor"))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)

                HStack(spacing: 9) {
                    ForEach(DeviceCardStyle.palette, id: \.self) { hex in
                        colorButton(hex)
                    }
                    ColorPicker(
                        L10n.string("devices.profile.appearance.customColor"),
                        selection: customColor,
                        supportsOpacity: false
                    )
                    .fixedSize()
                    .accessibilityIdentifier("devices.appearance.customColor")
                }
            }

            if !hasValidEmoji {
                SettingsInlineFeedback(
                    kind: .error,
                    title: L10n.string("devices.profile.appearance.customIcon"),
                    detail: L10n.string("devices.profile.appearance.invalidEmoji")
                )
            } else if let errorMessage {
                SettingsInlineFeedback(kind: .error, title: L10n.string("devices.saveFailed"), detail: errorMessage)
            }
        } actions: {
            Button(L10n.string("common.cancel"), action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button(L10n.string("devices.profile.appearance.save"), action: save)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(readingImage || !canSave || !hasValidEmoji || displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("devices.appearance.save")
        }
        .onChange(of: emoji) { _, _ in errorMessage = nil }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.png,.jpeg,.heic,.tiff,.webP]) { result in
            guard case .success(let url) = result else { return }
            readingImage = true
            Task {
                let data = await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return HardwareImageImport.thumbnail(from: url)
                }.value
                readingImage = false
                if let data { choose(.init(source: .image, png: data)) }
                else { errorMessage = HardwareText.label("invalid") }
            }
        }
    }

    private var productControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(HardwareText.label("model")).fontWeight(.medium)
                Spacer()
                if selection.source == .automatic {
                    Text(HardwareText.label("auto")).font(.caption).foregroundStyle(.secondary)
                } else {
                    Button(HardwareText.label("restore")) {
                        choose(.init(source: .automatic, productID: detected?.id))
                    }.buttonStyle(.link).accessibilityIdentifier("hardware.auto")
                }
                Button(HardwareText.label("browse")) { pickingProduct = true }
                    .accessibilityIdentifier("hardware.pick")
            }
            if let product = selectedProduct {
                let finishes = HardwareArtwork.finishes(for: product)
                if !finishes.isEmpty {
                    Divider()
                    HStack {
                        Text(HardwareText.label("finish"))
                        Spacer()
                        Picker(HardwareText.label("finish"), selection: $selection.finish) {
                            Text(HardwareText.label("standard")).tag(Int?.none)
                            ForEach(finishes, id: \.code) { finish in
                                Text(HardwareText.label(finish.key)).tag(Optional(finish.code))
                            }
                        }.labelsHidden().fixedSize().accessibilityIdentifier("hardware.finish")
                    }
                }
            }
        }.padding(14).blocksSurface(.section)
    }

    private func iconButton(_ glyph: String) -> some View {
        let isSelected = selection.source == .symbol && trimmedEmoji.isEmpty && icon == glyph
        let label = L10n.string("devices.profile.appearance.glyph.\(glyph)")
        return Button {
            icon = glyph
            choose(.init(source: .symbol))
            errorMessage = nil
        } label: {
            DeviceIllustration(appearance: .init(icon: glyph, colorHex: colorHex))
                .frame(width: 36, height: 32)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(
                    isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: BlocksVisualTokens.CornerRadius.control)
                )
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: BlocksVisualTokens.CornerRadius.control)
                            .strokeBorder(Color.accentColor, lineWidth: 1.5)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func colorButton(_ hex: String) -> some View {
        let isSelected = colorHex.caseInsensitiveCompare(hex) == .orderedSame
        let label = L10n.string("devices.profile.appearance.swatch.\(hex.dropFirst())")
        return Button {
            colorHex = hex
            errorMessage = nil
        } label: {
            Circle()
                .fill(DeviceCardStyle.color(hex: hex))
                .frame(width: 23, height: 23)
                .frame(width: 28, height: 28)
                .overlay {
                    Circle()
                        .strokeBorder(isSelected ? Color.primary : Color.primary.opacity(0.12), lineWidth: 1.5)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var customColor: Binding<Color> {
        Binding {
            DeviceCardStyle.color(hex: colorHex)
        } set: { value in
            guard let color = NSColor(value).usingColorSpace(.sRGB) else { return }
            let components = [color.redComponent, color.greenComponent, color.blueComponent]
            let channels = components.map { Int((min(1, max(0, $0)) * 255).rounded()) }
            colorHex = String(format: "#%02X%02X%02X", channels[0], channels[1], channels[2])
            errorMessage = nil
        }
    }

    private func save() {
        do {
            try onSave(appearance, displayName.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
