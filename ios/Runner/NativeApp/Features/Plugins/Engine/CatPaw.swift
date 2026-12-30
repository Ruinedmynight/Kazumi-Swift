import Foundation
import CryptoKit
#if os(iOS) && !targetEnvironment(macCatalyst)
import NodeMobile
#endif

struct CatPawError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct CatPawSite: Decodable, Identifiable, Sendable {
    let key: String
    let name: String
    var id: String { key }
}

struct CatPawMedia: Decodable, Sendable {
    let url: String
    let headers: [String: String]
}

struct CatPawSource: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String

    var folder: URL { Self.root.appendingPathComponent(id) }
    static var root: URL {
        URL.applicationSupportDirectory.appending(path: "Kazumi/CatPaw", directoryHint: .isDirectory)
    }

    static func installed() -> [Self] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { dir -> Self? in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("source.json")),
                  let source = try? JSONDecoder().decode(Self.self, from: data),
                  source.id == dir.lastPathComponent else { return nil }
            return source
        }.sorted { $0.name < $1.name }
    }

    static func install(address: String, name: String) async throws -> Self {
        guard var parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", parts.host != nil, parts.user == nil, parts.password == nil,
              let original = parts.url else { throw CatPawError("请输入 HTTPS 脚本地址") }
        var expected: String?
        if parts.path.lowercased().hasSuffix(".js.md5") {
            let checksum = try await download(original, limit: 1024)
            let text = String(decoding: checksum, as: UTF8.self)
            expected = text.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() }
            guard expected?.count == 32 else { throw CatPawError("校验文件格式无效") }
            parts.percentEncodedPath.removeLast(4)
        }
        guard parts.path.lowercased().hasSuffix(".js"), let url = parts.url else {
            throw CatPawError("地址应指向 index.js 或 index.js.md5")
        }
        let data = try await download(url, limit: 32 << 20)
        if let expected, hex(Insecure.MD5.hash(data: data)) != expected {
            throw CatPawError("脚本与 MD5 文件不匹配，已取消安装")
        }
        return try save(data, name: name.isEmpty ? (url.host ?? "猫爪") : name)
    }

    static func install(file: URL, name: String) async throws -> Self {
        let granted = file.startAccessingSecurityScopedResource()
        defer { if granted { file.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let limit = 32 << 20
        guard let data = try handle.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
            throw CatPawError("请选择不超过 32 MB 的 JS 脚本")
        }
        return try save(data, name: name.isEmpty ? file.deletingPathExtension().lastPathComponent : name)
    }

    private static func save(_ data: Data, name: String) throws -> Self {
        let id = hex(SHA256.hash(data: data))
        let source = Self(id: id, name: name)
        let fm = FileManager.default
        var folder = source.folder
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try data.write(to: folder.appendingPathComponent("index.js"), options: .atomic)
        let settings = folder.appendingPathComponent("settings.json")
        if !fm.fileExists(atPath: settings.path) { try Data("{}".utf8).write(to: settings, options: .atomic) }
        if let existing = installed().first(where: { $0.id == id }) { return existing }
        try JSONEncoder().encode(source).write(to: folder.appendingPathComponent("source.json"), options: .atomic)
        return source
    }

    private static func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func download(_ url: URL, limit: Int) async throws -> Data {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: URLRequest(url: url, timeoutInterval: 45))
        guard response.url?.scheme == "https", let http = response as? HTTPURLResponse,
              http.statusCode == 200, response.expectedContentLength <= Int64(limit) else {
            throw CatPawError("脚本下载失败或文件过大")
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw CatPawError("文件过大") }
            data.append(byte)
        }
        guard !data.isEmpty else { throw CatPawError("文件为空") }
        return data
    }

    func plugin(for site: CatPawSite) -> Plugin {
        let suffix = SHA256.hash(data: Data(site.key.utf8)).prefix(3)
        return Plugin(api: "1", type: "catpaw", name: "\(site.name) · \(name) [\(id.prefix(6))-\(Self.hex(suffix))]",
                      version: "1", useWebview: false, baseUrl: id, searchURL: site.key)
    }
}

extension Plugin {
    var isCatPaw: Bool { type == "catpaw" }
}

actor CatPawHost {
    static let shared = CatPawHost()
    private let secret = UUID().uuidString
    private let session = URLSession(configuration: .ephemeral)
    private var launched = false
    private var endpoint: URL?

    private func launch(_ args: [String]) {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let thread = Thread {
            // Node expects writable, contiguous argv storage for the lifetime of the runtime.
            var storage = args.flatMap { $0.utf8CString }
            storage.withUnsafeMutableBufferPointer { buffer in
                var offset = 0
                var argv: [UnsafeMutablePointer<CChar>?] = []
                for arg in args {
                    argv.append(buffer.baseAddress?.advanced(by: offset))
                    offset += arg.utf8.count + 1
                }
                argv.append(nil)
                _ = node_start(Int32(args.count), &argv)
            }
        }
        thread.stackSize = 8 << 20
        thread.start()
        #endif
    }

    private func connect() async throws -> URL {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if let endpoint { return endpoint }
        let root = CatPawSource.root
        let ready = root.appendingPathComponent("host.port")
        if !launched {
            guard let script = Bundle.main.path(forResource: "Host", ofType: "cjs") else {
                throw CatPawError("缺少猫爪运行环境")
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: ready)
            let args = ["node", script, root.path, secret, ready.path]
            launch(args)
            launched = true
        }
        for _ in 0..<150 {
            if let raw = try? String(contentsOf: ready, encoding: .utf8), let port = UInt16(raw),
               let url = URL(string: "http://127.0.0.1:\(port)/") {
                endpoint = url
                return url
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CatPawError("本机 Node.js 启动超时")
        #else
        throw CatPawError("当前平台不支持本机猫爪源")
        #endif
    }

    func call<T: Decodable & Sendable>(_ action: String, id: String, site: String = "", value: String = "") async throws -> T {
        guard id.count == 64, id.allSatisfy(\.isHexDigit),
              FileManager.default.fileExists(atPath: CatPawSource.root.appending(path: id + "/source.json").path)
        else { throw CatPawError("请先手动安装并信任该猫爪源") }
        let url = try await connect()
        var request = URLRequest(url: url, timeoutInterval: action == "sites" || action == "website" ? 100 : 45)
        request.httpMethod = "POST"
        request.setValue(secret, forHTTPHeaderField: "X-Kazumi-Key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["action": action, "id": id, "site": site, "value": value])
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw CatPawError(String(decoding: data.prefix(256), as: UTF8.self))
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func stop(_ id: String) async throws {
        guard launched else { return }
        let _: [String: String] = try await call("stop", id: id)
    }

    func play(_ plugin: Plugin, episode: String) async throws -> CatPawMedia {
        try await call("play", id: plugin.baseUrl, site: plugin.searchURL, value: episode)
    }
}
