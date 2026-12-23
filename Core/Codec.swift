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
        let body = try initial([62,4,91,0])
        return [90,165,0] + body + [0,0,0x62,0xff,0,0]
    }

    func identify(_ packet: Bytes) throws -> Bytes {
        guard packet.count >= 43 else { throw CodecError.malformed }
        let body = try initial(Array(packet.dropFirst(3).dropLast(6)))
        guard body.starts(with: [4,62,91]) else { throw CodecError.malformed }
        challenge = Array(body[4..<20])
        return Array(body[20..<34])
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
        for start in stride(from: 3, to: frame.count, by: 16) {
            let mask = try aes(block(1, counter, 1 + (start - 3) / 16))
            for i in 0..<min(16, frame.count - start) { result[start+i] ^= mask[i] }
        }
        return result
    }

    private func tag(_ frame: Bytes, _ counter: Int) throws -> Bytes {
        var state = try aes(block(89, counter, frame.count - 3))
        for start in [0] + Array(stride(from: 3, to: frame.count, by: 16)) {
            let count = start == 0 ? 3 : min(16, frame.count - start)
            for i in 0..<count { state[i] ^= frame[start+i] }
            state = try aes(state)
        }
        let mask = try aes(block(1, counter, 0))
        return (0..<4).map { state[$0] ^ mask[$0] }
    }

    func seal(_ frame: Bytes) throws -> Bytes {
        guard next <= 65535 else { throw CodecError.exhausted }
        let counter = next
        next += 1
        return try transform(frame, counter) + tag(frame, counter) + word(counter)
    }

    func open(_ packet: Bytes) throws -> Bytes? {
        let end = packet.count - 6
        guard end >= 7, Int(packet[2]) == end - 7 else { return nil }
        let counter = Int(packet[end+4]) * 256 + Int(packet[end+5])
        guard counter > lastReceived else { return nil }
        let frame = try transform(Array(packet.prefix(end)), counter)
        let expected = try tag(frame, counter)
        var diff: UInt8 = 0
        for i in 0..<4 { diff |= expected[i] ^ packet[end+i] }
        guard diff == 0 else { return nil }
        lastReceived = counter
        next = max(next, counter + 1)
        return frame
    }
}
