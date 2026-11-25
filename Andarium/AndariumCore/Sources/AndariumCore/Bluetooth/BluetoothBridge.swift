// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The layer between the HCI controller and the radio: it implements the
/// controller's `HciLinkLayer` (addresses and handles) on top of a
/// `BluetoothRadio` (peer keys and attributes), and turns the radio's events
/// into the controller's `HciLinkEvents`.
///
/// ```text
/// HciController  ⇄  BluetoothBridge  ⇄  BluetoothRadio (Core Bluetooth, or a scripted radio)
///   addresses,        peer keys, L2CAP fixed channels,
///   handles, ACL      the attribute bridge, advertising data
/// ```
///
/// Like the controller it has no queue, timer or socket of its own: its owner
/// calls every method on the controller's queue, calls `tick` when
/// `nextDeadline` passes, and gives it `post`, which runs a closure later on that
/// same queue, outside every call of the controller and of the bridge.
///
/// The controller's seam rules shape it:
/// - Nothing is told to the controller from inside a call it made to the
///   bridge: every result (an advertisement, a connect, an ended link, a PDU
///   for the guest) is queued and run by `post`, in order.
/// - What the controller refuses stays here: a link keeps its PDUs, in order,
///   and offers them again from `post` when the controller says `outputRoom`
///   (or when something new is queued and the controller has not refused).
/// - A radio that calls back from inside one of the bridge's calls is
///   tolerated: its event waits until that call has returned.
public final class BluetoothBridge: HciLinkLayer, BluetoothRadioEvents {
    /// What a connect asked of the radio is waiting for.
    private enum AttemptState {
        /// The radio still owes an answer about an older connect to the same peer: this one waits.
        case held
        case connecting
        /// The radio connected; the controller has not been told yet.
        case connected
        /// The radio lost the peer between its connect and the controller being told.
        case lost
    }

    private struct Attempt {
        var peer: PeerKey
        var state: AttemptState
    }

    private enum ScanState { case off, learning, full }

    private let radio: any BluetoothRadio
    private let clock: () -> UInt64
    private let post: (@escaping () -> Void) -> Void
    /// The controller; the bridge holds it weakly (it holds the bridge).
    public weak var events: (any HciLinkEvents)?

    private var peers: PeerTable
    private let stats = BridgeCounterBox()
    private var links: [UInt16: BridgeLink] = [:]
    private var linksByPeer: [PeerKey: BridgeLink] = [:]
    private var attempts: [HciConnectAttempt: Attempt] = [:]
    private var attemptByPeer: [PeerKey: HciConnectAttempt] = [:]
    /// Peers whose old radio connect or link the radio has not yet ended, and when the wait ends.
    private var barriers: [PeerKey: UInt64] = [:]
    private var wanted: [HciAddress] = []
    private var guestScanning = false
    private var scanState = ScanState.off
    private var power = RadioPower.unknown

    private var outbox: [() -> Void] = []
    private var flushScheduled = false
    private var flushing = false
    private var pumpQueued = false
    /// The controller refused a PDU and has not told that there is room.
    private var blockedOnRoom = false
    private var servedAfter: UInt16 = 0
    private var depth = 0
    private var deferredEvents: [() -> Void] = []

    /// `salt` is the installation's Bluetooth salt, which the addresses of the
    /// peers derive from. `clock` is a monotonic time in nanoseconds, the
    /// controller's own. `post` runs a closure later on the controller's queue.
    public init(
        radio: any BluetoothRadio, salt: [UInt8], clock: @escaping () -> UInt64, post: @escaping (@escaping () -> Void) -> Void
    ) {
        self.radio = radio
        self.clock = clock
        self.post = post
        self.peers = PeerTable(salt: salt)
    }

    init(
        radio: any BluetoothRadio, clock: @escaping () -> UInt64, post: @escaping (@escaping () -> Void) -> Void, peers: PeerTable
    ) {
        self.radio = radio
        self.clock = clock
        self.post = post
        self.peers = peers
    }

    // MARK: Observation

    public var counters: BluetoothBridgeCounters {
        var counters = stats.value
        counters.peerCollisions = peers.collisions
        counters.peerEvictions = peers.evictions
        return counters
    }

    /// Links and peers the bridge holds, for the bug report and the tests.
    public var linkCount: Int { links.count }
    public var peerCount: Int { peers.count }

