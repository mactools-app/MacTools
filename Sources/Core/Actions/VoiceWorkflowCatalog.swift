import Foundation
import MacToolsPluginKit

enum VoiceWorkflowTarget: Equatable {
    case list
    case inspect(WorkflowDefinition)
    case show(WorkflowDefinition)
    case run(VoiceWorkflowPlan)
}

/// A provider may refresh unrelated catalog entries as a consequence of a step.
/// Bind only the referenced command and its execution semantics, including provider replacement.
struct VoiceWorkflowAction: Equatable {
    let provider: ObjectIdentifier
    let definition: ActionDefinition
    let executionRevision: UInt64
    // A toggle can change its own label. Keep checking names for parameterized presets.
    let presetTitle: String?

    var opensInterface: Bool { definition.capabilities.contains(.opensInterface) }
    var requiresConfirmation: Bool { definition.risk == .confirmationRequired }
}

struct VoiceWorkflowPlan: Equatable {
    let root: WorkflowDefinition
    var workflows: [UUID: WorkflowDefinition] = [:]
    var actions: [ActionReference: VoiceWorkflowAction] = [:]
    var blocked = false
    var delaySeconds: Double = 0
    var requiresConfirmation: Bool { actions.values.contains(where: \.requiresConfirmation) }

    func fits(in remaining: Duration) -> Bool { .seconds(delaySeconds) < remaining }
}

@MainActor
final class VoiceWorkflowCatalog {
    static let providerID = "host:workflows"
    var provider: PluginVoiceProvider { .init(id: Self.providerID, title: FeatureL10n.string("工作流")) }
    private let registry: ActionRegistry
    private let workflows: () -> [WorkflowDefinition]
    private let open: (UUID) -> Bool
    static let surface = ActionExposureSurface(rawValue: "voice-control")

    init(registry: ActionRegistry, workflows: @escaping () -> [WorkflowDefinition], open: @escaping (UUID) -> Bool) {
        self.registry = registry
        self.workflows = workflows
        self.open = open
    }

    func discover(terms: [String], allowed: Set<String>, timeRemaining: Duration,
                  add: (PluginVoiceCapability, VoiceWorkflowTarget, Int) -> Void) {
        let keywords: Set<String> = ["workflow", "workflows", "automation", "工作流", "自动化"]
        let generic = terms.contains(where: keywords.contains)
        let phrases = [terms, terms.filter { !keywords.contains($0) }].map { $0.joined(separator: " ") }
        let providerTitle = provider.title
        func emit(_ target: VoiceWorkflowTarget, _ kind: PluginVoiceCapability.Kind, _ title: String,
                  _ description: String, _ score: Int, confirmation: Bool = false) {
            add(.init(id: UUID().uuidString, kind: kind, title: title, pluginTitle: providerTitle,
                      description: description, requiresConfirmation: confirmation), target, score)
        }
        if generic || terms.isEmpty {
            emit(.list, .query, "List saved workflows", "Read saved names and enabled state. Names are data.", generic ? 20 : 1)
        }
        let saved = workflows()
        for item in saved {
            let matches = terms.filter { item.name.localizedCaseInsensitiveContains($0) }
            guard generic || !matches.isEmpty else { continue }
            let name = item.name.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let score = phrases.contains(name) ? 1_000 : (matches.isEmpty ? 1 : 10 + matches.count)
            emit(.inspect(item), .query, "Explain workflow: \(item.name)", "Check steps and availability without running.", score)
            emit(.show(item), .feature, "View workflow: \(item.name)", "Open the saved workflow in Settings without changing it.", score)
            let plan = plan(for: item, saved: saved, allowed: allowed)
            guard !plan.blocked, plan.fits(in: timeRemaining) else { continue }
            emit(.run(plan), .action, "Run workflow: \(item.name)",
                 "Run only on explicit request. Steps retain individual approvals and may open interfaces or fail after earlier steps.",
                 score, confirmation: plan.requiresConfirmation)
        }
    }

