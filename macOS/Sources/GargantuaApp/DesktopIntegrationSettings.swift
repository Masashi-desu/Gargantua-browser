import AppKit
import GargantuaCore
import GargantuaData
import GargantuaExtensions
import GargantuaRuntime
import GargantuaSync
import GargantuaWorkspace

extension DesktopSettings {
    func workspace(_ doc: DesktopSettingsDocument) {
        doc.group("workspace", "フォルダへのアクセス", "選択したフォルダにだけアクセスを許可します。", icon: "directory")
        doc.row("ワークスペースを追加", controls: [
            doc.button("読み取りのみ…", kind: "secure") { [model] in await model.chooseWorkspace(fullAccess: false) },
            doc.button("フルアクセス…", confirm: "次に選択するフォルダへの書き込みとエディタの起動を許可しますか？") { [model] in
                await model.chooseWorkspace(fullAccess: true)
            }
        ])
        doc.group("grants", "許可したフォルダ", "\(model.workspaceGrants.count) 件", icon: "directory")
        for grant in model.workspaceGrants {
            let available = model.workspaceIsAvailable(grant.id)
            let editing = model.workspaceEditorIsRunning(grant.id)
            let access = grant.permissions.contains(.write)
            let path = grant.root.path
            let mode = access ? "読み取りのみに変更" : "フルアクセスを許可"
            var controls = [
                doc.toggle("フルアクセス", access, enabled: available, confirm: "\(path) を\(mode)しますか？") { [model] in
                    await model.setWorkspaceFullAccess(grant.id, enabled: $0)
                }
            ]
            if editing {
                controls.append(doc.button("エディタを停止") { [model] in await model.stopWorkspaceEditor(grant.id) })
            } else {
                controls.append(doc.button("エディタを起動", enabled: available && grant.permissions.contains(.editor),
                                           confirm: "\(path) でエディタを起動しますか？") { [model] in
                    await model.startWorkspaceEditor(grant)
                })
            }
            controls.append(doc.button("許可を取り消す", kind: "danger", confirm: "\(path) へのアクセスを取り消しますか？") { [model] in
                await model.revokeWorkspace(grant.id)
            })
            doc.row(grant.displayName, available ? path : "利用できません · \(path)", key: grant.id.description, controls: controls)
        }
    }

    func workspaceEditor(_ doc: DesktopSettingsDocument) {
        doc.group("workspaceEditor", "OpenVSCode Server", "このアプリの起動中、すべてのプロフィールで同じ実行ファイルを使います。", icon: "workspace")
        doc.row("エディタ", controls: [
            doc.button("実行ファイルを選択…", kind: "secure") { [model] in await model.chooseWorkspaceEditorExecutable() }
        ])
    }

    func packages(_ doc: DesktopSettingsDocument) {
        let formats: [ExtensionFormat] = [.gargantua, .chromium, .webKit]
        let options = formats.map { ($0.rawValue, ExtensionLabels.formatLabel($0)) }
        doc.group("installation", "パッケージを取り込む", "取り込み後、使いたいプロフィールの「拡張機能」で追加してください。", icon: "extensions")
        doc.row("パッケージ", "例　org.example.extension", controls: [
            doc.form("ディレクトリを選択…", [
                doc.input("形式", ExtensionFormat.gargantua.rawValue, options: options), doc.input("拡張機能ID")
            ]) { [model] fields in
                guard let format = formats.first(where: { $0.rawValue == fields[0] }) else { return }
                await model.chooseAndInstallExtension(format: format, identifier: fields[1])
            }
        ])
        doc.group("packages", "取り込み済みのパッケージ", "アンインストールすると、すべてのプロフィールから削除されます。", icon: "extensions")
        if model.managedExtensions.isEmpty { doc.row("取り込み済みのパッケージはありません") }
        for item in model.managedExtensions {
            let manifest = item.installation.manifest
            doc.row(manifest.name, "\(manifest.id.rawValue) · \(manifest.version) · \(ExtensionLabels.formatLabel(manifest.format))",
                    key: manifest.id.rawValue, controls: [
                doc.button("アンインストール", kind: "danger",
                           confirm: "すべてのプロフィールから \(manifest.name) を削除しますか？") { [model] in
                    await model.uninstallExtensionGlobally(manifest.id)
                }
            ])
        }
    }