    /// The time `tick` next has work, or nil: with no link, discovery, indication
    /// or radio connect to wait out, the bridge asks for no wake.
    public var nextDeadline: UInt64? {
        ([barriers.values.min()] + links.values.map { $0.att.nextDeadline }).compactMap { $0 }.min()
    }

    /// What the bridge holds, by its own count: the peers, each link's queues, table
    /// and caches, the attempts and what waits to be run.
    public var memoryUse: Int {
        let peerBytes = peers.count * 724
        return peerBytes + links.values.reduce(0) { $0 + $1.memoryUse } + attempts.count * 160 + barriers.count * 64
            + outbox.count * 96 + 4096
    }

    // MARK: Entry points

    /// Every call of the controller and of the radio runs inside one. Radio events that arrive while another
    /// call is on the stack wait until it has returned; the controller is told only from `post`.
    private func entry<T>(_ body: () -> T) -> T {
        depth += 1
        let result = body()
        depth -= 1
        if depth == 0 {
            runDeferredEvents()
            scheduleFlush()
        }
        return result
    }

    private func radioEvent(_ body: @escaping () -> Void) {
        if depth > 0 { deferredEvents.append(body) } else { entry(body) }
    }

    private func runDeferredEvents() {
        depth += 1
        defer { depth -= 1 }
        var runs = 0
        // A radio that answers every call from inside it would never end: what it says after this is not heard.
        while !deferredEvents.isEmpty, runs < 1024 {
            runs += 1
            deferredEvents.removeFirst()()
        }
        deferredEvents.removeAll()
    }

    private func scheduleFlush() {
        guard !outbox.isEmpty, !flushScheduled, !flushing else { return }
        flushScheduled = true
        post { [weak self] in self?.flush() }
    }

    private func flush() {
        flushScheduled = false
        guard !flushing, depth == 0 else { return scheduleFlush() }
        flushing = true
        defer { flushing = false }
        while !outbox.isEmpty { outbox.removeFirst()() }
    }

    /// Runs `work` from `post`: never inside a call of the controller or the bridge.
    private func later(_ work: @escaping () -> Void) {
        outbox.append { work() }
    }

    // MARK: The layer the controller sees

    public func setScanning(_ on: Bool) {
        entry {
            guestScanning = on
            updateRadioScan()
        }
    }

    public func setWanted(_ addresses: [HciAddress]) {
        entry {
            wanted = addresses
            updateRadioScan()
        }
    }

    public func connect(_ address: HciAddress, attempt: HciConnectAttempt) -> Bool {
        entry {
            guard let peer = peers.key(for: address), linksByPeer[peer] == nil else { return false }
            // The older attempt for a peer is over: the controller starts one only after ending the last.
            if let older = attemptByPeer[peer] { dropAttempt(older, radioCancel: true) }
            let held = barrierActive(peer)
            attempts[attempt] = Attempt(peer: peer, state: held ? .held : .connecting)
            attemptByPeer[peer] = attempt
            if !held, power == .on || power == .unknown { radio.connect(peer) }
            return true
        }
    }

    public func cancelConnect(_ attempt: HciConnectAttempt) {
        entry { dropAttempt(attempt, radioCancel: true) }
    }

    /// Forgets an attempt. What the radio was asked for it is cancelled, and nothing is asked of that peer
    /// until the radio has ended it (or two seconds have passed).
    private func dropAttempt(_ attempt: HciConnectAttempt, radioCancel: Bool) {
        guard let dropped = attempts.removeValue(forKey: attempt) else { return }
        if attemptByPeer[dropped.peer] == attempt { attemptByPeer[dropped.peer] = nil }
        guard radioCancel else { return }
        switch dropped.state {
        case .held: break
        case .connecting:
            radio.cancelConnect(dropped.peer)
            startBarrier(dropped.peer)
        case .connected:
            radio.disconnect(dropped.peer)
            startBarrier(dropped.peer)
        case .lost:
            break
        }
    }

    public func disconnect(handle: UInt16) {
        entry {
            guard let link = links[handle] else { return }
            remove(link)
            radio.disconnect(link.peer)
            startBarrier(link.peer)
        }
    }

    public func sendACL(handle: UInt16, boundary: UInt8, data: [UInt8]) -> HciACLDisposition {
        entry {
            guard let link = links[handle] else { return .consumed }
            var disposition = HciACLDisposition.consumed
            for item in link.reassembler.feed(boundary: boundary, data: data) {
                switch item {
                case .dropped:
                    noteDrop(link)
                case .pdu(let channel, let payload):
                    if serve(link, channel: channel, payload: payload) == .held { disposition = .held }
                }
                guard links[handle] === link else { break }
            }
            return disposition
        }
    }

