import CoreBluetooth

/// Just-in-time BLE link to the Z407: disconnected by default, connects on the first
/// command, and releases the speaker after `idleRelease` seconds without commands so
/// another client (the speaker accepts only one) can take it.
@MainActor
final class Z407Link: NSObject {
    enum State: Equatable {
        case bluetoothUnavailable
        case idle
        case connecting
        case ready
        /// Last attempt timed out or was refused: speaker asleep, powered off, or held by another client.
        case unreachable
    }

    /// A queued command. A volume/bass step normally waits until every earlier step is
    /// acknowledged; a `timed` one waits only `stepInterval`. Timed suits a sweep to the floor,
    /// where extra steps do nothing, so a margin covers any the speaker drops.
    struct Write {
        let command: Z407.Command
        var timed = false
    }

    var onStateChange: ((State) -> Void)?
    /// Called when the speaker acknowledges a volume/bass step: the point at which it counts.
    var onStepConfirmed: ((Z407.Command) -> Void)?
    /// Called for a step that was written but never acknowledged (timed out, or the link closed
    /// first): the speaker may or may not have applied it.
    var onStepUnconfirmed: ((Z407.Command) -> Void)?
    /// Called when the speaker stopped advertising for longer than `advertisingGapLimit` while this
    /// app had released it: another remote (the dial, another computer) held it, or it was off.
    /// Either may have changed its levels.
    var onAdvertisingGap: (() -> Void)?
    /// Commands to write at the start of each session, ahead of queued presses.
    var sessionPrologue: (() -> [Write])?
    /// Speaker notifications other than the initiate handshake step.
    var onResponse: ((Data) -> Void)?
    private(set) var state: State = .bluetoothUnavailable {
        didSet {
            guard state != oldValue else { return }
            Diagnostics.record("Link state: \(state)")
            onStateChange?(state)
        }
    }

    /// Commands accepted by `send` whose effect isn't confirmed yet: steps awaiting their
    /// acknowledgement, then those not yet written.
    var pendingCommands: [Z407.Command] { inFlight + (queued + outbox).map(\.command) }

    private let idleRelease: TimeInterval = 5
    private let acquireTimeout: TimeInterval = 6
    /// The speaker acknowledges every step however fast they arrive, but doesn't apply steps that
    /// reach it back to back (audible glitches, level drift). A timer alone can't prevent that: link
    /// stalls of up to ~0.3 s deliver several timed writes together. So a step also waits for the
    /// earlier steps' acknowledgements (unless `timed`), and at least this long after the previous
    /// step was written. Override with
    /// `defaults write io.github.jtsorlinis.z407-volume StepIntervalMs -int N`.
    private var stepInterval: TimeInterval {
        Double(UserDefaults.standard.object(forKey: "StepIntervalMs") as? Int ?? 40) / 1000
    }
    /// Acknowledgements have taken at most ~0.6 s; with no acknowledgement for this long, the
    /// steps in flight are written off as unconfirmed, and the next ones go ahead.
    private let ackTimeout: TimeInterval = 1.5
    /// The speaker advertises only while no remote holds it. Another instance of this app holds it
    /// for about 6 s at least, the dial for minutes. Advertisements also go unseen at the edge of
    /// range: gaps of up to 5.4 s were seen at -98 dBm with no other remote. Override with
    /// `defaults write io.github.jtsorlinis.z407-volume AdvertisingGapSeconds -float N`.
    private var advertisingGapLimit: TimeInterval {
        let seconds = UserDefaults.standard.double(forKey: "AdvertisingGapSeconds")
        return seconds > 0 ? seconds : 5
    }
    /// Fits a full volume re-sync issued while disconnected.
    private let maxQueued = 128
    private let peripheralIDKey = "Z407PeripheralIdentifier"

    private var central: CBCentralManager!
    /// Connection attempt or live link owned by the current session.
    private var peripheral: CBPeripheral?
    /// Previous link we asked CoreBluetooth to drop; redialling waits for its disconnect callback
    /// so a stale callback can't tear down the new session.
    private var releasing: CBPeripheral?
    private var commandCharacteristic: CBCharacteristic?
    private var writeType: CBCharacteristicWriteType = .withoutResponse
    /// The speaker answers `84 05` with a challenge; the first one is already answered by the
    /// pipelined `84 00`, later ones are keep-alives that need a fresh `84 00`.
    private var challengeAnswered = false
    /// User commands issued before the handshake reply.
    private var queued: [Write] = []
    /// Commands waiting for their write slot.
    private var outbox: [Write] = []
    /// Steps written and not yet acknowledged, oldest first.
    private var inFlight: [Z407.Command] = []
    /// While released: when the speaker last advertised (or watching began). Nil while not watching.
    private var lastAdvertisement: Date?
    private var idleTimer: Timer?
    private var acquireTimer: Timer?
    private var stepTimer: Timer?
    private var ackTimer: Timer?

