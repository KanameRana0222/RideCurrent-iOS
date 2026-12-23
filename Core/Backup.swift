import Foundation
import CryptoKit

struct Backup {
    private let file: URL
    init(name: String, directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) {
        let id = SHA256.hash(data: Data(name.uppercased().utf8)).map { String(format: "%02x", $0) }.joined()
        file = directory.appendingPathComponent(id + ".json")
    }
    func load() throws -> [Field:Int] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        return try JSONDecoder().decode([Field:Int].self, from: Data(contentsOf: file))
    }
    func save(_ info: VehicleInfo) -> Bool {
        do {
            var original = try load()
            for field in Field.writable where original[field] == nil && field.voltage(info[field]) != nil {
                original[field] = info[field]
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(original).write(to: file, options: .atomic)
            return try load() == original
        } catch { return false }
    }
}