    public func readRSSI(handle: UInt16) {
        entry {
            guard let link = links[handle] else { return }
            radio.readRSSI(link.peer)
        }
    }

    public func outputRoom() {
        entry {
            blockedOnRoom = false
            requestPump()
        }
    }

    public func reset() {
        entry {
            outbox.removeAll()
            pumpQueued = false
            blockedOnRoom = false
            for link in links.values {
                radio.disconnect(link.peer)
                startBarrier(link.peer)
            }
            links.removeAll()
            linksByPeer.removeAll()
            for (_, attempt) in attempts {
                switch attempt.state {
                case .connecting:
                    radio.cancelConnect(attempt.peer)
                    startBarrier(attempt.peer)
                case .connected:
                    radio.disconnect(attempt.peer)
                    startBarrier(attempt.peer)
                case .held, .lost:
                    break
                }
            }
            attempts.removeAll()
            attemptByPeer.removeAll()
            wanted = []
            guestScanning = false
            peers.removeAll()
            updateRadioScan()
        }
    }

    /// The owner's clock reached `nextDeadline`.
    public func tick() {
        entry {
            let now = clock()
            for (peer, deadline) in barriers where now >= deadline { liftBarrier(peer) }
            for link in Array(links.values) where links[link.handle] === link { link.att.tick() }
        }
    }

    // MARK: Scanning

    private func updateRadioScan() {
        let learning = wanted.contains { peers.key(for: $0) == nil }
        let desired: ScanState = guestScanning ? .full : (learning ? .learning : .off)
        guard desired != scanState else { return }
        scanState = desired
        guard power == .on || power == .unknown else { return }
        radio.setScanning(desired != .off, allowDuplicates: desired == .full)
    }

    // MARK: Barriers: one radio connect to a peer at a time

    private func startBarrier(_ peer: PeerKey) {
        barriers[peer] = clock() &+ BluetoothLimits.radioConnectBarrier
    }

    private func barrierActive(_ peer: PeerKey) -> Bool {
        guard let deadline = barriers[peer] else { return false }
        if clock() < deadline { return true }
        barriers[peer] = nil
        return false
    }

    /// The radio ended the old connect or link (or two seconds passed): a connect that was held goes out.
    private func liftBarrier(_ peer: PeerKey) {
        guard barriers.removeValue(forKey: peer) != nil else { return }
        guard let held = attemptByPeer[peer], var attempt = attempts[held], attempt.state == .held else { return }
        attempt.state = .connecting
        attempts[held] = attempt
        if power == .on || power == .unknown { radio.connect(peer) }
    }

    // MARK: The radio

    public func radioPower(_ power: RadioPower) {
        radioEvent { [self] in
            let before = self.power
            self.power = power
            guard before != power else { return }
            if power == .on {
                // The radio starts again: what the guest still wants is asked of it again.
                if scanState != .off { radio.setScanning(true, allowDuplicates: scanState == .full) }
                for (_, attempt) in attempts where attempt.state == .connecting { radio.connect(attempt.peer) }
            } else if power != .unknown {
                // No radio, no links: they end as a link that timed out does.
                for link in Array(links.values) { end(link, reason: 0x08, tellRadio: false) }
            }
        }
    }

    public func radioAdvertisement(_ advertisement: Advertisement) {
        radioEvent { [self] in
            stats.value.advertisementsHeard += 1
            let known = peers.count
            guard let address = peers.hear(advertisement.peer, pinned: { pinnedKeys() }, wanted: wanted) else { return }
            if peers.count != known, wanted.contains(address) { updateRadioScan() }
            let synthesized = Advertising.synthesize(advertisement)
            stats.value.advertisingFieldsDropped += synthesized.dropped
            let report = HciAdvertisingReport(
                address: address, connectable: advertisement.connectable, data: synthesized.data,
                scanResponse: synthesized.scanResponse, rssi: advertisement.rssi)
            later { [weak self] in self?.events?.linkAdvertisement(report) }
        }
    }

    /// The keys that stay in the table besides the wanted ones: linked peers and peers of an open connect.
    /// It runs while the table is being changed, so it never reads the table.
    private func pinnedKeys() -> Set<PeerKey> {
        var keys = Set(linksByPeer.keys)
        keys.formUnion(attemptByPeer.keys)
        return keys
    }

