import Foundation
import GargantuaAutomation
import GargantuaCore
import GargantuaData
import GargantuaEngine
import GargantuaWorkspace

extension GargantuaRuntime: AutomationCommandHandling {
    public func handle(
        _ command: GargantuaAutomation.AutomationCommand,
        context: GargantuaAutomation.AutomationRequestContext
    ) async throws -> GargantuaAutomation.JSONValue {
        let arguments = command.arguments.objectValue ?? [:]
        try await enforceCorePermission(command: command.name, arguments: arguments, context: context)
        switch command.name {
        case AutomationCommandName.serverStatus:
            let configuration = try await repository.databaseConfiguration()
            return .object([
                "status": .string("running"),
                "databaseJournal": .string(configuration.journalMode),
                "schemaVersion": .integer(Int64(configuration.schemaVersion)),
            ])

        case AutomationCommandName.serverStop:
            // The transport still has to encode and flush this command's response and completion
            // audit event. Closing the listener synchronously races that write and makes a valid
            // local CLI request look like a network failure. Notify lifecycle owners after a
            // bounded drain window; they still perform the authoritative shutdown.
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                await self?.emitServerStopRequest()
            }
            return .object(["status": .string("stopping")])

        case AutomationCommandName.auditList:
            let requestedProfile: ProfileID?
            if arguments["profileID"] != nil {
                requestedProfile = try profileID(arguments)
                try requireBoundary(profileID: requestedProfile, context: context)
            } else {
                if context.principal.boundary.profileIDs != nil {
                    throw AutomationCommandError.forbidden(
                        "A profile-bounded audit principal must select one permitted profile"
                    )
                }
                requestedProfile = nil
            }
            let requestedLimit = arguments["limit"]?.integerValue ?? 200
            guard requestedLimit > 0 else {
                throw AutomationCommandError.invalidArguments("limit must be positive")
            }
            let persistent = Set((await core.snapshot()).profiles.filter { !$0.isEphemeral }.map(\.id))
            let events = try await repository.auditEvents(matching: .init(
                profileID: requestedProfile,
                action: arguments["action"]?.stringValue,
                resourceKind: arguments["resourceKind"]?.stringValue,
                limit: min(Int(requestedLimit), 1_000)
            )).filter { event in
                event.profileID.map { persistent.contains($0) && allows(profileID: $0, context: context) } ?? true
            }
            return .array(try events.map { event in
                .object([
                    "id": .string(event.id.description),
                    "timestamp": .string(ISO8601DateFormatter().string(from: event.timestamp)),
                    "actorKind": .string(event.actor.kind),
                    "actorID": .string(event.actor.identifier),
                    "action": .string(event.action),
                    "resourceKind": .string(event.resource.kind),
                    "resourceID": .string(event.resource.identifier),
                    "profileID": event.profileID.map { .string($0.description) } ?? .null,
                    "outcome": .string(event.outcome.rawValue),
                    "metadata": try automationJSON(.object(event.metadata)),
                ])
            })

        case AutomationCommandName.profileList:
            let profiles = (await core.snapshot()).profiles.filter {
                !$0.isEphemeral && allows(profileID: $0.id, context: context)
            }
            return .array(profiles.map(profileJSON))

        case AutomationCommandName.profileGet:
            let id = try profileID(arguments)
            try requireBoundary(profileID: id, context: context)
            guard let profile = await core.profile(id: id) else { throw AutomationCommandError.resourceNotFound("profile") }
            return profileJSON(profile)

        case AutomationCommandName.profileCreate:
            if context.principal.boundary.profileIDs != nil {
                throw AutomationCommandError.forbidden("Profile-bounded principals cannot create global profiles")
            }
            let name = try string("name", in: arguments)
            let engine = arguments["engineID"]?.stringValue.map { RenderingEngineID(rawValue: $0) } ?? .webkit
            return profileJSON(try await createProfile(name: name, preferredEngine: engine))

        case AutomationCommandName.profileUpdate:
            let id = try profileID(arguments)
            try requireBoundary(profileID: id, context: context)
            guard var profile = await core.profile(id: id) else { throw AutomationCommandError.resourceNotFound("profile") }
            var changed = false
            if let name = arguments["name"]?.stringValue {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw AutomationCommandError.invalidArguments("name cannot be empty")
                }
                profile.name = trimmed
                changed = true
            }
            if let engineValue = arguments["engineID"]?.stringValue {
                let engineID = RenderingEngineID(rawValue: engineValue)
                guard await core.engineDescriptor(for: engineID) != nil else {
                    throw AutomationCommandError.invalidArguments("engineID is not registered")
                }
                profile.preferredEngine = engineID
                changed = true
            }
            if let settings = arguments["settings"]?.objectValue {
                profile.settings = try settings.mapValues(coreJSON)
                changed = true
            }
            if let browserSettings = arguments["browserSettings"] {
                profile.browserSettings = try updatedBrowserSettings(
                    profile.browserSettings,
                    from: browserSettings
                )
                changed = true
            }
            guard changed else {
                throw AutomationCommandError.invalidArguments(
                    "name, engineID, settings, or browserSettings is required"
                )
            }
            profile.updatedAt = Date()
            try await updateProfile(profile)
            return profileJSON(profile)

        case AutomationCommandName.profileDelete:
            let id = try profileID(arguments)
            try requireBoundary(profileID: id, context: context)
            try await deleteProfile(id)
            return .object(["deleted": .bool(true)])