    func extensions(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile) {
        if model.managedExtensions.isEmpty {
            doc.group("extensions", "拡張機能", icon: "extensions")
            doc.row("利用できる拡張機能はありません", "グローバル設定の「拡張機能パッケージ」で取り込んでください。")
        }
        for item in model.managedExtensions {
            let manifest = item.installation.manifest
            let id = manifest.id
            doc.group("extension", manifest.name, "\(id.rawValue) · \(manifest.version) · \(ExtensionLabels.formatLabel(manifest.format))")
            for report in item.compatibility { doc.row(ExtensionLabels.engineLabel(report.engineID), report.message) }
            var actions: [DesktopSettingsDocument.Control] = []
            if let binding = item.installation.binding(profileID: profile.id) {
                let engines = item.compatibility.filter(\.canEnable).map(\.engineID)
                let selected = extensionEngines[id.rawValue] ?? binding.engineID ?? engines.first ?? .webkit
                let enabled = engines.contains(selected) && model.extensionsEnabled(for: selected, profileID: profile.id)
                let info = enabled ? "" : "ブラウザの設定と拡張機能の互換性を確認してください。"
                doc.row("閲覧エンジン", info, key: id.rawValue, controls: [
                    doc.select("閲覧エンジン", selected.rawValue, engines.map { ($0.rawValue, ExtensionLabels.engineLabel($0)) },
                               enabled: !binding.isEnabled) { value in
                        self.extensionEngines[id.rawValue] = engines.first { $0.rawValue == value }
                    },
                    doc.toggle("有効にする", binding.isEnabled, enabled: binding.isEnabled || enabled,
                               confirm: "\(manifest.name) を\(binding.isEnabled ? "無効" : "有効")にしますか？") { [model] in
                        await model.setExtensionEnabled(id, enabled: $0, engineID: selected)
                    }
                ])
                if manifest.requestedPermissions.isEmpty { doc.row("追加の権限は必要ありません") }
                for permission in manifest.requestedPermissions.sorted(by: { $0.rawValue < $1.rawValue }) {
                    let label = ExtensionLabels.permissionLabel(permission)
                    let allowed = binding.grantedPermissions.contains(permission.scope)
                    let confirm = "\(manifest.name) に「\(label)」を\(allowed ? "禁止" : "許可")しますか？"
                    doc.row(label, controls: [
                        doc.toggle(label, allowed, confirm: confirm) { [model] in
                            await model.setExtensionPermission(permission, for: id, granted: $0)
                        }
                    ])
                }
                actions.append(doc.button("プロフィールから削除", kind: "danger",
                                          confirm: "「\(profile.name)」から \(manifest.name) を削除しますか？") { [model] in
                    await model.removeExtensionFromActiveProfile(id)
                })
            } else {
                actions.append(doc.button("プロフィールに追加", confirm: "「\(profile.name)」に \(manifest.name) を追加しますか？") { [model] in
                    await model.attachExtension(id)
                })
            }
            doc.row("管理", key: id.rawValue, controls: actions)
        }
    }