    public func radioConnected(_ peer: PeerKey) {
        radioEvent { [self] in
            guard linksByPeer[peer] == nil else { return }
            guard let id = attemptByPeer[peer], var attempt = attempts[id], attempt.state == .connecting else {
                // A connect that was cancelled, or never asked for: the radio link is ended and not reported.
                stats.value.staleRadioEvents += 1
                radio.disconnect(peer)
                startBarrier(peer)
                return
            }
            attempt.state = .connected
            attempts[id] = attempt
            later { [weak self] in self?.tellConnected(id) }
        }
    }

    /// Tells the controller that the radio connected an attempt, and makes the link if it takes it.
    private func tellConnected(_ id: HciConnectAttempt) {
        guard let attempt = attempts[id], let events else { return }
        switch attempt.state {
        case .lost:
            // The radio lost the peer before the controller was told: the attempt failed.
            dropAttempt(id, radioCancel: false)
            events.linkConnectFailed(id)
        case .connected:
            let peer = attempt.peer
            let handle = events.linkConnected(id)
            // A reset while the controller answered ended the attempt, and the radio link with it.
            guard attempts[id] != nil else { return }
            dropAttempt(id, radioCancel: false)
            guard let handle, links[handle] == nil, linksByPeer[peer] == nil else {
                radio.disconnect(peer)
                startBarrier(peer)
                return
            }
            let link = BridgeLink(handle: handle, peer: peer, bridge: self, stats: stats, clock: clock)
            links[handle] = link
            linksByPeer[peer] = link
        case .held, .connecting:
            break
        }
    }

    public func radioConnectFailed(_ peer: PeerKey, _ error: RadioError) {
        radioEvent { [self] in
            // The radio still had an older connect to this peer to end: that is its answer, not this attempt's.
            if barriers[peer] != nil { return liftBarrier(peer) }
            guard let id = attemptByPeer[peer], let attempt = attempts[id] else { return }
            switch attempt.state {
            case .connecting:
                dropAttempt(id, radioCancel: false)
                later { [weak self] in self?.events?.linkConnectFailed(id) }
            case .connected:
                attempts[id]?.state = .lost
            case .held, .lost:
                break
            }
        }
    }

    public func radioDisconnected(_ peer: PeerKey, _ error: RadioError?) {
        radioEvent { [self] in
            if let link = linksByPeer[peer] {
                stats.value.linksEndedByRadio += 1
                end(link, reason: error.map(\.hciReason) ?? 0x16, tellRadio: false)
            } else if let id = attemptByPeer[peer], attempts[id]?.state == .connected {
                attempts[id]?.state = .lost
            }
            liftBarrier(peer)
        }
    }

    public func radioDiscovered(_ peer: PeerKey, _ result: Result<AttributeTree, RadioError>) {
        radioEvent { [self] in forLink(peer) { $0.att.discovered(result) } }
    }

    public func radioServicesChanged(_ peer: PeerKey) {
        radioEvent { [self] in forLink(peer) { $0.att.servicesChanged() } }
    }

    public func radioValue(_ peer: PeerKey, _ attribute: AttributeID, _ result: Result<[UInt8], RadioError>) {
        radioEvent { [self] in forLink(peer) { $0.att.radioValue(attribute, result) } }
    }

    public func radioWrote(_ peer: PeerKey, _ attribute: AttributeID, _ error: RadioError?) {
        radioEvent { [self] in forLink(peer) { $0.att.radioWrote(attribute, error) } }
    }

    public func radioNotifyState(_ peer: PeerKey, _ characteristic: AttributeID, _ error: RadioError?) {
        radioEvent { [self] in forLink(peer) { $0.att.radioNotifyState(characteristic, error) } }
    }

    public func radioReadyToWriteWithoutResponse(_ peer: PeerKey) {
        radioEvent { [self] in forLink(peer) { $0.att.radioReady() } }
    }

    public func radioRSSI(_ peer: PeerKey, _ rssi: Int8) {
        radioEvent { [self] in
            guard let link = linksByPeer[peer] else { return }
            let handle = link.handle
            later { [weak self] in self?.events?.linkRSSI(handle: handle, rssi: rssi) }
        }
    }