    override init() {
        super.init()
        central = CBCentralManager(
            delegate: self, queue: nil,
            options: [CBCentralManagerOptionShowPowerAlertKey: false])
        PowerSource.observe { [weak self] in self?.powerSourceChanged() }
    }

    func send(_ command: Z407.Command) {
        switch state {
        case .bluetoothUnavailable:
            Diagnostics.record("Dropped \(command): Bluetooth unavailable")
        case .ready:
            enqueueWrite(command)
        case .connecting:
            enqueue(command)
        case .idle, .unreachable:
            enqueue(command)
            acquire()
        }
    }

    /// Starts a session with nothing queued (so `sessionPrologue` runs), unless one is open.
    func open() {
        guard state == .idle || state == .unreachable else { return }
        acquire()
    }

    /// Drops the link now instead of waiting for the idle timer (sleep, quit).
    func release() {
        guard state == .connecting || state == .ready else { return }
        Diagnostics.record("Releasing speaker")
        teardown(to: .idle)
    }

    // MARK: - Session lifecycle

    private func enqueue(_ command: Z407.Command) {
        guard queued.count < maxQueued else { return }
        queued.append(Write(command: command))
    }

    private func acquire() {
        if let last = lastAdvertisement {
            // Stop the watch's scan: while a released link's disconnect is pending, an
            // advertisement must not start a connection (`dial()` scans once it's safe).
            lastAdvertisement = nil
            central.stopScan()
            let gap = Date().timeIntervalSince(last)
            if gap > advertisingGapLimit {
                Diagnostics.record(String(format: "No advertisement for %.1f s: another remote has or had the speaker, or it was off", gap))
                onAdvertisingGap?()
            }
        }
        state = .connecting
        acquireTimer = commonModeTimer(acquireTimeout) { $0.acquireTimedOut() }
        if releasing == nil { dial() }
    }

    /// Connects straight to the remembered speaker (fast path, no advertisement needed to start)
    /// while also scanning, in case the remembered identifier is stale.
    private func dial() {
        if let id = UserDefaults.standard.string(forKey: peripheralIDKey).flatMap(UUID.init(uuidString:)),
           let known = central.retrievePeripherals(withIdentifiers: [id]).first {
            Diagnostics.record("Dialling remembered speaker \(id)")
            connect(known)
        }
        central.scanForPeripherals(withServices: [Z407.service])
    }

    private func connect(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        central.connect(p)
    }

    private func acquireTimedOut() {
        let phase = peripheral?.state == .connected ? "handshake did not complete" : "no speaker answered"
        Diagnostics.record("Timed out after \(acquireTimeout)s: \(phase) (asleep, or held by the dial remote / another computer?)")
        releasing = nil
        teardown(to: .unreachable)
    }

    /// The speaker accepts both handshake writes back to back without waiting for its challenge
    /// (measured with `--speed-probe`), saving a round trip per connect. User commands wait for
    /// the handshake reply so none land before the session is up.
    private func startSession() {
        challengeAnswered = true
        outbox = [Write(command: .handshakeInitiate), Write(command: .handshakeAcknowledge)]
        pump()
    }

    private func becomeReady() {
        acquireTimer?.invalidate()
        acquireTimer = nil
        state = .ready
        outbox += (sessionPrologue?() ?? []) + queued
        queued.removeAll()
        pump()
    }

