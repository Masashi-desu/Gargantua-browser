import AppKit
import GargantuaCore
import GargantuaEngine
import SwiftUI

struct ProfileChooserView: View {
    var managingProfiles = false
    @EnvironmentObject private var model: BrowserAppModel
    @State private var creating = false
    @State private var saving = false
    @FocusState private var editingName: Bool
    @State private var name = ""
    @State private var engineID: RenderingEngineID = .webkit
    @State private var activatingProfileID: ProfileID?
    @State private var activationError: String?

    var body: some View {
        ZStack {
            ProfileChooserBackground()

            if model.profiles.isEmpty || (creating && !managingProfiles) {
                profileCreationContent
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            } else if managingProfiles {
                profileManagementContent
            } else {
                profileSelectionContent
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.18), value: creating)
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

    private var profileSelectionContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                chooserHeader
                    .padding(.top, 58)

                LazyVStack(spacing: 16) {
                    ForEach(0..<profileCardRowCount, id: \.self) { rowIndex in
                        HStack(spacing: 16) {
                            ForEach(profileCardRange(for: rowIndex), id: \.self) { cardIndex in
                                if cardIndex < model.profiles.count {
                                    let profile = model.profiles[cardIndex]
                                    ProfileSelectionCard(
                                        profile: profile,
                                        label: profile.displayName(in: model.profiles),
                                        isActivating: activatingProfileID == profile.id,
                                        isDisabled: activatingProfileID != nil
                                    ) {
                                        activate(profile.id)
                                    }
                                } else {
                                    AddProfileCard(isDisabled: activatingProfileID != nil) {
                                        creating = true
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .frame(maxWidth: 744)
                .padding(.top, 42)
                .padding(.horizontal, 36)
                .padding(.bottom, 30)
                privateTabButton.padding(.bottom, 40)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var profileManagementContent: some View {
        let regular = model.profiles.filter { !$0.isEphemeral }
        return ScrollView {
            VStack(spacing: 16) {
                SettingsSurface {
                    SettingsSectionHeader(title: "プロフィール一覧", description: "閲覧エンジンの変更は、新しく開くタブに適用されます。", systemImage: "person.2")
                    ForEach(regular) { profile in
                        SettingsDivider()
                        ProfileManagementRow(profile: profile, name: profile.displayName(in: regular)) {
                            activate(profile.id)
                        }
                    }
                    SettingsDivider()
                    if creating {
                        HStack {
                            Image(systemName: "person").frame(width: 28, height: 28)
                            TextField("プロフィール名", text: $name)
                                .focused($editingName)
                                .onSubmit(saveProfile)
                                .onAppear { editingName = true }
                            ProfileEnginePicker(selection: $engineID)
                            Button("確定", action: saveProfile)
                                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Button("取消") { creating = false }
                                .keyboardShortcut(.cancelAction)
                        }
                    } else {
                        Button {
                            name = ""
                            let engines = model.availableEngines
                            engineID = engines.first(where: { $0.id == model.activeProfile?.preferredEngine })?.id
                                ?? engines.first?.id ?? .webkit
                            creating = true
                        } label: {
                            Label("プロフィールを追加", systemImage: "plus")
                        }
                        .disabled(model.availableEngines.isEmpty)
                    }
                }
                SettingsSurface {
                    SettingsSectionHeader(title: "プライベート閲覧", description: "通常のプロフィールと分けて閲覧します。", systemImage: "lock.shield") {
                        privateTabButton
                    }
                }
            }
            .disabled(activatingProfileID != nil || saving)
            .frame(maxWidth: 744)
            .padding(32)
            .frame(maxWidth: .infinity)
        }
    }

    private func saveProfile() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard creating, !saving, !trimmed.isEmpty else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await model.addProfile(name: trimmed, engineID: engineID)
                creating = false
            } catch {
                model.alertMessage = error.localizedDescription
            }
        }
    }

    private var privateTabButton: some View {
        Button {
            Task { await model.newPrivateTab() }
        } label: {
            Label("プライベートタブを開く", systemImage: "lock.shield")
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
        }
        .disabled(activatingProfileID != nil)
        .help("通常のプロフィールを作成せずに閲覧できます")
    }

    private var appIcon: some View {
        Image(nsImage: BrowserAppModel.applicationResourceBundle.image(forResource: "Gargantua")
            ?? NSApp.applicationIconImage)
            .resizable()
            .scaledToFit()
            .frame(width: 72, height: 72)
            .accessibilityHidden(true)
    }

    private var chooserHeader: some View {
        VStack(spacing: 15) {
            appIcon

            Text("Gargantua はどなたが使用しますか？")
                .font(.system(size: 25, weight: .medium))
                .multilineTextAlignment(.center)

            Text("プロフィールを使うと、Cookie、ログイン、権限、履歴、ダッシュボードを個別に管理できます。\n仕事とプライベートなど、用途ごとに環境を使い分けられます。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 600)
        .padding(.horizontal, 32)
    }

    private var profileCreationContent: some View {
        ScrollView {
            VStack(spacing: 26) {
                appIcon

                VStack(spacing: 8) {
                    Text(model.profiles.isEmpty ? "Gargantua へようこそ" : "プロフィールを作成")
                        .font(.system(size: 25, weight: .semibold))
                    Text("プロフィール名と普段使うブラウザを選んでください。どちらも後から変更できます。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("プロフィール名")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField("例：仕事用", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .font(.body)
                    }

                    VStack(alignment: .leading, spacing: 7) {
                        Text("標準ブラウザ")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Picker("標準ブラウザ", selection: $engineID) {
                            ForEach(model.availableEngines, id: \.id) { engine in
                                Text(engine.displayName).tag(engine.id)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                }
                .padding(22)
                .background(ProfileChooserStyle.cardBackground, in: RoundedRectangle(cornerRadius: 15))
                .overlay {
                    RoundedRectangle(cornerRadius: 15)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                }

                HStack(spacing: 12) {
                    if !model.profiles.isEmpty {
                        Button("キャンセル") {
                            creating = false
                            name = ""
                        }
                        .keyboardShortcut(.cancelAction)
                    }

                    Button("作成して開く") {
                        let profileName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task { await model.createProfile(name: profileName, engineID: engineID) }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if model.profiles.isEmpty { privateTabButton }
            }
            .frame(maxWidth: 470)
            .padding(.horizontal, 36)
            .padding(.top, 52)
            .padding(.bottom, 48)
            .frame(maxWidth: .infinity)
        }
    }

    private func activate(_ profileID: ProfileID) {
        guard activatingProfileID == nil else { return }
        activatingProfileID = profileID
        Task { @MainActor in
            defer { activatingProfileID = nil }
            do {
                try await model.activateProfile(profileID, offerIfUnavailable: true)
            } catch {
                activationError = error.localizedDescription
            }
        }
    }

    private var profileCardCount: Int {
        model.profiles.count + 1
    }

    private var profileCardRowCount: Int {
        (profileCardCount + 3) / 4
    }

    private func profileCardRange(for rowIndex: Int) -> Range<Int> {
        let start = rowIndex * 4
        return start..<min(start + 4, profileCardCount)
    }
}

private struct ProfileEnginePicker: View {
    @EnvironmentObject private var model: BrowserAppModel
    @Binding var selection: RenderingEngineID

    var body: some View {
        Picker("閲覧エンジン", selection: $selection) {
            if !model.availableEngines.contains(where: { $0.id == selection }) {
                Text("利用できません").tag(selection).disabled(true)
            }
            ForEach(model.availableEngines, id: \.id) { engine in
                Text(engine.displayName).tag(engine.id)
            }
        }
        .labelsHidden()
        .frame(width: 136)
    }
}

private struct ProfileManagementRow: View {
    @EnvironmentObject private var model: BrowserAppModel
    let profile: BrowserProfile
    let name: String
    let open: () -> Void
    @State private var confirming = false
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack {
            ProfileAvatarBadge(profile: profile, size: 28)
            if editing {
                TextField("プロフィール名", text: $draft)
                    .focused($focused)
                    .onAppear { focused = true }
                    .onSubmit {
                        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !value.isEmpty else { return }
                        editing = false
                        Task { await model.renameProfile(profile.id, to: value) }
                    }
                    .onExitCommand { editing = false }
                    .onChange(of: focused) { _, active in if !active { editing = false } }
            } else {
                Button(name) {
                    draft = profile.name
                    editing = true
                }
                .buttonStyle(.plain)
                .help("プロフィール名を変更")
                Spacer()
            }
            ProfileEnginePicker(selection: Binding(
                get: { profile.preferredEngine },
                set: { engine in Task { await model.setPreferredEngine(engine, for: profile.id) } }
            ))
            Button("開く", action: open).disabled(profile.id == model.activeProfileID)
            Button("削除", role: .destructive) { confirming = true }
                .alert(model.profileDeletionPrompt(for: profile), isPresented: $confirming) {
                    Button("削除", role: .destructive) {
                        Task { await model.deleteProfile(profile.id) }
                    }
                    Button("キャンセル", role: .cancel) {}
                } message: {
                    Text(model.profileDeletionDetails(for: profile))
                }
        }
        .onChange(of: profile.name) { _, _ in editing = false }
    }
}

private struct ProfileSelectionCard: View {
    let profile: BrowserProfile
    let label: String
    let isActivating: Bool
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 12) {
                ZStack {
                    ProfileAvatarBadge(profile: profile, size: 78)
                    if isActivating {
                        Circle()
                            .fill(.black.opacity(0.46))
                            .frame(width: 78, height: 78)
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    }
                }

                Text(label)
                    .truncationMode(.middle)
                    .font(.callout.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .center)

                Text(isActivating ? "開いています…" : "このプロフィールを開く")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(.horizontal, 16)
            .frame(width: 174, height: 196, alignment: .center)
            .background(
                isHovering ? ProfileChooserStyle.hoveredCardBackground : ProfileChooserStyle.cardBackground,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(isHovering ? 0.16 : 0.07), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled && !isActivating ? 0.58 : 1)
        .onHover { isHovering = $0 && !isDisabled }
        .accessibilityHint("選択すると、このプロフィールのブラウザへ移動します")
    }
}

private struct AddProfileCard: View {
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 12) {
                Image(systemName: "plus")
                    .font(.system(size: 25, weight: .semibold))
                    .frame(width: 78, height: 78)
                    .background(Color.secondary.opacity(0.22), in: Circle())

                Text("追加")
                    .font(.callout.weight(.medium))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .center)

                Text("新しいプロフィール")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(.horizontal, 16)
            .frame(width: 174, height: 196, alignment: .center)
            .background(
                isHovering ? Color.primary.opacity(0.035) : Color.clear,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        Color.secondary.opacity(isHovering ? 0.72 : 0.46),
                        style: StrokeStyle(lineWidth: 1.2, dash: [4, 3])
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovering = $0 && !isDisabled }
        .accessibilityHint("新しいプロフィールの作成画面へ移動します")
    }
}

private struct ProfileChooserBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color.white.opacity(0.025), Color.indigo.opacity(0.055)]
                    : [Color.white.opacity(0.5), Color.indigo.opacity(0.055)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
    }
}

private enum ProfileChooserStyle {
    static let cardBackground = Color(nsColor: .controlBackgroundColor).opacity(0.76)
    static let hoveredCardBackground = Color(nsColor: .controlBackgroundColor).opacity(0.98)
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
                        ProfileAvatarBadge(profile: profile, size: 22)
                        Text(profile.displayName(in: model.profiles))
                        Spacer()
                        Text(profile.preferredEngine == .chromium ? "Chromium" : "WebKit")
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