        case AutomationCommandName.profileSelect:
            guard [.user, .commandLine].contains(context.principal.kind),
                  context.principal.boundary.profileIDs == nil else {
                throw AutomationCommandError.forbidden(
                    "Changing the global external-open default requires an unbounded human-owner credential"
                )
            }
            let id = try profileID(arguments)
            try requireBoundary(profileID: id, context: context)
            try await setExplicitDefaultProfile(id)
            return .object(["selected": .string(id.description)])

        case AutomationCommandName.tabList:
            let requestedProfile: ProfileID?
            if let value = arguments["profileID"]?.stringValue {
                guard let uuid = UUID(uuidString: value) else { throw GargantuaRuntimeError.invalidIdentifier(value) }
                requestedProfile = ProfileID(rawValue: uuid)
                try requireBoundary(profileID: requestedProfile, context: context)
            } else {
                requestedProfile = nil
            }
            let snapshot = await core.snapshot()
            let persistent = Set(snapshot.profiles.filter { !$0.isEphemeral }.map(\.id))
            let tabs = snapshot.tabs.filter {
                persistent.contains($0.profileID) && (requestedProfile == nil || $0.profileID == requestedProfile)
                    && allows(tab: $0, context: context)
            }
            return .array(tabs.map(tabJSON))

        case AutomationCommandName.tabGet:
            let id = try tabID(arguments)
            guard let tab = await core.tab(id: id) else { throw AutomationCommandError.resourceNotFound("tab") }
            try requireTabBoundary(tab, context: context)
            return tabJSON(tab)

        case AutomationCommandName.tabOpen:
            if context.principal.boundary.tabIDs != nil {
                throw AutomationCommandError.forbidden("Tab-bounded principals cannot create new tabs")
            }
            let profile = try profileID(arguments)
            try requireBoundary(profileID: profile, context: context)
            let url = try optionalURL(arguments["url"])
            try requireOriginBoundary(url, context: context)
            let engine = arguments["engineID"]?.stringValue.map { RenderingEngineID(rawValue: $0) }
            return tabJSON(try await openTab(profileID: profile, url: url, engineID: engine))

        case AutomationCommandName.open:
            if context.principal.boundary.tabIDs != nil {
                throw AutomationCommandError.forbidden("Tab-bounded principals cannot create new tabs")
            }
            let url = try requiredURL(arguments["url"])
            try requireOriginBoundary(url, context: context)
            if arguments["profileID"] != nil {
                let profile = try profileID(arguments)
                try requireBoundary(profileID: profile, context: context)
                let engine = arguments["engineID"]?.stringValue.map { RenderingEngineID(rawValue: $0) }
                return tabJSON(try await openTab(profileID: profile, url: url, engineID: engine))
            }
            let source: ExternalOpenSource = context.principal.kind == .mcpAgent
                ? .mcp(agentID: context.principal.id)
                : .cli(clientID: context.principal.id)
            let request = ExternalOpenRequest(url: url, source: source)
            let decision = await core.resolveExternalOpen(request)
            switch decision {
            case let .resolved(profileID, engineID, _, _):
                try requireBoundary(profileID: profileID, context: context)
                // `open` can omit profileID and be resolved by an explicit user rule/default.
                // Re-evaluate the live Core ceiling against that concrete profile before opening.
                try await enforceCorePermission(
                    command: command.name,
                    arguments: ["profileID": .string(profileID.description)],
                    context: context
                )
                return tabJSON(try await openTab(profileID: profileID, url: url, engineID: engineID))
            case let .requiresUserSelection(profileIDs, suggestedEngine, matchedRule):
                let allowed = profileIDs.filter { allows(profileID: $0, context: context) }
                guard !allowed.isEmpty else {
                    throw AutomationCommandError.forbidden("No profile is inside this principal's boundary")
                }
                let requestID = UUID()
                emit(.profileSelectionRequired(
                    id: requestID,
                    request: request,
                    decision: .requiresUserSelection(
                        availableProfileIDs: allowed,
                        suggestedEngineID: suggestedEngine,
                        matchedRuleID: matchedRule
                    )
                ))
                return .object([
                    "status": .string("profile-selection-required"),
                    "requestID": .string(requestID.uuidString.lowercased()),
                ])
            }

        case AutomationCommandName.tabClose:
            let id = try tabID(arguments)
            if let tab = await core.tab(id: id) { try requireTabBoundary(tab, context: context) }
            try await closeTab(id)
            return .object(["closed": .bool(true)])

        case AutomationCommandName.tabActivate:
            let id = try tabID(arguments)
            if let tab = await core.tab(id: id) { try requireTabBoundary(tab, context: context) }
            try await selectTab(id)
            return .object(["active": .string(id.description)])

        case AutomationCommandName.tabNavigate:
            let id = try tabID(arguments)
            guard let tab = await core.tab(id: id) else { throw AutomationCommandError.resourceNotFound("tab") }
            try requireTabBoundary(tab, context: context)
            let url = try requiredURL(arguments["url"])
            try requireOriginBoundary(url, context: context)
            try await updateNavigation(tabID: id, url: url, title: tab.title, loadingState: .loading)
            return .object(["queued": .bool(true), "tabID": .string(id.description)])

        case AutomationCommandName.dataGet:
            let profile = try profileID(arguments)
            try ensureProfileIsActive(profile)
            let namespace = try namespace(arguments, context: context)
            try requireBoundary(profileID: profile, namespace: namespace, context: context)
            let record = try await repository.arbitraryData(
                profileID: profile,
                namespace: namespace,
                owner: owner(for: context.principal),
                key: try string("key", in: arguments)
            )
            guard let record else { throw AutomationCommandError.resourceNotFound("data") }
            return try automationJSON(record.value)