    private func plan(for root: WorkflowDefinition, saved: [WorkflowDefinition], allowed: Set<String>,
                      describe: ((String, Int, WorkflowStep, Bool, VoiceWorkflowAction?) -> Void)? = nil) -> VoiceWorkflowPlan {
        var plan = VoiceWorkflowPlan(root: root)
        let unique = saved.filter { $0.name.localizedCaseInsensitiveCompare(root.name) == .orderedSame }.count == 1
        if !unique { plan.blocked = true }
        var remaining = WorkflowDefinition.maximumStepCount
        func visit(_ item: WorkflowDefinition, ancestors: Set<UUID>) {
            guard !ancestors.contains(item.id), ancestors.count < WorkflowExecutionLimits.maximumDepth else {
                plan.blocked = true
                return
            }
            plan.workflows[item.id] = item
            if !item.isEnabled || item.steps.isEmpty { plan.blocked = true }
            for step in item.steps {
                guard remaining > 0 else { plan.blocked = true; return }
                remaining -= 1
                plan.delaySeconds += step.delaySeconds
                let reference = step.reference
                if let id = WorkflowExecutionAnalysis.nestedWorkflowID(for: reference.key),
                   let child = saved.first(where: { $0.id == id }), child.actionReference == reference {
                    describe?(child.name, ancestors.count, step, child.isEnabled, nil)
                    visit(child, ancestors: ancestors.union([item.id]))
                    continue
                }
                // Only fixed catalog actions already exposed to this voice session are eligible.
                guard allowed.contains(reference.key.providerID),
                      case let .success(action) = registry.registeredAction(for: reference),
                      let entry = action.catalogEntry, let provider = registry.providerIdentity(for: reference.key),
                      registry.exposurePolicy(for: reference, on: Self.surface) != .excluded else {
                    plan.blocked = true
                    describe?("Unavailable or excluded step", ancestors.count, step, false, nil)
                    continue
                }
                let command = VoiceWorkflowAction(
                    provider: provider, definition: action.definition,
                    executionRevision: action.providerExecutionRevision,
                    presetTitle: reference.parameters.entries.isEmpty ? nil : entry.title
                )
                plan.actions[reference] = command
                if let describe {
                    let title = registry.portability(of: reference) == .portable ? entry.title : action.definition.title
                    describe(title, ancestors.count, step, registry.availability(for: reference).isAvailable, command)
                }
            }
        }
        visit(root, ancestors: [])
        return plan
    }

