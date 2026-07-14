import GargantuaCore
import GargantuaEngine
import SwiftUI

struct ProfileChooserView: View {
    @EnvironmentObject private var model: BrowserAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var name = ""
    @State private var engineID: RenderingEngineID = .webkit
    @State private var activatingProfileID: ProfileID?
    @State private var activationError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("プロフィールを選択")
                        .font(.title2.weight(.semibold))
                    Text("Cookie、ログイン、権限、履歴、ダッシュボードを分離します。")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "person.2.badge.gearshape")
                    .font(.largeTitle)
                    .foregroundStyle(.green)
            }

            if model.profiles.isEmpty || creating {
                GroupBox("新しいプロフィール") {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("プロフィール名", text: $name)
                        Picker("標準ブラウザ", selection: $engineID) {
                            ForEach(model.availableEngines, id: \.id) { Text($0.displayName).tag($0.id) }
                        }
                        HStack {
                            if !model.profiles.isEmpty {
                                Button("キャンセル") { creating = false }
                            }
                            Spacer()
                            Button("作成して開く") {
                                Task { await model.createProfile(name: name, engineID: engineID) }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(8)
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: [.init(.adaptive(minimum: 190), spacing: 12)], spacing: 12) {
                        ForEach(model.profiles) { profile in
                            Button {
                                guard activatingProfileID == nil else { return }
                                activatingProfileID = profile.id
                                Task { @MainActor in
                                    do {
                                        try await model.activateProfile(profile.id)
                                    } catch {
                                        activationError = error.localizedDescription
                                        activatingProfileID = nil
                                    }
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 15) {
                                    HStack {
                                        Circle().fill(Color.green.opacity(0.75)).frame(width: 12, height: 12)
                                        Spacer()
                                        if activatingProfileID == profile.id {
                                            ProgressView()
                                                .controlSize(.small)
                                        } else {
                                            Image(systemName: profile.preferredEngine == .chromium ? "circle.hexagongrid" : "safari")
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(profile.name).font(.headline)
                                    Text(profile.id.description.prefix(8))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(15)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 13))
                            }
                            .buttonStyle(.plain)
                            .disabled(activatingProfileID != nil)
                        }
                    }
                }
                HStack {
                    Button("プロフィールを作成") { creating = true }
                    Spacer()
                    if model.activeProfileID != nil { Button("閉じる") { dismiss() } }
                }
            }
        }
        .padding(24)
        .frame(width: 560, height: model.profiles.isEmpty ? 350 : 450)
        .alert(
            "プロフィールを開けません",
            isPresented: Binding(
                get: { activationError != nil },
                set: { if !$0 { activationError = nil } }
            )
        ) {
            Button("OK") { activationError = nil }
        } message: {
            Text(activationError ?? "")
        }
    }
}

struct ExternalOpenChooserView: View {
    @EnvironmentObject private var model: BrowserAppModel
    let pending: BrowserAppModel.PendingExternalOpen
    @State private var engineID: RenderingEngineID?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("外部からURLを開く", systemImage: "arrow.down.left.square")
                .font(.title2.weight(.semibold))
            Text(pending.request.url.absoluteString)
                .font(.callout.monospaced())
                .lineLimit(2)
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            Text("勝手に既定プロフィールへ送らず、今回使用するプロフィールを選択します。")
                .foregroundStyle(.secondary)
            Text("要求元: \(model.externalOpenSourceDescription(pending.request.source))")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("ブラウザ", selection: $engineID) {
                Text("プロフィール設定を使用").tag(RenderingEngineID?.none)
                ForEach(model.availableEngines, id: \.id) { engine in
                    Text(engine.displayName).tag(Optional(engine.id))
                }
            }

            ForEach(model.profiles.filter { pending.allowedProfileIDs.contains($0.id) }) { profile in
                Button {
                    Task { await model.completeExternalOpen(profileID: profile.id, engineID: engineID) }
                } label: {
                    HStack {
                        Circle().fill(Color.green.opacity(0.72)).frame(width: 10, height: 10)
                        Text(profile.name)
                        Spacer()
                        Text(profile.preferredEngine == .chromium ? "Chrome" : "WebKit")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
            }

            if model.profiles.isEmpty {
                ContentUnavailableView(
                    "プロフィールがありません",
                    systemImage: "person.crop.circle.badge.plus",
                    description: Text("プロフィールを作成した後、このURLの選択を続けます。")
                )
                Button("プロフィールを作成") {
                    model.createProfileForExternalOpen(pending.id)
                }
                .buttonStyle(.borderedProminent)
            } else if model.profiles.allSatisfy({ !pending.allowedProfileIDs.contains($0.id) }) {
                Text("この要求で選択できるプロフィールは残っていません。キャンセルして要求元から再実行してください。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("キャンセル", role: .cancel) {
                    model.cancelExternalOpen(pending.id)
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 540)
        .onAppear { engineID = pending.suggestedEngine }
    }
}
