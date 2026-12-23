import Foundation

final class Session {
    private enum Phase { case connecting, hello, preparing, confirm, auth, current, info, ready, writing, delay, verify, closed }
    private var phase = Phase.connecting
    private let codec: Codec
    private let manual: Bool
    private var secret: Bytes
    private var serial = Bytes()
    private var buffer = Bytes()
    private var timerID = 0
    private var pending: Change?
    private var written = false
    private var attempts = 0
    private var queue = [Field]()
    private var fresh = VehicleInfo()
    private var samples = [Field:[Int]]()
    private var scanning = false

    let name: String
    var ready: Bool { phase == .ready }
    private(set) var amps: Int?
    private(set) var info = VehicleInfo()
    var send: (Bytes) -> Void = { _ in }
    var update: (String) -> Void = { _ in }
    var disconnected: (String) -> Void = { _ in }
    var backup: (VehicleInfo) -> Bool = { _ in false }
    var schedule: (Int, @escaping () -> Void) -> Void = { ms, action in
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: action)
    }

    init(name: String, key: Bytes?) {
        self.name = name
        codec = Codec(name)
        manual = key != nil
        secret = key ?? (0..<32).map { _ in UInt8.random(in: 0...255) }
    }

    private func run(_ action: () throws -> Void) {
        guard phase != .closed else { return }
        do { try action() } catch { close("协议数据异常，请重新连接") }
    }

    // Only one deadline is active. Late callbacks cannot advance a newer phase.
    private func after(_ ms: Int, _ action: @escaping (Session) throws -> Void) {
        timerID += 1
        let id = timerID
        schedule(ms) { [weak self] in
            guard let self, self.timerID == id else { return }
            self.run { try action(self) }
        }
    }

    private func wait(_ step: Phase, _ message: String, _ ms: Int = 6000) {
        phase = step
        after(ms) { s in
            switch s.phase {
            case .current:
                s.amps = nil
                if s.written { s.finish("电流写入未确认，请重新读取") }
                else { try s.readInfo() }
            case .confirm: s.close("车端确认超时")
            case .auth: s.close("认证超时，请检查密钥或重新配对")
            default: s.close("通信超时，请重新连接")
            }
        }
        update(message)
    }

    func start() { wait(.connecting, "正在连接车辆…", 15000) }
    func connected() {
        guard phase == .connecting else { return }
        wait(.hello, "正在核对序列号…")
        run { send(try codec.hello()) }
    }
    func close(_ message: String = "已断开连接") {
        guard phase != .closed else { return }
        phase = .closed
        timerID += 1
        secret.removeAll()
        disconnected(written ? "\(message)，写入结果未确认，请重新连接读取" : message)
    }

    func receive(_ chunk: Bytes) {
        run {
            buffer += chunk
            while phase != .closed && buffer.count >= Frame.prefix {
                let size = try Frame.packetSize(buffer)
                guard buffer.count >= size else { break }
                let packet = Array(buffer.prefix(size))
                buffer.removeFirst(size)
                try handle(packet)
            }
        }
    }

    private var authFrame: Bytes { Frame.handshake(.auth, serial) }
    private func authenticate() throws {
        codec.session(secret)
        wait(.auth, "正在认证…")
        send(try codec.seal(authFrame))
    }
    private func prepare(_ index: Int) throws {
        if index == 3 {
            codec.session(codec.identity)
            wait(.confirm, "请在 60 秒内按下车辆配对键", 60000)
            send(try codec.seal(Frame.handshake(.setPassword, secret)))
        } else {
            after(510) { try $0.prepare(index + 1) }
            send(try codec.seal(authFrame))
        }
    }

    private func handle(_ packet: Bytes) throws {
        if phase == .hello {
            serial = try codec.identify(packet)
            guard String(bytes: serial, encoding: .ascii)?.uppercased() == name.uppercased() else {
                return close("序列号与所选车辆不符")
            }
            if manual { return try authenticate() }
            codec.session(secret)
            phase = .preparing
            update("正在准备配对…")
            return try prepare(0)
        }
        guard phase != .preparing, phase != .connecting else { return }
        var decoded = try codec.open(packet)
        if decoded == nil && phase == .confirm {
            codec.session(secret)
            decoded = try codec.open(packet)
            if decoded == nil { codec.session(codec.identity) }
        }
        guard let p = decoded else { return }
        switch phase {
        case .confirm where Frame.isReply(p, from: Address.ble, command: .setPassword) && p.count == Frame.header:
            if Frame.status(p) == Frame.success { try authenticate() }
            else if Frame.status(p) != Frame.pending { close("车辆拒绝配对") }
        case .auth where Frame.isReply(p, from: Address.ble, command: .auth):
            guard Frame.status(p) == Frame.success else { return close("认证失败，请检查密钥") }
            secret.removeAll()
            try readCurrent()
        case .current:
            guard let value = Field.current.parse(p) else { return }
            amps = value
            if let pending {
                finish(value == pending.target ? "已写入并核对 \(value) A" : "写入未确认，实际为 \(value) A")
            } else { try readInfo() }
        case .info:
            if let value = queue.first?.parse(p) { try accept(value) }
        case .verify:
            if let value = pending?.field.parse(p) { checked(value) }
        default: break
        }
    }

    func refresh() { if ready { run { try readCurrent() } } }
    private func readCurrent() throws {
        wait(.current, written ? "正在回读电流上限…" : "正在读取电流上限…")
        send(try codec.seal(Field.current.request))
    }

    private func readInfo() throws {
        fresh = VehicleInfo()
        samples.removeAll()
        scanning = false
        queue = Field.basic
        try readNext()
    }
    private func accept(_ raw: Int?) throws {
        let field = queue.removeFirst()
        if let raw {
            if scanning { samples[field, default: []].append(raw) }
            else { fresh.values[field] = raw }
        }
        try readNext()
    }
    private func readNext() throws {
        if queue.isEmpty && !scanning && fresh.needsScan {
            scanning = true
            queue = Field.scan.flatMap { Array(repeating: $0, count: 3) }
        }
        guard let field = queue.first else {
            fresh.scanned = samples.compactMapValues { list in
                list.first { n in list.filter { $0 == n }.count >= 2 }
            }
            return try complete()
        }
        phase = .info
        let stage = written ? "写后核对" : pending != nil ? "写前核对" : scanning ? "容量兼容扫描" : "正在读取"
        update("\(stage) · \(field.label)…")
        after(scanning ? 650 : 3000) { try $0.accept(nil) }
        send(try codec.seal(field.request))
    }

    private func complete() throws {
        let previous = info
        info = fresh
        guard let pending else {
            return finish("已读取 \(info.values.count)/\(Field.basic.count) 项" + (amps == nil ? " · 电流未读到" : ""))
        }
        if written {
            guard info[pending.field] == pending.target else { return finish("写入未确认，请重新读取") }
            if pending.field == .dis { return finish("仪表电压已核对，断电保持仍需验证") }
            return finish(info[.core] == info.expected ? "计量档位和容量已核对" : "计量档位已核对，容量尚未匹配")
        }
        guard previous.sameConfig(info), pending.allowed(name, info, amps) else {
            return finish("配置变化或读取不完整，请重新确认")
        }
        guard backup(info) else { return finish("备份失败，未写入") }
        try write(pending)
    }

    func apply(_ change: Change) {
        guard ready, change.allowed(name, info, amps) else { return }
        pending = change
        run {
            if change.field == .current { try write(change) }
            else { try readInfo() }
        }
    }
    private func write(_ change: Change) throws {
        let packet = try codec.seal(change.packet)
        attempts = 0
        written = true
        wait(.writing, "正在写入\(change.field.label)…")
        send(packet)
    }
    func sent() {
        guard phase == .writing, let pending else { return }
        if pending.field == .current { delay(450) { try $0.readCurrent() } }
        else { delay(pending.field == .dis ? 2200 : 2400) { try $0.verify() } }
    }
    private func delay(_ ms: Int, _ action: @escaping (Session) throws -> Void) {
        phase = .delay
        update("等待车辆更新，准备回读…")
        after(ms, action)
    }
    private func verify() throws {
        guard let pending else { return }
        phase = .verify
        attempts += 1
        after(4500) { $0.checked(nil) }
        send(try codec.seal(pending.field.request))
    }
    private func checked(_ value: Int?) {
        if value == pending?.target { delay(3000) { try $0.readInfo() } }
        else if attempts < 3 { delay(1000) { try $0.verify() } }
        else {
            info = VehicleInfo()
            finish("写入未确认，请重新读取车辆信息")
        }
    }
    private func finish(_ message: String) {
        timerID += 1
        phase = .ready
        written = false
        pending = nil
        update(message)
    }
}