        case AutomationCommandName.dataList, AutomationCommandName.dataQuery:
            let profile = try profileID(arguments)
            try ensureProfileIsActive(profile)
            guard let namespaceText = arguments["namespace"]?.stringValue else {
                // A cross-namespace result set cannot honor a namespace-specific Core deny without
                // evaluating every record. Keep the initial API fail-closed and require one scope.
                throw AutomationCommandError.invalidArguments("namespace is required")
            }
            let namespace = try DataNamespace(rawValue: namespaceText)
            try requireBoundary(profileID: profile, namespace: namespace, context: context)
            var records = try await repository.arbitraryData(matching: .init(
                profileID: profile,
                namespace: namespace,
                owner: owner(for: context.principal),
                limit: 1_000
            ))
            if command.name == AutomationCommandName.dataQuery,
               let query = arguments["query"]?.stringValue,
               !query.isEmpty {
                records = records.filter { record in
                    if record.key.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil { return true }
                    guard let data = try? JSONEncoder().encode(record.value),
                          let text = String(data: data, encoding: .utf8) else { return false }
                    return text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                }
            }
            return .array(try records.map { record in
                .object([
                    "id": .string(record.id.description),
                    "namespace": .string(record.namespace.rawValue),
                    "key": .string(record.key),
                    "schemaVersion": .integer(Int64(record.schemaVersion)),
                    "value": try automationJSON(record.value),
                ])
            })

        case AutomationCommandName.dataPut:
            let profile = try profileID(arguments)
            try ensureProfileIsActive(profile)
            let namespace = try namespace(arguments, context: context)
            try requireBoundary(profileID: profile, namespace: namespace, context: context)
            let value = try coreJSON(arguments["value"] ?? .null)
            let key = try string("key", in: arguments)
            let requestedSchemaVersion = arguments["schemaVersion"]?.integerValue ?? 1
            guard requestedSchemaVersion > 0 else {
                throw AutomationCommandError.invalidArguments("schemaVersion must be a positive integer")
            }
            let existing = try await repository.arbitraryData(
                profileID: profile,
                namespace: namespace,
                owner: owner(for: context.principal),
                key: key
            )
            let record = ArbitraryDataRecord(
                id: existing?.id ?? ArbitraryDataRecordID(),
                namespace: namespace,
                key: key,
                owner: owner(for: context.principal),
                profileID: profile,
                permissions: [.structuredDataRead, .structuredDataWrite],
                schemaVersion: UInt(requestedSchemaVersion),
                value: value,
                createdAt: existing?.createdAt ?? Date(),
                updatedAt: Date()
            )
            try await repository.putArbitraryData(record)
            return .object(["id": .string(record.id.description)])

        case AutomationCommandName.dataDelete:
            let profile = try profileID(arguments)
            try ensureProfileIsActive(profile)
            let namespace = try namespace(arguments, context: context)
            try requireBoundary(profileID: profile, namespace: namespace, context: context)
            guard let record = try await repository.arbitraryData(
                profileID: profile,
                namespace: namespace,
                owner: owner(for: context.principal),
                key: try string("key", in: arguments)
            ) else { throw AutomationCommandError.resourceNotFound("data") }
            try await repository.deleteArbitraryData(id: record.id)
            return .object(["deleted": .bool(true)])

        case AutomationCommandName.workspaceGrantList:
            let requestedProfile: ProfileID?
            if arguments["profileID"] != nil {
                requestedProfile = try profileID(arguments)
                try requireBoundary(profileID: requestedProfile, context: context)
            } else {
                requestedProfile = nil
            }
            let grants = await workspaceGrants(profileID: requestedProfile).filter { grant in
                allows(profileID: grant.profileID, context: context)
                    && (context.principal.boundary.workspaceRootIDs?.contains(grant.id.rawValue) ?? true)
            }
            var values: [GargantuaAutomation.JSONValue] = []
            for grant in grants {
                values.append(workspaceGrantJSON(grant, available: await workspaces.isAvailable(grant.id)))
            }
            return .array(values)

        case AutomationCommandName.workspaceRegister:
            guard context.principal.kind == .user || context.principal.kind == .commandLine,
                  arguments["userSelected"]?.boolValue == true
            else {
                throw AutomationCommandError.forbidden("Only an explicit user or CLI selection can register a workspace root")
            }
            let profile = try profileID(arguments)
            try requireBoundary(profileID: profile, context: context)
            guard context.principal.boundary.workspaceRootIDs == nil else {
                throw AutomationCommandError.forbidden("Workspace-bounded principals cannot register new roots")
            }
            let rootPath = try string("rootPath", in: arguments)
            guard rootPath.hasPrefix("/"), !rootPath.contains("\0") else {
                throw AutomationCommandError.invalidArguments("rootPath must be an absolute local path")
            }
            let grant = try await registerUserSelectedWorkspace(
                profileID: profile,
                root: URL(fileURLWithPath: rootPath, isDirectory: true),
                permissions: try workspacePermissions(arguments),
                displayName: arguments["displayName"]?.stringValue
            )
            return workspaceGrantJSON(grant)

        case AutomationCommandName.workspaceUpdate:
            let workspace = try workspaceID(arguments)
            guard let existing = await workspaces.grant(workspace) else {
                throw AutomationCommandError.resourceNotFound("workspace")
            }
            try requireBoundary(profileID: existing.profileID, workspaceID: workspace, context: context)
            let updated = try await updateWorkspaceGrant(
                id: workspace,
                permissions: try workspacePermissions(arguments),
                displayName: arguments["displayName"]?.stringValue
            )
            return workspaceGrantJSON(updated)

