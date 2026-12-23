import Foundation
import CommonCrypto
import CryptoKit

typealias Bytes = [UInt8]

func parseKey(_ text: String) -> Bytes? {
    guard [32, 64].contains(text.utf8.count), text.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
    let chars = Array(text)
    return stride(from: 0, to: chars.count, by: 2).compactMap { UInt8(String(chars[$0...($0+1)]), radix: 16) }
}

enum CodecError: Error { case malformed, crypto, exhausted }

// 根据 NinebotCrypto (Enc2) 与 BFG 校准逻辑逆向整理；模块名按寄存器用途标注。
enum Address {
    static let client: UInt8 = 0x3E
    static let ble: UInt8 = 0x04
    static let dash: UInt8 = 0x01
    static let meter: UInt8 = 0x10
    static let center: UInt8 = 0x09
}

enum Command: UInt8 {
    case read = 0x01, write = 0x02, readReply = 0x04
    case preComm = 0x5B, setPassword = 0x5C, auth = 0x5D
}

// 5A A5 LEN | SRC DST CMD INDEX | DATA[LEN]；握手应答的 INDEX 表示状态。
enum Frame {
    private static let magic: Bytes = [0x5A, 0xA5]
    static let prefix = 3
    static let header = prefix + 4
    static let tagSize = 4
    static let trailer = tagSize + 2
    static let pending: UInt8 = 0
    static let success: UInt8 = 1

    static func packetSize(_ buffer: Bytes) throws -> Int {
        guard buffer.starts(with: magic) else { throw CodecError.malformed }
        return header + Int(buffer[2]) + trailer
    }

    private static func request(_ module: UInt8, _ command: Command, _ index: UInt8, _ data: Bytes) -> Bytes {
        magic + [UInt8(data.count), Address.client, module, command.rawValue, index] + data
    }

    static func handshake(_ command: Command, _ data: Bytes = []) -> Bytes {
        request(Address.ble, command, 0, data)
    }

    static func read(_ field: Field) -> Bytes {
        request(field.module, .read, field.index, [field.width])
    }

    static func write(_ field: Field, _ value: Int) -> Bytes {
        // 当前可写值均为单字节；双字节寄存器的高字节固定为零。
        var data = Bytes(repeating: 0, count: Int(field.width))
        data[0] = UInt8(value)
        return request(field.module, .write, field.index, data)
    }

    static func isReply(_ frame: Bytes, from module: UInt8, command: Command) -> Bool {
        frame.count >= header && frame[3] == module &&
            frame[4] == Address.client && frame[5] == command.rawValue
    }

    static func status(_ frame: Bytes) -> UInt8 { frame[6] }

    static func value(_ frame: Bytes, for field: Field) -> Int? {
        guard isReply(frame, from: field.module, command: .readReply), frame[6] == field.index else { return nil }
        let size = frame.count - header
        if field == .current {
            guard (1...2).contains(size) else { return nil }
        } else if size < Int(field.width) { return nil }
        return Int(frame[header]) + (field.width == 2 && size >= 2 ? Int(frame[header + 1]) << 8 : 0)
    }
}

// One Enc2 instance per connection. The two peers share a packet counter.
final class Codec {
    let identity: Bytes
    private let fixed = parseKey("97CFB802844143DE56002B3B34780A5D")!
    private var key = Bytes()
    private var challenge = Bytes()
    private var next = 2
    private var lastReceived = -1

    init(_ name: String) {
        identity = Array((Array(name.utf8) + Bytes(repeating: 0, count: 16)).prefix(16))
    }

    private func derive(_ a: Bytes, _ b: Bytes) {
        key = Array(Insecure.SHA1.hash(data: Data(Array(a.prefix(16)) + b)).prefix(16))
    }