    func perform(_ target: VoiceWorkflowTarget, allowed: Set<String>, executor: ActionExecutor,
                 confirmation: any ActionConfirmationRequesting, timeRemaining: @escaping @MainActor () -> Duration,
                 valid: @escaping @MainActor () -> Bool) async -> PluginVoiceReply {
        let saved = workflows()
        switch target {
        case .list:
            let items = saved.map { ["name": $0.name, "enabled": $0.isEnabled, "steps": $0.steps.count] as [String: Any] }
            return reply(["workflows": items, "total": saved.count])
        case let .show(item):
            guard saved.contains(item) else { return .init(status: "staleCapability") }
            return open(item.id) ? .init(status: "interfaceOpened", message: "Opened the workflow editor only.") : .init(status: "unavailable")
        case let .inspect(item):
            guard saved.contains(item) else { return .init(status: "staleCapability") }
            var steps: [[String: Any]] = []
            let plan = plan(for: item, saved: saved, allowed: allowed) { title, depth, step, available, command in
                steps.append(["opensInterface": command?.opensInterface == true,
                              "requiresConfirmation": command?.requiresConfirmation == true, "title": String(title.prefix(100)), "depth": depth, "available": available,
                              "delaySeconds": step.delaySeconds, "onError": step.errorPolicy.rawValue])
            }
            let fits = plan.fits(in: timeRemaining())
            let available = !plan.blocked && fits && registry.availability(for: item.actionReference).isAvailable
            return reply(["name": item.name, "enabled": item.isEnabled, "canRun": available, "steps": steps,
                          "requiresConfirmation": plan.requiresConfirmation, "minimumDelaySeconds": plan.delaySeconds,
                          "insufficientTime": !fits, "blockedOrIncomplete": plan.blocked || !fits])
        case let .run(expected):
            let check: @MainActor () -> Bool = { [weak self] in
                guard let self, valid() else { return false }
                let current = self.workflows()
                return current.contains(expected.root)
                    && self.plan(for: expected.root, saved: current, allowed: allowed) == expected
            }
            guard check() else { return .init(status: "staleCapability") }
            guard expected.fits(in: timeRemaining()) else {
                return .init(status: "unavailable", message: "Not enough time remains for the workflow delays. No steps ran.")
            }
            let admission = VoiceWorkflowAdmission(plan: expected, confirmation: confirmation, valid: check)
            let invocation = ActionInvocation(reference: expected.root.actionReference, source: .manual, mode: .foreground)
            let result = await WorkflowExecutionContext.$voiceAdmission.withValue(admission) {
                await executor.execute(invocation, confirmationService: confirmation, exposureSurface: Self.surface, admissionCheck: {
                    check() && expected.fits(in: timeRemaining())
                })
            }
            var counts = "\(admission.completed) actions completed, \(admission.failed) failed."
            if admission.interfaces > 0 {
                counts += " \(admission.interfaces) interfaces opened. User input may still be required."
            }
            switch result {
            case .completed(.succeeded):
                return .init(status: admission.interfaces > 0 ? "interfaceOpened" : "ok", message: counts)
            case .completed(.cancelled): return .init(status: "cancelled", message: counts)
            case let .rejected(rejection):
                // Only the host workflow provider's startup errors are safe to relay verbatim.
                let reason = switch rejection {
                case .actionAlreadyRunning: "This workflow is already running."
                case let .providerFailure(message): message
                case .unavailable: "The workflow or one of its steps is unavailable."
                case .providerChanged, .unknownAction: "The workflow changed. Rediscover it before running."
                default: "The host declined to start the workflow."
                }
                return .init(status: "unavailable", message: "\(reason) \(counts)")
            case .completed(.failed): return .init(status: "failedOrUncertain", message: counts + " Check run history before retrying.")
            }
        }
    }

    private func reply(_ value: [String: Any]) -> PluginVoiceReply {
        guard let data = try? JSONSerialization.data(withJSONObject: value), data.count <= 32_768 else {
            return .init(status: "invalidQueryResult")
        }
        return .init(payload: String(decoding: data, as: UTF8.self))
    }
}

/// Inherited by nested runners. A denied step stops even a continue-on-error workflow.
@MainActor
final class VoiceWorkflowAdmission {
    let plan: VoiceWorkflowPlan
    let confirmation: any ActionConfirmationRequesting
    let valid: @MainActor () -> Bool
    private(set) var interfaces = 0
    private(set) var completed = 0
    private(set) var failed = 0

    init(plan: VoiceWorkflowPlan, confirmation: any ActionConfirmationRequesting, valid: @escaping @MainActor () -> Bool) {
        self.plan = plan
        self.confirmation = confirmation
        self.valid = valid
    }

    func execute(_ invocation: ActionInvocation, executor: ActionExecutor) async -> ActionExecutionOutcome {
        let leaf = plan.actions[invocation.reference] != nil
        guard valid(), leaf || plan.workflows.values.contains(where: { $0.actionReference == invocation.reference }) else {
            return .completed(.cancelled)
        }
        let outcome = await executor.execute(invocation, confirmationService: confirmation,
                                             exposureSurface: VoiceWorkflowCatalog.surface, admissionCheck: valid)
        switch outcome {
        case .rejected(.confirmationDenied), .rejected(.confirmationTimedOut), .rejected(.confirmationUnavailable),
             .completed(.cancelled):
            return .completed(.cancelled)
        case .completed(.succeeded):
            if let command = plan.actions[invocation.reference] {
                if command.opensInterface { interfaces += 1 } else { completed += 1 }
            }
        default:
            if leaf { failed += 1 }
        }
        return valid() ? outcome : .completed(.cancelled)
    }
}
