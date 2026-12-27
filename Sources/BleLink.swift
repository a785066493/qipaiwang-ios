import Foundation
import CoreBluetooth

// MARK: - iOS 蓝牙联机（BLE GATT 通道）
/// iOS 拿不到经典蓝牙 RFCOMM，这里用 BLE：房主当外设广播服务，客人当中心扫描连接。
/// 帧格式与 TCP 通道完全一致（JSON + '\n'），只是按 MTU 切片传输，收端按 '\n' 拼回。
/// 服务 UUID 固定，安卓/电脑端将来接 BLE 时按同一套 UUID 与分帧规则实现即可。

let PK_BLE_SVC = CBUUID(string: "7A1E0001-0B6C-4E58-9C2A-5D3F1B7E0A01")
let PK_BLE_RX  = CBUUID(string: "7A1E0002-0B6C-4E58-9C2A-5D3F1B7E0A01") // 客人写入
let PK_BLE_TX  = CBUUID(string: "7A1E0003-0B6C-4E58-9C2A-5D3F1B7E0A01") // 房主通知

final class PKBle: NSObject {

    static let shared = PKBle()

    var onHostJoin: ((Int) -> Void)?
    var onHostLine: ((Int, String) -> Void)?
    var onHostLeave: ((Int, String) -> Void)?
    var onFound: ((String, String) -> Void)?
    var onScanEnd: (() -> Void)?
    var onConnected: (() -> Void)?
    var onConnectFail: ((String) -> Void)?
    var onClientLine: ((String) -> Void)?
    var onClientLost: ((String) -> Void)?
    var onStateChanged: (() -> Void)?

    private var pm: CBPeripheralManager?
    private var cm: CBCentralManager?
    private var tx: CBMutableCharacteristic?
    private var advName = "玩家"
    private var wantAdv = false
    private var built = false
    private var seq = 0

    private final class Sub {
        let id: Int
        var buf = Data()
        init(_ i: Int) { id = i }
    }
    private var subs: [UUID: Sub] = [:]
    private var centrals: [UUID: CBCentral] = [:]
    // 房主发数据的待发队列：updateValue 返回 false（发送窗口满）时先攒着，等 peripheralManagerIsReady 再续传
    private var txQ: [UUID: [Data]] = [:]

    private var cache: [UUID: CBPeripheral] = [:]
    private var scanTimer: Timer?
    private var scanning = false

    private var target: CBPeripheral?
    private var rx: CBCharacteristic?
    private var cliBuf = Data()
    private var cliReady = false
    private var cliQ: [Data] = []
    private var cliWriting = false
    private var cliKey: UInt64 = 0

    var isOn: Bool {
        if let p = pm, p.state == .poweredOn { return true }
        if let c = cm, c.state == .poweredOn { return true }
        return false
    }

    var stateText: String {
        let st = pm?.state ?? cm?.state ?? .unknown
        switch st {
        case .poweredOn: return "on"
        case .poweredOff: return "off"
        case .unauthorized: return "denied"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        default: return "unknown"
        }
    }

    // MARK: 启动

    func boot() {
        if cm == nil { cm = CBCentralManager(delegate: self, queue: nil) }
        if pm == nil { pm = CBPeripheralManager(delegate: self, queue: nil) }
    }

