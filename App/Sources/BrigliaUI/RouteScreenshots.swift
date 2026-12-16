import SwiftUI

extension Screenshots {
    /// The screenshot lab writes {en,it}/{light,dark}/selector-{current,models,
    /// long-labels,fixed,waiting}.png. Filter on "selector-" for the full set.
    static var routeShots: [Shot] {
        routeExamples.map { example in
            Shot(name: "selector-" + example.name, size: RoutePanelView.size, view: { lang in
                AnyView(RoutePanelView(panel: example.panel, l: L(lang, name: "Bree"), expanded: example.field, send: { _ in }))
            })
        }
    }

    static var routeExamples: [(name: String, panel: RoutePanel, field: RouteDraft.Field?)] {
        let router = RoutePicker.Provider(
            id: "openrouter", name: "OpenRouter",
            saved: .init(provider: "openrouter", model: "deepseek/deepseek-v4.1-flash-1214", effort: "high"),
            models: [
                .init(id: "deepseek/deepseek-v4.1-flash-1214", label: "DeepSeek V4.1 Flash · 1214",
                      efforts: ["low", "medium", "high"], defaultEffort: "medium"),
                .init(id: "deepseek/deepseek-v4.1-flash-1017", label: "DeepSeek V4.1 Flash · 1017",
                      efforts: ["default", "high"], defaultEffort: "default")
            ])
        let chat = RoutePicker.Provider(id: "chatgpt", name: "ChatGPT",
            saved: .init(provider: "chatgpt", model: "gpt-6.2-sol", effort: "medium"),
            models: [.init(id: "gpt-6.2-sol", label: "GPT-6.2 Sol", efforts: ["medium", "high"], defaultEffort: "medium")])
        let models = ["A", "B"].map { suffix in
            RoutePicker.Model(id: "research/translation-multilingual-instruct-long-context-extended-2026-12-15-revision-" + suffix,
                              label: "Multilingual Instruct · Extended Context · Translation Research Edition",
                              efforts: ["default"], defaultEffort: "default")
        }
        let server = RoutePicker.Provider(id: "server:desk", name: "Studio · Mac mini",
            saved: .init(provider: "server:desk", model: models[0].id, effort: "default"), models: models)
        let basis = String(repeating: "a", count: 64)
        let current = RouteDraft(.init(basis: basis, providers: [router, chat, server], current: router.saved))
        var changed = current
        changed.select(.provider, id: server.id)
        let fixed = RouteDraft(.init(basis: basis, providers: [server], current: server.saved))

        return [("current", .ready(current), nil), ("models", .ready(current), .model),
                ("long-labels", .ready(changed), .model), ("fixed", .ready(fixed), nil),
                ("waiting", .waiting(cancelTicket: "pending"), nil)]
    }
}
