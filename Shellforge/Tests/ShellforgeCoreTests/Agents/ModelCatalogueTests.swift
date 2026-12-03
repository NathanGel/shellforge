import Foundation
import Testing
@testable import ShellforgeTestSupport
@testable import ShellforgeCore

@Suite struct ModelCatalogueTests {
    private func home() throws -> URL {
        let url = TestScratch.root.appendingPathComponent("shellforge-models-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A launcher whose PATH holds only `bin`: no test reaches the developer's own CLIs.
    private func launcher(bin: URL) -> CommandLauncher {
        CommandLauncher(resolve: { ResolvedEnvironment(variables: ["PATH": bin.path, "HOME": bin.deletingLastPathComponent().path], source: .fallback("test")) })
    }

    private func script(_ name: String, in bin: URL, _ body: String) throws {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let file = bin.appendingPathComponent(name)
        try ("#!/bin/sh\n" + body).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    @Test func aFreshClaudeOffersTheAliases() throws {
        let home = try home()
        let models = try ModelCatalogue(home: home, launcher: launcher(bin: home.appendingPathComponent("bin"))).models(for: AgentPresets.claude)
        #expect(models.map(\.id) == ["opus", "sonnet", "fable", "haiku"])
    }

    @Test func codexWithNoCacheOffersItsConfiguredModel() throws {
        let home = try home()
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try "model = \"gpt-5.7\"\n".write(to: home.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
        let models = try ModelCatalogue(home: home, launcher: launcher(bin: home.appendingPathComponent("bin"))).models(for: AgentPresets.codex)
        #expect(models.map(\.id) == ["gpt-5.7"])
    }

    /// New Task asks on every open and every agent switch: a list is read again only once a file
    /// it came from changed, or a new one appeared.
    @Test func aPresetsListIsKeptUntilItsFilesChange() throws {
        let home = try home()
        let catalogue = ModelCatalogue(home: home, launcher: launcher(bin: home.appendingPathComponent("bin")))
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        let config = home.appendingPathComponent(".codex/config.toml")
        try "model = \"gpt-5.7\"\n".write(to: config, atomically: true, encoding: .utf8)
        #expect(try catalogue.models(for: AgentPresets.codex).map(\.id) == ["gpt-5.7"])
        #expect(try catalogue.models(for: AgentPresets.codex).map(\.id) == ["gpt-5.7"])
        #expect(catalogue.fileReads == 1)
        // Atomically written: a new file, with a new inode and size.
        try "model = \"gpt-5.8-mini\"\n".write(to: config, atomically: true, encoding: .utf8)
        #expect(try catalogue.models(for: AgentPresets.codex).map(\.id) == ["gpt-5.8-mini"])
        #expect(catalogue.fileReads == 2)
        // Claude's catalogue directory appearing is a change too.
        #expect(try catalogue.models(for: AgentPresets.claude).map(\.id) == ["opus", "sonnet", "fable", "haiku"])
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/cache/model-catalog"), withIntermediateDirectories: true)
        _ = try catalogue.models(for: AgentPresets.claude)
        #expect(catalogue.fileReads == 4)
    }

    @Test func piIsListedByItsCLI() throws {
        let home = try home(), bin = home.appendingPathComponent("bin")
        try script("pi", in: bin, """
        echo 'provider  model   context  max-out  thinking  images'
        echo 'anthropic claude-x 200K    64K      yes       yes'
        """)
        let models = try ModelCatalogue(home: home, launcher: launcher(bin: bin)).models(for: AgentPresets.pi)
        #expect(models.map(\.id) == ["anthropic/claude-x"])
    }

    @Test func piNotInstalledSaysItCannotBeLaunched() throws {
        let home = try home()
        #expect(throws: PiModelCatalogError.unavailable) {
            try ModelCatalogue(home: home, launcher: launcher(bin: home.appendingPathComponent("bin"))).models(for: AgentPresets.pi)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aSilentPiTimesOut() throws {
        let home = try home(), bin = home.appendingPathComponent("bin")
        // By path: the launcher's PATH holds only `bin`, so a bare `sleep` would fail at once instead of hanging.
        // A PI that never answers: only its deadline ends it, and the time limit fails a call that
        // waits for it.
        try script("pi", in: bin, "exec /bin/sleep 86400\n")
        let started = Date()
        let error = #expect(throws: PiModelCatalogError.self) {
            try ModelCatalogue(home: home, launcher: launcher(bin: bin)).models(for: AgentPresets.pi)
        }
        #expect(error == .timedOut)
        #expect(PiModelCatalog.timeout == 5)
        #expect(error?.localizedDescription == "PI didn’t answer within 5 seconds.")
        // The deadline is not cut short. How far past it the call returns is the host's to say: a
        // busy runner wakes the waiting thread late, so no upper bound is read off the wall clock.
        let waited = Date().timeIntervalSince(started)
        #expect(waited >= PiModelCatalog.timeout - 0.5, "PI was given \(waited) s, not its five")
    }

    @Test func anAgentWithAFixedListOffersIt() throws {
        let home = try home()
        let agent = AgentDefinition(id: "local", name: "Local", command: "local", models: .fixed(["a", "b"]),
                                    reasoningLevels: ["low", "high"], defaultReasoning: "high")
        let models = try ModelCatalogue(home: home, launcher: launcher(bin: home.appendingPathComponent("bin"))).models(for: agent)
        #expect(models == [AgentModel(id: "a", label: "a", detail: nil, efforts: ["low", "high"], defaultEffort: "high"),
                           AgentModel(id: "b", label: "b", detail: nil, efforts: ["low", "high"], defaultEffort: "high")])
    }

    @Test func theRememberedModelWinsElseTheFirst() {
        let a = AgentModel(id: "a", label: "A", detail: nil, efforts: ["low", "high"], defaultEffort: "high")
        let b = AgentModel(id: "b", label: "B", detail: nil, efforts: [], defaultEffort: nil)
        #expect(ModelPreference.resolve(catalog: [a, b], remembered: "b") == ModelPreference(model: "b", reasoning: nil))
        #expect(ModelPreference.resolve(catalog: [a, b], remembered: "gone") == ModelPreference(model: "a", reasoning: "high"))
        #expect(ModelPreference.resolve(catalog: [], remembered: "a") == ModelPreference(model: "", reasoning: nil))
    }

    @Test func aSavedDefaultWinsOverTheRememberedModel() {
        let a = AgentModel(id: "a", label: "A", detail: nil, efforts: ["low", "high"], defaultEffort: "high")
        let b = AgentModel(id: "b", label: "B", detail: nil, efforts: ["low", "high"], defaultEffort: "high")
        let saved = ModelPreference(model: "b", reasoning: "low")
        #expect(ModelPreference.resolve(catalog: [a, b], remembered: "a", saved: saved) == saved)
        // A saved level the model no longer offers falls back to the model's own default.
        #expect(ModelPreference.resolve(catalog: [a, b], remembered: "a", saved: ModelPreference(model: "b", reasoning: "max"))
                == ModelPreference(model: "b", reasoning: "high"))
    }

    @Test func aSavedModelThatIsGoneStartsNothing() {
        let a = AgentModel(id: "a", label: "A", detail: nil, efforts: [], defaultEffort: nil)
        let saved = ModelPreference(model: "gone", reasoning: "high")
        #expect(ModelPreference.resolution(catalog: [a], remembered: "a", saved: saved) == .missing(saved))
        #expect(ModelPreference.resolve(catalog: [a], remembered: "a", saved: saved) == ModelPreference(model: "", reasoning: nil))
    }

    @Test func settingsDefaultsAreSavedPerAgent() {
        let defaults = ScratchDefaults.make()
        #expect(ModelSettings.load(for: "claude", defaults: defaults) == nil)
        ModelSettings.save(ModelPreference(model: "opus", reasoning: "low"), for: "claude", defaults: defaults)
        #expect(ModelSettings.load(for: "claude", defaults: defaults) == ModelPreference(model: "opus", reasoning: "low"))
        #expect(ModelSettings.loadAll(for: ["claude", "codex"], defaults: defaults)
                == ["claude": ModelPreference(model: "opus", reasoning: "low")])
    }
}
