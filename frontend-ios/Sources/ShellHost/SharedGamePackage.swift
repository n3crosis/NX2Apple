import Foundation
import ShellUI

/// Network sharing transports the shell's existing framework and assembled ROMFS, not a new build product.
enum SharedGamePackage {
    enum PackageError: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let reason): return reason }
        }
    }

    private static let imageName = "romfs.img"
    private static let manifestName = "game.manifest.json"
    private static let shaders = "msl/"
    private static let maxFileCount = 65_535
    private static let installLock = NSLock()

    static func export(entry: CatalogueEntry, dataRoot: URL, romfs: URL? = nil, to destination: URL) throws {
        let fm = FileManager.default
        guard entry.problem == nil, let manifest = entry.manifest, let framework = entry.frameworkURL,
              validManifest(manifest), manifest.framework == framework.lastPathComponent else {
            throw PackageError.invalid("This game has no shareable framework")
        }
        let appFolder = dataRoot.appendingPathComponent(manifest.titleID, isDirectory: true)
        let image = romfs ?? DataLocator.romfs(in: appFolder, manifest: manifest, fm)?.romfs
        guard let image, validImage(image, manifest: manifest, fm: fm) else {
            throw PackageError.invalid("This game needs a complete matching ROMFS image")
        }

        // Remove the sender's fallback from the readiness check unless it actually travels with the package.
        // Prefer an embedded trailer or the exported framework over the sender's mutable override.
        var core = entry
        core.fallbackBundledFrameworkURL = nil
        let noExternalData = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let coreReady = ExternalShaders.isSatisfied(entry: core, appFolder: noExternalData, dataURL: nil, romfsURL: image)
        var sources: [SharedGameArchive.Source] = []
        try collect(framework, prefix: manifest.framework + "/", into: &sources)
        try append(image, as: imageName, to: &sources)
        if !coreReady {
            switch ShaderResources.readiness(entry: entry, appFolder: appFolder, dataURL: image.deletingLastPathComponent(),
                                              romfsURL: image) {
            case .ready(.documentsFolder(let folder)), .ready(.dataFolder(let folder)), .ready(.frameworkFolder(let folder)):
                try collect(folder, prefix: shaders, into: &sources)
            default:
                throw PackageError.invalid("This game needs shareable shader resources")
            }
        }
        try validateEntries(sources.map { ($0.path, $0.bytes) }, framework: manifest.framework)
        try SharedGameArchive.write(sources.sorted { $0.path < $1.path }, to: destination)
    }

    static func inspect(_ package: URL) throws -> (id: String, name: String) {
        let reader = try SharedGameArchive.Reader(package)
        defer { try? reader.input.close() }
        let manifest = try readManifest(reader)
        return (manifest.titleID, manifest.name)
    }

    /// Finish copying and checking both existing artifacts before exposing the marker to the normal catalogue.
    /// Deliberately refuses replacement, including existing app data without a visible framework.
    @discardableResult
    static func install(_ package: URL, gamesRoot: URL, hotRoot: URL, dataRoot: URL,
                        environment: HostEnvironment = HostEnvironment()) throws -> String {
        let fm = FileManager.default
        let reader = try SharedGameArchive.Reader(package)
        defer { try? reader.input.close() }
        let manifest = try readManifest(reader)
        let id = manifest.titleID
        let installed = hotRoot.appendingPathComponent(manifest.framework, isDirectory: true)
        let data = dataRoot.appendingPathComponent(id, isDirectory: true)
        func existsIgnoringCase(_ url: URL) -> Bool {
            let siblings = (try? fm.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
            return siblings.contains { $0.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame }
        }
        func ensureNewTitle() throws {
            // Do not let a preflight scan promote or discard unrelated hot-push staging.
            let sameGame: (CatalogueEntry) -> Bool = { $0.id.caseInsensitiveCompare(id) == .orderedSame }
            guard !existsIgnoringCase(installed), !existsIgnoringCase(data),
                  !GameCatalogue.scan(root: gamesRoot).contains(where: sameGame),
                  !GameCatalogue.scan(root: hotRoot).contains(where: sameGame) else {
                throw PackageError.invalid("This game is already installed or has existing game data")
            }
        }
        try ensureNewTitle()

        let token = UUID().uuidString
        let stage = hotRoot.appendingPathComponent(".share-" + token, isDirectory: true)
        let stagedFramework = stage.appendingPathComponent(manifest.framework, isDirectory: true)
        let stagedData = stage.appendingPathComponent("data", isDirectory: true)
        let readyStage = hotRoot.appendingPathComponent(HotFrameworkReady.stagingPrefix + id + "-" + token, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage); try? fm.removeItem(at: readyStage) }
        for file in reader.entries.values.sorted(by: { $0.path < $1.path }) {
            let root = file.path.hasPrefix(manifest.framework + "/") ? stage : stagedData
            try SharedGameArchive.copy(file, from: reader, to: root.appendingPathComponent(file.path))
        }

        let entry = GameCatalogue.readFramework(at: stagedFramework)
        let image = stagedData.appendingPathComponent(imageName)
        let executable = stagedFramework.appendingPathComponent(manifest.frameworkExecutable)
        guard entry.problem == nil, entry.manifest == manifest,
              let footprint = GameCatalogue.frameworkFootprint(at: stagedFramework), footprint.files > 0,
              let executableSize = try regularBytes(executable), executableSize > 0,
              validImage(image, manifest: manifest, fm: fm),
              ExternalShaders.isSatisfied(entry: entry, appFolder: stagedData, dataURL: stagedData, romfsURL: image) else {
            throw PackageError.invalid("The game package is missing a valid framework, data or shaders")
        }
        let resolution = DataResolution(url: stagedData, source: .app, pickedIsStale: false, romfsURL: image)
        guard GameStateResolver.state(for: entry, data: resolution, environment: environment) == .playable else {
            throw PackageError.invalid("This game requires a different app build or operating system")
        }

        guard let stagedInode = try fm.attributesOfItem(atPath: stagedFramework.path)[.systemFileNumber] as? NSNumber else {
            throw PackageError.invalid("The staged game framework could not be identified")
        }
        installLock.lock()
        defer { installLock.unlock() }
        try Task.checkCancellation()
        try ensureNewTitle()
        try fm.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try fm.moveItem(at: stagedData, to: data)
        // Data is present before the watcher can see the ready framework. No fallible copying after publication.
        do {
            let ready = HotFrameworkReady(titleID: id, files: footprint.files, bytes: footprint.bytes, replaceExisting: false)
            try JSONEncoder().encode(ready).write(to: stage.appendingPathComponent(HotFrameworkReady.fileName), options: .atomic)
            try fm.moveItem(at: stage, to: readyStage)
            GameCatalogue.promoteStagedFrameworks(in: hotRoot, gameDataRoot: dataRoot)
            // The watcher can promote our stage before we get the catalogue lock. Compare the actual
            // renamed directory, not whether marker cleanup succeeded or some other framework exists.
            let promotedInode = (try? fm.attributesOfItem(atPath: installed.path))?[.systemFileNumber] as? NSNumber
            guard promotedInode == stagedInode else {
                throw PackageError.invalid("The game framework could not be installed")
            }
        } catch {
            try? fm.removeItem(at: data)
            throw error
        }
        _ = BackupExclusion.apply(appDataRoot: dataRoot)
        return id
    }

    private static func readManifest(_ reader: SharedGameArchive.Reader) throws -> GameManifest {
        let manifests = reader.entries.values.filter {
            let parts = $0.path.split(separator: "/")
            return parts.count == 2 && parts[0].hasSuffix(".framework") && parts[1] == Substring(manifestName)
        }
        guard manifests.count == 1, let record = manifests.first,
              record.bytes > 0, record.bytes <= UInt64(SharedGameArchive.metadataLimit) else {
            throw PackageError.invalid("A sharing package must contain exactly one game")
        }
        let content = try reader.read(record.start, Int(record.bytes))
        guard SharedGameArchive.checksum(content) == record.crc else {
            throw PackageError.invalid("The game manifest failed its checksum")
        }
        let manifest = try GameManifest.parse(content)
        guard validManifest(manifest), record.path == manifest.framework + "/" + manifestName else {
            throw PackageError.invalid("The game manifest does not match the supplied framework")
        }
        try validateEntries(reader.entries.values.map { ($0.path, $0.bytes) }, framework: manifest.framework)
        return manifest
    }

    private static func validManifest(_ manifest: GameManifest) -> Bool {
        let id = manifest.titleID
        return id.utf8.count == 16 && id.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) }
            && manifest.framework == "DmGame" + id + ".framework"
            && [manifest.frameworkExecutable, manifest.launcher, manifest.profile, manifest.shaderMap, manifest.imageMarker, manifest.romfsMarker]
                .filter { !$0.isEmpty }.allSatisfy(safePath)
            && !manifest.frameworkExecutable.isEmpty
            && (manifest.icon.map(safePath) ?? true)
    }

    private static func validImage(_ url: URL, manifest: GameManifest, fm: FileManager) -> Bool {
        guard let expected = RomfsIdentity.parse(manifest.romfsIdentity),
              (try? regularBytes(url)) != nil,
              DataLocator.isComplete(url, manifest: manifest, fm) else { return false }
        return RomfsIdentity.ofImage(at: url) == expected
    }

    static func safePath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count <= 24 && path.utf8.count <= 1_024
            && path.utf8.elementsEqual(path.precomposedStringWithCanonicalMapping.utf8)
            && !path.contains("\\") && !path.contains(":")
            && !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && parts.allSatisfy { component in
                !component.isEmpty && !component.hasPrefix(".") && component.utf8.count <= 255
            }
    }

    private static func privateItem(_ name: Substring) -> Bool {
        let lower = name.lowercased()
        let blocked: Set<String> = ["prod.keys", "title.keys", "saves", "save", "dm.env", "game.env", "embedded.mobileprovision"]
        return blocked.contains(lower) || [".keys", ".p12", ".pfx", ".mobileprovision"].contains { lower.hasSuffix($0) }
    }

    private static func validateEntries(_ entries: [(String, UInt64)], framework: String) throws {
        guard !entries.isEmpty, entries.count <= maxFileCount, entries.contains(where: { $0.0 == imageName && $0.1 > 0 }),
              entries.contains(where: { $0.0 == framework + "/" + manifestName && $0.1 > 0 }) else {
            throw PackageError.invalid("The sharing package needs a framework and its ROMFS image")
        }
        var nodes: [String: (path: String, file: Bool)] = [:]
        var total: UInt64 = 0
        for (path, bytes) in entries {
            guard bytes <= SharedGameArchive.maximumBytes - total,
                  safePath(path), !path.split(separator: "/").contains(where: privateItem),
                  path == imageName || path.hasPrefix(framework + "/") || path.hasPrefix(shaders) else {
                throw PackageError.invalid("The sharing package contains unrelated, invalid or oversized files")
            }
            total += bytes
            var name = ""
            let parts = path.split(separator: "/")
            for (index, part) in parts.enumerated() {
                name += (index == 0 ? "" : "/") + String(part)
                let key = name.lowercased()
                let file = index == parts.count - 1
                if let prior = nodes[key] {
                    guard prior.path == name && !prior.file && !file else {
                        throw PackageError.invalid("The sharing package contains colliding paths")
                    }
                } else {
                    nodes[key] = (name, file)
                }
            }
        }
    }

    private static func regularBytes(_ url: URL) throws -> UInt64? {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular else { return nil }
        return (attrs[.size] as? NSNumber)?.uint64Value
    }

    private static func collect(_ folder: URL, prefix: String, into sources: inout [SharedGameArchive.Source]) throws {
        let fm = FileManager.default
        var walkError: Error?
        guard try fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory,
              let walk = fm.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                                       options: [.skipsHiddenFiles], errorHandler: { _, error in walkError = error; return false }) else {
            throw PackageError.invalid("A game folder could not be read")
        }
        for case let url as URL in walk {
            try Task.checkCancellation()
            let relative = String(url.path.dropFirst(folder.path.count + 1))
            if relative.split(separator: "/").contains(where: privateItem) {
                walk.skipDescendants()
                continue
            }
            if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { continue }
            try append(url, as: prefix + relative, to: &sources)
        }
        if let walkError { throw walkError }
    }

    private static func append(_ url: URL, as path: String, to sources: inout [SharedGameArchive.Source]) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular, let size = (attrs[.size] as? NSNumber)?.uint64Value,
              safePath(path), sources.count < maxFileCount else {
            throw PackageError.invalid("A game file is not shareable")
        }
        let executable = ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o111 != 0
        sources.append(.init(path: path, url: url, bytes: size, executable: executable))
    }
}
