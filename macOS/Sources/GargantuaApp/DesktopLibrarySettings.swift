import AppKit
import GargantuaCore
import GargantuaData
import GargantuaRuntime
import GargantuaSync

extension DesktopSettings {
    func permissions(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile) {
        let dashboard = model.snapshot.dashboards.first { $0.profileID == profile.id }
        doc.group("dashboard", "ダッシュボード", "ランチャーに許可する操作を選びます。", icon: "browser")
        doc.row(dashboard?.entryPoint ?? "未設定", dashboard?.assetRevision ?? "", controls: [
            doc.button("フォルダを選択…", kind: "secure") { [model] in await model.chooseDashboardDirectory() }
        ])
        if let dashboard {
            for (id, title, permissions) in [
                ("reading", "閲覧情報", ProfilePermissionSettingsView.readingPermissions),
                ("data", "保存データ", ProfilePermissionSettingsView.dataPermissions),
                ("operations", "操作", ProfilePermissionSettingsView.operationPermissions)
            ] {
                doc.group(id, title)
                for item in permissions {
                    let allowed = dashboard.grantedPermissions.contains(item.scope)
                    let message = "このダッシュボードに「\(item.title)」を\(allowed ? "禁止" : "許可")しますか？"
                    doc.row(item.title, item.description, key: dashboard.assetRevision, controls: [
                        doc.toggle(item.title, allowed, confirm: message) { [model] in
                            await model.setDashboardPermission(item.scope, granted: $0)
                        }
                    ])
                }
            }
        }
        doc.group("sites", "サイトの権限", icon: "browser")
        var found = false
        for grant in model.snapshot.permissions where grant.profileID == profile.id && grant.subject == .user("local-owner") {
            guard grant.scope == .cameraCapture || grant.scope == .microphoneCapture,
                  case let .host(origin) = grant.resource else { continue }
            found = true
            let title = grant.scope == .cameraCapture ? "カメラ" : "マイク"
            let allowed = grant.decision == .allow
            doc.row(origin, title, controls: [
                doc.toggle(title, allowed, confirm: "\(origin) の\(title)の利用を\(allowed ? "禁止" : "許可")しますか？") { [model] in
                    await model.setSitePermission(origin: origin, scope: grant.scope, allowed: $0)
                }
            ])
        }
        if !found { doc.row("サイトに設定した権限はありません") }
    }

    func routing(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile) {
        doc.summary = "外部アプリから開いたURLに適用します。"
        let profiles = model.profiles.filter { !$0.isEphemeral }
        let choices = profiles.map { ($0.id.description, $0.displayName(in: profiles)) }
        let engines = model.availableEngines
        let selected: String
        if case let .explicitlySelected(id) = model.snapshot.externalOpenPolicy.defaultProfile {
            selected = id.description
        } else { selected = "auto" }
        doc.group("target", "開くプロフィール", icon: "profile")
        doc.row("既定のプロフィール", controls: [
            doc.select("プロフィール", selected, [("auto", "開くときに選択")] + choices) { [model] value in
                await model.setDefaultProfile(profiles.first { $0.id.description == value }?.id)
            }
        ])
        doc.group("routing", "URLルール", icon: "browser")
        let inputs = [
            doc.input("ホスト名"),
            doc.input("プロフィール", profile.id.description, options: choices),
            doc.input("閲覧エンジン", "auto", options: [("auto", "プロフィール設定")] + engines.map {
                ($0.id.rawValue, $0.displayName)
            })
        ]
        doc.row("新しいルール", "例　example.com", controls: [
            doc.form("追加", inputs) { [model] values in
                guard let destination = profiles.first(where: { $0.id.description == values[1] }) else { return }
                let engine = engines.first { $0.id.rawValue == values[2] }
                await model.addHostRule(host: values[0], profileID: destination.id, engineID: engine?.id)
            }
        ])
        for rule in model.snapshot.urlRules {
            let title = URLRuleSettingsView.ruleLabel(rule.pattern)
            let name = profiles.first { $0.id == rule.profileID }?.name ?? "未選択"
            let engine = engines.first { $0.id == rule.engineID }?.displayName ?? "プロフィール設定"
            doc.row(title, "\(name) · \(engine)", key: rule.id.description, controls: [
                doc.button("削除", kind: "danger", confirm: "「\(title)」のURLルールを削除しますか？") { [model] in
                    await model.deleteURLRule(rule.id)
                }
            ])
        }
    }

