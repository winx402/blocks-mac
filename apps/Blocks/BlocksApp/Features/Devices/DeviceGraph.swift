import SwiftUI

struct DeviceIllustration: View {
    let appearance: DeviceAppearance
    var body: some View {
        GeometryReader { box in
            let unit = min(box.size.width / 128, box.size.height / 88)
            let tint = DeviceCardStyle.color(hex: appearance.colorHex)
            ZStack {
                if let artwork = HardwareArtwork.image(for: appearance.hardware) {
                    Image(nsImage: artwork)
                        .resizable().interpolation(.high).scaledToFit()
                        .scaleEffect(appearance.hardware?.source == .image ? 1 : 1.20)
                } else if let emoji = appearance.emoji, !emoji.isEmpty {
                    Text(verbatim: emoji).font(.system(size: unit * 73))
                } else if ["macmini","desktopcomputer","laptopcomputer","tv","ipad","iphone","server.rack"].contains(appearance.icon) {
                    Canvas { context, size in
                        context.translateBy(x: (size.width - 128*unit)/2, y: (size.height - 88*unit)/2)
                        context.scaleBy(x: unit, y: unit)
                        draw(in: &context, tint: tint)
                    }
                } else {
                    Image(systemName: appearance.icon).resizable().scaledToFit()
                        .symbolRenderingMode(.hierarchical).foregroundStyle(tint.gradient)
                        .padding(unit * 9)
                }
            }.frame(width: box.size.width, height: box.size.height)
        }.accessibilityHidden(true)
    }

    private func draw(in context: inout GraphicsContext, tint: Color) {
        let dark = Color(red: 0.13, green: 0.15, blue: 0.2)
        let metal = GraphicsContext.Shading.linearGradient(
            Gradient(colors: [Color(white: 0.59), Color(white: 0.91), Color(white: 0.77), Color(white: 0.57)]),
            startPoint: CGPoint(x: 8, y: 38), endPoint: CGPoint(x: 120, y: 45))
        func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> Path {
            Path(roundedRect: CGRect(x: x,y: y,width: w,height: h), cornerRadius: r)
        }
        context.fill(Path(ellipseIn: CGRect(x: 17,y: 78,width: 94,height: 5)), with: .color(.black.opacity(0.11)))
        switch appearance.icon {
        case "macmini":
            var top = Path()
            top.move(to: CGPoint(x: 10, y: 52))
            top.addLine(to: CGPoint(x: 23, y: 21))
            top.addQuadCurve(to: CGPoint(x: 33,y: 15), control: CGPoint(x: 25,y: 15))
            top.addLine(to: CGPoint(x: 95,y: 15))
            top.addQuadCurve(to: CGPoint(x: 105,y: 21), control: CGPoint(x: 103,y: 15))
            top.addLine(to: CGPoint(x: 118,y: 52))
            top.closeSubpath()
            context.fill(top, with: .linearGradient(Gradient(colors: [Color(white: 0.94), Color(white: 0.72)]),
                                                  startPoint: CGPoint(x: 64,y: 15), endPoint: CGPoint(x: 64,y: 52)))
            context.fill(box(10,45,108,30,9), with: metal)
            context.stroke(box(10,45,108,30,9), with: .color(.gray.opacity(0.6)), lineWidth: 0.8)
            context.fill(box(36,57,10,4,2), with: .color(dark))
            context.fill(box(53,57,10,4,2), with: .color(dark))
            context.fill(box(80,56,6,6,3), with: .color(dark))
            context.fill(box(98,57,3,3,1.5), with: .color(.white))
            if let mark = context.resolveSymbolGraphic("square.2.layers.3d.fill", color: tint) {
                context.draw(mark, at: CGPoint(x: 64, y: 30))
            }
        case "server.rack":
            context.fill(box(24,9,80,68,9), with: metal)
            for offset: CGFloat in [0,18,36] {
                context.fill(box(33+offset,17,15,51,3), with: .color(dark))
                context.fill(box(36+offset,20,9,44,2), with: .color(.gray.opacity(0.48)))
                context.fill(box(94,24+offset/2,4,4,2), with: .color(tint))
            }
        default:
            let laptop = appearance.icon == "laptopcomputer"
            let phone = appearance.icon == "iphone"
            let mobile = phone || appearance.icon == "ipad"
            let w: CGFloat = mobile ? (phone ? 40 : 73) : laptop ? 104 : 114
            let h: CGFloat = mobile ? 80 : 64
            let x = 64 - w/2
            let y: CGFloat = mobile ? 3 : laptop ? 8 : 5
            if laptop {
                context.fill(box(2,70,124,8,4), with: metal)
                context.fill(box(53,71,22,3,1), with: .color(.gray))
            } else if !mobile {
                context.fill(box(54,64,20,14,2), with: metal)
                context.fill(box(40,76,48,4,2), with: metal)
            }
            let bezel = box(x,y,w,h,phone ? 8 : 5)
            context.fill(bezel, with: .color(dark))
            context.stroke(bezel, with: .color(.gray), lineWidth: 1)
            let screen = box(x+3,y+3,w-6,h-6,phone ? 6 : 3)
            context.fill(screen, with: .linearGradient(Gradient(colors: [.cyan, tint, .indigo]),
                startPoint: CGPoint(x: x,y: y), endPoint: CGPoint(x: x+w, y: y+h)))
            var glass = context
            glass.clip(to: screen)
            var wave = Path()
            wave.move(to: CGPoint(x: x,y: y+10))
            wave.addCurve(to: CGPoint(x: x+w,y: y+19), control1: CGPoint(x: x+w*0.33,y: y-14), control2: CGPoint(x: x+w*0.48,y: y+h*1.45))
            wave.addLine(to: CGPoint(x: x+w,y: y+h))
            wave.addLine(to: CGPoint(x: x,y: y+h))
            glass.fill(wave, with: .linearGradient(Gradient(colors: [tint,.indigo,.cyan]),
                startPoint: CGPoint(x: x,y: y), endPoint: CGPoint(x: x+w,y: y+h)))
            glass.fill(Path(ellipseIn: CGRect(x: x-20,y: y+h*0.68,width: w+18,height: h)), with: .color(.black.opacity(0.16)))
            if laptop || phone { context.fill(box(57,y+2,14,4,2), with: .color(dark)) }
        }
    }
}

