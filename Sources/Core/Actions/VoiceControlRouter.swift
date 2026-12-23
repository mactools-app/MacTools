import Foundation
import MacToolsPluginKit

/// A session can invoke only discovered provider capabilities and validated application targets.
@MainActor
final class VoiceControlRouter {
    private struct Grant {
        let owner: String
        let ownerIdentity: ObjectIdentifier
        let contextID: UUID
        let allowedPluginIDs: Set<String>
        let expires: ContinuousClock.Instant
        // VoiceConversation ends at 570 seconds, before the 600-second host grant expires.
        var workflowDeadline: ContinuousClock.Instant { expires.advanced(by: .seconds(-30)) }
        var issued: [String: Binding] = [:]
    }
    private struct Binding: Equatable {
        enum Operation: Equatable {
            case application(VoiceApplicationTarget)
            case workflow(VoiceWorkflowTarget)
            case action(ActionReference, ActionDefinition, parameterized: Bool)
            case query(PluginVoiceQuery)
            case feature
        }
        let pluginID: String
        let identity: ObjectIdentifier
        let operation: Operation
    }
    private let registry: ActionRegistry
    private let executor: ActionExecutor
    private let confirmation: any ActionConfirmationRequesting
    private let plugins: () -> [any MacToolsPlugin]
    private let openFeature: (String) -> Void
    private let applications: any VoiceApplicationControlling
    private let workflowCatalog: VoiceWorkflowCatalog?
    private let now: () -> ContinuousClock.Instant
    // A colon cannot occur in an installable plugin ID, so this host entry cannot collide.
    static let applicationProviderID = "host:applications"
    private var contexts: [String: UUID] = [:]
    private var grants: [UUID: Grant] = [:]
    private var operations: [UUID: (UUID, Task<PluginVoiceReply, Never>)] = [:]
    private let surface = ActionExposureSurface(rawValue: "voice-control")

    private func hasSelfActions(_ plugin: any MacToolsPlugin) -> Bool {
        (plugin as? any PluginVoiceSelfActionProviding)?.voiceSelfActionIDs.isEmpty == false
            || (plugin as? any PluginVoiceSelfParameterizedActionProviding)?.voiceSelfParameterizedActionIDs.isEmpty == false
    }

    private func allowsSelfAction(_ plugin: any MacToolsPlugin, id: String, parameterized: Bool) -> Bool {
        if parameterized {
            return (plugin as? any PluginVoiceSelfParameterizedActionProviding)?.voiceSelfParameterizedActionIDs.contains(id) == true
        }
        return (plugin as? any PluginVoiceSelfActionProviding)?.voiceSelfActionIDs.contains(id) == true
    }

    init(registry: ActionRegistry, executor: ActionExecutor,
         confirmation: any ActionConfirmationRequesting,
         plugins: @escaping () -> [any MacToolsPlugin], openFeature: @escaping (String) -> Void,
         applications: (any VoiceApplicationControlling)? = nil,
         workflowCatalog: VoiceWorkflowCatalog? = nil,
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.registry = registry; self.executor = executor; self.confirmation = confirmation
        self.plugins = plugins; self.openFeature = openFeature
        self.applications = applications ?? SystemVoiceApplicationController()
        self.workflowCatalog = workflowCatalog
        self.now = now
    }