    private func openControl(_ doc: DesktopSettingsDocument, _ profile: ProfileID,
                             _ url: URL) -> [DesktopSettingsDocument.Control] {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil else { return [] }
        return [doc.button("新しいタブで開く", kind: "link") { [model] in
            await model.openSharedTab(profile, url: url)
        }]
    }

    func activity(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile) {
        doc.viewControls("activity", showDownloads ? "downloads" : "history",
                         [("history", "履歴"), ("downloads", "ダウンロード")]) {
            self.showDownloads = $0 == "downloads"
        }
        if showDownloads {
            downloads(doc, profile)
        } else {
            history(doc, profile)
        }
    }

    private func history(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile) {
        let history = model.snapshot.history.filter { $0.profileID == profile.id }.sorted { $0.visitedAt > $1.visitedAt }
        doc.group("history", "閲覧履歴", icon: "recovery")
        doc.row("\(history.count) 件", controls: [
            doc.button("履歴を消去", kind: "danger", enabled: !history.isEmpty,
                       confirm: "「\(profile.name)」の閲覧履歴をすべて消去しますか？") { [model] in
                await model.clearHistory()
            }
        ])
        for item in history.prefix(historyLimit) {
            let title = item.title.isEmpty ? item.url.host ?? item.url.absoluteString : item.title
            doc.row(title, "\(item.visitedAt.formatted()) · \(item.url.absoluteString)", key: item.id.description,
                    controls: openControl(doc, profile.id, item.url))
        }
        if historyLimit < history.count {
            doc.row("残り \(history.count - historyLimit) 件", controls: [
                doc.button("さらに表示", kind: "link") { self.historyLimit += 100 }
            ])
        }
    }

    private func downloads(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile) {
        let downloads = model.snapshot.downloads.filter { $0.profileID == profile.id }.sorted { $0.updatedAt > $1.updatedAt }
        doc.group("downloads", "ダウンロード", "\(downloads.count) 件", icon: "import")
        for item in downloads.prefix(downloadLimit) {
            var parts = [item.state.rawValue, ByteCountFormatter.string(fromByteCount: item.receivedBytes, countStyle: .file)]
            if let total = item.totalBytes { parts.append("合計 " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) }
            if let hash = item.contentHash { parts.append("SHA-256 \(hash.prefix(12))…") }
            if let error = item.failureDescription { parts.append(error) }
            doc.row(item.suggestedFilename ?? item.sourceURL.lastPathComponent, parts.joined(separator: " · "))
        }
        if downloadLimit < downloads.count {
            doc.row("残り \(downloads.count - downloadLimit) 件", controls: [
                doc.button("さらに表示", kind: "link") { self.downloadLimit += 100 }
            ])
        }
    }

    func bookmarks(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile) {
        let creation = bookmarkEditor.flatMap { $0.item == nil ? $0 : nil }
        let actions = showBookmarkSettings || creation != nil ? [] : [
            doc.button("ブックマークを追加", kind: "link") { self.bookmarkEditor = BookmarkEditor(item: nil, folder: false) },
            doc.button("フォルダを作成", kind: "link") { self.bookmarkEditor = BookmarkEditor(item: nil, folder: true) }
        ]
        doc.viewControls("bookmarkView", showBookmarkSettings ? "settings" : "list",
                         [("list", "一覧"), ("settings", "設定")], actions: actions) {
            self.showBookmarkSettings = $0 == "settings"
        }
        let items = model.snapshot.bookmarks.filter { $0.profileID == profile.id }
        let folders = Dictionary(uniqueKeysWithValues: items.filter { $0.url == nil }.map { ($0.id, $0) })
        let folder = bookmarkFolder.flatMap { folders[$0] }
        let root = folder?.root ?? bookmarkRoot
        if !showBookmarkSettings {
            if let creation {
                bookmarkForm(doc, item: nil, folder: creation.folder, root: root, parent: folder?.id, folders: folders)
            }
            let children = items.filter { $0.root == root && $0.parentID == folder?.id }.sorted { $0.sortOrder < $1.sortOrder }
            bookmarkList(doc, profile, children: children, root: root, folder: folder)
            return
        }
        doc.group("folders", "保存先", icon: "directory")
        let destinations = BookmarkRoot.allCases.map { ($0.rawValue, $0.localizedTitle) }
        var navigation = [doc.select("ブックマークの種類", root.rawValue, destinations) { value in
            self.bookmarkRoot = BookmarkRoot(rawValue: value) ?? .bar
            self.bookmarkFolder = nil
            self.bookmarkEditor = nil
        }]
        if let folder { navigation.append(parentFolderButton(doc, folder)) }
        doc.row(folder?.title ?? root.localizedTitle, key: folder?.id.description ?? "", controls: navigation)
        if let id = bookmarkEditor?.item, let item = items.first(where: { $0.id == id }) {
            bookmarkForm(doc, item: item, folder: item.url == nil, root: root, parent: folder?.id, folders: folders)
        }
    }

