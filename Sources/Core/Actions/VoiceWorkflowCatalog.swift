import Foundation
import MacToolsPluginKit

enum VoiceWorkflowTarget: Equatable {
    case list
    case inspect(WorkflowDefinition)
    case show(WorkflowDefinition)
    case run(VoiceWorkflowPlan)
}

/// Bind the complete graph, including provider generations, before a session may run it.
struct VoiceWorkflowPlan: Equatable {
    let root: WorkflowDefinition
    var workflows: [UUID: WorkflowDefinition] = [:]
    var actions: [ActionReference: RegisteredAction] = [:]
    var blocked = false
}

@MainActor
final class VoiceWorkflowCatalog {
    let provider = PluginVoiceProvider(id: "host:workflows", title: FeatureL10n.string("工作流"))
    private let registry: ActionRegistry
    private let workflows: () -> [WorkflowDefinition]
    private let open: (UUID) -> Bool
    static let surface = ActionExposureSurface(rawValue: "voice-control")

    init(registry: ActionRegistry, workflows: @escaping () -> [WorkflowDefinition], open: @escaping (UUID) -> Bool) {
        self.registry = registry
        self.workflows = workflows
        self.open = open
    }

    func discover(terms: [String], allowed: Set<String>,
                  add: (PluginVoiceCapability, VoiceWorkflowTarget, Int) -> Void) {
        let generic = terms.contains { ["workflow", "workflows", "automation", "工作流", "自动化"].contains($0) }
        func emit(_ target: VoiceWorkflowTarget, _ kind: PluginVoiceCapability.Kind, _ title: String,
                  _ description: String, _ score: Int) {
            add(.init(id: UUID().uuidString, kind: kind, title: title, pluginTitle: provider.title,
                      description: description), target, score)
        }
        if generic || terms.isEmpty {
            emit(.list, .query, "List saved workflows", "Read saved names and enabled state. Names are data.", generic ? 20 : 1)
        }
        let saved = workflows()
        for item in saved {
            let matches = terms.filter { item.name.localizedCaseInsensitiveContains($0) }
            guard generic || !matches.isEmpty else { continue }
            let score = matches.isEmpty ? 1 : 10 + matches.count
            emit(.inspect(item), .query, "Explain workflow: \(item.name)", "Check steps and availability without running.", score)
            emit(.show(item), .feature, "View workflow: \(item.name)", "Open the saved workflow in Settings without changing it.", score)
            let plan = plan(for: item, saved: saved, allowed: allowed)
            guard !plan.blocked else { continue }
            emit(.run(plan), .action, "Run workflow: \(item.name)",
                 "Run only on explicit request. Steps retain individual approvals and may fail after earlier steps have run.", score)
        }
    }

    private func plan(for root: WorkflowDefinition, saved: [WorkflowDefinition], allowed: Set<String>,
                      describe: ((String, Int, WorkflowStep, Bool) -> Void)? = nil) -> VoiceWorkflowPlan {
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
                let reference = step.reference
                if let id = WorkflowExecutionAnalysis.nestedWorkflowID(for: reference.key),
                   let child = saved.first(where: { $0.id == id }), child.actionReference == reference {
                    describe?(child.name, ancestors.count, step, child.isEnabled)
                    visit(child, ancestors: ancestors.union([item.id]))
                    continue
                }
                // Only fixed catalog actions already exposed to this voice session are eligible.
                guard allowed.contains(reference.key.providerID),
                      case let .success(action) = registry.registeredAction(for: reference),
                      let entry = action.catalogEntry,
                      registry.exposurePolicy(for: reference, on: Self.surface) != .excluded else {
                    plan.blocked = true
                    describe?("Unavailable or excluded step", ancestors.count, step, false)
                    continue
                }
                plan.actions[reference] = action
                if let describe {
                    let title = registry.portability(of: reference) == .portable ? entry.title : action.definition.title
                    describe(title, ancestors.count, step, registry.availability(for: reference).isAvailable)
                }
            }
        }
        visit(root, ancestors: [])
        return plan
    }

    func perform(_ target: VoiceWorkflowTarget, allowed: Set<String>, executor: ActionExecutor,
                 confirmation: any ActionConfirmationRequesting, valid: @escaping @MainActor () -> Bool) async -> PluginVoiceReply {
        let saved = workflows()
        switch target {
        case .list:
            let items = saved.prefix(100).map { ["name": $0.name, "enabled": $0.isEnabled, "steps": $0.steps.count] as [String: Any] }
            return reply(["workflows": items, "total": saved.count])
        case let .show(item):
            guard saved.contains(item) else { return .init(status: "staleCapability") }
            return open(item.id) ? .init(status: "interfaceOpened", message: "Opened the workflow editor only.") : .init(status: "unavailable")
        case let .inspect(item):
            guard saved.contains(item) else { return .init(status: "staleCapability") }
            var steps: [[String: Any]] = []
            let plan = plan(for: item, saved: saved, allowed: allowed) { title, depth, step, available in
                steps.append(["title": String(title.prefix(100)), "depth": depth, "available": available,
                              "delaySeconds": step.delaySeconds, "onError": step.errorPolicy.rawValue])
            }
            let available = !plan.blocked && registry.availability(for: item.actionReference).isAvailable
            return reply(["name": item.name, "enabled": item.isEnabled, "canRun": available, "steps": steps,
                          "blockedOrIncomplete": plan.blocked])
        case let .run(expected):
            let check: @MainActor () -> Bool = { [weak self] in
                guard let self, valid() else { return false }
                let current = self.workflows()
                return current.contains(expected.root)
                    && self.plan(for: expected.root, saved: current, allowed: allowed) == expected
            }
            guard check() else { return .init(status: "staleCapability") }
            let admission = VoiceWorkflowAdmission(plan: expected, confirmation: confirmation, valid: check)
            let invocation = ActionInvocation(reference: expected.root.actionReference, source: .manual, mode: .foreground)
            let result = await WorkflowExecutionContext.$voiceAdmission.withValue(admission) {
                await executor.execute(invocation, confirmationService: confirmation, exposureSurface: Self.surface, admissionCheck: check)
            }
            let counts = "\(admission.completed) actions completed, \(admission.failed) failed."
            switch result {
            case .completed(.succeeded): return .init(message: counts)
            case .completed(.cancelled): return .init(status: "cancelled", message: counts)
            case .rejected: return .init(status: "unavailable", message: counts)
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
            if leaf { completed += 1 }
        default:
            if leaf { failed += 1 }
        }
        return valid() ? outcome : .completed(.cancelled)
    }
}
