// SPDX-License-Identifier: GPL-2.0-or-later

#if ANDARIUM_BLUETOOTH

import AndariumCore
import CoreBluetooth
import Foundation

/// A Core Bluetooth object the radio holds a reference to for as long as an id or an operation names it: its identity
/// is the object's, so a token is never reused for another object while it is mapped.
nonisolated final class RadioToken: Hashable {
    let object: AnyObject

    init(_ object: AnyObject) { self.object = object }

    static func == (left: RadioToken, right: RadioToken) -> Bool { left.object === right.object }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(object)) }
}

/// The session's radio: Core Bluetooth behind the bridge's seam (`BluetoothRadio`). Every method and every delegate
/// callback runs on the session's queue. The decisions that Core Bluetooth's callbacks make hard (which operation a
/// callback answers, what holds a connect back, what an id names, where a discovery stands) are made by the pure types
/// of `AndariumCore` (`RadioAttribution`, `RadioAttributes`, `DiscoveryChain`); this class makes the calls they name and
/// maps the values.
///
/// The central manager is made at the first `radioNeeded`, with iOS's power alert on and no state restoration, so a
/// run whose guest never uses Bluetooth has none. A peripheral is connected with no options and never reconnected by
/// iOS. After `releaseRadio` nothing is reported. In the Simulator no manager is ever made.
nonisolated final class CoreBluetoothRadio: NSObject, @unchecked Sendable, BluetoothSessionRadio, CBCentralManagerDelegate,
    CBPeripheralDelegate
{
    private struct Sighting {
        var peripheral: CBPeripheral
        var at: UInt64
    }

    weak var events: (any BluetoothRadioEvents)?
    var activity: (() -> Void)?

    private let queue: DispatchQueue
    private let clock: () -> UInt64
    private var manager: CBCentralManager?
    private var released = false
    private var iosPower = RadioPower.unknown
    private var attribution: RadioAttribution
    private var attributes = RadioAttributes<RadioToken>()
    private var chains: [PeerKey: DiscoveryChain<RadioToken>] = [:]
    private var chainCounters = DiscoveryChainCounters()
    private var seen: [PeerKey: Sighting] = [:]
    private var writeLengths: [PeerKey: (withResponse: Int, withoutResponse: Int)] = [:]
    private var facts = RadioFacts()
    private var reportsScheduled = false

    init(queue: DispatchQueue, clock: @escaping () -> UInt64) {
        self.queue = queue
        self.clock = clock
        attribution = RadioAttribution(clock: clock)
        super.init()
    }

    private func assertOnQueue() { dispatchPrecondition(condition: .onQueue(queue)) }

    /// Whether a central manager exists (for the tests of the Simulator's refusal).
    var hasManager: Bool {
        assertOnQueue()
        return manager != nil
    }

    // MARK: BluetoothSessionRadio

    var nextDeadline: UInt64? {
        assertOnQueue()
        return released ? nil : attribution.nextDeadline
    }

    func tick() {
        assertOnQueue()
        guard !released else { return }
        perform(attribution.tick())
        deliverReports()
    }

    var statistics: RadioStatistics {
        assertOnQueue()
        var statistics = RadioStatistics()
        statistics.power = iosPower
        statistics.facts = facts
        statistics.attribution = attribution.counters
        statistics.attributes = attributes.counters
        var chains = chainCounters
        for chain in self.chains.values { chains.add(chain.counters) }
        statistics.chains = chains
        return statistics
    }

    /// Stops the scan, ends every connection and pending connect the radio made, drops its delegates and its
    /// manager. Nothing is reported after it.
    func releaseRadio() {
        assertOnQueue()
        guard !released else { return }
        released = true
        if let manager {
            manager.stopScan()
            for sighting in seen.values where sighting.peripheral.state != .disconnected {
                manager.cancelPeripheralConnection(sighting.peripheral)
            }
            manager.delegate = nil
        }
        for sighting in seen.values { sighting.peripheral.delegate = nil }
        manager = nil
        seen.removeAll()
        chains.removeAll()
        writeLengths.removeAll()
        attributes = RadioAttributes()
        events = nil
        activity = nil
    }

    // MARK: BluetoothRadio

    func radioNeeded() {
        assertOnQueue()
        guard !released, manager == nil, iosPower == .unknown else { return }
        #if targetEnvironment(simulator)
        // The Simulator has no radio and makes no manager: the guest sees Bluetooth that is not supported.
        iosPower = .unsupported
        post { [self] in events?.radioPower(.unsupported) }
        #else
        facts.managerCreated = true
        facts.authorizationAtCreation = RadioMapping.authorization(CBManager.authorization)
        manager = CBCentralManager(
            delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: true])
        #endif
    }

    func setScanning(_ on: Bool, allowDuplicates: Bool) {
        assertOnQueue()
        guard !released, let manager else { return }
        if on {
            guard iosPower == .on else { return }
            manager.scanForPeripherals(
                withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates])
        } else {
            manager.stopScan()
        }
    }

    func connect(_ peer: PeerKey, _ operation: RadioOperation) {
        assertOnQueue()
        guard !released else { return }
        guard let peripheral = knownPeripheral(peer) else {
            facts.connectsWithoutPeripheral += 1
            post { [self] in events?.radioConnectFailed(peer, operation, .connectionFailed) }
            return
        }
        perform(attribution.connect(peer, operation, state: RadioMapping.peripheralState(peripheral.state)))
        scheduleReports()
    }

    func cancelConnect(_ peer: PeerKey, _ operation: RadioOperation) {
        assertOnQueue()
        guard !released else { return }
        perform(attribution.cancelConnect(peer, operation))
        scheduleReports()
    }

    func disconnect(_ peer: PeerKey, _ operation: RadioOperation) {
        assertOnQueue()
        guard !released else { return }
        perform(attribution.disconnect(peer, operation))
        scheduleReports()
    }

    func discover(_ peer: PeerKey, _ operation: RadioOperation) {
        assertOnQueue()
        guard !released else { return }
        perform(attribution.discover(peer, operation))
        scheduleReports()
    }

    func read(_ peer: PeerKey, _ attribute: AttributeID) {
        assertOnQueue()
        guard !released else { return }
        switch attributes.read(peer, attribute) {
        case .refuse(let error):
            post { [self] in events?.radioValue(peer, attribute, .failure(error ?? .other)) }
        case .issue(let token):
            guard let peripheral = seen[peer]?.peripheral else {
                if case .read(let id) = attributes.valueArrived(token, .failed) {
                    post { [self] in events?.radioValue(peer, id, .failure(.peripheralDisconnected)) }
                }
                return
            }
            if let characteristic = token.object as? CBCharacteristic {
                peripheral.readValue(for: characteristic)
            } else if let descriptor = token.object as? CBDescriptor {
                peripheral.readValue(for: descriptor)
            }
        }
    }

    func write(_ peer: PeerKey, _ attribute: AttributeID, _ value: [UInt8], withResponse: Bool) {
        assertOnQueue()
        guard !released else { return }
        switch attributes.write(peer, attribute, withResponse: withResponse) {
        case .refuse(let error):
            guard withResponse else { return }
            post { [self] in events?.radioWrote(peer, attribute, error ?? .other) }
        case .issue(let token):
            let data = Data(value.prefix(BluetoothLimits.attributeValue))
            guard let peripheral = seen[peer]?.peripheral else {
                if withResponse, let id = attributes.writeAnswered(token) {
                    post { [self] in events?.radioWrote(peer, id, .peripheralDisconnected) }
                }
                return
            }
            if let characteristic = token.object as? CBCharacteristic {
                peripheral.writeValue(data, for: characteristic, type: withResponse ? .withResponse : .withoutResponse)
            } else if withResponse, let descriptor = token.object as? CBDescriptor {
                peripheral.writeValue(data, for: descriptor)
            } else if withResponse, let id = attributes.writeAnswered(token) {
                post { [self] in events?.radioWrote(peer, id, .other) }
            }
        }
    }

    func setNotify(_ peer: PeerKey, _ characteristic: AttributeID, _ on: Bool) {
        assertOnQueue()
        guard !released else { return }
        switch attributes.setNotify(peer, characteristic, on) {
        case .refuse(let error):
            post { [self] in events?.radioNotifyState(peer, characteristic, error) }
        case .issue(let token):
            if let peripheral = seen[peer]?.peripheral, let object = token.object as? CBCharacteristic {
                peripheral.setNotifyValue(on, for: object)
            } else if let id = attributes.notifyAnswered(token) {
                post { [self] in events?.radioNotifyState(peer, id, .other) }
            }
        }
    }

    func readRSSI(_ peer: PeerKey) {
        assertOnQueue()
        guard !released else { return }
        seen[peer]?.peripheral.readRSSI()
    }

    func canSendWriteWithoutResponse(_ peer: PeerKey) -> Bool {
        assertOnQueue()
        return seen[peer]?.peripheral.canSendWriteWithoutResponse ?? false
    }

    func maximumWriteLength(_ peer: PeerKey, withResponse: Bool) -> Int {
        assertOnQueue()
        guard let peripheral = seen[peer]?.peripheral else { return 20 }
        return peripheral.maximumWriteValueLength(for: withResponse ? .withResponse : .withoutResponse)
    }

    // MARK: What the attribution says

    private func perform(_ actions: [RadioAttribution.Action]) {
        for action in actions {
            switch action {
            case .connectPeripheral(let peer):
                if let peripheral = seen[peer]?.peripheral { manager?.connect(peripheral, options: nil) }
            case .cancelPeripheralConnection(let peer):
                // The link is the bridge's no more: what its ids named is gone.
                attributes.peerEnded(peer)
                writeLengths[peer] = nil
                if let peripheral = seen[peer]?.peripheral { manager?.cancelPeripheralConnection(peripheral) }
            case .startChain(let peer):
                startChain(peer)
            case .abandonChain(let peer):
                dropChain(peer)
            }
        }
    }

    /// Reports wait in the attribution until the radio says them from the queue, never from inside a call of the
    /// bridge.
    private func scheduleReports() {
        guard attribution.hasReports, !reportsScheduled else { return }
        reportsScheduled = true
        queue.async { [weak self] in
            guard let self else { return }
            reportsScheduled = false
            guard !released else { return }
            deliverReports()
        }
    }

    private func deliverReports() {
        for report in attribution.takeReports() {
            guard !released else { return }
            switch report {
            case .connected(let peer, let operation): events?.radioConnected(peer, operation)
            case .connectFailed(let peer, let operation, let error): events?.radioConnectFailed(peer, operation, error)
            case .disconnected(let peer, let operation, let error): events?.radioDisconnected(peer, operation, error)
            case .discovered(let peer, let operation, let result): events?.radioDiscovered(peer, operation, result)
            }
        }
        activity?()
    }

    private func post(_ work: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self, !released else { return }
            work()
            activity?()
        }
    }

    // MARK: Peripherals

    private func knownPeripheral(_ peer: PeerKey) -> CBPeripheral? {
        if let sighting = seen[peer] { return sighting.peripheral }
        guard let manager, let peripheral = manager.retrievePeripherals(withIdentifiers: [RadioMapping.identifier(of: peer)]).first
        else { return nil }
        return remember(peripheral) ? peripheral : nil
    }

    /// Keeps the peripheral, up to `BluetoothLimits.peerKeys` of them: the oldest sighting with nothing live goes.
    @discardableResult
    private func remember(_ peripheral: CBPeripheral) -> Bool {
        let key = RadioMapping.peerKey(peripheral.identifier)
        let now = clock()
        if seen[key] != nil {
            seen[key]?.at = now
            return true
        }
        if seen.count >= BluetoothLimits.peerKeys {
            let idle = seen.filter { $0.value.peripheral.state == .disconnected && !attribution.isBusy($0.key) }
            guard let victim = idle.min(by: { $0.value.at < $1.value.at }) else { return false }
            victim.value.peripheral.delegate = nil
            seen[victim.key] = nil
            writeLengths[victim.key] = nil
            facts.peripheralsEvicted += 1
        }
        peripheral.delegate = self
        seen[key] = Sighting(peripheral: peripheral, at: now)
        return true
    }

    // MARK: Discovery

    private func startChain(_ peer: PeerKey) {
        guard let peripheral = seen[peer]?.peripheral, peripheral.state == .connected else {
            perform(attribution.chainEnded(peer, .failure(.peripheralDisconnected)))
            return
        }
        var chain = DiscoveryChain<RadioToken>(peerName: peripheral.name)
        let step = chain.start()
        chains[peer] = chain
        issue(step, on: peripheral)
    }

    private func dropChain(_ peer: PeerKey) {
        guard let chain = chains.removeValue(forKey: peer) else { return }
        chainCounters.add(chain.counters)
    }

    private func issue(_ step: DiscoveryChain<RadioToken>.Step, on peripheral: CBPeripheral) {
        switch step {
        case .discoverServices:
            peripheral.discoverServices(nil)
        case .discoverIncludedServices(let token):
            if let service = token.object as? CBService { peripheral.discoverIncludedServices(nil, for: service) }
        case .discoverCharacteristics(let token):
            if let service = token.object as? CBService { peripheral.discoverCharacteristics(nil, for: service) }
        case .discoverDescriptors(let token):
            if let characteristic = token.object as? CBCharacteristic { peripheral.discoverDescriptors(for: characteristic) }
        }
    }

    /// Hands the chain a callback and does what it says next.
    private func step(
        _ peripheral: CBPeripheral, _ body: (inout DiscoveryChain<RadioToken>) -> DiscoveryChain<RadioToken>.Outcome
    ) {
        let peer = RadioMapping.peerKey(peripheral.identifier)
        guard var chain = chains[peer] else { return }
        let outcome = body(&chain)
        chains[peer] = chain
        switch outcome {
        case .next(let step):
            issue(step, on: peripheral)
        case .finished(let tree):
            dropChain(peer)
            let result = attributes.install(peer, tree)
            sampleWriteLength(peer, peripheral, afterDiscovery: true)
            perform(attribution.chainEnded(peer, result))
        case .failed(let error):
            dropChain(peer)
            perform(attribution.chainEnded(peer, .failure(error)))
        case .unsolicited:
            break
        }
    }

    /// The most the radio writes in one operation, for the report: at the connection, and after the first discovery.
    private func sampleWriteLength(_ peer: PeerKey, _ peripheral: CBPeripheral, afterDiscovery: Bool) {
        let withResponse = peripheral.maximumWriteValueLength(for: .withResponse)
        let withoutResponse = peripheral.maximumWriteValueLength(for: .withoutResponse)
        for value in [withResponse, withoutResponse] {
            facts.writeLengthSmallest = min(facts.writeLengthSmallest ?? value, value)
            facts.writeLengthLargest = max(facts.writeLengthLargest ?? value, value)
        }
        if afterDiscovery {
            if let before = writeLengths[peer], withResponse > before.withResponse || withoutResponse > before.withoutResponse {
                facts.writeLengthGrew += 1
            }
        } else {
            writeLengths[peer] = (withResponse, withoutResponse)
        }
    }

    // MARK: CBCentralManagerDelegate

    /// A callback of Core Bluetooth: on the queue, ignored once released, and followed by what it caused.
    private func callback(_ body: () -> Void) {
        assertOnQueue()
        guard !released else { return }
        body()
        deliverReports()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        callback {
            guard let power = RadioMapping.power(central.state) else { return }
            let wasOn = iosPower == .on
            iosPower = power
            if power == .on {
                attribution.powerOn()
            } else if wasOn {
                // What the attribution held is over, and what ids named is gone; Core Bluetooth stopped the scan.
                perform(attribution.powerLeftOn())
                for peer in Array(seen.keys) {
                    attributes.peerEnded(peer)
                    dropChain(peer)
                }
                writeLengths.removeAll()
            }
            events?.radioPower(power)
        }
    }

    func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        callback {
            guard remember(peripheral) else { return }
            let mapped = RadioMapping.advertisement(
                peer: RadioMapping.peerKey(peripheral.identifier), data: advertisementData, rssi: RSSI)
            facts.advertisementsMapped += 1
            facts.advertisementFieldsOmitted += mapped.omitted
            events?.radioAdvertisement(mapped.advertisement)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        callback {
            let peer = RadioMapping.peerKey(peripheral.identifier)
            perform(attribution.didConnect(peer))
            sampleWriteLength(peer, peripheral, afterDiscovery: false)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        callback {
            let peer = RadioMapping.peerKey(peripheral.identifier)
            perform(attribution.didFailToConnect(peer, RadioMapping.error(error) ?? .connectionFailed))
            attributes.peerEnded(peer)
            writeLengths[peer] = nil
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        callback {
            let peer = RadioMapping.peerKey(peripheral.identifier)
            let state = RadioMapping.peripheralState(peripheral.state)
            perform(attribution.didDisconnect(peer, RadioMapping.error(error), state: state))
            // A disconnection while the peripheral says connected belongs to an earlier connection: the current
            // one, and what its ids name, stand.
            guard state != .connected else { return }
            attributes.peerEnded(peer)
            dropChain(peer)
            writeLengths[peer] = nil
        }
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        callback {
            let all = peripheral.services ?? []
            let infos = all.prefix(BluetoothLimits.tableServices).compactMap { service in
                RadioMapping.uuid(service.uuid).map { DiscoveryChain<RadioToken>.ServiceInfo(token: RadioToken(service), uuid: $0) }
            }
            step(peripheral) { $0.servicesDiscovered(Array(infos), total: all.count, error: RadioMapping.error(error)) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverIncludedServicesFor service: CBService, error: (any Error)?) {
        callback {
            let all = service.includedServices ?? []
            let infos = all.prefix(BluetoothLimits.tableServices).compactMap { included in
                RadioMapping.uuid(included.uuid).map { DiscoveryChain<RadioToken>.ServiceInfo(token: RadioToken(included), uuid: $0) }
            }
            step(peripheral) {
                $0.includedServicesDiscovered(
                    for: RadioToken(service), Array(infos), total: all.count, error: RadioMapping.error(error))
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        callback {
            let all = service.characteristics ?? []
            let infos = all.prefix(BluetoothLimits.attributeHandles / 2).compactMap { characteristic in
                RadioMapping.uuid(characteristic.uuid).map {
                    DiscoveryChain<RadioToken>.CharacteristicInfo(
                        token: RadioToken(characteristic), uuid: $0, properties: RadioMapping.properties(characteristic.properties))
                }
            }
            step(peripheral) {
                $0.characteristicsDiscovered(
                    for: RadioToken(service), Array(infos), total: all.count, error: RadioMapping.error(error))
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: (any Error)?) {
        callback {
            let all = characteristic.descriptors ?? []
            let infos = all.prefix(BluetoothLimits.descriptorsPerCharacteristic).compactMap { descriptor in
                RadioMapping.uuid(descriptor.uuid).map { DiscoveryChain<RadioToken>.DescriptorInfo(token: RadioToken(descriptor), uuid: $0) }
            }
            step(peripheral) {
                $0.descriptorsDiscovered(
                    for: RadioToken(characteristic), Array(infos), total: all.count, error: RadioMapping.error(error))
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        callback { value(peripheral, RadioToken(characteristic), RadioMapping.bytes(characteristic.value), error) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: (any Error)?) {
        callback {
            let mapped = RadioMapping.descriptorValue(descriptor.value)
            switch mapped.kind {
            case .string: facts.descriptorValuesString += 1
            case .number: facts.descriptorValuesNumber += 1
            case .data: facts.descriptorValuesData += 1
            case .other: facts.descriptorValuesOther += 1
            }
            value(peripheral, RadioToken(descriptor), mapped.bytes, error)
        }
    }

    /// A value of a characteristic or a descriptor: the answer to the oldest read of it, else a notification.
    private func value(_ peripheral: CBPeripheral, _ token: RadioToken, _ bytes: [UInt8], _ error: (any Error)?) {
        let peer = RadioMapping.peerKey(peripheral.identifier)
        let mapped = RadioMapping.error(error)
        let outcome: RadioAttributes<RadioToken>.ReadOutcome
        if let code = RadioMapping.attCode(error) {
            outcome = .attError(code)
        } else {
            outcome = error == nil ? .value : .failed
        }
        switch attributes.valueArrived(token, outcome) {
        case .read(let id):
            events?.radioValue(peer, id, mapped.map { Result<[UInt8], RadioError>.failure($0) } ?? .success(bytes))
        case .notification(let id):
            // An error with no read to answer says nothing the bridge could use.
            if mapped == nil { events?.radioValue(peer, id, .success(bytes)) }
        case .unmatched:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        callback { written(peripheral, RadioToken(characteristic), error) }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: (any Error)?) {
        callback { written(peripheral, RadioToken(descriptor), error) }
    }

    private func written(_ peripheral: CBPeripheral, _ token: RadioToken, _ error: (any Error)?) {
        guard let id = attributes.writeAnswered(token) else { return }
        events?.radioWrote(RadioMapping.peerKey(peripheral.identifier), id, RadioMapping.error(error))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) {
        callback {
            guard let id = attributes.notifyAnswered(RadioToken(characteristic)) else { return }
            events?.radioNotifyState(RadioMapping.peerKey(peripheral.identifier), id, RadioMapping.error(error))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        callback { events?.radioServicesChanged(RadioMapping.peerKey(peripheral.identifier)) }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        callback { events?.radioReadyToWriteWithoutResponse(RadioMapping.peerKey(peripheral.identifier)) }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: (any Error)?) {
        callback {
            guard error == nil else { return }
            events?.radioRSSI(RadioMapping.peerKey(peripheral.identifier), Int8(clamping: RSSI.intValue))
        }
    }
}

#endif