    private func aes(_ input: Bytes) throws -> Bytes {
        guard key.count == 16, input.count == 16 else { throw CodecError.crypto }
        var result = Bytes(repeating: 0, count: 16)
        var size = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                             CCOptions(kCCOptionECBMode), key, 16, nil, input, 16, &result, 16, &size)
        guard status == kCCSuccess, size == 16 else { throw CodecError.crypto }
        return result
    }

    private func initial(_ body: Bytes) throws -> Bytes {
        derive(identity, fixed)
        let mask = try aes(fixed)
        return body.indices.map { body[$0] ^ mask[$0 % 16] }
    }

    func hello() throws -> Bytes {
        let frame = Frame.handshake(.preComm)
        let body = Array(frame.dropFirst(Frame.prefix))
        let checksum = ~body.reduce(0) { $0 + Int($1) }
        let tail: Bytes = [0, 0, UInt8(truncatingIfNeeded: checksum), UInt8(truncatingIfNeeded: checksum >> 8), 0, 0]
        return try Array(frame.prefix(Frame.prefix)) + initial(body) + tail
    }

    func identify(_ packet: Bytes) throws -> Bytes {
        let serialStart = Frame.header + 16
        let serialEnd = serialStart + 14
        guard packet.count >= serialEnd + Frame.trailer else { throw CodecError.malformed }
        let body = try initial(Array(packet.dropFirst(Frame.prefix).dropLast(Frame.trailer)))
        let frame = Array(packet.prefix(Frame.prefix)) + body
        guard Frame.isReply(frame, from: Address.ble, command: .preComm) else { throw CodecError.malformed }
        challenge = Array(frame[Frame.header..<serialStart])
        return Array(frame[serialStart..<serialEnd])
    }

    func session(_ password: Bytes) { derive(password, challenge) }

    private func word(_ value: Int) -> Bytes {
        [UInt8(value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    private func block(_ flag: UInt8, _ counter: Int, _ suffix: Int) -> Bytes {
        var result: Bytes = [flag,0,0]
        result += word(counter)
        result += challenge.prefix(8)
        result += [0] + word(suffix)
        return result
    }

    private func transform(_ frame: Bytes, _ counter: Int) throws -> Bytes {
        var result = frame
        for start in stride(from: Frame.prefix, to: frame.count, by: 16) {
            let mask = try aes(block(1, counter, 1 + (start - Frame.prefix) / 16))
            for i in 0..<min(16, frame.count - start) { result[start+i] ^= mask[i] }
        }
        return result
    }

    private func tag(_ frame: Bytes, _ counter: Int) throws -> Bytes {
        var state = try aes(block(89, counter, frame.count - Frame.prefix))
        for start in [0] + Array(stride(from: Frame.prefix, to: frame.count, by: 16)) {
            let count = start == 0 ? Frame.prefix : min(16, frame.count - start)
            for i in 0..<count { state[i] ^= frame[start+i] }
            state = try aes(state)
        }
        let mask = try aes(block(1, counter, 0))
        return (0..<Frame.tagSize).map { state[$0] ^ mask[$0] }
    }

    func seal(_ frame: Bytes) throws -> Bytes {
        guard next <= 65535 else { throw CodecError.exhausted }
        let counter = next
        next += 1
        return try transform(frame, counter) + tag(frame, counter) + word(counter)
    }

    func open(_ packet: Bytes) throws -> Bytes? {
        let end = packet.count - Frame.trailer
        guard end >= Frame.header, Int(packet[2]) == end - Frame.header else { return nil }
        let counter = Int(packet[end + Frame.tagSize]) * 256 + Int(packet[packet.count - 1])
        guard counter > lastReceived else { return nil }
        let frame = try transform(Array(packet.prefix(end)), counter)
        let expected = try tag(frame, counter)
        var diff: UInt8 = 0
        for i in 0..<Frame.tagSize { diff |= expected[i] ^ packet[end+i] }
        guard diff == 0 else { return nil }
        lastReceived = counter
        next = max(next, counter + 1)
        return frame
    }
}