private extension GraphicsContext {
    func resolveSymbolGraphic(_ symbol: String, color: Color) -> GraphicsContext.ResolvedText? {
        resolve(Text(Image(systemName: symbol)).font(.system(size: 13)).foregroundColor(color))
    }
}

struct DeviceGraph: View {
    let local: LocalDeviceIdentity
    let name: String
    let appearance: DeviceAppearance
    let lines: [ConnectionLine]
    @Binding var highlighted: LinkMethod?
    let endpoint: (Bool) -> Void
    let select: (LinkMethod) -> Void

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 2) {
                node(local.name, local.appearance, true)
                links.frame(maxWidth: .infinity)
                node(name, appearance, false)
            }
            .frame(height: max(139, CGFloat(lines.count) * 26 + 4))
            .padding(.horizontal, 8)
            HStack(spacing: 14) {
                if let line = lines.first(where: { $0.method == highlighted }) {
                    Text(line.method.name).fontWeight(.semibold)
                    Text(line.status)
                } else {
                    legend("solid", [])
                    legend("dashed", [5,3])
                    legend("dotted", [1,3])
                }
            }.font(.caption).foregroundStyle(.secondary).frame(height: 20)
        }
        .padding(.vertical, 10)
        .background {
            LinearGradient(colors: [DeviceCardStyle.color(hex: local.appearance.colorHex).opacity(0.14),
                                    Color.clear, DeviceCardStyle.color(hex: appearance.colorHex).opacity(0.13)],
                           startPoint: .leading, endPoint: .trailing)
                .clipShape(RoundedRectangle(cornerRadius: 16))
        }
        .blocksSurface(.section, cornerRadius: 16)
        .accessibilityElement(children: .contain)
    }

    private func legend(_ key: String, _ dash: [CGFloat]) -> some View {
        HStack(spacing: 5) {
            Path { p in p.move(to: .init(x: 0,y: 2)); p.addLine(to: .init(x: 18,y: 2)) }
                .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: dash)).frame(width: 18,height: 4)
            Text(GraphText.get(key))
        }
    }

    private func node(_ title: String, _ image: DeviceAppearance, _ mine: Bool) -> some View {
        Button { endpoint(mine) } label: {
            VStack(spacing: 3) {
                DeviceIllustration(appearance: image).frame(width: 110, height: 79)
                Text(title).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                let product = DeviceCardStyle.product(image)
                Text(product?.family ?? (mine ? LinkCopy.text("local") : GraphText.get("peer")))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help(product?.displayName ?? title)
            }.frame(width: 134).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel([title, DeviceCardStyle.product(image)?.displayName, GraphText.get(mine ? "editLocal" : "editPeer")].compactMap { $0 }.joined(separator: " · "))
        .accessibilityIdentifier(mine ? "devices.graph.local" : "devices.graph.peer")
        .help(GraphText.get(mine ? "editLocal" : "editPeer"))
    }

    private var links: some View {
        GeometryReader { proxy in
            let layout = DeviceCurveLayout(count: lines.count, size: proxy.size)
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    for (i,line) in lines.enumerated() {
                        let active = line.phase == .connected
                        let selected = highlighted == line.method
                        let color = selected || line.phase != .unconfirmed ? line.method.color : .secondary
                        let dash: [CGFloat] = active ? [] : line.phase == .unconfirmed ? [1,4] : [6,5]
                        var layer = context
                        layer.opacity = highlighted != nil && !selected ? 0.25 : active ? 1 : 0.8
                        for right in [false,true] {
                            layer.stroke(layout.rail(i, right: right), with: .color(color),
                                         style: StrokeStyle(lineWidth: selected ? 3 : active ? 2.2 : 1.6, lineCap: .round, dash: dash))
                            if active && (line.direction == .bidirectional || (line.direction == .sending) == right) {
                                let p = layout.point(i, progress: 0.83, right: right)
                                let q = layout.point(i, progress: 0.77, right: right)
                                var arrow = Path()
                                arrow.move(to: CGPoint(x: -4,y: -3.4))
                                arrow.addLine(to: .zero)
                                arrow.addLine(to: CGPoint(x: -4,y: 3.4))
                                var transform = CGAffineTransform(translationX: q.x,y: q.y)
                                transform = transform.rotated(by: atan2(q.y-p.y,q.x-p.x))
                                layer.stroke(arrow.applying(transform), with: .color(color),
                                             style: StrokeStyle(lineWidth: 2,lineCap: .round,lineJoin: .round))
                            }
                        }
                    }
                    if !lines.isEmpty {
                        for x in [CGFloat(5),proxy.size.width-5] {
                            let height = layout.port(lines.count - 1) - layout.port(0) + 8
                            let bar = Path(roundedRect: CGRect(x: x-3,y: proxy.size.height/2-height/2,width: 6,height: height), cornerRadius: 3)
                            context.fill(bar, with: .color(.secondary.opacity(0.8)))
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { point in if let i = layout.hit(point) { select(lines[i].method) } }
                .accessibilityHidden(true)
                ForEach(Array(lines.enumerated()), id: \.element.id) { i, line in
                    let on = line.phase == .connected
                    let hot = highlighted == line.method
                    let size: CGFloat = lines.count > 4 ? 23 : 29
                    Button { select(line.method) } label: {
                        Image(systemName: line.method.presentation.0)
                            .font(.system(size: size * 0.52, weight: .medium))
                            .foregroundStyle(on ? Color.white : line.method.color)
                            .frame(width: size + 4, height: size)
                            .background(on ? line.method.color : line.method.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(line.method.color.opacity(on ? 0 : 0.52)))
                            .scaleEffect(hot ? 1.08 : 1)
                    }
                    .buttonStyle(.plain).accessibilityLabel(line.method.name + " · " + line.status)
                    .help(line.method.name + " · " + line.status)
                    .accessibilityIdentifier("devices.graph." + line.method.id)
                    .position(x: proxy.size.width/2,y:layout.center(i))
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let p): highlighted = layout.hit(p).map { lines[$0].method }
                case .ended: highlighted = nil
                }
            }
        }
    }
}

