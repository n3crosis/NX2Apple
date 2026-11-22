import CoreImage.CIFilterBuiltins
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum SharedGameSheetRequest: Identifiable {
    case send(CatalogueEntry, URL, URL?, (any FrameworkShareTunnel)?)
    case receive(URL?, URL, URL, URL, HostEnvironment)

    var id: String {
        switch self {
        case .send(let entry, _, _, _): "share.send.\(entry.id)"
        case .receive: "share.receive"
        }
    }
}

/// App routing is deliberately distinct from the game-launch router. Parsing never does any network I/O.
enum SharedGameLink {
    static func isAppLink(_ url: URL) -> Bool {
        url.scheme == "nx2apple" && url.host == "receive"
    }

    static func wrap(_ invitation: URL) throws -> URL {
        var parts = URLComponents()
        parts.scheme = "nx2apple"
        parts.host = "receive"
        parts.queryItems = [URLQueryItem(name: "url", value: invitation.absoluteString)]
        guard let url = parts.url else { throw FrameworkShareError.invitation }
        return url
    }

    static func invitation(from url: URL) throws -> URL {
        if !isAppLink(url) {
            _ = try FrameworkShareInvitation(url: url, allowExternal: true)
            return url
        }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty, parts.fragment == nil,
              let query = parts.queryItems, query.count == 1, query[0].name == "url",
              let text = query[0].value, let invitation = URL(string: text) else {
            throw FrameworkShareError.invitation
        }
        _ = try FrameworkShareInvitation(url: invitation, allowExternal: true)
        return invitation
    }
}

private final class SharedGameScratch: Sendable {
    let directory: URL
    let package: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        package = directory.appendingPathComponent("game.zip")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

struct SharedGameSheet: View {
    let request: SharedGameSheetRequest
    let didInstall: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var server: FrameworkShareServer
    @State private var confirmExternal = false
    @State private var job: Task<Void, Never>?
    @State private var installing = false
    @State private var outgoing: URL?
    @State private var localCode: CGImage?
    #if os(iOS)
    @State private var showSystemShare = false
    #endif
    @State private var alreadyCopied = false
    @State private var pastedLink = ""
    @State private var reviewed: (URL, Bool)?
    @State private var staged: (SharedGameScratch, String)?
    @State private var failure: String?

