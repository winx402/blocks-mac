import Foundation

/// One sleep cycle creates at most one ticket, held only in memory.
/// A screen removal alone cannot distinguish a deliberate system disconnect.
struct AirPlayRecovery: Equatable {
    let entryID: UUID
    let owner: UUID
    let displayID: UUID
    let mode: AirPlayMode
    let network: String
    let receiver: DeviceObservation

    init?(entry: DeviceServiceEntry, session: AirPlaySession, network: String?, suppressed: Bool) {
        guard !suppressed, let network, !network.isEmpty, entry.airPlay?.allowedNetwork == network,
              session.displayID == entry.airPlay?.displayID,
              DeviceLinkActivity.sending(entry.id, session.mode).recovery == .wakeCandidate(entry.id),
              AirPlayReceiver.unique(entry.observation, in: [entry.observation]) else { return nil }
        self.entryID = entry.id
        self.owner = entry.deviceID
        self.displayID = session.displayID
        self.mode = session.mode
        self.network = network
        self.receiver = entry.observation
    }

    func allows(_ entry: DeviceServiceEntry, network: String?, displays: [AirPlayDisplay]?) -> Bool {
        guard entry.id == entryID, entry.deviceID == owner, entry.observation == receiver,
              entry.airPlay?.allowedNetwork == self.network, entry.airPlay?.displayID == displayID,
              network == self.network, let displays else { return false }
        return !displays.contains {
            $0.id == displayID || $0.markedAirPlay || ($0.markedSidecar && $0.active) ||
            AirPlayDisplay.normalized($0.name) == AirPlayDisplay.normalized(receiver.name)
        }
    }
}
