import Foundation
import Combine
import CoreBluetooth

struct Candidate: Identifiable {
    let name: String
    let peripheral: CBPeripheral
    let rssi: Int
    var id: UUID { peripheral.identifier }
}

// All callbacks, deadlines and UI actions run on the main queue.
final class Bluetooth: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published private(set) var status = "请将车辆停稳并靠近车辆"
    @Published private(set) var candidates = [Candidate]()
    @Published private(set) var scanning = false
    @Published private(set) var session: Session?
    @Published private(set) var originals = [Field:Int]()
    @Published var key: Bytes?
    private var central: CBCentralManager?
    private var device: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var queue = [Data]()
    private var inFlight = false
    private var scanTimer: DispatchWorkItem?
    private var wantsScan = false
    private let serviceID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private let txID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private let rxID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    func scan() {
        guard session == nil else { return }
        stopScan()
        candidates = []
        wantsScan = true
        if let central { centralManagerDidUpdateState(central) }
        else { central = CBCentralManager(delegate: self, queue: .main) }
    }

    func stopScan() {
        scanTimer?.cancel()
        wantsScan = false
        if central?.state == .poweredOn { central?.stopScan() }
        if scanning { status = candidates.isEmpty ? "未找到车辆，请靠近后重试" : "请选择车辆序列号" }
        scanning = false
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            guard wantsScan else { return }
            scanning = true
            status = "正在扫描附近车辆…"
            central.scanForPeripherals(withServices: nil)
            let timer = DispatchWorkItem { [weak self] in self?.stopScan() }
            scanTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: timer)
            return
        case .unknown, .resetting:
            if session == nil && !scanning { status = "正在初始化蓝牙…"; return }
            status = "蓝牙正在重置"
        case .unauthorized: status = "请在系统设置 → 隐私与安全性 → 蓝牙中允许访问"
        case .poweredOff: status = "请打开系统蓝牙后重新扫描"
        default: status = "此设备不支持低功耗蓝牙"
        }
        scanning = false
        stopScan()
        candidates = []
        session?.close(status)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard scanning, let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name,
              name.utf8.count == 14, name.utf8.allSatisfy({ (32...126).contains($0) }),
              !candidates.contains(where: { $0.id == peripheral.identifier }) else { return }
        candidates.append(Candidate(name: name, peripheral: peripheral, rssi: RSSI.intValue))
    }

    func connect(_ candidate: Candidate) {
        guard let central, central.state == .poweredOn, session == nil else { return }
        stopScan()
        candidates = []
        let peripheral = candidate.peripheral
        device = peripheral
        peripheral.delegate = self
        let store = Backup(name: candidate.name)
        originals = (try? store.load()) ?? [:]
        let s = Session(name: candidate.name, key: key)
        session = s
        s.update = { [weak self] in self?.status = $0 }
        s.disconnected = { [weak self] in self?.reset($0) }
        s.send = { [weak self] packet in
            self?.queue.append(Data(packet))
            self?.flush()
        }
        s.backup = { [weak self] info in
            guard store.save(info), let values = try? store.load() else { return false }
            self?.originals = values
            return true
        }
        s.start()
        central.connect(peripheral)
    }

    private func reset(_ message: String) {
        if let device {
            device.delegate = nil
            if central?.state == .poweredOn { central?.cancelPeripheralConnection(device) }
        }
        device = nil
        session = nil
        originals = [:]
        tx = nil
        rx = nil
        queue.removeAll()
        inFlight = false
        status = message
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        if peripheral === device { peripheral.discoverServices([serviceID]) }
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if peripheral === device { session?.close("连接失败，请靠近车辆重试") }
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if peripheral === device { session?.close("蓝牙连接已断开") }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === device else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            session?.close("未找到车辆服务"); return
        }
        peripheral.discoverCharacteristics([txID,rxID], for: service)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === device else { return }
        guard error == nil, let tx = service.characteristics?.first(where: { $0.uuid == txID }),
              let rx = service.characteristics?.first(where: { $0.uuid == rxID }),
              tx.properties.contains(.writeWithoutResponse) || tx.properties.contains(.write),
              rx.properties.contains(.notify) else { session?.close("车辆通信通道不兼容"); return }
        self.tx = tx
        self.rx = rx
        peripheral.setNotifyValue(true, for: rx)
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === device, characteristic === rx else { return }
        guard error == nil, characteristic.isNotifying else { session?.close("订阅通知失败"); return }
        session?.connected()
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === device, characteristic === rx else { return }
        guard error == nil, let data = characteristic.value else { session?.close("接收数据失败"); return }
        session?.receive(Bytes(data))
    }

    private func flush() {
        guard let device, let tx, !inFlight, !queue.isEmpty else { return }
        let type: CBCharacteristicWriteType = tx.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        while let data = queue.first {
            guard data.count <= device.maximumWriteValueLength(for: type) else {
                session?.close("蓝牙可发送长度不足"); return
            }
            if type == .withoutResponse && !device.canSendWriteWithoutResponse { return }
            queue.removeFirst()
            inFlight = type == .withResponse
            device.writeValue(data, for: tx, type: type)
            if inFlight { return }
        }
        session?.sent()
    }
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        if peripheral === device { flush() }
    }
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === device, characteristic === tx, inFlight else { return }
        guard error == nil else { session?.close("蓝牙发送失败"); return }
        inFlight = false
        if queue.isEmpty { session?.sent() } else { flush() }
    }
}