    init(request: SharedGameSheetRequest, didInstall: @escaping () -> Void) {
        self.request = request
        self.didInstall = didInstall
        if case .send(_, _, _, let tunnel) = request {
            _server = State(initialValue: FrameworkShareServer(tunnel: tunnel))
        } else {
            _server = State(initialValue: FrameworkShareServer())
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                switch request {
                case .send(let entry, _, _, let tunnel):
                    Text(entry.title)
                    Text(hostText("Only share games you have permission to share. Save data is not included."))
                    Text(hostText("Keep this sheet open and the app in the foreground until the transfer finishes."))
                    if let outgoing {
                        if let localCode {
                            Image(decorative: localCode, scale: 1)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 224, height: 224)
                                .padding(16)
                                .background(.white)
                                .accessibilityLabel(hostText("Local sharing QR code"))
                        }
                        #if os(iOS)
                        Button(hostText("Share link")) { showSystemShare = true }
                        #endif
                        Button(hostText(alreadyCopied ? "Link copied" : "Copy link")) {
                            #if os(iOS)
                            UIPasteboard.general.setItems([["public.utf8-plain-text": outgoing.absoluteString]], options: [.localOnly: true])
                            #elseif os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(outgoing.absoluteString, forType: .string)
                            #endif
                            alreadyCopied = true
                        }
                    } else {
                        Text(hostText("Local sharing uses Wi-Fi or wired LAN and is not encrypted."))
                        Button(hostText("Start local sharing")) { startSending(external: false) }.disabled(job != nil)
                        if tunnel != nil {
                            Button(hostText("Share over the internet")) { confirmExternal = true }.disabled(job != nil)
                        }
                    }
                case .receive:
                    if let staged {
                        Text(staged.1)
                        Text(hostText("Only install games from people you trust. This will not start the game."))
                        Button(hostText("Install game"), action: install).disabled(job != nil)
                    } else if let reviewed {
                        Text(hostText(reviewed.1
                            ? "This will download over the internet through Cloudflare. Only continue if you trust the sender."
                            : "This will download over an unencrypted local network. Only continue if you trust the sender."))
                        Button(hostText("Download game")) { download(reviewed.0, external: reviewed.1) }.disabled(job != nil)
                    } else {
                        TextField(hostText("Sharing link"), text: $pastedLink)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            #endif
                        Button(hostText("Review link")) { review(URL(string: pastedLink.trimmingCharacters(in: .whitespacesAndNewlines))) }
                            .disabled(pastedLink.isEmpty)
                    }
                }
                if job != nil { ProgressView() }
                if let failure { Text(failure).foregroundStyle(.secondary) }
            }
            .navigationTitle(hostText(title))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(hostText("Close")) { dismiss() }.disabled(installing)
                }
            }
        }
        .confirmationDialog(hostText("Share over the internet"), isPresented: $confirmExternal, titleVisibility: .visible) {
            Button(hostText("Create external link")) { startSending(external: true) }
        } message: {
            Text(hostText("The link grants access to this game over the internet through Cloudflare. Copy it only to someone you trust."))
        }
        .interactiveDismissDisabled(installing)
        .onAppear {
            if case .receive(let invitation?, _, _, _, _) = request { review(invitation) }
        }
        .onDisappear(perform: stop)
        #if os(iOS)
        .sheet(isPresented: $showSystemShare) {
            if let outgoing { SharedGameLinkActivity(link: outgoing) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            if !installing { dismiss(); stop() }
        }
        #endif
    }

    private var title: String.LocalizationValue {
        if case .send = request { return "Share game" }
        return "Receive game"
    }

    private func startSending(external: Bool) {
        guard job == nil, case .send(let entry, let dataRoot, let romfs, _) = request else { return }
        failure = nil
        job = Task { @MainActor in
            defer { job = nil }
            do {
                let worker = Task.detached(priority: .utility) {
                    let scratch = try SharedGameScratch()
                    let scoped = romfs?.startAccessingSecurityScopedResource() ?? false
                    defer { if scoped { romfs?.stopAccessingSecurityScopedResource() } }
                    try SharedGamePackage.export(entry: entry, dataRoot: dataRoot, romfs: romfs, to: scratch.package)
                    return scratch
                }
                let scratch = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                let invitation = try await server.start(file: scratch.package, external: external)
                try Task.checkCancellation()
                let link = try SharedGameLink.wrap(invitation)
                if !external {
                    let filter = CIFilter.qrCodeGenerator()
                    filter.message = Data(link.absoluteString.utf8)
                    if let image = filter.outputImage {
                        localCode = CIContext().createCGImage(image, from: image.extent)
                    }
                }
                outgoing = link
            } catch {
                await server.stop()
                if !Task.isCancelled { failure = hostText("Could not share this game") }
            }
        }
    }

    private func review(_ url: URL?) {
        failure = nil
        do {
            guard let url else { throw FrameworkShareError.invitation }
            let invitation = try SharedGameLink.invitation(from: url)
            reviewed = (invitation, try FrameworkShareInvitation(url: invitation, allowExternal: true).external)
            pastedLink = ""
        } catch {
            failure = hostText("Invalid sharing invitation")
        }
    }

    private func download(_ invitation: URL, external: Bool) {
        guard job == nil else { return }
        failure = nil
        job = Task { @MainActor in
            defer { job = nil }
            do {
                let scratch = try SharedGameScratch()
                try await FrameworkShareClient.receive(invitation: invitation, into: scratch.package, allowExternal: external)
                let description = try await Task.detached(priority: .utility) {
                    try SharedGamePackage.inspect(scratch.package)
                }.value
                try Task.checkCancellation()
                staged = (scratch, description.name)
            } catch {
                if !Task.isCancelled { failure = hostText("Could not receive the shared game") }
            }
        }
    }

    private func install() {
        guard job == nil, let (scratch, _) = staged,
              case .receive(_, let gamesRoot, let hotRoot, let dataRoot, let environment) = request else { return }
        failure = nil
        installing = true
        job = Task { @MainActor in
            defer { job = nil; installing = false }
            do {
                _ = try await Task.detached(priority: .utility) {
                    try SharedGamePackage.install(scratch.package, gamesRoot: gamesRoot, hotRoot: hotRoot,
                                                  dataRoot: dataRoot, environment: environment)
                }.value
                didInstall()
                dismiss()
            } catch {
                failure = hostText("Could not receive the shared game")
            }
        }
    }

    private func stop() {
        if !installing { job?.cancel() }
        staged = nil
        outgoing = nil
        localCode = nil
        #if os(iOS)
        showSystemShare = false
        #endif
        if case .send = request {
            let server = server
            Task { await server.stop() }
        }
    }
}

#if os(iOS)
/// Share only the invitation text, never the game archive or its local file URL.
private struct SharedGameLinkActivity: UIViewControllerRepresentable {
    let link: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [link.absoluteString], applicationActivities: nil)
        controller.excludedActivityTypes = [.airDrop]
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
