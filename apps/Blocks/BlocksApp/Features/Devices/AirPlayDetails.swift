import SwiftUI

@MainActor
struct AirPlayDetails: View {
    @ObservedObject var model: DeviceManagementModel
    @ObservedObject var monitor: AirPlayMonitor
    let entry: DeviceServiceEntry
    @State private var confirmDisplay: AirPlayDisplay?
    @State private var error: String?
    @State private var confirmInput: SocketObservation?

    private func text(_ key: String) -> String { L10n.string("devices.airplay." + key) }

    private func date(_ value: Date) -> String {
        value.formatted(Date.FormatStyle(date: .abbreviated, time: .standard, locale: L10n.languageDisplayLocale))
    }

    private func bind(_ display: AirPlayDisplay?) {
        do { try monitor.bind(display, to: entry); error = nil }
        catch { self.error = error.localizedDescription }
    }

    private func confirm(_ token: SocketObservation, content: IncomingDisplay.Content) {
        Task {
            await model.refreshInteractions()
            do { try model.confirmIncoming(token, for: entry, content: content); error = nil }
            catch { self.error = error.localizedDescription }
        }
    }

    var body: some View {
        let state = entry.airPlay
        let live = monitor.sessions[entry.id]
        let candidate = monitor.candidate(for: entry)
        if let incoming = model.incomingDisplay, incoming.matches(entry) {
            Label(LinkCopy.text(incoming.content == .screen ? "receive.screen" : "receive.window"), systemImage: "airplayvideo")
                .font(.headline)
            Text(LinkCopy.text("receive.policy")).font(.callout).foregroundStyle(.secondary)
            Button(LinkCopy.text("receive.forget")) { model.forgetIncoming() }
                .accessibilityIdentifier("devices.airplay.forgetIncoming")
            Divider()
        } else if let token = model.incomingCandidate, live == nil {
            Button(LinkCopy.text("receive.confirm")) { confirmInput = token }
                .confirmationDialog(LinkCopy.text("receive.ask"), isPresented: Binding(
                    get: { confirmInput != nil }, set: { if !$0 { confirmInput = nil } }
                ), presenting: confirmInput) { token in
                    Button(LinkCopy.text("receive.chooseScreen")) { confirm(token, content: .screen) }
                    Button(LinkCopy.text("receive.chooseWindow")) { confirm(token, content: .window) }
                } message: { _ in
                    Text(L10n.format("devices.links.receive.hint", entry.observation.name))
                }
        }
        if let live {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(text("mode")).font(.headline)
                    LabeledContent(text("since"), value: date(live.observedAt))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                AirPlayModePicker(monitor: monitor, entry: entry, live: live)
                    .id(live.id)
            }
            Divider()
        } else if model.incomingDisplay?.matches(entry) != true {
            let certain = monitor.displays != nil && state?.displayID != nil &&
                monitor.displays?.contains { $0.id == state?.displayID } == false && candidate == nil
            let key = certain ? "display.off" : state?.displayID == nil ? "display.start" : "display.uncertain"
            Label(LinkCopy.text(key), systemImage: "airplayvideo").font(.headline)
            if let last = state?.lastSeen { LabeledContent(text("last"), value: date(last)) }
        }
        if let candidate, candidate.id != state?.displayID {
            let profileName = model.profiles.first { $0.id == entry.deviceID }.map { model.displayName(for: $0) }
            Text(L10n.format("devices.airplay.pairTarget", candidate.name, profileName ?? entry.observation.name))
                .font(.callout).foregroundStyle(.secondary)
            Button(text("pair")) {
                if state?.displayID == nil && candidate.markedAirPlay {
                    bind(candidate)
                } else {
                    confirmDisplay = candidate
                }
            }
                .confirmationDialog(text("confirm"), isPresented: Binding(
                    get: { confirmDisplay != nil }, set: { if !$0 { confirmDisplay = nil } }
                ), presenting: confirmDisplay) { display in
                    Button(text("pair")) { bind(display) }
                } message: { display in
                    Text(L10n.format("devices.airplay.pairHint", display.name))
                }
        } else if state?.displayID == nil && model.incomingDisplay?.matches(entry) != true {
            Text(LinkCopy.text("display.help")).font(.callout).foregroundStyle(.secondary)
        }
        HStack {
            if monitor.pending == entry.id {
                if monitor.modePending != nil {
                    ProgressView(text("switching")).controlSize(.small)
                } else {
                    ProgressView().controlSize(.small)
                    Button(text("stop")) { monitor.cancelAction() }
                }
            } else if live != nil {
                Button(text("disconnect")) { monitor.perform(.disconnect, for: entry) }
                Button(text("reconnect")) { monitor.perform(.reconnect, for: entry) }
            } else if candidate == nil && model.incomingDisplay?.matches(entry) != true {
                Button(text("connect")) { monitor.perform(.connect, for: entry) }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("devices.airplay.connect")
            }
            if monitor.feedback[entry.id] == .permission, let url = PermissionAssistKind.accessibility.settingsURL {
                Link(text("allow"), destination: url)
            }
            Spacer(minLength: 0)
            if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                Link(text("displays"), destination: url)
            }
        }
        .disabled(monitor.pending != nil && monitor.pending != entry.id)
        if let result = monitor.feedback[entry.id] {
            Text(text("event." + result.rawValue)).font(.caption).foregroundStyle(.secondary)
        }
        if state?.displayID != nil && model.incomingDisplay?.matches(entry) != true {
            let allowed = state?.allowedNetwork
            let identified = AirPlayReceiver.unique(entry.observation, in: [entry.observation])
            Divider()
            Toggle(isOn: Binding(
                get: { allowed != nil },
                set: { value in
                    do { try monitor.setRestore(value, entry: entry); error = nil }
                    catch { self.error = error.localizedDescription }
                }
            )) {
                HStack { Text(text("wake")); Spacer(minLength: 0) }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(monitor.modePending != nil ||
                      (allowed == nil && (monitor.network == nil || live == nil || live?.mode == .unknown || !identified)))
            .accessibilityIdentifier("devices.airplay.restore")
            let hint = !identified ? "needsIdentity" : monitor.network == nil ? "unknownNetwork" :
                allowed != nil && monitor.network != allowed ? "away" :
                allowed == nil && (live == nil || live?.mode == .unknown) ? "wakeDisabled" : "policy"
            Text(text(hint)).font(.caption).foregroundStyle(.secondary)
        }
        if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
        if monitor.savingFailed { Text(text("storage")).foregroundStyle(.red) }
        if state?.displayID != nil {
            Button(text("unpair")) { bind(nil) }
                .disabled(monitor.modePending != nil)
                .buttonStyle(.link).font(.caption)
        }
    }
}