    func launcher(_ doc: DesktopSettingsDocument, _ profile: BrowserProfile) {
        doc.group("dashboards", "新しいタブの表示", "ダッシュボードはプロフィール別に管理できます。", icon: "newTab")
        doc.row("ダッシュボードを追加", controls: [
            doc.text("作成", placeholder: "名前") { name in
                _ = try await self.model.createDashboardSource(profileID: profile.id, name: name)
                self.reload()
            },
            doc.button("フォルダを選択…", kind: "secure") {
                await self.model.chooseDashboardDirectory()
                self.reload()
            }
        ])
        for source in sources {
            let state = source.isSelected ? "使用中" : (source.isValid ? "使う" : "読み込めません")
            doc.row(source.displayName, source.relativePath, key: source.id, controls: [
                doc.button(state, enabled: source.isValid && !source.isSelected,
                           confirm: "「\(source.displayName)」を新しいタブに表示しますか？") {
                    try await self.model.selectDashboardSource(profileID: profile.id, source: source)
                    self.reload()
                },
                doc.button("Finderで開く") { NSWorkspace.shared.open(source.rootURL) }
            ])
        }
        doc.group("storage", "保存場所", icon: "directory")
        for (title, url) in [("ダッシュボード", dashboards), ("使用中のファイル", assets)] {
            guard let url else { continue }
            doc.row(title, url.path, controls: [
                doc.button("Finderで開く") { NSWorkspace.shared.open(url) },
                doc.button("パスをコピー") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.path, forType: .string)
                }
            ])
        }
    }

    private func diagram(_ doc: DesktopSettingsDocument, _ database: ProfileDatabaseOverview) {
        let layout = DiagramLayout(overview: database, allColumns: showAllColumns)
        let scales = [60, 75, 90, 100, 125, 150, 200]
        let zoom = doc.select("拡大率", String(diagramScale), scales.map { (String($0), "\($0)%") }) {
            if let value = Int($0) { self.diagramScale = value }
        }
        doc.row("すべての列を表示", "PK は主キー、FK は外部キーを示します。", controls: [
            doc.toggle("すべての列を表示", showAllColumns) { self.showAllColumns = $0 }, zoom
        ])
        let entities: [DesktopSettingsDocument.Control] = layout.nodes.map { node in
            var control = doc.button(node.id, kind: "link") { self.selectedTable = node.id }
            let columns = node.columns.map { col in
                [col.primaryKeyPosition > 0 ? "PK" : "", node.foreignColumns.contains(col.name) ? "FK" : "", col.name]
                    .filter { !$0.isEmpty }.joined(separator: " ")
            }
            control["entity"] = ["x": node.origin.x, "y": node.origin.y, "width": DiagramLayout.cardWidth,
                                 "height": node.height, "columns": columns, "selected": selectedTable == node.id] as [String: Any]
            return control
        }
        let edges = database.foreignKeys.flatMap { key in
            layout.connectors(key).map { line -> [String: Any] in
                let a = line.start
                let b = line.end
                let x = line.sameSide ? a.x + (line.sourceRight ? 22 : -22) : (a.x + b.x) / 2
                let arrow = b.x + (line.targetRight ? 7 : -7)
                let path = "M\(a.x) \(a.y) C\(x) \(a.y),\(x) \(b.y),\(b.x) \(b.y) "
                    + "M\(arrow) \(b.y - 4) L\(b.x) \(b.y) L\(arrow) \(b.y + 4)"
                return ["path": path, "related": selectedTable == nil || key.sourceTableID == selectedTable
                        || key.targetTableID == selectedTable]
            }
        }
        doc.diagram(["width": layout.size.width, "height": layout.size.height, "scale": Double(diagramScale) / 100,
                     "header": DiagramLayout.headerHeight, "inset": DiagramLayout.inset, "row": DiagramLayout.rowHeight,
                     "edges": edges], controls: entities)
        if let selectedTable {
            doc.row(selectedTable, controls: [
                doc.button("定義を表示", kind: "link") { self.databaseDiagram = false },
                doc.button("選択を解除", kind: "link") { self.selectedTable = nil }
            ])
        }
    }

    func databaseSettings(_ doc: DesktopSettingsDocument) {
        guard let database else { return }
        doc.group("database", "テーブルと外部キー",
                  "テーブル \(database.tables.count) 件 · 外部キー \(database.foreignKeys.count) 件 · 読み取り専用")
        let modes = [("diagram", "ER図"), ("text", "テキスト")]
        doc.row("表示形式", controls: [
            doc.select("表示形式", databaseDiagram ? "diagram" : "text", modes) { self.databaseDiagram = $0 == "diagram" },
            doc.button("再読み込み", kind: "link") { self.reload() }
        ])
        if databaseDiagram, !database.tables.isEmpty { diagram(doc, database) }
        doc.group("schemas", "保存データ", "スキーマと件数を表示します。レコードの内容は表示しません。")
        if database.structuredDataSchemas.isEmpty { doc.row("登録済みのスキーマはありません") }
        for schema in database.structuredDataSchemas {
            doc.row(schema.namespace, "\(schema.ownerKind) · v\(schema.schemaVersion) · \(schema.recordCount) 件")
        }
        doc.group("tables", "テーブルの定義", "\(database.tables.count) 件")
        if let table = database.tables.first(where: { $0.id == selectedTable }) ?? database.tables.first {
            doc.row("テーブル", "\(table.profileRowCount) 件", controls: [
                doc.select("テーブル", table.id, database.tables.map { ($0.id, $0.id) }) { self.selectedTable = $0 }
            ])
            let columns = table.columns.map {
                [$0.name, $0.declaredType, $0.primaryKeyPosition > 0 ? "PK \($0.primaryKeyPosition)" : "",
                 $0.isRequired ? "NOT NULL" : "", $0.defaultValue.map { "DEFAULT " + $0 } ?? ""]
                    .filter { !$0.isEmpty }.joined(separator: " ")
            }
            doc.row("列", columns.joined(separator: "\n"))
            doc.row("SQL", table.creationSQL, controls: [
                doc.button("定義をコピー") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(table.creationSQL, forType: .string)
                }
            ])
        }
        doc.group("relations", "リレーション", "外部キーの参照元から参照先をたどれます。")
        for key in database.foreignKeys {
            let pair = key.columns.map { "\($0.source) → \($0.target)" }.joined(separator: " · ")
            doc.row("\(key.sourceTableID) → \(key.targetTableID)", pair, controls: [
                doc.button("参照元", kind: "link") { self.selectedTable = key.sourceTableID },
                doc.button("参照先", kind: "link") { self.selectedTable = key.targetTableID }
            ])
        }
    }
}