    /// 等蓝牙就绪（首次创建管理器时状态是 unknown，要等系统回调 poweredOn）
    func whenOn(timeout: Double, done: @escaping (Bool) -> Void) {
        boot()
        if isOn { done(true); return }
        if !Thread.isMainThread { DispatchQueue.main.async { self.whenOn(timeout: timeout, done: done) }; return }
        let start = Date()
        func poll() {
            if self.isOn { done(true); return }
            if Date().timeIntervalSince(start) > timeout { done(false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { poll() }
        }
        poll()
    }

    // MARK: 房主（外设）

    func startAdvertise(name: String) {
        if !Thread.isMainThread { DispatchQueue.main.async { self.startAdvertise(name: name) }; return }
        boot()
        advName = name.isEmpty ? "玩家" : name
        wantAdv = true
        if !built { buildService(); return }
        startAdvNow()
    }

    private func buildService() {
        guard let pm = pm, pm.state == .poweredOn else { return }
        let notify = CBMutableCharacteristic(type: PK_BLE_TX,
                                             properties: [.notify],
                                             value: nil,
                                             permissions: [.readable])
        let write = CBMutableCharacteristic(type: PK_BLE_RX,
                                            properties: [.write, .writeWithoutResponse],
                                            value: nil,
                                            permissions: [.writeable])
        let svc = CBMutableService(type: PK_BLE_SVC, primary: true)
        svc.characteristics = [notify, write]
        tx = notify
        pm.removeAllServices()
        pm.add(svc)
        built = true
    }

    private func startAdvNow() {
        guard wantAdv, let pm = pm, pm.state == .poweredOn, tx != nil else { return }
        pm.stopAdvertising()
        pm.startAdvertising([
            CBAdvertisementDataLocalNameKey: advName,
            CBAdvertisementDataServiceUUIDsKey: [PK_BLE_SVC]
        ])
    }

    func stopAdvertise() {
        if !Thread.isMainThread { DispatchQueue.main.async { self.stopAdvertise() }; return }
        wantAdv = false
        pm?.stopAdvertising()
        let ids = subs.values.map { $0.id }
        subs.removeAll()
        centrals.removeAll()
        txQ.removeAll()
        for id in ids { onHostLeave?(id, "房主关闭了房间") }
    }

    func hostSend(id: Int, line: String) {
        if !Thread.isMainThread { DispatchQueue.main.async { self.hostSend(id: id, line: line) }; return }
        guard let key = subs.first(where: { $0.value.id == id })?.key else { return }
        let data = Data((line + "\n").utf8)
        let cap = txCap(key)
        var off = 0
        while off < data.count {
            let end = min(off + cap, data.count)
            txQ[key, default: []].append(data.subdata(in: off..<end))
            off = end
        }
        flush(key)
    }

    /// 这条链路一次能带的字节数（按协商出来的 MTU 走，别硬写 180 撑爆对方）
    private func txCap(_ key: UUID) -> Int {
        let most = centrals[key]?.maximumUpdateValueLength ?? 180
        return max(20, min(180, most))
    }

    /// 把待发队列往这条链路上推，推不动就停下等 ready 回调，绝不丢数据
    private func flush(_ key: UUID) {
        guard let pm = pm, pm.state == .poweredOn, let t = tx, let central = centrals[key] else { return }
        guard var q = txQ[key], !q.isEmpty else { return }
        let cap = txCap(key)
        var rounds = 0
        while !q.isEmpty, rounds < 64 {
            rounds += 1
            var chunk = q[0]
            if chunk.count > cap {
                // MTU 变小了：这条切一段出去，剩下的留在队头
                q[0] = chunk.subdata(in: cap..<chunk.count)
                chunk = chunk.subdata(in: 0..<cap)
            } else {
                q.removeFirst()
            }
            if !pm.updateValue(chunk, for: t, onSubscribedCentrals: [central]) {
                // 发送窗口满了：这块放回队头，等 peripheralManagerIsReady 再续
                q.insert(chunk, at: 0)
                break
            }
        }
        txQ[key] = q
    }

    private func flushAll() {
        for k in txQ.keys { flush(k) }
    }

    func kick(id: Int) {
        if !Thread.isMainThread { DispatchQueue.main.async { self.kick(id: id) }; return }
        guard let key = subs.first(where: { $0.value.id == id })?.key else { return }
        hostSend(id: id, line: "{\"t\":\"kick\"}")
        txQ.removeValue(forKey: key)
        subs.removeValue(forKey: key)
        centrals.removeValue(forKey: key)
        onHostLeave?(id, "被房主请出房间")
    }

    private func ingest(_ centralID: UUID, _ d: Data) {
        var sub = subs[centralID]
        if sub == nil {
            seq += 1
            let s = Sub(1000 + seq)
            subs[centralID] = s
            sub = s
            onHostJoin?(s.id)
        }
        guard let cur = sub else { return }
        cur.buf.append(d)
        let nl = Data([0x0A])
        while let r = cur.buf.range(of: nl) {
            let chunk = cur.buf.subdata(in: cur.buf.startIndex..<r.lowerBound)
            cur.buf.removeSubrange(cur.buf.startIndex...r.lowerBound)
            var line = String(data: chunk, encoding: .utf8) ?? ""
            if line.hasSuffix("\r") { line.removeLast() }
            if line.isEmpty || line == "\u{01}" { continue }
            onHostLine?(cur.id, line)
        }
        if cur.buf.count > 1_000_000 { cur.buf = Data() }
    }

    // MARK: 客人（中心）

    func startScan(sec: Double) {
        if !Thread.isMainThread { DispatchQueue.main.async { self.startScan(sec: sec) }; return }
        boot()
        stopScanQuiet()
        guard let cm = cm, cm.state == .poweredOn else {
            onScanEnd?()
            return
        }
        scanCache()
        scanning = true
        cm.scanForPeripherals(withServices: [PK_BLE_SVC],
                              options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        scanTimer?.invalidate()
        scanTimer = Timer.scheduledTimer(withTimeInterval: max(3, sec), repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.scanning = false
            self.cm?.stopScan()
            self.onScanEnd?()
        }
    }

    private func scanCache() {}

    private func stopScanQuiet() {
        scanTimer?.invalidate()
        scanTimer = nil
        if scanning { cm?.stopScan(); scanning = false }
    }

    func connect(addr: String) {
        if !Thread.isMainThread { DispatchQueue.main.async { self.connect(addr: addr) }; return }
        boot()
        guard let cm = cm else { onConnectFail?("蓝牙初始化失败"); return }
        guard cm.state == .poweredOn else {
            onConnectFail?(cm.state == .unauthorized ? "没有蓝牙权限：到 设置 → 隐私与安全性 → 蓝牙 里打开" : "蓝牙没打开，先到控制中心把蓝牙开起来")
            return
        }
        stopScanQuiet()
        guard let u = UUID(uuidString: addr) else {
            onConnectFail?("配对信息不对，让对方重新开一次蓝牙房间")
            return
        }
        var per = cache[u]
        if per == nil { per = cm.retrievePeripherals(withIdentifiers: [u]).first }
        guard let p = per else {
            onConnectFail?("没找到这台设备，靠近一点再搜一次")
            return
        }
        p.delegate = self
        target = p
        cliReady = false
        cliBuf = Data()
        cm.connect(p, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self, let t = self.target, t.state != .connected, !self.cliReady else { return }
            self.cm?.cancelPeripheralConnection(t)
            self.target = nil
            self.onConnectFail?("蓝牙连接超时，靠近一点再试")
        }
    }

    func clientSend(line: String) {
        if !Thread.isMainThread { DispatchQueue.main.async { self.clientSend(line: line) }; return }
        guard let p = target, rx != nil, p.state == .connected else { return }
        let data = Data((line + "\n").utf8)
        let cap = max(20, p.maximumWriteValueLength(for: .withResponse))
        var off = 0
        while off < data.count {
            let end = min(off + cap, data.count)
            cliQ.append(data.subdata(in: off..<end))
            off = end
        }
        pumpClient()
    }

    /// 一条一条带应答地写：iOS 的 withoutResponse 写快了会被系统直接丢掉（发长语音就断），
    /// 所以统一按「带应答 + 等回调」串行发，丢一块就重发一块
    private func pumpClient() {
        guard !cliWriting, let p = target, let ch = rx, p.state == .connected else { return }
        guard !cliQ.isEmpty else { return }
        cliWriting = true
        let chunk = cliQ[0]
        p.writeValue(chunk, for: ch, type: .withResponse)
        cliKey = cliKey &+ 1
        let me = cliKey
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self, self.cliWriting, self.cliKey == me else { return }
            self.cliWriting = false
            self.pumpClient()          // 兜底：对方没回写应答，也继续往下发，别把队列卡死
        }
    }

    func clientClose(quiet: Bool) {
        if !Thread.isMainThread { DispatchQueue.main.async { self.clientClose(quiet: quiet) }; return }
        cliQ.removeAll()
        cliWriting = false
        cliKey = cliKey &+ 1
        if let p = target { cm?.cancelPeripheralConnection(p) }
        target = nil
        rx = nil
        cliReady = false
        cliBuf = Data()
        if !quiet { onClientLost?("已离开房间") }
    }

    func clientBye(_ line: String) {
        clientSend(line: line)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.clientClose(quiet: true)
        }
    }

    private func ingestClient(_ d: Data) {
        cliBuf.append(d)
        let nl = Data([0x0A])
        while let r = cliBuf.range(of: nl) {
            let chunk = cliBuf.subdata(in: cliBuf.startIndex..<r.lowerBound)
            cliBuf.removeSubrange(cliBuf.startIndex...r.lowerBound)
            var line = String(data: chunk, encoding: .utf8) ?? ""
            if line.hasSuffix("\r") { line.removeLast() }
            if line.isEmpty || line == "\u{01}" { continue }
            onClientLine?(line)
        }
        if cliBuf.count > 1_000_000 { cliBuf = Data() }
    }
}

// MARK: - 外设端回调

extension PKBle: CBPeripheralManagerDelegate {

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        onStateChanged?()
        if peripheral.state == .poweredOn {
            if !built { buildService() }
            if wantAdv { startAdvNow() }
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if error == nil, wantAdv { startAdvNow() }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for r in requests {
            centrals[r.central.identifier] = r.central
            if r.characteristic.uuid == PK_BLE_RX, let d = r.value { ingest(r.central.identifier, d) }
            peripheral.respond(to: r, withResult: .success)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == PK_BLE_TX else { return }
        centrals[central.identifier] = central
        if subs[central.identifier] == nil {
            seq += 1
            let s = Sub(1000 + seq)
            subs[central.identifier] = s
            onHostJoin?(s.id)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard characteristic.uuid == PK_BLE_TX else { return }
        if let s = subs.removeValue(forKey: central.identifier) {
            txQ.removeValue(forKey: central.identifier)
            centrals.removeValue(forKey: central.identifier)
            onHostLeave?(s.id, "连接断开")
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        flushAll()
    }
}

// MARK: - 中心端回调

extension PKBle: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onStateChanged?()
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        cache[peripheral.identifier] = peripheral
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? "玩家"
        onFound?(peripheral.identifier.uuidString, name)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        target = peripheral
        peripheral.delegate = self
        peripheral.discoverServices([PK_BLE_SVC])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        target = nil
        onConnectFail?("蓝牙连不上这台设备")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let was = cliReady
        target = nil
        rx = nil
        cliReady = false
        cliQ.removeAll()
        cliWriting = false
        cliKey = cliKey &+ 1
        if was { onClientLost?("与房主的连接断开了") }
    }
}

// MARK: - 外设发现回调（客人侧）

extension PKBle: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let svcs = peripheral.services else {
            onConnectFail?("这台设备的蓝牙服务不完整")
            return
        }
        for s in svcs where s.uuid == PK_BLE_SVC {
            peripheral.discoverCharacteristics([PK_BLE_RX, PK_BLE_TX], for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chs = service.characteristics else { return }
        for c in chs {
            if c.uuid == PK_BLE_TX { peripheral.setNotifyValue(true, for: c) }
            if c.uuid == PK_BLE_RX { rx = c }
        }
        if rx != nil {
            cliReady = true
            onConnected?()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == PK_BLE_RX else { return }
        cliKey = cliKey &+ 1          // 作废那条兜底定时器
        if error == nil, !cliQ.isEmpty { cliQ.removeFirst() }
        cliWriting = false
        pumpClient()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == PK_BLE_TX, characteristic.isNotifying, !cliReady, rx != nil {
            cliReady = true
            onConnected?()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == PK_BLE_TX, let d = characteristic.value else { return }
        ingestClient(d)
    }
}
