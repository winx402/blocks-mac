import SwiftUI

struct DeviceProfileBanner: View {
    let name: String
    let appearance: DeviceAppearance

    var body: some View {
        HStack(spacing: 16) {
            DeviceCardEmblem(appearance: appearance, size: 64)

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.string("devices.profile.mine"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(name)
                    .font(.title2.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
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
    let onSave: (DeviceAppearance) throws -> Void

    @State private var icon: String
    @State private var emoji: String
    @State private var colorHex: String
    @State private var errorMessage: String?

    init(
        name: String,
        appearance: DeviceAppearance,
        canSave: Bool,
        onCancel: @escaping () -> Void,
        onSave: @escaping (DeviceAppearance) throws -> Void
    ) {
        self.name = name
        self.canSave = canSave
        self.onCancel = onCancel
        self.onSave = onSave
        _icon = State(initialValue: appearance.icon)
        _emoji = State(initialValue: appearance.emoji ?? "")
        _colorHex = State(initialValue: appearance.colorHex)
    }

    private var trimmedEmoji: String { emoji.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasValidEmoji: Bool { DeviceAppearance.isValidCustomGlyph(emoji) }
    private var appearance: DeviceAppearance {
        DeviceAppearance(
            icon: icon,
            colorHex: colorHex,
            emoji: hasValidEmoji && !trimmedEmoji.isEmpty ? trimmedEmoji : nil
        )
    }

    var body: some View {
        DeviceProfilePage(
            title: L10n.string("devices.profile.appearance.edit"),
            colorHex: colorHex,
            navigation: .back(onCancel)
        ) {
            EmptyView()
        } content: {
            DeviceProfileBanner(name: name, appearance: appearance)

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
                        text: $emoji,
                        prompt: Text(L10n.string("devices.profile.appearance.emojiPrompt"))
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 136)
                    .accessibilityIdentifier("devices.appearance.emoji")
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.string("devices.profile.appearance.color"))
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
                .disabled(!canSave || !hasValidEmoji)
                .accessibilityIdentifier("devices.appearance.save")
        }
        .onChange(of: emoji) { _, _ in errorMessage = nil }
    }

    private func iconButton(_ glyph: String) -> some View {
        let isSelected = trimmedEmoji.isEmpty && icon == glyph
        let label = L10n.string("devices.profile.appearance.glyph.\(glyph)")
        return Button {
            icon = glyph
            emoji = ""
            errorMessage = nil
        } label: {
            Image(systemName: glyph)
                .font(.system(size: 17, weight: .medium))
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
            try onSave(appearance)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
