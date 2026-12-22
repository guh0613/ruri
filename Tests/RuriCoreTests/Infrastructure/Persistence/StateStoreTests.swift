import Foundation
import Darwin
import Testing
@testable import RuriCore

struct StateStoreTests {
    private func paths() -> LauncherPaths { LauncherPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("ruri-state-\(UUID())")) }

    @Test func staleWriterWithoutBaselineCannotEraseNewerAccounts() throws {
        let paths = paths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let baseline = try StateStore.save(PersistentState(), to: paths)
        var other = baseline; other.accounts.append(try Account(username: "OtherPlayer"))
        try StateStore.save(other, to: paths)
        var stale = baseline; stale.settings.defaultMemorySettings = .init(maximumMB: 8192)
        #expect(throws: (any Error).self) { try StateStore.save(stale, to: paths) }
        #expect(try StateStore.load(paths).accounts == other.accounts)
        #expect(try StateStore.load(paths).settings.defaultMemorySettings == nil)
    }
    @Test func concurrentInstallAndPreferencesPreserveBothAndAllowFollowingSave() throws {
        let paths = paths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        var initial = PersistentState(); initial.instances = [GameInstance(name: "Old", gameVersion: "1.21.1")]
        let baseline = try StateStore.save(initial, to: paths)
        let downloaded = GameInstance(name: "Installed elsewhere", gameVersion: "26.2")
        try StateStore.update(paths) { $0.instances.append(downloaded) }
        var local = baseline; local.settings.defaultMemorySettings = .init(maximumMB: 8192); local.instances[0].favorite = true
        var merged = try StateStore.save(local, to: paths, basedOn: baseline)
        #expect(merged.instances.count == 2 && merged.instances.contains(downloaded))
        #expect(merged.instances[0].favorite && merged.settings.defaultMemorySettings?.maximumMB == 8192)
        merged.settings.appearance = "dark"
        try StateStore.save(merged, to: paths)
        #expect(try StateStore.load(paths).settings.appearance == "dark")
    }
    @Test func editsToDifferentInstanceFieldsMergeButConflictingRenameAndDeletionFail() throws {
        let paths = paths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        var initial = PersistentState(); initial.instances = [GameInstance(name: "Original", gameVersion: "1.21.1")]
        let baseline = try StateStore.save(initial, to: paths)
        try StateStore.update(paths) { $0.instances[0].playTime = 600 }
        var local = baseline; local.instances[0].name = "Renamed"
        let merged = try StateStore.save(local, to: paths, basedOn: baseline)
        #expect(merged.instances[0].playTime == 600 && merged.instances[0].name == "Renamed")
        var conflict = baseline; conflict.instances[0].name = "A different name"
        #expect(throws: (any Error).self) { try StateStore.save(conflict, to: paths, basedOn: baseline) }
        var deletion = baseline; deletion.instances.removeAll()
        #expect(throws: (any Error).self) { try StateStore.save(deletion, to: paths, basedOn: baseline) }
        #expect(try StateStore.load(paths).instances == merged.instances)
    }
    @Test func failedMutationAndInvalidReferencesLeaveStateBytesUntouched() throws {
        let paths = paths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        try StateStore.save(PersistentState(), to: paths)
        let data = try Data(contentsOf: paths.state)
        #expect(throws: (any Error).self) {
            try StateStore.update(paths) { state in
                state.settings.defaultMemorySettings = .init(maximumMB: 8192)
                throw RuriError.message("cancelled change")
            }
        }
        #expect(throws: (any Error).self) { try StateStore.update(paths) { $0.selectedDirectoryID = UUID() } }
        #expect(try Data(contentsOf: paths.state) == data)
    }
    @Test func aSecondWriterCannotEnterAnActiveTransaction() throws {
        let paths = paths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        try StateStore.update(paths) { state in
            #expect(throws: (any Error).self) { try StateStore.update(paths) { $0.settings.appearance = "dark" } }
            state.settings.defaultMemorySettings = .init(maximumMB: 6144)
        }
        #expect(try StateStore.load(paths).settings.defaultMemorySettings?.maximumMB == 6144)
        #expect(try StateStore.load(paths).settings.appearance == "system")
    }

    @Test(arguments: [false, true], [false, true])
    func completedTransactionReleasesInheritedLock(onlyIfChanged: Bool, fails: Bool) throws {
        let paths = paths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        enum FixtureFailure: Error { case cancelled }
        var inherited: Int32?
        defer { if let inherited { close(inherited) } }
        let mutation: (inout PersistentState) throws -> Void = { state in
            // posix_spawn can temporarily retain this open file description,
            // even with O_CLOEXEC. A duplicate reproduces that without timing.
            inherited = try duplicateStateLock(paths)
            state.settings.appearance = "dark"
            if fails { throw FixtureFailure.cancelled }
        }
        do {
            if onlyIfChanged { try StateStore.updateIfChanged(paths, mutation) }
            else { try StateStore.update(paths, mutation) }
            #expect(!fails)
        } catch FixtureFailure.cancelled {
            #expect(fails)
        }
        #expect(try StateStore.load(paths).settings.appearance == (fails ? "system" : "dark"))
        let service = InstanceService(paths: paths)
        _ = try service.create(name: "First", game: "1.21.1", selections: [], directoryID: GameDirectory.defaultID)
        _ = try service.create(name: "Second", game: "1.21.1", selections: [], directoryID: GameDirectory.defaultID)
        #expect(try StateStore.load(paths).instances.map(\.name) == ["First", "Second"])
    }

    private func duplicateStateLock(_ paths: LauncherPaths) throws -> Int32 {
        var expected = stat()
        try #require(stat(paths.root.appendingPathComponent(".ruri-state.lock").path, &expected) == 0)
        let descriptor = try #require(try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").compactMap(Int32.init).first { fd in
            var info = stat()
            return fstat(fd, &info) == 0 && info.st_dev == expected.st_dev && info.st_ino == expected.st_ino
        })
        let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 3)
        try #require(duplicate >= 0)
        return duplicate
    }

    @Test func upgradesEarlierStatesWithoutInventingLocalInstallationsAndRejectsFutureSchemas() throws {
        let paths = paths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        try paths.prepare()
        var earlier = PersistentState(); earlier.schemaVersion = 9
        earlier.instances = [GameInstance(name: "Existing game", gameVersion: "1.21.1")]
        try JSONEncoder().encode(earlier).write(to: paths.state)
        let loaded = try StateStore.load(paths)
        #expect(loaded.instances.first?.importedInstallation == nil)
        #expect(try StateStore.save(loaded, to: paths).schemaVersion == StateStore.currentSchemaVersion)
        earlier.schemaVersion = StateStore.currentSchemaVersion + 1
        try JSONEncoder().encode(earlier).write(to: paths.state)
        #expect(throws: (any Error).self) { try StateStore.load(paths) }
    }

    @Test func localInstallationMetadataIsValidatedAndMergedAsOneUnit() throws {
        let paths = paths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let component = MinecraftDirectoryComponent(name: "Fabric", version: "0.16.10")
        var game = GameInstance(name: "Imported game", gameVersion: "1.21.1")
        game.importedInstallation = .init(sourceVersionID: "Original version", components: [component])
        var initial = PersistentState(); initial.instances = [game]
        let baseline = try StateStore.save(initial, to: paths)
        #expect(try StateStore.load(paths).instances == [game])
        let bytes = try Data(contentsOf: paths.state)
        let invalid: [ImportedMinecraftInstallation] = [
            .init(sourceVersionID: " ", components: []),
            .init(sourceVersionID: "bad\nlabel", components: []),
            .init(sourceVersionID: "Original", components: [component, component]),
            .init(sourceVersionID: "Original", components: [.init(name: "Bad\ncomponent", version: "1")])
        ]
        for metadata in invalid {
            #expect(throws: (any Error).self) { try StateStore.update(paths) { $0.instances[0].importedInstallation = metadata } }
            #expect(try Data(contentsOf: paths.state) == bytes)
        }
        try StateStore.update(paths) { $0.instances[0].importedInstallation = .init(sourceVersionID: "Other version", components: [component]) }
        var local = baseline
        local.instances[0].importedInstallation = .init(sourceVersionID: "Original version", components: [.init(name: "Fabric", version: "0.19.5")])
        #expect(throws: (any Error).self) { try StateStore.save(local, to: paths, basedOn: baseline) }
        #expect(try StateStore.load(paths).instances[0].importedInstallation?.sourceVersionID == "Other version")
        #expect(try StateStore.load(paths).instances[0].importedInstallation?.components == [component])
    }

    @Test func registeringInstancePersistsSelectsAndPreparesExternalDirectory() throws {
        let paths = paths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let service = InstanceService(paths: paths)
        let existing = try service.create(name: "Existing", game: "1.21.1", selections: [], directoryID: GameDirectory.defaultID)
        try service.select(existing.id)
        try StateStore.update(paths) { $0.settings.appearance = "dark" }

        var imported = GameInstance(name: "Imported Pack", gameVersion: "1.20.1")
        imported.directoryID = GameDirectory.defaultID
        imported.installed = true
        let registered = try service.register(imported, select: true)
        #expect(registered.instance == imported)
        #expect(registered.state.selectedDirectoryID == GameDirectory.defaultID)
        #expect(registered.state.selectedInstanceID == imported.id)
        #expect(registered.state.settings.appearance == "dark")
        #expect(try service.resolve(id: imported.id) == imported)
        let loaded = try StateStore.load(paths)
        #expect(loaded.instances.map(\.id) == [existing.id, imported.id])
        #expect(loaded.selectedInstanceID == imported.id)

        let minecraftRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ruri-external-\(UUID())")
        defer { try? FileManager.default.removeItem(at: minecraftRoot) }
        try FileManager.default.createDirectory(at: minecraftRoot, withIntermediateDirectories: true)
        let withExternal = try MinecraftFolderStore.add(name: "External", url: minecraftRoot, paths: paths)
        let externalDirectory = try #require(withExternal.gameDirectories?.first)
        var draft = GameInstance(name: "Catalog Instance", gameVersion: "1.20.1")
        draft.directoryID = externalDirectory.id
        let external = try service.register(draft, prepareDirectory: true, select: true)
        #expect(external.instance.repositoryVersionID == "Catalog Instance")
        #expect(external.state.selectedDirectoryID == externalDirectory.id)
        #expect(external.state.selectedInstanceID == external.instance.id)

        var missingDirectoryDraft = GameInstance(name: "Orphan", gameVersion: "1.20.1")
        missingDirectoryDraft.directoryID = UUID()
        #expect(throws: OperationFailure.self) {
            try service.register(missingDirectoryDraft, prepareDirectory: true, select: true)
        }
    }
}
