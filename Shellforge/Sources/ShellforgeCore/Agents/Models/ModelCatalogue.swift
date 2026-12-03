import Foundation

/// Every agent's model list, for the New Task sheet: a preset's from the files its CLI keeps (PI's
/// from a launch of it), anyone else's from its definition. Blocking — call it off the main actor.
/// Claude's, Codex's and Grok's lists are kept until a file they came from changes: the sheet asks
/// on every open and every agent switch, and `~/.claude.json` can run to tens of megabytes.
public struct ModelCatalogue: Sendable {
    public let home: URL
    private let launcher: CommandLauncher
    private let kept = Kept()

    /// Each preset's list with the stamps of the files it was read from, shared by the copies of
    /// one catalogue.
    private final class Kept: Sendable {
        let lists = Locked<[String: (stamps: FileStamps, models: [AgentModel])]>([:])
        let reads = Locked(0)
    }

    public init(home: URL, launcher: CommandLauncher) {
        self.home = home
        self.launcher = launcher
    }

    /// How many times a preset's files were read rather than kept, for tests.
    var fileReads: Int { kept.reads.withLock { $0 } }

    public func models(for agent: AgentDefinition) throws -> [AgentModel] {
        switch agent.id {
        case AgentPresets.claude.id:
            return keptList(agent.id, sources: ModelFiles.claudeSources(home: home)) { ModelFiles.claudeModels(home: home) }
        case AgentPresets.codex.id:
            return keptList(agent.id, sources: ModelFiles.codexSources(home: home)) { ModelFiles.codexModels(home: home) }
        case AgentPresets.grok.id:
            return keptList(agent.id, sources: GrokModelCatalog.sources(home: home)) { GrokModelCatalog.models(home: home) }
        case AgentPresets.pi.id:
            guard let executable = launcher.locate(agent.command) else { throw PiModelCatalogError.unavailable }
            return try PiModelCatalog.discover(executable: executable, launcher: launcher)
        default:
            switch agent.models {
            case .fixed(let ids): return ids.map { model($0, of: agent) }
            case .command(let words):
                guard let command = words.first else { return [] }
                let out = try launcher.run(command, Array(words.dropFirst()), timeout: 5)
                guard out.status == 0, !out.timedOut else { return [] }
                return out.stdout.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { model($0, of: agent) }
            }
        }
    }

    /// The list kept for `key` while the same files are all as they were; else `read` again.
    /// Stamped before the read, so a change made while it reads is caught on the next ask.
    private func keptList(_ key: String, sources: [String], read: () -> [AgentModel]) -> [AgentModel] {
        if let known = kept.lists.withLock({ $0[key] }), known.stamps.files == sources, known.stamps.areCurrent {
            return known.models
        }
        let stamps = FileStamps(sources)
        let models = read()
        kept.reads.withLock { $0 += 1 }
        kept.lists.withLock { $0[key] = (stamps, models) }
        return models
    }

    private func model(_ id: String, of agent: AgentDefinition) -> AgentModel {
        AgentModel(id: id, label: id, detail: nil, efforts: agent.reasoningLevels, defaultEffort: agent.defaultReasoning)
    }
}