    private func bookmarkList(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile, children: [Bookmark],
                              root: BookmarkRoot, folder: Bookmark?) {
        doc.group("bookmarks", folder?.title ?? root.localizedTitle, "\(children.count) 件", icon: "bookmarks")
        if let folder {
            doc.row("", controls: [parentFolderButton(doc, folder)])
        }
        for (index, item) in children.enumerated() {
            var controls: [DesktopSettingsDocument.Control] = []
            if let url = item.url {
                controls = openControl(doc, profile.id, url)
            } else {
                controls.append(doc.button("開く", kind: "link") {
                    self.bookmarkFolder = item.id
                    self.bookmarkEditor = nil
                })
            }
            controls.append(doc.button("編集", kind: "link") {
                if self.bookmarkEditor?.item != item.id {
                    self.bookmarkEditor = BookmarkEditor(item: item.id, folder: item.url == nil)
                }
                self.showBookmarkSettings = true
            })
            controls.append(doc.button("上へ", enabled: index > 0) { [model] in await model.moveBookmark(item.id, by: -1) })
            controls.append(doc.button("下へ", enabled: index + 1 < children.count) { [model] in await model.moveBookmark(item.id, by: 1) })
            let prompt = item.url == nil ? "「\(item.title)」と中身を削除しますか？" : "「\(item.title)」を削除しますか？"
            controls.append(doc.button("削除", kind: "danger", confirm: prompt) { [model] in await model.deleteBookmark(item.id) })
            doc.row(item.title, item.url?.absoluteString ?? "フォルダ", key: item.id.description, controls: controls)
        }
    }

    private func parentFolderButton(_ doc: DesktopSettingsDocument, _ folder: Bookmark) -> DesktopSettingsDocument.Control {
        doc.button("親フォルダ", kind: "link") {
            self.bookmarkFolder = folder.parentID
            self.bookmarkEditor = nil
        }
    }

    private func bookmarkForm(_ doc: DesktopSettingsDocument, item: Bookmark?, folder: Bool, root: BookmarkRoot,
                              parent: BookmarkID?, folders: [BookmarkID: Bookmark]) {
        var options = BookmarkRoot.allCases.map { ($0.rawValue, $0.localizedTitle) }
        for target in folders.values.sorted(by: { $0.id.description < $1.id.description }) {
            var cursor: Bookmark? = target
            var visited: Set<BookmarkID> = []
            var path: [String] = []
            while let step = cursor, step.id != item?.id, visited.insert(step.id).inserted {
                path.append(step.title)
                cursor = step.parentID.flatMap { folders[$0] }
            }
            if cursor == nil {
                let label = ([target.root.localizedTitle] + path.reversed()).joined(separator: " / ")
                options.append((target.id.description, label))
            }
        }
        var inputs = [doc.input("名前", item?.title ?? "")]
        if !folder { inputs.append(doc.input("URL", item?.url?.absoluteString ?? "")) }
        inputs.append(doc.input("保存先", parent?.description ?? root.rawValue, options: options))
        let title = folder ? "フォルダ" : "ブックマーク"
        let heading = item == nil ? (folder ? "フォルダを作成" : "ブックマークを追加") : title + "を編集"
        doc.group("editor", heading, icon: folder ? "directory" : "bookmarks")
        doc.row(title, key: item?.id.description ?? "", controls: [
            doc.form("保存", inputs, draftID: bookmarkEditor?.draftID) { [model] inputs in
                guard let target = inputs.last else { return }
                let parent = folders.values.first { $0.id.description == target }
                guard let root = parent?.root ?? BookmarkRoot(rawValue: target) else { return }
                let url = folder ? nil : inputs[1]
                let saved: Bool
                if let item {
                    saved = await model.updateBookmarkItem(item.id, title: inputs[0], urlText: url, parentID: parent?.id, root: root)
                } else {
                    saved = await model.createBookmarkItem(title: inputs[0], urlText: url, parentID: parent?.id, root: root)
                }
                if saved {
                    self.bookmarkEditor = nil
                    self.bookmarkRoot = root
                    self.bookmarkFolder = parent?.id
                    self.showBookmarkSettings = false
                }
            },
            doc.button("キャンセル", kind: "link") {
                self.bookmarkEditor = nil
                self.showBookmarkSettings = false
            }
        ])
    }
}