        case AutomationCommandName.workspaceRevoke:
            let workspace = try workspaceID(arguments)
            guard let existing = await workspaces.grant(workspace) else {
                throw AutomationCommandError.resourceNotFound("workspace")
            }
            try requireBoundary(profileID: existing.profileID, workspaceID: workspace, context: context)
            try await revokeWorkspace(workspace)
            return .object(["revoked": .bool(true)])

        case AutomationCommandName.workspaceList, AutomationCommandName.workspaceTree:
            let workspace = try workspaceID(arguments)
            let path = arguments["path"]?.stringValue ?? ""
            try await requireWorkspaceBoundary(workspace, relativePath: path, context: context)
            let entries: [WorkspaceEntry]
            if command.name == AutomationCommandName.workspaceTree {
                let depth = Int(arguments["depth"]?.integerValue ?? 8)
                let limit = Int(arguments["limit"]?.integerValue ?? 2_000)
                guard (0...64).contains(depth), (0...10_000).contains(limit) else {
                    throw AutomationCommandError.invalidArguments("depth or limit is outside the allowed range")
                }
                entries = try await workspaces.tree(workspace, at: path, maximumDepth: depth, limit: limit)
            } else {
                entries = try await workspaces.list(workspace, at: path)
            }
            return .array(entries.map { .object([
                "path": .string($0.relativePath),
                "directory": .bool($0.isDirectory),
                "symlink": .bool($0.isSymbolicLink),
                "bytes": $0.byteCount.map { .integer($0) } ?? .null,
            ]) })

        case AutomationCommandName.workspaceRead:
            let workspace = try workspaceID(arguments)
            let path = try string("path", in: arguments)
            try await requireWorkspaceBoundary(workspace, relativePath: path, context: context)
            let data = try await workspaces.read(workspace, relativePath: path)
            return .object(["base64": .string(data.base64EncodedString())])

        case AutomationCommandName.workspaceWrite:
            let workspace = try workspaceID(arguments)
            let path = try string("path", in: arguments)
            try await requireWorkspaceBoundary(workspace, relativePath: path, context: context)
            let data = Data((try string("content", in: arguments)).utf8)
            try await workspaces.write(workspace, relativePath: path, data: data)
            return .object(["written": .bool(true)])

        case AutomationCommandName.workspaceSearch:
            let workspace = try workspaceID(arguments)
            let path = arguments["path"]?.stringValue ?? ""
            try await requireWorkspaceBoundary(workspace, relativePath: path, context: context)
            let matches = try await workspaces.search(workspace, at: path, query: try string("query", in: arguments))
            return .array(matches.map { .object([
                "path": .string($0.relativePath), "line": .integer(Int64($0.line)),
                "column": .integer(Int64($0.column)), "preview": .string($0.preview),
            ]) })

        case AutomationCommandName.workspaceDiff:
            let workspace = try workspaceID(arguments)
            let path = try string("path", in: arguments)
            try await requireWorkspaceBoundary(workspace, relativePath: path, context: context)
            let diff = try await workspaces.unifiedDiff(
                workspace,
                relativePath: path,
                replacement: try string("content", in: arguments)
            )
            return .object(["diff": .string(diff)])

        case AutomationCommandName.workspaceTerminal:
            let workspace = try workspaceID(arguments)
            let directory = arguments["path"]?.stringValue ?? ""
            try await requireWorkspaceBoundary(workspace, relativePath: directory, context: context)
            guard let commandValues = arguments["command"]?.arrayValue,
                  let executable = commandValues.first?.stringValue,
                  commandValues.allSatisfy({ $0.stringValue != nil })
            else { throw AutomationCommandError.invalidArguments("command must be a non-empty string array") }
            let result = try await runWorkspaceTerminal(
                workspaceID: workspace,
                executable: executable,
                arguments: commandValues.dropFirst().compactMap(\.stringValue),
                relativeDirectory: directory
            )
            return .object([
                "exitCode": .integer(Int64(result.exitCode)),
                "stdout": .string(String(decoding: result.standardOutput, as: UTF8.self)),
                "stderr": .string(String(decoding: result.standardError, as: UTF8.self)),
                "stdoutBase64": .string(result.standardOutput.base64EncodedString()),
                "stderrBase64": .string(result.standardError.base64EncodedString()),
            ])

        case AutomationCommandName.workspaceEditorStart:
            let workspace = try workspaceID(arguments)
            try await requireWorkspaceBoundary(workspace, relativePath: "", context: context)
            let session = try await startWorkspaceEditor(workspaceID: workspace)
            return .object([
                "sessionID": .string(session.id.uuidString.lowercased()),
                "workspaceRootID": .string(workspace.rawValue),
                "running": .bool(true),
            ])

        case AutomationCommandName.workspaceEditorStop:
            let workspace = try workspaceID(arguments)
            try await requireWorkspaceBoundary(workspace, relativePath: "", context: context)
            await stopWorkspaceEditor(workspaceID: workspace)
            return .object(["stopped": .bool(true)])

        case AutomationCommandName.workspaceEditorStatus:
            let requestedProfile = arguments["profileID"] == nil ? nil : try profileID(arguments)
            if let requestedProfile { try requireBoundary(profileID: requestedProfile, context: context) }
            let statuses = await workspaceEditorStatuses(profileID: requestedProfile).filter { status in
                allows(profileID: status.profileID, context: context)
                    && (context.principal.boundary.workspaceRootIDs?.contains(status.workspaceID.rawValue) ?? true)
            }
            return .array(statuses.map { status in .object([
                "sessionID": .string(status.sessionID.uuidString.lowercased()),
                "workspaceRootID": .string(status.workspaceID.rawValue),
                "profileID": .string(status.profileID.description),
                "running": .bool(status.isRunning),
            ]) })

