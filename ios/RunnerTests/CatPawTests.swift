import Foundation
import Testing
@testable import Runner

struct CatPawTests {
    @Test("同名站点按源与站点键区分，持久化保留本机标记")
    func roundTrip() {
        let a = CatPawSource(id: String(repeating: "a", count: 64), name: "示例")
        let b = CatPawSource(id: String(repeating: "b", count: 64), name: "示例")
        let site = CatPawSite(key: "alpha", name: "相同站点")
        let rule = a.plugin(for: site)
        #expect(rule.id != b.plugin(for: site).id)
        #expect(rule.id != a.plugin(for: .init(key: "beta", name: site.name)).id)
        let config = RuleExecutionConfig(plugin: Plugin(json: rule.toJSON()))
        #expect(config.isCatPaw)
        #expect(config.baseUrl == a.id)
        #expect(config.searchUrl == site.key)
    }

    @MainActor
    @Test("移除一个源的站点时保留另一源和普通规则")
    func replaceSites() async throws {
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = PluginsController(fileURL: folder.appendingPathComponent("plugins.json"))
        let site = CatPawSite(key: "alpha", name: "站点")
        let a = CatPawSource(id: String(repeating: "a", count: 64), name: "示例")
        let b = CatPawSource(id: String(repeating: "b", count: 64), name: "示例")
        let normal = Plugin(api: "1", name: "普通", version: "1")
        try await controller.updatePlugin(normal)
        try await controller.replaceCatPawSites(id: a.id, rules: [a.plugin(for: site)])
        try await controller.replaceCatPawSites(id: b.id, rules: [b.plugin(for: site)])
        try await controller.replaceCatPawSites(id: a.id, rules: [])
        controller.load()
        #expect(controller.pluginList.map(\.id) == [normal.id, b.plugin(for: site).id])
    }
}