/// Selection follows the observed session, including changes made in System Settings.
private struct AirPlayModePicker: View {
    @ObservedObject var monitor: AirPlayMonitor
    let entry: DeviceServiceEntry?
    let live: AirPlaySession
    @State private var confirmation: AirPlayModeRequest?

    private func text(_ key: String) -> String { L10n.string("devices.airplay." + key) }

    var body: some View {
        let next: AirPlayMode = live.mode == .mirror ? .extended : .mirror
        let request = monitor.modeRequest(for: entry, destination: next)
        if request != nil || monitor.modePending?.sessionID == live.id {
            Picker(text("mode"), selection: Binding(
                get: { live.mode },
                set: { value in
                    guard let request, request.destination == value else { return }
                    if monitor.needsMirrorConfirmation(request) {
                        confirmation = request
                    } else {
                        monitor.perform(.changeMode(request), for: entry)
                    }
                }
            )) {
                Text(text("mirror")).tag(AirPlayMode.mirror)
                Text(text("extended")).tag(AirPlayMode.extended)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(monitor.pending != nil)
            .accessibilityLabel(text("mode"))
            .accessibilityIdentifier("devices.airplay.mode")
            .confirmationDialog(
                L10n.format("devices.airplay.mirrorTitle", confirmation?.name ?? request?.name ?? ""),
                isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
                titleVisibility: .visible, presenting: confirmation
            ) { approved in
                Button(text("startMirror")) { monitor.approveMirror(approved, entry: entry, remember: false) }
                Button(text("mirrorForSession")) { monitor.approveMirror(approved, entry: entry, remember: true) }
                Button(L10n.string("common.cancel"), role: .cancel) {}
            } message: { _ in
                Text(text("mirrorWarning"))
            }
        } else {
            VStack(alignment: .trailing, spacing: 4) {
                Text(text(live.mode.rawValue))
                if monitor.pending == nil {
                    Text(text("manualMode")).font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }
}

/// Current system display only. No records or permissions are added to a device.
struct CurrentAirPlayDisplay: View {
    @ObservedObject var monitor: AirPlayMonitor

    var body: some View {
        if let session = monitor.standaloneSession,
           let screen = monitor.standaloneDisplay(in: monitor.displays), screen.id == session.displayID {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Image(systemName: "airplayvideo").font(.title2).foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.string("devices.airplay.current")).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: screen.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                    if monitor.modePending?.sessionID == session.id {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel(L10n.string("devices.airplay.switching"))
                    }
                    AirPlayModePicker(monitor: monitor, entry: nil, live: session)
                        .id(session.id)
                }
                if let feedback = monitor.feedback[session.id] {
                    Text(L10n.string("devices.airplay.event." + feedback.rawValue))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .blocksSurface(.section)
            .accessibilityIdentifier("devices.airplay.current")
        }
    }
}