struct DeviceOverview: View {
    @ObservedObject var model: DeviceManagementModel
    let profile: DeviceProfile
    let local: LocalDeviceIdentity
    let appearance: DeviceAppearance
    let lines: [ConnectionLine]
    let onEdit: (Bool) -> Void
    let onOpen: (LinkMethod) -> Void
    let onAdd: () -> Void
    let history: () -> Void
    @State private var lineHover: LinkMethod?
    @State private var rowHover: LinkMethod?
    @FocusState private var focused: LinkMethod?

    private var highlight: LinkMethod? { lineHover ?? rowHover ?? focused }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { overview }
    }

    @ViewBuilder private var overview: some View {
        DeviceGraph(local: local, name: model.displayName(for: profile), appearance: appearance,
                    lines: lines, highlighted: Binding(get: { highlight }, set: { lineHover = $0 }),
                    endpoint: onEdit, select: onOpen)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.string("devices.profile.connections")).font(.headline).accessibilityAddTraits(.isHeader)
                Text(lines.count, format: .number).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(action: onAdd) {
                    Label(GraphText.get("add"), systemImage: "plus")
                }.buttonStyle(.link).accessibilityIdentifier("devices.graph.add")
            }
            if lines.isEmpty {
                Text(L10n.string("devices.profile.connections.empty")).foregroundStyle(.secondary)
                    .accessibilityIdentifier("devices.details.entries.empty")
            } else if lines.count > 4 {
                ScrollViewReader { proxy in
                    ScrollView { rows }
                        .frame(height: lines.count > 7 ? 152 : 203)
                        .onChange(of: lineHover) { _, method in
                            if let method { proxy.scrollTo("graph-row-" + method.id, anchor: .center) }
                        }
                }.blocksSurface(.section)
            } else {
                rows.blocksSurface(.section)
            }
        }
        HStack {
            Button(action: history) {
                Label(L10n.string("devices.airplay.history"), systemImage: "clock.arrow.circlepath")
            }.buttonStyle(.link).accessibilityIdentifier("devices.details.history")
            Spacer()
            if lines.count > 4 {
                Text(GraphText.get("scroll")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(lines) { line in
                if line.id != lines.first?.id { Divider().padding(.leading,54) }
                FeatureRow(icon: line.method.presentation.0, tint: line.method.color, title: line.method.name,
                           value: line.status, active: line.phase == .connected) { onOpen(line.method) }
                    .background(line.method.color.opacity(highlight == line.method ? 0.13 : 0))
                    .onHover { over in
                        if over { rowHover = line.method } else if rowHover == line.method { rowHover = nil }
                    }
                    .focused($focused, equals: line.method)
                    .accessibilityIdentifier("devices.method." + line.id.rawValue)
                    .id("graph-row-" + line.id.rawValue)
            }
        }
    }
}

struct DeviceMethodCatalog: View {
    let configured: [LinkMethod]
    let suggestions: [LinkMethod]
    let onSelect: (LinkMethod) -> Void

    var body: some View {
        ForEach(["collaboration","media","remote","files","management"], id: \.self) { group in
            let choices = LinkMethod.allCases.filter { $0.group == group && !suggestions.contains($0) }
            if !choices.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(GraphText.get(group)).font(.headline).foregroundStyle(.secondary)
                    VStack(spacing: 0) {
                        ForEach(choices) { method in
                            if method != choices.first { Divider().padding(.leading,54) }
                            FeatureRow(icon: method.presentation.0, tint: method.color,
                                       title: method.name, value: GraphText.get(configured.contains(method) ? "manage" : "addSingle"),
                                       detail: GraphText.get("about." + method.id)) { onSelect(method) }
                                .accessibilityIdentifier("devices.catalog." + method.id)
                        }
                    }.blocksSurface(.section)
                }
            }
        }
    }
}