        case AutomationCommandName.pageScreenshot:
            let id = try tabID(arguments)
            guard let tab = await core.tab(id: id) else { throw AutomationCommandError.resourceNotFound("tab") }
            try requireTabBoundary(tab, context: context)
            try requireAutomatablePage(tab)
            guard let pageAutomation else { throw GargantuaRuntimeError.unavailable("No page engine is attached") }
            let snapshot = try await pageAutomation.snapshot(tabID: id)
            return .object([
                "mediaType": .string(snapshot.mediaType),
                "width": .integer(Int64(snapshot.pixelWidth)), "height": .integer(Int64(snapshot.pixelHeight)),
                "base64": .string(snapshot.data.base64EncodedString()),
            ])

        case AutomationCommandName.pageGet:
            let id = try tabID(arguments)
            guard let tab = await core.tab(id: id) else { throw AutomationCommandError.resourceNotFound("tab") }
            try requireTabBoundary(tab, context: context)
            try requireAutomatablePage(tab)
            guard let pageAutomation else { throw GargantuaRuntimeError.unavailable("No page engine is attached") }
            return try automationJSON(await pageAutomation.evaluate(tabID: id, source: "document.documentElement.outerHTML"))

        case AutomationCommandName.pageInteract:
            let id = try tabID(arguments)
            guard let tab = await core.tab(id: id) else { throw AutomationCommandError.resourceNotFound("tab") }
            try requireTabBoundary(tab, context: context)
            try requireAutomatablePage(tab)
            guard let pageAutomation else { throw GargantuaRuntimeError.unavailable("No page engine is attached") }
            return try automationJSON(await pageAutomation.interact(tabID: id, action: try coreJSON(command.arguments)))

        case AutomationCommandName.pageDevTools:
            let id = try tabID(arguments)
            guard let tab = await core.tab(id: id) else { throw AutomationCommandError.resourceNotFound("tab") }
            try requireTabBoundary(tab, context: context)
            try requireAutomatablePage(tab)
            guard let pageAutomation else { throw GargantuaRuntimeError.unavailable("No page engine is attached") }
            try await pageAutomation.openDeveloperTools(tabID: id)
            return .object(["opened": .bool(true)])