    private func armIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = commonModeTimer(idleRelease) { $0.release() }
    }

    /// Timers must also fire while the status menu is open (event-tracking run loop mode).
    private func commonModeTimer(_ interval: TimeInterval, _ action: @escaping @MainActor (Z407Link) -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func teardown(to newState: State) {
        for timer in [idleTimer, acquireTimer, stepTimer, ackTimer] { timer?.invalidate() }
        idleTimer = nil
        acquireTimer = nil
        stepTimer = nil
        ackTimer = nil
        writeOffInFlight("Link closed")
        lastAdvertisement = nil
        if central.state == .poweredOn {
            central.stopScan()
            if let p = peripheral, p.state != .disconnected {
                if p.state == .connected { releasing = p }
                central.cancelPeripheralConnection(p)
            }
        }
        if !queued.isEmpty || !outbox.isEmpty {
            Diagnostics.record("Dropped \(queued.count + outbox.count) unsent command(s)")
        }
        peripheral = nil
        commandCharacteristic = nil
        challengeAnswered = false
        queued.removeAll()
        outbox.removeAll()
        state = newState
        startWatching()
    }

    private func fail(_ reason: String) {
        Diagnostics.record(reason)
        teardown(to: .unreachable)
    }

    // MARK: - Writes

    private func enqueueWrite(_ command: Z407.Command) {
        outbox.append(Write(command: command))
        pump()
    }

    /// Writes queued commands in order, pausing `stepInterval` after each volume/bass step. A step
    /// that isn't `timed` also waits until every earlier step is acknowledged, so the speaker has
    /// taken them before it arrives. Flow control (`peripheralIsReady`), the step timer and
    /// acknowledgements re-invoke it.
    private func pump() {
        guard let p = peripheral, let c = commandCharacteristic else { return }
        while let next = outbox.first, stepTimer == nil,
              !(next.command.isStep && !next.timed && !inFlight.isEmpty) {
            if writeType == .withoutResponse && !p.canSendWriteWithoutResponse { break }
            outbox.removeFirst()
            let command = next.command
            p.writeValue(command.payload, for: c, type: writeType)
            Diagnostics.record("→ \(command) [\(command.payload.hex)]")
            if command.isStep {
                inFlight.append(command)
                armAckTimer()
                stepTimer = commonModeTimer(stepInterval) {
                    $0.stepTimer = nil
                    $0.pump()
                }
            }
        }
        if state == .ready { armIdleTimer() }
    }

    /// Whether `value` acknowledges a step in flight.
    private func acknowledgesStep(_ value: Data) -> Bool {
        inFlight.contains { $0.acknowledgement == value }
    }

    /// Acks echo the command, so one is matched to the oldest step in flight with that command.
    private func stepAcknowledged(_ value: Data) {
        guard let index = inFlight.firstIndex(where: { $0.acknowledgement == value }) else { return }
        let step = inFlight.remove(at: index)
        armAckTimer()
        onStepConfirmed?(step)
        pump()
    }

    /// Runs while steps are in flight; each write and acknowledgement restarts it.
    private func armAckTimer() {
        ackTimer?.invalidate()
        ackTimer = inFlight.isEmpty ? nil : commonModeTimer(ackTimeout) {
            $0.ackTimer = nil
            $0.writeOffInFlight("No acknowledgement for \($0.ackTimeout) s")
            $0.pump()
        }
    }

    private func writeOffInFlight(_ reason: String) {
        guard !inFlight.isEmpty else { return }
        let steps = inFlight
        inFlight.removeAll()
        Diagnostics.record("\(reason): \(steps.count) step(s) unconfirmed \(steps)")
        steps.forEach { onStepUnconfirmed?($0) }
    }

    // MARK: - Watching while released

    /// While released, scans for the speaker's advertisements, which stop whenever any remote
    /// holds it. Advertisements from any Z407 count: matching the remembered identifier would
    /// misfire if the speaker's address ever changed, and two Z407s in range is unlikely.
    /// Only on mains power: the scan reports every advertisement in range, which keeps bluetoothd
    /// at about 1 % CPU. On battery, other remotes go unnoticed until the next sync (wake, etc.).
    private func startWatching() {
        guard central.state == .poweredOn, state == .idle || state == .unreachable,
              PowerSource.isExternal else { return }
        lastAdvertisement = Date()
        central.scanForPeripherals(withServices: [Z407.service],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    private func powerSourceChanged() {
        if PowerSource.isExternal {
            guard lastAdvertisement == nil else { return }
            startWatching()
            if lastAdvertisement != nil { Diagnostics.record("On mains power: watching for other remotes") }
        } else if lastAdvertisement != nil {
            lastAdvertisement = nil
            central.stopScan()
            Diagnostics.record("On battery: stopped watching for other remotes")
        }
    }

    private func sawAdvertisement() {
        guard let last = lastAdvertisement else { return }
        let now = Date()
        let gap = now.timeIntervalSince(last)
        lastAdvertisement = now
        if gap > advertisingGapLimit {
            Diagnostics.record(String(format: "Speaker advertising again after %.1f s: another remote had it, or it was off", gap))
            onAdvertisingGap?()
        } else if gap > advertisingGapLimit / 2 {
            Diagnostics.record(String(format: "Advertisement gap %.1f s (limit %.1f s)", gap, advertisingGapLimit))
        }
    }
}

// Delegates are called on the main queue (`queue: nil` above).
extension Z407Link: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Diagnostics.record("Bluetooth power: \(central.state.name), permission: \(CBManager.authorization.name)")
        if central.state == .poweredOn {
            if state == .bluetoothUnavailable {
                state = .idle
                startWatching()
            }
        } else {
            releasing = nil
            teardown(to: .bluetoothUnavailable)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        guard state == .connecting else { return sawAdvertisement() }
        central.stopScan()
        Diagnostics.record("Discovered \(p.name ?? "unnamed") \(p.identifier) RSSI \(rssi)")
        guard peripheral?.identifier != p.identifier else { return }
        if let stale = peripheral { central.cancelPeripheralConnection(stale) }
        connect(p)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard p === peripheral, state == .connecting else {
            central.cancelPeripheralConnection(p)
            return
        }
        Diagnostics.record("Connected; discovering services")
        central.stopScan()
        UserDefaults.standard.set(p.identifier.uuidString, forKey: peripheralIDKey)
        p.discoverServices([Z407.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard p === peripheral else { return }
        fail("Connect failed: \(error?.localizedDescription ?? "unknown")")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        if p === releasing {
            releasing = nil
            // The speaker only starts advertising again now, so the watch's clock starts here.
            if lastAdvertisement != nil { lastAdvertisement = Date() }
            if state == .connecting && peripheral == nil { dial() }
            return
        }
        guard p === peripheral else { return }
        Diagnostics.record("Speaker disconnected: \(error?.localizedDescription ?? "no error")")
        teardown(to: state == .connecting ? .unreachable : .idle)
    }
}

extension Z407Link: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p === peripheral else { return }
        guard error == nil, let service = p.services?.first(where: { $0.uuid == Z407.service }) else {
            return fail("Z407 service not found: \(error?.localizedDescription ?? "missing")")
        }
        p.discoverCharacteristics([Z407.commandCharacteristic, Z407.responseCharacteristic], for: service)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard p === peripheral else { return }
        let chars = service.characteristics ?? []
        guard error == nil,
              let command = chars.first(where: { $0.uuid == Z407.commandCharacteristic }),
              let response = chars.first(where: { $0.uuid == Z407.responseCharacteristic }) else {
            return fail("Z407 characteristics not found: \(error?.localizedDescription ?? "missing")")
        }
        commandCharacteristic = command
        writeType = command.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        p.setNotifyValue(true, for: response)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard p === peripheral, characteristic.uuid == Z407.responseCharacteristic else { return }
        guard error == nil, characteristic.isNotifying else {
            return fail("Subscribe failed: \(error?.localizedDescription ?? "not notifying")")
        }
        Diagnostics.record("Subscribed; sending handshake and queued commands")
        startSession()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard p === peripheral, characteristic.uuid == Z407.responseCharacteristic,
              let value = characteristic.value else { return }
        Diagnostics.record("← [\(value.hex)]")
        switch value {
        case Z407.Response.initiateAck:
            if challengeAnswered {
                challengeAnswered = false
            } else {
                // A keep-alive: answer ahead of queued steps, which can take seconds to drain.
                outbox.insert(Write(command: .handshakeAcknowledge), at: 0)
                pump()
            }
        case _ where Z407.Response.isAcknowledge(value):
            if state == .connecting { becomeReady() }
            onResponse?(value)
        case _ where acknowledgesStep(value):
            stepAcknowledged(value)
        default:
            onResponse?(value)
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        guard p === peripheral else { return }
        pump()
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { Diagnostics.record("Write failed: \(error.localizedDescription)") }
    }
}

private extension CBManagerState {
    var name: String {
        switch self {
        case .poweredOn: "on"
        case .poweredOff: "off"
        case .unauthorized: "unauthorized"
        case .unsupported: "unsupported"
        case .resetting: "resetting"
        case .unknown: "unknown"
        @unknown default: "state \(rawValue)"
        }
    }
}

private extension CBManagerAuthorization {
    var name: String {
        switch self {
        case .allowedAlways: "allowed"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "not yet asked"
        @unknown default: "authorization \(rawValue)"
        }
    }
}