    /// Runs `body` for the link of a peer; an event for no link is counted and ignored.
    private func forLink(_ peer: PeerKey, _ body: (BridgeLink) -> Void) {
        guard let link = linksByPeer[peer] else {
            stats.value.staleRadioEvents += 1
            return
        }
        body(link)
    }

    // MARK: Links

    /// Takes a link out of the tables, with everything it holds.
    private func remove(_ link: BridgeLink) {
        guard links[link.handle] === link else { return }
        links[link.handle] = nil
        if linksByPeer[link.peer] === link { linksByPeer[link.peer] = nil }
        link.close()
    }

    /// Ends a link and tells the controller (a link the controller itself ended is not told).
    fileprivate func end(_ link: BridgeLink, reason: UInt8, tellRadio: Bool) {
        guard links[link.handle] === link else { return }
        remove(link)
        if tellRadio {
            radio.disconnect(link.peer)
            startBarrier(link.peer)
        }
        let handle = link.handle
        later { [weak self] in self?.events?.linkDisconnected(handle: handle, reason: reason) }
    }

    /// An L2CAP drop on a link; the last of a window ends it.
    private func noteDrop(_ link: BridgeLink) {
        stats.value.l2capDrops += 1
        if link.l2capDrops.note(clock()) { violation(link) }
    }

    fileprivate func violation(_ link: BridgeLink) {
        stats.value.linksEndedByViolation += 1
        end(link, reason: 0x08, tellRadio: true)
    }

    /// Serves one PDU of a fixed channel.
    private func serve(_ link: BridgeLink, channel: UInt16, payload: [UInt8]) -> AttServer.Receipt {
        guard !payload.isEmpty else {
            noteDrop(link)
            return .consumed
        }
        switch channel {
        case L2capChannel.att:
            return link.att.receive(payload)
        case L2capChannel.signaling:
            if let answer = L2capSignaling.answer(payload) {
                stats.value.signalingAnswered += 1
                queueControl(link, channel: channel, payload: answer)
            }
        case L2capChannel.smp:
            switch link.smp.answer(payload, now: clock()) {
            case .refused(let pdu):
                stats.value.pairingRefused += 1
                queueControl(link, channel: channel, payload: pdu)
            case .suppressed:
                stats.value.pairingRefusalsSuppressed += 1
            case .ignored:
                break
            }
        default:
            noteDrop(link)
        }
        return .consumed
    }

    /// A signaling or pairing answer for the guest. A link holds at most
    /// `controlResponsesQueued` of them while the output is full; the PDU that
    /// would make another is dropped, as an L2CAP drop.
    fileprivate func queueControl(_ link: BridgeLink, channel: UInt16, payload: [UInt8]) {
        guard link.controlQueued < BluetoothLimits.controlResponsesQueued else {
            stats.value.controlResponsesDropped += 1
            return noteDrop(link)
        }
        link.append(OutEntry(kind: .control, channel: channel, payload: payload))
        requestPump()
    }

    // MARK: Output toward the guest

    fileprivate func requestPump() {
        guard !pumpQueued else { return }
        pumpQueued = true
        later { [weak self] in self?.pump() }
    }

    /// Offers each link's PDUs to the controller in order, links in turn, until it refuses one (it says
    /// `outputRoom` when it can take more) or nothing is left.
    private func pump() {
        pumpQueued = false
        guard !blockedOnRoom, let events else { return }
        var progressed = true
        while progressed, !blockedOnRoom {
            progressed = false
            let order = links.keys.sorted()
            let start = order.firstIndex { $0 > servedAfter } ?? 0
            for handle in order[start...] + order[..<start] {
                guard let link = links[handle], let first = link.out.first else { continue }
                let framed = L2capChannel.frame(channel: first.channel, payload: first.payload)
                guard events.linkACL(handle: handle, pdu: framed) else {
                    blockedOnRoom = true
                    break
                }
                servedAfter = handle
                progressed = true
                guard links[handle] === link else { continue }
                link.taken(first)
            }
        }
    }

    // MARK: Used by the links

    fileprivate func radioCall(_ body: (any BluetoothRadio) -> Void) { body(radio) }

    fileprivate func releaseCredit(_ handle: UInt16) {
        later { [weak self] in self?.events?.linkReleaseCredit(handle: handle) }
    }

    fileprivate func discover(_ peer: PeerKey) { radio.discover(peer) }
}

/// One PDU waiting for the guest.
struct OutEntry {
    var kind: AttOutKind
    var channel: UInt16
    var payload: [UInt8]
}