        default:
            throw AutomationCommandError.methodNotFound(command.name)
        }
    }

    private func string(_ name: String, in arguments: [String: GargantuaAutomation.JSONValue]) throws -> String {
        guard let value = arguments[name]?.stringValue, !value.isEmpty else {
            throw AutomationCommandError.invalidArguments("Missing \(name)")
        }
        return value
    }

    private func emitServerStopRequest() {
        emit(.serverStopRequested)
    }

    private func profileID(_ arguments: [String: GargantuaAutomation.JSONValue]) throws -> ProfileID {
        let value = try string("profileID", in: arguments)
        guard let uuid = UUID(uuidString: value) else { throw GargantuaRuntimeError.invalidIdentifier(value) }
        return ProfileID(rawValue: uuid)
    }

    private func tabID(_ arguments: [String: GargantuaAutomation.JSONValue]) throws -> TabID {
        let value = try string("tabID", in: arguments)
        guard let uuid = UUID(uuidString: value) else { throw GargantuaRuntimeError.invalidIdentifier(value) }
        return TabID(rawValue: uuid)
    }

    private func workspaceID(_ arguments: [String: GargantuaAutomation.JSONValue]) throws -> WorkspaceID {
        WorkspaceID(rawValue: try string("workspaceRootID", in: arguments))
    }

    private func workspacePermissions(
        _ arguments: [String: GargantuaAutomation.JSONValue]
    ) throws -> WorkspacePermission {
        guard let values = arguments["permissions"]?.arrayValue, !values.isEmpty else {
            throw AutomationCommandError.invalidArguments("permissions must be a non-empty array")
        }
        var result: WorkspacePermission = []
        for value in values {
            switch value.stringValue {
            case "list": result.insert(.list)
            case "read": result.insert(.read)
            case "search": result.insert(.search)
            case "write": result.insert(.write)
            case "terminal": result.insert(.terminal)
            case "editor": result.insert(.editor)
            default: throw AutomationCommandError.invalidArguments("Unknown workspace permission")
            }
        }
        return result
    }

    private func workspaceGrantJSON(
        _ grant: WorkspaceGrant,
        available: Bool = true
    ) -> GargantuaAutomation.JSONValue {
        var permissions: [GargantuaAutomation.JSONValue] = []
        if grant.permissions.contains(.list) { permissions.append(.string("list")) }
        if grant.permissions.contains(.read) { permissions.append(.string("read")) }
        if grant.permissions.contains(.search) { permissions.append(.string("search")) }
        if grant.permissions.contains(.write) { permissions.append(.string("write")) }
        if grant.permissions.contains(.terminal) { permissions.append(.string("terminal")) }
        if grant.permissions.contains(.editor) { permissions.append(.string("editor")) }
        return .object([
            "workspaceRootID": .string(grant.id.rawValue),
            "profileID": .string(grant.profileID.description),
            "displayName": .string(grant.displayName),
            "permissions": .array(permissions),
            "available": .bool(available),
        ])
    }

    private func namespace(
        _ arguments: [String: GargantuaAutomation.JSONValue],
        context: AutomationRequestContext
    ) throws -> DataNamespace {
        try DataNamespace(rawValue: arguments["namespace"]?.stringValue ?? "principal.\(context.principal.id)")
    }

    private func requiredURL(_ value: GargantuaAutomation.JSONValue?) throws -> URL {
        guard let text = value?.stringValue,
              let url = URL(string: text),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false,
              url.user == nil,
              url.password == nil else {
            throw AutomationCommandError.invalidArguments("A valid HTTP(S) URL is required")
        }
        return url
    }

    private func requireAutomatablePage(_ tab: BrowserTab) throws {
        guard let scheme = tab.url?.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            throw AutomationCommandError.forbidden("Internal dashboard and browser UI pages cannot be automated")
        }
    }

    private func optionalURL(_ value: GargantuaAutomation.JSONValue?) throws -> URL? {
        guard value != nil else { return nil }
        return try requiredURL(value)
    }

    private func profileJSON(_ profile: BrowserProfile) -> GargantuaAutomation.JSONValue {
        .object([
            "id": .string(profile.id.description), "name": .string(profile.name),
            "engineID": .string(profile.preferredEngine.rawValue), "ephemeral": .bool(profile.isEphemeral),
            "browserSettings": .object([
                "webKit": .object([
                    "javaScriptEnabled": .bool(profile.browserSettings.webKit.javaScriptEnabled),
                    "linkPreviewsEnabled": .bool(profile.browserSettings.webKit.linkPreviewsEnabled),
                    "mediaAutoplayEnabled": .bool(profile.browserSettings.webKit.mediaAutoplayEnabled),
                    "developerToolsEnabled": .bool(profile.browserSettings.webKit.developerToolsEnabled),
                    "extensionsEnabled": .bool(profile.browserSettings.webKit.extensionsEnabled),
                ]),
                "chrome": .object([
                    "javaScriptEnabled": .bool(profile.browserSettings.chrome.javaScriptEnabled),
                    "imagesEnabled": .bool(profile.browserSettings.chrome.imagesEnabled),
                    "localStorageEnabled": .bool(profile.browserSettings.chrome.localStorageEnabled),
                    "developerToolsEnabled": .bool(profile.browserSettings.chrome.developerToolsEnabled),
                    "extensionsEnabled": .bool(profile.browserSettings.chrome.extensionsEnabled),
                ]),
            ]),
        ])
    }

    private func tabJSON(_ tab: BrowserTab) -> GargantuaAutomation.JSONValue {
        .object([
            "id": .string(tab.id.description), "profileID": .string(tab.profileID.description),
            "windowID": .string(tab.windowID.description), "engineID": .string(tab.engineID.rawValue),
            "url": tab.url.map { .string($0.absoluteString) } ?? .null,
            "title": .string(tab.title), "loadingState": .string(tab.loadingState.rawValue),
        ])
    }

    private func owner(for principal: AutomationPrincipal) -> StructuredDataOwner {
        switch principal.kind {
        case .dashboard: .dashboard(DashboardID(rawValue: UUID(uuidString: principal.id) ?? UUID()))
        case .extensionProcess: .extension(ExtensionID(rawValue: principal.id))
        case .mcpAgent: .agent(principal.id)
        case .user: .user(principal.id)
        default: .agent(principal.id)
        }
    }

    private func allows(profileID: ProfileID, context: AutomationRequestContext) -> Bool {
        context.principal.boundary.profileIDs?.contains(profileID.description) ?? true
    }

    private func allows(tab: BrowserTab, context: AutomationRequestContext) -> Bool {
        guard allows(profileID: tab.profileID, context: context) else { return false }
        if let tabIDs = context.principal.boundary.tabIDs, !tabIDs.contains(tab.id.description) { return false }
        if let origins = context.principal.boundary.origins {
            let allowed = Set(origins.compactMap(Self.canonicalBoundaryOrigin))
            guard allowed.count == origins.count,
                  let origin = Self.origin(of: tab.url),
                  allowed.contains(origin) else { return false }
        }
        return true
    }

    private func requireTabBoundary(_ tab: BrowserTab, context: AutomationRequestContext) throws {
        guard allows(tab: tab, context: context) else {
            throw AutomationCommandError.forbidden("Tab is outside this principal's resource boundary")
        }
    }

    private func requireOriginBoundary(_ url: URL?, context: AutomationRequestContext) throws {
        guard let configured = context.principal.boundary.origins else { return }
        let allowed = Set(configured.compactMap(Self.canonicalBoundaryOrigin))
        guard allowed.count == configured.count else {
            throw AutomationCommandError.forbidden("The principal contains an invalid origin boundary")
        }
        guard let origin = Self.origin(of: url), allowed.contains(origin) else {
            throw AutomationCommandError.forbidden("Target URL is outside this principal's origin boundary")
        }
    }

    private func requireWorkspaceBoundary(
        _ workspaceID: WorkspaceID,
        relativePath: String,
        context: AutomationRequestContext
    ) async throws {
        try ensureWorkspaceGrantIsStable(workspaceID)
        guard let grant = await workspaces.grant(workspaceID) else {
            throw AutomationCommandError.resourceNotFound("workspace")
        }
        try ensureWorkspaceGrantIsStable(workspaceID)
        try ensureProfileIsActive(grant.profileID)
        guard await workspaces.isAvailable(workspaceID) else {
            throw AutomationCommandError.forbidden("Workspace root must be selected again before use")
        }
        try ensureWorkspaceGrantIsStable(workspaceID)
        try requireBoundary(profileID: grant.profileID, workspaceID: workspaceID, context: context)
        if let byWorkspace = context.principal.boundary.workspacePathPrefixes {
            guard let prefixes = byWorkspace[workspaceID.rawValue] else {
                throw AutomationCommandError.forbidden("Workspace has no permitted path prefix")
            }
            let normalized = relativePath.split(separator: "/").reduce(into: [String]()) { result, component in
                if component == "." || component.isEmpty { return }
                if component == ".." { result.append("..") } else { result.append(String(component)) }
            }.joined(separator: "/")
            guard !normalized.split(separator: "/").contains(".."),
                  prefixes.contains(where: { prefix in
                      let clean = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                      return clean.isEmpty || normalized == clean || normalized.hasPrefix(clean + "/")
                  }) else {
                throw AutomationCommandError.forbidden("Workspace path is outside this principal's prefix boundary")
            }
        }
    }

    private func requireBoundary(
        profileID: ProfileID? = nil,
        namespace: DataNamespace? = nil,
        workspaceID: WorkspaceID? = nil,
        context: AutomationRequestContext
    ) throws {
        if let profileID, !allows(profileID: profileID, context: context) {
            throw AutomationCommandError.forbidden("Profile is outside this principal's resource boundary")
        }
        if let namespace, let allowed = context.principal.boundary.dataNamespaces,
           !allowed.contains(namespace.rawValue) {
            throw AutomationCommandError.forbidden("Namespace is outside this principal's resource boundary")
        }
        if let workspaceID, let allowed = context.principal.boundary.workspaceRootIDs,
           !allowed.contains(workspaceID.rawValue) {
            throw AutomationCommandError.forbidden("Workspace is outside this principal's resource boundary")
        }
    }

    private static func origin(of url: URL?) -> String? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              ["http", "https"].contains(scheme) else { return nil }
        return canonicalOrigin(scheme: scheme, host: host, port: url.port)
    }

    private static func canonicalBoundaryOrigin(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              ["http", "https"].contains(scheme),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/" else { return nil }
        components.scheme = scheme
        components.host = host
        return canonicalOrigin(scheme: scheme, host: host, port: components.port)
    }

    private static func canonicalOrigin(scheme: String, host: String, port: Int?) -> String? {
        let normalizedPort: Int?
        if (scheme == "https" && port == 443) || (scheme == "http" && port == 80) {
            normalizedPort = nil
        } else {
            normalizedPort = port
        }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = normalizedPort
        return components.string
    }

    private func coreJSON(_ value: GargantuaAutomation.JSONValue) throws -> GargantuaCore.JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(GargantuaCore.JSONValue.self, from: data)
    }

    private func automationJSON(_ value: GargantuaCore.JSONValue) throws -> GargantuaAutomation.JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(GargantuaAutomation.JSONValue.self, from: data)
    }

    private func updatedBrowserSettings(
        _ current: ProfileBrowserSettings,
        from value: GargantuaAutomation.JSONValue
    ) throws -> ProfileBrowserSettings {
        guard let root = value.objectValue else {
            throw AutomationCommandError.invalidArguments("browserSettings must be an object")
        }
        var result = current
        if let value = root["webKit"] {
            guard let settings = value.objectValue else {
                throw AutomationCommandError.invalidArguments("browserSettings.webKit must be an object")
            }
            try requireOnlyKeys(
                settings,
                allowed: [
                    "javaScriptEnabled", "linkPreviewsEnabled", "mediaAutoplayEnabled",
                    "developerToolsEnabled", "extensionsEnabled",
                ],
                path: "browserSettings.webKit"
            )
            try assignBoolean(settings, "javaScriptEnabled", to: &result.webKit.javaScriptEnabled)
            try assignBoolean(settings, "linkPreviewsEnabled", to: &result.webKit.linkPreviewsEnabled)
            try assignBoolean(settings, "mediaAutoplayEnabled", to: &result.webKit.mediaAutoplayEnabled)
            try assignBoolean(settings, "developerToolsEnabled", to: &result.webKit.developerToolsEnabled)
            try assignBoolean(settings, "extensionsEnabled", to: &result.webKit.extensionsEnabled)
        }
        if let value = root["chrome"] {
            guard let settings = value.objectValue else {
                throw AutomationCommandError.invalidArguments("browserSettings.chrome must be an object")
            }
            try requireOnlyKeys(
                settings,
                allowed: [
                    "javaScriptEnabled", "imagesEnabled", "localStorageEnabled",
                    "developerToolsEnabled", "extensionsEnabled",
                ],
                path: "browserSettings.chrome"
            )
            try assignBoolean(settings, "javaScriptEnabled", to: &result.chrome.javaScriptEnabled)
            try assignBoolean(settings, "imagesEnabled", to: &result.chrome.imagesEnabled)
            try assignBoolean(settings, "localStorageEnabled", to: &result.chrome.localStorageEnabled)
            try assignBoolean(settings, "developerToolsEnabled", to: &result.chrome.developerToolsEnabled)
            try assignBoolean(settings, "extensionsEnabled", to: &result.chrome.extensionsEnabled)
        }
        let unknown = Set(root.keys).subtracting(["webKit", "chrome"])
        guard unknown.isEmpty else {
            throw AutomationCommandError.invalidArguments(
                "Unknown browserSettings keys: \(unknown.sorted().joined(separator: ", "))"
            )
        }
        return result
    }

    private func requireOnlyKeys(
        _ values: [String: GargantuaAutomation.JSONValue],
        allowed: Set<String>,
        path: String
    ) throws {
        let unknown = Set(values.keys).subtracting(allowed)
        guard unknown.isEmpty else {
            throw AutomationCommandError.invalidArguments(
                "Unknown \(path) keys: \(unknown.sorted().joined(separator: ", "))"
            )
        }
    }

    private func assignBoolean(
        _ values: [String: GargantuaAutomation.JSONValue],
        _ key: String,
        to destination: inout Bool
    ) throws {
        guard let value = values[key] else { return }
        guard let boolean = value.boolValue else {
            throw AutomationCommandError.invalidArguments("\(key) must be a boolean")
        }
        destination = boolean
    }

    private func enforceCorePermission(
        command: String,
        arguments: [String: GargantuaAutomation.JSONValue],
        context: AutomationRequestContext
    ) async throws {
        let subject = actorIdentity(for: context.principal)
        var profileID = arguments["profileID"]?.stringValue
            .flatMap(UUID.init(uuidString:))
            .map(ProfileID.init(rawValue:))
        // Private sessions are local UI capabilities. Even a wildcard owner
        // token must not be able to enumerate or address them.
        if let profileID, await core.profile(id: profileID)?.isEphemeral == true {
            throw AutomationCommandError.resourceNotFound("profile")
        }
        var resource: PermissionResource = .application

        if let text = arguments["tabID"]?.stringValue,
           let uuid = UUID(uuidString: text),
           let tab = await core.tab(id: TabID(rawValue: uuid)) {
            guard await core.profile(id: tab.profileID)?.isEphemeral == false else {
                throw AutomationCommandError.resourceNotFound("tab")
            }
            profileID = tab.profileID
            resource = .tab(tab.id)
        } else if let text = arguments["workspaceRootID"]?.stringValue {
            let workspaceID = WorkspaceID(rawValue: text)
            if let grant = await workspaces.grant(workspaceID) { profileID = grant.profileID }
            resource = .workspace(workspaceID)
        } else if let namespaceText = arguments["namespace"]?.stringValue,
                  let namespace = try? DataNamespace(rawValue: namespaceText) {
            resource = .data(namespace: namespace)
        } else if [
            AutomationCommandName.dataGet,
            AutomationCommandName.dataPut,
            AutomationCommandName.dataDelete,
        ].contains(command),
                  let namespace = try? DataNamespace(rawValue: "principal.\(context.principal.id)") {
            resource = .data(namespace: namespace)
        } else if let profileID {
            resource = .profile(profileID)
        }

        guard let scope = coreScope(for: command) else { return }
        let result = try await core.authorize(
            subject: subject, profileID: profileID, scope: scope, resource: resource
        )
        if case .denied(.explicitlyDenied) = result {
            throw AutomationCommandError.forbidden("A live Core permission deny overrides this token")
        }
        if Self.highRiskCommands.contains(command), !result.isAllowed {
            throw AutomationCommandError.forbidden("A live Core permission grant is required for this high-risk command")
        }
    }

    private func actorIdentity(for principal: AutomationPrincipal) -> ActorIdentity {
        switch principal.kind {
        case .user: .user(principal.id)
        case .dashboard: .system(component: "dashboard:\(principal.id)")
        case .extensionProcess: .extension(ExtensionID(rawValue: principal.id))
        case .commandLine: .cli(clientID: principal.id)
        case .mcpAgent: .mcp(agentID: principal.id)
        case .internalService: .system(component: principal.id)
        }
    }

    private func coreScope(for command: String) -> PermissionScope? {
        switch command {
        case AutomationCommandName.profileList, AutomationCommandName.profileGet: .profilesRead
        case AutomationCommandName.auditList: .auditRead
        case AutomationCommandName.profileCreate, AutomationCommandName.profileUpdate,
             AutomationCommandName.profileDelete, AutomationCommandName.profileSelect: .profilesControl
        case AutomationCommandName.tabList, AutomationCommandName.tabGet: .tabsRead
        case AutomationCommandName.tabOpen, AutomationCommandName.tabClose,
             AutomationCommandName.tabActivate, AutomationCommandName.tabNavigate,
             AutomationCommandName.open: .tabsControl
        case AutomationCommandName.pageGet: .pageRead
        case AutomationCommandName.pageInteract: .pageControl
        case AutomationCommandName.pageScreenshot: .screenshots
        case AutomationCommandName.pageDevTools: .developerTools
        case AutomationCommandName.dataGet, AutomationCommandName.dataList,
             AutomationCommandName.dataQuery: .structuredDataRead
        case AutomationCommandName.dataPut, AutomationCommandName.dataDelete: .structuredDataWrite
        case AutomationCommandName.workspaceList, AutomationCommandName.workspaceTree,
             AutomationCommandName.workspaceRead, AutomationCommandName.workspaceSearch,
             AutomationCommandName.workspaceDiff, AutomationCommandName.workspaceGrantList,
             AutomationCommandName.workspaceEditorStatus: .workspaceRead
        case AutomationCommandName.workspaceWrite: .workspaceWrite
        case AutomationCommandName.workspaceTerminal: .terminalExecute
        case AutomationCommandName.workspaceRegister, AutomationCommandName.workspaceUpdate,
             AutomationCommandName.workspaceRevoke, AutomationCommandName.workspaceEditorStart,
             AutomationCommandName.workspaceEditorStop: .workspaceWrite
        default: nil
        }
    }

    private static let highRiskCommands: Set<String> = [
        AutomationCommandName.profileDelete,
        AutomationCommandName.profileSelect,
        AutomationCommandName.auditList,
        AutomationCommandName.tabClose,
        AutomationCommandName.pageInteract,
        AutomationCommandName.pageDevTools,
        AutomationCommandName.dataPut,
        AutomationCommandName.dataDelete,
        AutomationCommandName.workspaceWrite,
        AutomationCommandName.workspaceTerminal,
        AutomationCommandName.workspaceRegister,
        AutomationCommandName.workspaceUpdate,
        AutomationCommandName.workspaceRevoke,
        AutomationCommandName.workspaceEditorStart,
        AutomationCommandName.workspaceEditorStop,
    ]
}
