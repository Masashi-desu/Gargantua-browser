#if os(macOS)
import Foundation

/// A short-lived projection of the host's settings. Only display values and
/// control indices go to the settings webview. Handlers and target identities
/// stay here. There is no second store of user preferences.
@MainActor
public final class DesktopSettingsDocument {
    public typealias Control = [String: Any]
    public typealias Option = (String, String)
    private typealias Handler = @MainActor ([String]) async throws -> Void

    private var groups: [[String: Any]] = []
    private var items: [[String: Any]] = []
    private var handlers: [Handler?] = []
    private var identities: [String] = []
    private var revision = UUID().uuidString
    public let page: String
    public var summary: String

    public init(page: String, summary: String) {
        self.page = page
        self.summary = summary
    }

    public func group(_ id: String, _ title: String, _ detail: String = "", icon: String = "settings") {
        finishGroup()
        groups.append(["id": id, "title": title, "detail": detail, "icon": icon])
    }

    /// Page-wide actions stay available independently of the selected cards.
    public func viewControls(_ id: String, _ value: String, _ options: [Option],
                             detail: String = "", actions: [Control] = [],
                             _ choose: @escaping @MainActor (String) async throws -> Void) {
        finishGroup()
        groups.append(["id": id, "role": "viewControls", "detail": detail])
        var mode = select("表示形式", value, options, choose)
        mode["role"] = "displayMode"
        row("", controls: [mode] + actions)
    }

    private func finishGroup() {
        guard !groups.isEmpty, !items.isEmpty else { return }
        groups[groups.count - 1]["items"] = items
        items = []
    }

    public func row(_ title: String, _ detail: String = "", key: String = "",
                    avatar: [String: String]? = nil, role: String? = nil, controls: [Control] = []) {
        identities.append(key)
        var item: [String: Any] = ["title": title, "detail": detail, "controls": controls]
        item["avatar"] = avatar
        item["role"] = role
        items.append(item)
    }

    public func diagram(_ geometry: [String: Any], controls: [Control]) {
        items.append(["diagram": geometry, "controls": controls])
    }

    private func register(_ title: String, _ kind: String, _ enabled: Bool,
                          _ confirm: String?, _ perform: @escaping Handler) -> Control {
        var control: Control = ["id": String(handlers.count), "kind": kind, "title": title, "disabled": !enabled]
        if let confirm { control["confirm"] = confirm }
        handlers.append(enabled ? perform : nil)
        return control
    }

    public func button(_ title: String, kind: String = "action", enabled: Bool = true,
                       confirm: String? = nil, _ run: @escaping @MainActor () async throws -> Void) -> Control {
        register(title, kind, enabled, confirm) { _ in try await run() }
    }

    public func toggle(_ title: String, _ active: Bool, enabled: Bool = true, confirm: String? = nil,
                       _ run: @escaping @MainActor (Bool) async throws -> Void) -> Control {
        var c = register(title, "toggle", enabled, confirm) { _ in try await run(!active) }
        c["active"] = active
        return c
    }

    public func select(_ title: String, _ value: String, _ options: [Option], enabled: Bool = true,
                       confirm: String? = nil, _ run: @escaping @MainActor (String) async throws -> Void) -> Control {
        var c = register(title, "select", enabled && !options.isEmpty, confirm) { values in
            guard let choice = values.first, options.contains(where: { $0.0 == choice }) else { return }
            try await run(choice)
        }
        c["value"] = value
        c["options"] = options.map { ["id": $0.0, "title": $0.1] }
        return c
    }

    public func text(_ title: String, _ value: String = "", placeholder: String = "", multiline: Bool = false, enabled: Bool = true,
                     confirm: String? = nil, _ run: @escaping @MainActor (String) async throws -> Void) -> Control {
        var c = register(title, multiline ? "multiline" : "text", enabled, confirm) { values in
            if let value = values.first { try await run(value) }
        }
        c["value"] = value
        c["placeholder"] = placeholder.isEmpty ? title : placeholder
        return c
    }

    public func search(_ title: String, _ value: String, _ run: @escaping @MainActor (String) -> Void) -> Control {
        var c = text(title, value, placeholder: "名前や ID で検索", run)
        c["kind"] = "search"
        return c
    }

    public func input(_ title: String, _ value: String = "", kind: String = "text",
                      options: [Option]? = nil, required: Bool = true) -> Control {
        var input: Control = ["title": title, "kind": kind, "value": value, "required": required]
        if let options {
            input["kind"] = "select"
            input["options"] = options.map { ["id": $0.0, "title": $0.1] }
        }
        return input
    }

    public func form(_ title: String, _ inputs: [Control], enabled: Bool = true, confirm: String? = nil, draftID: String? = nil,
                     _ run: @escaping @MainActor ([String]) async throws -> Void) -> Control {
        var c = register(title, "form", enabled, confirm) { fields in
            guard fields.count == inputs.count else { return }
            try await run(fields)
        }
        c["inputs"] = inputs
        c["draftID"] = draftID
        return c
    }

    public func display(previous: DesktopSettingsDocument?) -> [String: Any] {
        finishGroup()
        if let previous, page == previous.page, identities == previous.identities,
           (groups as NSArray).isEqual(to: previous.groups) {
            revision = previous.revision
        }
        return ["page": page, "revision": revision, "summary": summary, "groups": groups]
    }

    public func perform(_ event: [String: Any]) async throws {
        guard event["revision"] as? String == revision, event["page"] as? String == page,
              let key = event["id"] as? String, let i = Int(key), handlers.indices.contains(i),
              let handler = handlers[i] else { return }
        try await handler(event["fields"] as? [String] ?? [event["value"] as? String ?? ""])
    }
}
#endif