/// A link of the bridge: the guest's handle, the radio's peer, the L2CAP
/// reassembly and the queue toward the guest, and the ATT server.
final class BridgeLink: AttServerHost {
    let handle: UInt16
    let peer: PeerKey
    private unowned let bridge: BluetoothBridge
    private let stats: BridgeCounterBox
    var reassembler = L2capReassembler()
    var smp = SmpRefusal()
    var l2capDrops = DropWindow(limit: BluetoothLimits.l2capDropsBeforeDisconnect, window: BluetoothLimits.l2capDropWindow)
    private(set) var out: [OutEntry] = []
    private(set) var controlQueued = 0
    private var notificationsQueued = 0
    private var notificationBytes = 0
    private(set) var att: AttServer!
    private var open = true

    init(handle: UInt16, peer: PeerKey, bridge: BluetoothBridge, stats: BridgeCounterBox, clock: @escaping () -> UInt64) {
        self.handle = handle
        self.peer = peer
        self.bridge = bridge
        self.stats = stats
        att = AttServer(host: self, stats: stats, clock: clock)
    }

    var memoryUse: Int {
        out.reduce(0) { $0 + $1.payload.count + 40 } + reassembler.pendingByteCount + att.memoryUse + 1024
    }

    func close() {
        open = false
        out.removeAll()
        controlQueued = 0
        notificationsQueued = 0
        notificationBytes = 0
        reassembler.reset()
    }

    func append(_ entry: OutEntry) {
        guard open else { return }
        switch entry.kind {
        case .control:
            controlQueued += 1
        case .notification:
            // The oldest notification goes first when the link holds too many.
            while notificationsQueued >= BluetoothLimits.notificationEntries
                || notificationBytes + entry.payload.count > BluetoothLimits.notificationBytes
            {
                guard let oldest = out.firstIndex(where: { $0.kind == .notification }) else { break }
                notificationBytes -= out[oldest].payload.count
                notificationsQueued -= 1
                out.remove(at: oldest)
                stats.value.notificationsDropped += 1
            }
            notificationsQueued += 1
            notificationBytes += entry.payload.count
        case .response, .indication:
            break
        }
        out.append(entry)
    }

    /// The controller took the first PDU.
    func taken(_ entry: OutEntry) {
        guard open, !out.isEmpty else { return }
        out.removeFirst()
        switch entry.kind {
        case .control:
            controlQueued -= 1
        case .notification:
            notificationsQueued -= 1
            notificationBytes -= entry.payload.count
            stats.value.notificationsSent += 1
        case .response:
            att.responseTaken()
        case .indication:
            att.indicationTaken()
        }
    }

    // MARK: AttServerHost

    func attRead(_ id: AttributeID) { bridge.radioCall { $0.read(peer, id) } }

    func attWrite(_ id: AttributeID, _ value: [UInt8], withResponse: Bool) {
        bridge.radioCall { $0.write(peer, id, value, withResponse: withResponse) }
    }

    func attSetNotify(_ id: AttributeID, _ on: Bool) { bridge.radioCall { $0.setNotify(peer, id, on) } }

    func attDiscover() { bridge.discover(peer) }

    var attCanWriteWithoutResponse: Bool {
        var can = false
        bridge.radioCall { can = $0.canSendWriteWithoutResponse(peer) }
        return can
    }

    func attMaximumWriteLength(withResponse: Bool) -> Int {
        var length = 0
        bridge.radioCall { length = $0.maximumWriteLength(peer, withResponse: withResponse) }
        return length
    }

    func attSend(_ pdu: [UInt8], kind: AttOutKind) {
        if kind == .control, controlQueued >= BluetoothLimits.controlResponsesQueued {
            stats.value.controlResponsesDropped += 1
            return
        }
        append(OutEntry(kind: kind, channel: L2capChannel.att, payload: pdu))
        bridge.requestPumpFromLink()
    }

    func attReleaseCredit() { bridge.releaseCredit(handle) }

    func attDisconnect() { bridge.violation(self) }

    func attLinkEnds(_ error: RadioError) {
        bridge.endFromLink(self, reason: error.hciReason)
    }
}

extension BluetoothBridge {
    fileprivate func requestPumpFromLink() { requestPump() }

    fileprivate func endFromLink(_ link: BridgeLink, reason: UInt8) {
        end(link, reason: reason, tellRadio: true)
    }
}
