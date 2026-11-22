import Foundation
import Testing
@testable import ShellHost

@Suite struct SharedGamePackageTests {
    private var id: String { Fixtures.orbit }
    private var frameworkName: String { "DmGame\(id).framework" }

    private func package(in box: FrameworkBox) throws -> (archive: URL, romfs: Data) {
        let framework = try box.makeFramework(folder: frameworkName)
        let manifest = framework.appendingPathComponent("game.manifest.json")
        let text = try String(contentsOf: manifest, encoding: .utf8).replacingOccurrences(
            of: "DMROMFSID1 fixture",
            with: "DMROMFSID1 title=\(id) version=1.0 build=v0 size=61 index=90b5abb4d1ea10d2"
        )
        try Data(text.utf8).write(to: manifest)
        try box.write("executable stub", to: framework.appendingPathComponent("DmGame"))
        try box.write("sender receipt", to: framework.appendingPathComponent(".nx-local-sign.json"))
        let dataRoot = box.documents.appendingPathComponent("games", isDirectory: true)
        let data = dataRoot.appendingPathComponent(id, isDirectory: true)
        try box.write("private save", to: data.appendingPathComponent("save/slot.bin"))
        try box.write("private identity", to: data.appendingPathComponent("identity.p12"))
        try box.write("private settings", to: data.appendingPathComponent("dm.env"))
        try box.write("shader stub", to: data.appendingPathComponent("msl/b-3f9a2c/game.metallib"))
        let image = ShellDataFolderTests.dmromfs(ShellDataFolderTests.indexA)
        try image.write(to: data.appendingPathComponent("romfs.img"))
        let archive = box.root.appendingPathComponent("package.zip")
        try SharedGamePackage.export(entry: GameCatalogue.readFramework(at: framework), dataRoot: dataRoot, to: archive)
        return (archive, image)
    }

    @Test func installedPackagePreservesUpstreamArtifactsButNoUserFiles() throws {
        let source = try FrameworkBox()
        let destination = try FrameworkBox()
        let (archive, image) = try package(in: source)
        let summary = try SharedGamePackage.inspect(archive)
        #expect(summary.id == id)
        #expect(summary.name == "Orbit Fixture")
        let appData = destination.documents.appendingPathComponent("games")
        let gameData = appData.appendingPathComponent(id)
        let result = try SharedGamePackage.install(archive, gamesRoot: destination.resources, hotRoot: destination.frameworks,
                                                   dataRoot: appData)
        #expect(result == id)
        let installed = destination.frameworks.appendingPathComponent(frameworkName)
        #expect(GameCatalogue.readFramework(at: installed).id == id)
        #expect(try Data(contentsOf: gameData.appendingPathComponent("romfs.img")) == image)
        #expect(FileManager.default.fileExists(atPath: gameData.appendingPathComponent("msl/b-3f9a2c/game.metallib").path))
        for unrelated in ["save", "identity.p12", "dm.env"] {
            #expect(!FileManager.default.fileExists(atPath: gameData.appendingPathComponent(unrelated).path))
        }
        #expect(!FileManager.default.fileExists(atPath: installed.appendingPathComponent(".nx-local-sign.json").path))
        #expect(throws: SharedGamePackage.PackageError.self) {
            try SharedGamePackage.install(archive, gamesRoot: destination.resources, hotRoot: destination.frameworks, dataRoot: appData)
        }
    }

    @Test func simultaneousInstallsAdmitOnlyOneNewTitle() async throws {
        let source = try FrameworkBox()
        let destination = try FrameworkBox()
        let (archive, image) = try package(in: source)
        let dataRoot = destination.documents.appendingPathComponent("games")
        let hotRoot = destination.frameworks
        let gamesRoot = destination.resources
        let installed = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    (try? SharedGamePackage.install(archive, gamesRoot: gamesRoot, hotRoot: hotRoot, dataRoot: dataRoot)) != nil
                }
            }
            var successes = 0
            for await result in group where result { successes += 1 }
            return successes
        }
        #expect(installed == 1)
        #expect(try Data(contentsOf: dataRoot.appendingPathComponent(id).appendingPathComponent("romfs.img")) == image)
    }

    @Test func corruptTransferLeavesNoInstalledDataOrFramework() throws {
        let source = try FrameworkBox()
        let destination = try FrameworkBox()
        let (archive, _) = try package(in: source)
        let reader = try SharedGameArchive.Reader(archive)
        let image = try #require(reader.entries["romfs.img"])
        try reader.input.close()
        let file = try FileHandle(forWritingTo: archive)
        try file.seek(toOffset: image.start)
        try file.write(contentsOf: Data([0]))
        try file.close()

        let dataRoot = destination.documents.appendingPathComponent("games")
        #expect(throws: SharedGamePackage.PackageError.self) {
            try SharedGamePackage.install(archive, gamesRoot: destination.resources, hotRoot: destination.frameworks, dataRoot: dataRoot)
        }
        #expect(!FileManager.default.fileExists(atPath: dataRoot.appendingPathComponent(id).path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.frameworks.path).isEmpty)
    }

    @Test func unsafeArchivePathsAndNoncanonicalSpellingsAreRejected() {
        #expect(SharedGamePackage.safePath("DmGame.framework/msl/p0/safe.metallib"))
        for path in ["../outside", "folder/../outside", "/absolute", "same//item", "a\\b", "a:b", "msl/e\u{301}.bin"] {
            #expect(!SharedGamePackage.safePath(path))
        }
    }
}
