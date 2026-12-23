import Foundation

enum Field: Int, CaseIterable, Codable {
    case profile, soc, core, dash, energy, remain, battery, volts, meter, color, center, dis
    case c0e, c0f, c1a, c1e, current

    static let basic = Array(allCases.prefix(through: Field.dis.rawValue))
    static let scan: [Field] = [.c0e,.c0f,.c1a,.core,.c1e]
    static let writable: [Field] = [.dis, .profile]
    static let voltages = [72,60,48]
    static let range = 40...85

    var label: String {
        ["计量档位","计量电量","容量","仪表版本","剩余能量","剩余容量","仪表电量","铅酸电压",
         "计量版本","彩屏版本","中控版本","仪表电压","容量 0E","容量 0F","容量 1A","容量 1E","电流上限"][rawValue]
    }
    var index: UInt8 {
        let indices: Bytes = [0,2,28,0x1a,0x1e,0x44,0xb5,0xb1,0x3d,0xd1,2,0x92,14,15,26,30,0xa6]
        return indices[rawValue]
    }
    var module: UInt8 {
        if self == .center { return 9 }
        return self == .profile || self == .soc || Self.scan.contains(self) ? 16 : 1
    }
    var width: UInt8 { self == .profile || self == .soc ? 1 : 2 }
    var request: Bytes { [90,165,1,62,module,1,index,width] }

    func parse(_ frame: Bytes) -> Int? {
        guard frame.count >= 8, frame[3...6].elementsEqual([module,62,4,index]) else { return nil }
        if self == .current {
            guard frame.count <= 9 else { return nil }
            if frame.count == 8 { return Int(frame[7]) }
        }
        guard frame.count >= 7 + Int(width) else { return nil }
        return Int(frame[7]) + (width == 2 ? Int(frame[8]) << 8 : 0)
    }

    func voltage(_ raw: Int?) -> Int? {
        guard Self.writable.contains(self), let raw, (0...255).contains(raw) else { return nil }
        let i = (raw & 15) - (self == .dis ? 1 : 0)
        return Self.voltages.indices.contains(i) ? Self.voltages[i] : nil
    }

    static func capacity(_ raw: Int?) -> Int? {
        guard let raw, profile.voltage(raw) != nil else { return nil }
        if raw == 0x52 { return 24500 }
        return [20000,10500,18000,36000,10500,26000,14000,38000,
                13000,22000,39000,45000,46000,55000,52000,18000][raw >> 4]
    }

    func describe(_ raw: Int?) -> String {
        guard let raw else { return "—" }
        switch self {
        case .current: return "\(raw) A"
        case .profile, .dis:
            guard let v = voltage(raw) else { return "未知" }
            if self == .profile, let capacity = Self.capacity(raw) {
                return "\(v) V · \(capacity) mAh · 档 \(raw >> 4)"
            }
            return "\(v) V"
        case .soc, .battery: return "\(raw)%"
        case .core, .remain: return "\(raw) mAh"
        case .energy: return "\(raw) Wh"
        case .volts: return String(format: "%.2f V", Double(raw)/100)
        default: return String(format: "0x%04X", raw)
        }
    }
}

struct VehicleInfo: Equatable {
    var values: [Field:Int] = [:]
    var scanned: [Field:Int] = [:]
    subscript(field: Field) -> Int? { values[field] }
    var expected: Int? { Field.capacity(self[.profile]) }
    var needsScan: Bool {
        expected != nil && (![0x286,0x429].contains(self[.meter] ?? -1) || self[.core] != expected)
    }
    var compatible: Int? {
        func valid(_ field: Field) -> Int? {
            guard let n = scanned[field], (5000...100000).contains(n) else { return nil }
            return n
        }
        let a = valid(.c0e), b = valid(.c0f), c = valid(.c1a), d = valid(.core)
        if let a, a == b { return a }
        if [a,b,d].contains(expected) { return expected }
        if let d, d == a || d == b { return d }
        if let c, c == valid(.c1e) { return c }
        return a ?? b ?? d
    }
    var mode: String? {
        guard expected != nil else { return nil }
        let soc = (0...100).contains(self[.soc] ?? -1)
        if soc && self[.core] == expected { return "标准" }
        if compatible != nil && (soc || (0...100).contains(self[.battery] ?? -1)) { return "容量兼容" }
        return nil
    }
    var estimated: Int? {
        guard let energy = self[.energy], let remain = self[.remain], remain >= 500 else { return nil }
        return Field.voltages.first { abs(Double(energy)*1000/Double(remain) - Double($0)) <= 4.5 }
    }
    func blocked(_ name: String, _ field: Field) -> String? {
        if name.uppercased().hasPrefix("N") { return "此序列号的仪表和计量模块仅支持读取" }
        if field.voltage(self[field]) == nil { return "\(field.label)无法识别" }
        if mode == nil { return "计量档位、电量或容量未通过校验" }
        if field == .dis && (self[.dash] != 0x259 || self[.color] != 0x155 ||
            self[.center] != 0x5ca || self[.meter] != 0x429) { return "四项固件版本未匹配已验证组合" }
        return nil
    }
    func sameConfig(_ other: Self) -> Bool {
        let fields: [Field] = [.dis,.profile,.core,.meter,.center,.color,.dash]
        return fields.allSatisfy { self[$0] == other[$0] } && mode == other.mode && compatible == other.compatible
    }
}

struct Change {
    let field: Field
    let target: Int

    func allowed(_ name: String, _ info: VehicleInfo, _ amps: Int?) -> Bool {
        if field == .current { return amps != nil && amps != target && Field.range.contains(target) }
        guard let old = info[field], old != target, info.blocked(name, field) == nil,
              field.voltage(target) != nil else { return false }
        return field == .profile || old >> 4 == target >> 4
    }
    var packet: Bytes {
        var bytes: Bytes = [90,165,field.width,62,field.module,2,field.index,UInt8(target)]
        if field.width == 2 { bytes.append(0) }
        return bytes
    }
}