    func context(owner: String) -> PluginVoiceControlHostContext {
        let identity = plugins().first { $0.metadata.id == owner }.map(ObjectIdentifier.init)
        let contextID = UUID()
        revoke(owner: owner)
        contexts[owner] = contextID
        return PluginVoiceControlHostContext(providers: { [weak self] in
            guard let self else { return [] }
            return self.plugins().filter {
                $0.metadata.id != owner || self.hasSelfActions($0)
            }.map {
                PluginVoiceProvider(id: $0.metadata.id, title: $0.metadata.title)
            } + [.init(id: Self.applicationProviderID,
                       title: AppL10n.feature("voice.applications.title", defaultValue: "应用"))] + (self.workflowCatalog.map { [$0.provider] } ?? [])
        }, begin: { [weak self] excluded in
            guard let self, owner == "voice-control", let identity,
                  self.contexts[owner] == contextID,
                  self.plugins().contains(where: { $0.metadata.id == owner && ObjectIdentifier($0) == identity }) else { return nil }
            self.endSessions(owner: owner)
            let id = UUID()
            let allowed = Set(self.plugins().filter {
                $0.metadata.id != owner || self.hasSelfActions($0)
            }.map(\.metadata.id)).union([Self.applicationProviderID])
                .union(self.workflowCatalog == nil ? [] : [VoiceWorkflowCatalog.providerID]).subtracting(excluded)
            self.grants[id] = Grant(owner: owner, ownerIdentity: identity, contextID: contextID, allowedPluginIDs: allowed,
                                    expires: self.now().advanced(by: .seconds(600)))
            return id
        }, end: { [weak self] id in
            guard self?.grants[id]?.owner == owner else { return }
            self?.end(id)
        }, request: { [weak self] id, request in
            guard let self, self.grants[id]?.owner == owner else { return .init(status: "sessionEnded") }
            let operationID = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self else { return PluginVoiceReply(status: "sessionEnded") }
                return await self.route(request, sessionID: id)
            }
            self.operations[operationID] = (id, task)
            defer { self.operations[operationID] = nil }
            return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        })
    }

    func revoke(owner: String) {
        contexts[owner] = nil
        endSessions(owner: owner)
    }

    private func endSessions(owner: String) {
        for id in grants.keys.filter({ grants[$0]?.owner == owner }) { end(id) }
    }

    private func end(_ id: UUID) {
        grants[id] = nil
        for (_, operation) in operations where operation.0 == id { operation.1.cancel() }
    }

    private func valid(_ id: UUID) -> Bool {
        guard let grant = grants[id] else { return false }
        return now() < grant.expires && !Task.isCancelled && contexts[grant.owner] == grant.contextID
            && plugins().contains { $0.metadata.id == grant.owner && ObjectIdentifier($0) == grant.ownerIdentity }
    }

    private func canAdmitAction(_ binding: Binding, sessionID: UUID) -> Bool {
        guard valid(sessionID),
              grants[sessionID]?.allowedPluginIDs.contains(binding.pluginID) == true,
              let plugin = plugins().first(where: { $0.metadata.id == binding.pluginID }),
              ObjectIdentifier(plugin) == binding.identity,
              case let .action(reference, _, parameterized) = binding.operation else { return false }
        if binding.pluginID == grants[sessionID]?.owner {
            guard allowsSelfAction(plugin, id: reference.key.actionID, parameterized: parameterized) else {
                return false
            }
        }
        return parameterized
            ? (plugin as? any PluginVoiceParameterizedActionProviding)?.voiceParameterizedActionIDs.contains(reference.key.actionID) == true
            : registry.catalogEntries.contains { $0.reference == reference }
    }

    private func needsButton(_ key: ActionKey, owner: String) -> Bool {
        key.providerID == owner && key.actionID == "automatic-plugin-access-on"
    }

    private func confirmationService(sessionID: UUID) -> any ActionConfirmationRequesting {
        VoiceSessionConfirmation { [weak self] request in
            guard let self, valid(sessionID), let grant = grants[sessionID],
                  let owner = plugins().first(where: { $0.metadata.id == grant.owner && ObjectIdentifier($0) == grant.ownerIdentity }) else { return false }
            let approved: Bool
            if let presenter = owner as? any PluginVoiceConfirmationPresenting {
                // Changing future plugin access remains an explicit in-app button decision.
                let changesAccess = needsButton(request.reference.key, owner: grant.owner)
                approved = await presenter.confirmVoiceAction(.init(title: request.confirmation.title,
                    message: request.confirmation.message, confirmButtonTitle: request.confirmation.confirmButtonTitle,
                    allowsDirectControl: !changesAccess))
            } else { approved = await confirmation.confirm(request) }
            return approved && valid(sessionID)
        }
    }

    private func route(_ request: PluginVoiceRequest, sessionID: UUID) async -> PluginVoiceReply {
        guard valid(sessionID) else { return .init(status: "sessionEnded") }
        switch request {
        case let .search(query): return await discover(query, sessionID: sessionID)
        case let .perform(id, parameters):
            guard let binding = grants[sessionID]?.issued[id] else { return .init(status: "staleCapability") }
            if case let .workflow(target) = binding.operation {
                guard parameters.entries.isEmpty else { return .init(status: "invalidParameters") }
                guard let workflowCatalog, let grant = grants[sessionID],
                      binding.identity == ObjectIdentifier(workflowCatalog),
                      grant.allowedPluginIDs.contains(VoiceWorkflowCatalog.providerID) else { return .init(status: "unavailable") }
                let reply = await workflowCatalog.perform(target, allowed: grant.allowedPluginIDs.subtracting([grant.owner]),
                    executor: executor, confirmation: confirmationService(sessionID: sessionID),
                    timeRemaining: { [now] in now().duration(to: grant.workflowDeadline) },
                    valid: { [weak self] in self?.valid(sessionID) == true })
                return valid(sessionID) ? reply : .init(status: "sessionEnded")
            }
            if case let .application(target) = binding.operation {
                guard parameters.entries.isEmpty else { return .init(status: "invalidParameters") }
                guard binding.pluginID == Self.applicationProviderID,
                      binding.identity == ObjectIdentifier(applications),
                      grants[sessionID]?.allowedPluginIDs.contains(Self.applicationProviderID) == true else {
                    return .init(status: "unavailable")
                }
                do {
                    try await applications.open(target)
                    guard valid(sessionID) else { return .init(status: "sessionEnded") }
                    return .init(message: "Opened or activated the selected application. An already active app remains visible.")
                } catch {
                    return .init(status: valid(sessionID) ? "failedOrUncertain" : "sessionEnded",
                                 message: "The app could not be opened or its result is uncertain. Rediscover and clarify before retrying.")
                }
            }
            guard let plugin = plugins().first(where: { $0.metadata.id == binding.pluginID }),
                  ObjectIdentifier(plugin) == binding.identity else { return .init(status: "staleCapability") }
            switch binding.operation {
            case .application, .workflow: return .init(status: "unavailable")
            case let .action(reference, expected, parameterized):
                if binding.pluginID == grants[sessionID]?.owner {
                    guard allowsSelfAction(plugin, id: reference.key.actionID, parameterized: parameterized) else {
                        return .init(status: "unavailable")
                    }
                }
                guard registry.definition(for: reference.key) == expected else { return .init(status: "staleCapability") }
                guard parameterized
                    ? (plugin as? any PluginVoiceParameterizedActionProviding)?.voiceParameterizedActionIDs.contains(reference.key.actionID) == true
                    : registry.catalogEntries.contains(where: { $0.reference == reference }) else { return .init(status: "staleCapability") }
                guard parameterized || parameters.entries.isEmpty else { return .init(status: "invalidParameters") }
                let target = parameterized
                    ? ActionReference(key: reference.key, schemaVersion: reference.schemaVersion, parameters: parameters)
                    : reference
                guard registry.exposurePolicy(for: target, on: surface) != .excluded else { return .init(status: "unavailable") }
                let result = await executor.execute(
                    ActionInvocation(reference: target, source: .manual, mode: .foreground),
                    confirmationService: confirmationService(sessionID: sessionID), exposureSurface: surface,
                    admissionCheck: { [weak self] in self?.canAdmitAction(binding, sessionID: sessionID) == true })
                guard valid(sessionID) else { return .init(status: "sessionEnded") }
                switch result {
                case let .completed(.succeeded(message)):
                    if expected.capabilities.contains(.opensInterface) {
                        return .init(status: "interfaceOpened", message: "Opened only the requested interface. No application operation was completed or verified. For an action goal, continue with the general computer task tools; do not hand a chooser back to the user.")
                    }
                    return .init(message: message)
                case .completed(.cancelled): return .init(status: "cancelled")
                case let .completed(.failed(message)): return .init(status: "failedOrUncertain", message: message)
                case let .rejected(.unavailable(reason)):
                    return .init(status: "unavailable", message: reason ?? "The action is currently unavailable. Rediscover or clarify; do not retry a write.")
                case .rejected(.confirmationDenied):
                    return .init(status: "cancelled", message: "Approval was not granted: it was cancelled, expired or interrupted. No action was started. Ask before requesting another approval.")
                case .rejected(.confirmationTimedOut):
                    return .init(status: "unavailable", message: "Approval expired. Ask before requesting a new approval; do not retry a write.")
                case .rejected(.confirmationUnavailable):
                    return .init(status: "unavailable", message: "A specific native approval could not be prepared. Inspect a fresh, narrower target before requesting input; do not retry the write.")
                case .rejected: return .init(status: "unavailable", message: "The host rejected this action. Rediscover or clarify; do not retry a write.")
                }
            case let .query(expected):
                let queryID = expected.id
                guard parameters.entries.isEmpty,
                      let provider = plugin as? any PluginVoiceQueryProviding,
                      let query = provider.voiceQueries.first(where: { $0.id == queryID }), query == expected else { return .init(status: "unavailable") }
                if query.includesPrivateContent && query.confirmation == nil { return .init(status: "permissionRequired") }
                if let prompt = query.confirmation {
                    let approved = await confirmationService(sessionID: sessionID).confirm(.init(
                        reference: .init(key: .init(providerID: binding.pluginID, actionID: query.id)),
                        confirmation: prompt, source: .manual))
                    guard approved, valid(sessionID) else { return .init(status: "cancelled") }
                }
                guard valid(sessionID),
                      provider.voiceQueries.first(where: { $0.id == queryID }) == expected,
                      plugins().contains(where: { $0.metadata.id == binding.pluginID && ObjectIdentifier($0) == binding.identity }) else {
                    return .init(status: "staleCapability")
                }
                do {
                    let payload = try await provider.readVoiceQuery(id: queryID)
                    guard valid(sessionID),
                          plugins().contains(where: { $0.metadata.id == binding.pluginID && ObjectIdentifier($0) == binding.identity }) else {
                        return .init(status: "sessionEnded")
                    }
                    guard payload.utf8.count <= 32_768,
                          (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) != nil else { return .init(status: "invalidQueryResult") }
                    return .init(payload: payload)
                } catch { return .init(status: "unavailable") }
            case .feature:
                guard parameters.entries.isEmpty else { return .init(status: "invalidParameters") }
                openFeature(binding.pluginID)
                return .init(status: "interfaceOpened", message: "Opened only the requested feature interface. No application operation was completed or verified. For an action goal, continue with the general computer task tools; do not hand a chooser back to the user.")
            }
        }
    }

    private func discover(_ request: String, sessionID: UUID) async -> PluginVoiceReply {
        // VoiceTools registers the owner's named tools before the conversation starts.
        // Discover those by identity, independently of localized search text and workflow names.
        let toolsOnly = request == "computer task"
        let query = toolsOnly ? "" : request
        guard query.utf8.count <= 256, let grant = grants[sessionID] else { return .init(status: "invalidRequest") }
        let search = VoiceDiscoverySearch(query)
        let terms = search.terms
        var candidates: [(PluginVoiceCapability, Binding, Int)] = []
        var functionNames: [String: String] = [:]
        func add(_ plugin: any MacToolsPlugin, kind: PluginVoiceCapability.Kind,
                 title: String, description: String, parameters: [ActionParameterDefinition] = [],
                 confirm: Bool = false, functionName: String? = nil, operation: Binding.Operation) {
            let score = search.score(title: title, details: "\(plugin.metadata.title) \(description) \(plugin.metadata.id)")
            guard terms.isEmpty || score > 0 else { return }
            guard !toolsOnly || functionName != nil else { return }
            let capability = PluginVoiceCapability(id: UUID().uuidString, kind: kind, title: title,
                pluginTitle: plugin.metadata.title, description: description,
                parameters: parameters, requiresConfirmation: confirm)
            candidates.append((capability, Binding(pluginID: plugin.metadata.id,
                identity: ObjectIdentifier(plugin), operation: operation), score))
            if let functionName { functionNames[capability.id] = functionName }
        }
        for plugin in plugins() where grant.allowedPluginIDs.contains(plugin.metadata.id) {
            let pluginID = plugin.metadata.id
            if toolsOnly && pluginID != grant.owner { continue }
            let functions = (plugin as? any PluginVoiceFunctionProviding)?.voiceFunctions.filter(\.isValid) ?? []
            let functionGroups = Dictionary(grouping: functions, by: \.actionID)
            func functionName(for actionID: String) -> String? {
                guard let entries = functionGroups[actionID], entries.count == 1 else { return nil }
                return entries[0].name
            }
            let selfActions: Set<String>? = pluginID == grant.owner
                ? (plugin as? any PluginVoiceSelfActionProviding)?.voiceSelfActionIDs ?? [] : nil
            let hasInterfaceAction = registry.catalogEntries.contains { entry in
                entry.reference.key.providerID == pluginID
                    && registry.definition(for: entry.reference.key)?.capabilities.contains(.opensInterface) == true
                    && registry.exposurePolicy(for: entry.reference, on: surface) != .excluded
            }
            if selfActions == nil && !hasInterfaceAction {
                add(plugin, kind: .feature, title: plugin.metadata.title,
                    description: plugin.metadata.defaultDescription, operation: .feature)
            }
            let typedActions = (plugin as? any PluginVoiceParameterizedActionProviding)?.voiceParameterizedActionIDs ?? []
            let hasPrivateQuery = (plugin as? any PluginVoiceQueryProviding)?.voiceQueries.contains {
                $0.includesPrivateContent
            } == true
            for entry in registry.catalogEntries where entry.reference.key.providerID == pluginID {
                // A device-local preset title can disclose the very target protected by the query.
                if hasPrivateQuery, typedActions.contains(entry.reference.key.actionID),
                   registry.portability(of: entry.reference) != .portable { continue }
                guard selfActions?.contains(entry.reference.key.actionID) ?? true else { continue }
                guard let definition = registry.definition(for: entry.reference.key),
                      registry.exposurePolicy(for: entry.reference, on: surface) != .excluded else { continue }
                let interface = definition.capabilities.contains(.opensInterface)
                add(plugin, kind: interface ? .feature : .action, title: entry.title,
                    description: (interface ? "Interface only; opens controls without completing an application operation. " : "") + definition.description + " " + definition.keywords.joined(separator: " "),
                    confirm: definition.risk == .confirmationRequired,
                    functionName: interface ? nil : functionName(for: definition.key.actionID),
                    operation: .action(entry.reference, definition, parameterized: false))
            }
            if let provider = plugin as? any PluginVoiceParameterizedActionProviding,
               let actionProvider = plugin as? any PluginActionProviding {
                for definition in actionProvider.actionDefinitions where provider.voiceParameterizedActionIDs.contains(definition.key.actionID)
                    && definition.key.providerID == pluginID {
                    if selfActions != nil && !allowsSelfAction(plugin, id: definition.key.actionID, parameterized: true) { continue }
                    let reference = ActionReference(key: definition.key, schemaVersion: definition.parameterSchemaVersion)
                    guard registry.definition(for: definition.key) == definition else { continue }
                    let interface = definition.capabilities.contains(.opensInterface)
                    add(plugin, kind: interface ? .feature : .action, title: definition.title,
                        description: (interface ? "Interface only; opens controls without completing an application operation. " : "") + definition.description + " " + definition.keywords.joined(separator: " "),
                        parameters: definition.parameters,
                        confirm: definition.risk == .confirmationRequired,
                        functionName: interface ? nil : functionName(for: definition.key.actionID),
                        operation: .action(reference, definition, parameterized: true))
                }
            }
            if selfActions != nil { continue }
            if let provider = plugin as? any PluginVoiceQueryProviding {
                for query in provider.voiceQueries {
                    add(plugin, kind: .query, title: query.title, description: query.description,
                        confirm: query.includesPrivateContent || query.confirmation != nil, operation: .query(query))
                }
            }
        }
        if !toolsOnly, let workflowCatalog, grant.allowedPluginIDs.contains(VoiceWorkflowCatalog.providerID) {
            workflowCatalog.discover(terms: terms, allowed: grant.allowedPluginIDs.subtracting([grant.owner]),
                                     timeRemaining: now().duration(to: grant.workflowDeadline)) { item, target, score in
                candidates.append((item, Binding(pluginID: VoiceWorkflowCatalog.providerID,
                    identity: ObjectIdentifier(workflowCatalog), operation: .workflow(target)), score))
            }
        }
        if !terms.isEmpty, grant.allowedPluginIDs.contains(Self.applicationProviderID) {
            let apps = await applications.applications()
            guard valid(sessionID) else { return .init(status: "sessionEnded") }
            let appTerms = search.appTerms
            let exactNames = [appTerms, search.terms].map { $0.joined(separator: " ") }
            for app in apps {
                let displayName = app.name.lowercased()
                let filename = app.url.deletingPathExtension().lastPathComponent.lowercased()
                let name = displayName + " " + filename
                let exact = exactNames.contains(displayName) || exactNames.contains(filename)
                let score = exact ? 1000 : appTerms.reduce(0) { total, term in
                    total + (name.contains(term) ? 10 : app.searchText.contains(term) ? 1 : 0)
                }
                guard appTerms.isEmpty || score > 0 else { continue }
                let title = String(format: AppL10n.feature("voice.applications.open", defaultValue: "打开或切换到 %@"), app.name)
                let capability = PluginVoiceCapability(id: UUID().uuidString, kind: .action, title: title,
                    pluginTitle: AppL10n.feature("voice.applications.title", defaultValue: "应用"),
                    description: "Launch or activate this application; never hide it. Location: \(app.location). If multiple apps match, ask the user to choose.")
                candidates.append((capability, Binding(pluginID: Self.applicationProviderID,
                    identity: ObjectIdentifier(applications), operation: .application(app)), score))
            }
        }
        let ranked = candidates.sorted { left, right in
            if left.2 != right.2 { return left.2 > right.2 }
            let order: [PluginVoiceCapability.Kind] = [.action, .query, .feature]
            if left.0.kind != right.0.kind { return order.firstIndex(of: left.0.kind)! < order.firstIndex(of: right.0.kind)! }
            return left.0.title.localizedStandardCompare(right.0.title) == .orderedAscending
        }
        // Reserve room for both result families without wasting slots on sparse searches.
        let appCount = ranked.lazy.filter { $0.1.pluginID == Self.applicationProviderID }.count
        let appLimit = 25 - min(15, ranked.count - appCount)
        let nativeLimit = 25 - min(5, appCount)
        var appSlots = appLimit
        var nativeSlots = nativeLimit
        guard valid(sessionID), let current = grants[sessionID] else { return .init(status: "sessionEnded") }
        var issued = current.issued
        var results: [PluginVoiceCapability] = []
        var names: [String: String] = [:]
        var directEligible: [String] = []
        for (candidate, binding, _) in ranked {
            if results.count == 25 { break }
            if binding.pluginID == Self.applicationProviderID {
                guard appSlots > 0 else { continue }
                appSlots -= 1
            } else {
                guard nativeSlots > 0 else { continue }
                nativeSlots -= 1
            }
            // Full binding equality includes the provider instance, action schema, target and policy.
            let id = issued.first(where: { $0.value == binding })?.key ?? candidate.id
            issued[id] = binding
            guard issued.count <= 1_024 else {
                return .init(status: "discoveryLimit", message: "Start a new conversation to discover more commands.")
            }
            names[id] = functionNames[candidate.id]
            var details = candidate.description
            if case let .action(reference, _, parameterized) = binding.operation {
                if candidate.requiresConfirmation && !needsButton(reference.key, owner: current.owner) {
                    directEligible.append(id)
                }
                // Typed writes require their actual target and parameters before preflight.
                if !parameterized {
                    let availability = registry.availability(for: reference)
                    if !availability.isAvailable {
                        let reason = availability.reason ?? "Check the plugin and its permissions."
                        details = "Currently unavailable. \(reason.prefix(240)) " + details
                    }
                }
            } else if case .query = binding.operation, candidate.requiresConfirmation {
                directEligible.append(id)
            }
            results.append(.init(id: id, kind: candidate.kind, title: candidate.title,
                pluginTitle: candidate.pluginTitle, description: details, parameters: candidate.parameters,
                requiresConfirmation: candidate.requiresConfirmation))
        }
        guard valid(sessionID) else { return .init(status: "sessionEnded") }
        grants[sessionID]?.issued = issued
        var extra: [String: Any] = [:]
        if !names.isEmpty { extra["voiceFunctions"] = names }
        if !directEligible.isEmpty { extra["directControlEligible"] = directEligible }
        let metadata = extra.isEmpty ? nil : try? JSONSerialization.data(withJSONObject: extra)
        return .init(capabilities: results, payload: metadata.map { String(decoding: $0, as: UTF8.self) })
    }
}

@MainActor
private final class VoiceSessionConfirmation: ActionConfirmationRequesting {
    let operation: (ActionConfirmationRequest) async -> Bool
    init(_ operation: @escaping (ActionConfirmationRequest) async -> Bool) { self.operation = operation }
    func confirm(_ request: ActionConfirmationRequest) async -> Bool { await operation(request) }
}
