#if DEBUG
    import CryptoKit
    import Foundation
    import MnoteCore
    import MnoteEngine
    import SwiftUI
    #if os(iOS)
        import UIKit
    #endif

    /// What a platform shell lets the scripted gate tests do.
    protocol ScriptHost: AnyObject {
        var currentSession: DocumentSession? { get }
        var allSessions: [DocumentSession] { get }
        /// A second document object on the same file, as a second window has one.
        func scriptSecond(_ args: [String]) async throws -> String?
        func scriptNew() async throws
        func scriptOpen(_ url: URL) async throws
        func scriptSaveAs(_ url: URL) async throws
        func scriptSave() async throws
        func scriptClose() async throws
        func scriptCommand(_ name: String) async throws
        func scriptMove(to url: URL) async throws
        func scriptQuit()
        func scriptActivate()
        var windowSummary: String { get }
        func scriptNewTab()
        func scriptScreenshot() async throws -> Data
    }

    /// Scripted tests inside the app process, so that no test takes over mouse or keyboard.
    ///
    /// `-mnoteScript "new; draw 3; report"`: commands separated by semicolons, results are printed
    /// as lines starting with `@`. Paths are relative to the app's temporary folder, so the test
    /// script never has to reach into the app's container.
    enum Testing {
        static var argument: String? {
            let arguments = ProcessInfo.processInfo.arguments
            guard let i = arguments.firstIndex(of: "-mnoteScript"), i + 1 < arguments.count
            else { return nil }
            return arguments[i + 1]
        }
        /// The question waiting for `click`.
        static var prompt: DocumentPrompt?
        /// Set while timing: counting strokes for the status line takes seconds on a large document.
        static var isTiming = false
        /// What another writer does between our check of a file and its replacement, once.
        nonisolated static let race = Box<(@Sendable () -> Void)?>(nil)
        static var lastError: String?
        private static var panelAnswer: URL?

        /// What the next save panel returns; nil cancels it.
        static func takePanelAnswer() -> URL? {
            defer { panelAnswer = nil }
            return panelAnswer
        }

        static var isActive: Bool {
            argument != nil || ProcessInfo.processInfo.arguments.contains("-mnoteTesting")
        }

        static func url(_ path: String) -> URL {
            path.hasPrefix("/")
                ? URL(filePath: path) : URL.temporaryDirectory.appending(path: path)
        }

        /// Strokes through the engine's pen input, as the canvas will send them.
        static func drawStrokes(_ count: Int, in session: DocumentSession) {
            guard let engine = session.engine as? EngineDocument else { return }
            session.setPenStyle(.brush)
            for n in 0..<count {
                let y = 40 + Double((strokeCounter + n) % 40) * 12
                let now = ProcessInfo.processInfo.systemUptime
                let samples = (0...20).map { i -> MnotePenSample in
                    // MnotePenPhase: down 0, move 1, up 2.
                    let phase: UInt8 = i == 0 ? 0 : i == 20 ? 2 : 1
                    let x = 40 + Double(i) * 10
                    let wave = sin(Double(i) / 3) * 8
                    return MnotePenSample(
                        time_s: now + Double(i) / 240, x: x, y: y + wave, pressure: 0.5,
                        tilt_x: 0, tilt_y: 0, phase: phase,
                        tool: 0, modifiers: 0)
                }
                engine.push(samples)
            }
            strokeCounter += count
        }
        private static var strokeCounter = 0

        /// Draw without a break for `seconds`, one sample every 1/120 s straight into the engine,
        /// and report the longest time the main thread did not answer.
        private static func stream(
            _ seconds: Double, into session: DocumentSession
        ) async -> String {
            guard let engine = session.engine as? EngineDocument else { return "stream: no engine" }
            session.setPenStyle(.brush)
            isTiming = true
            defer { isTiming = false }
            let clock = ContinuousClock()
            let watch = Task.detached { () -> (max: Duration, over16: Int, over50: Int) in
                var worst = Duration.zero
                var over16 = 0
                var over50 = 0
                while !Task.isCancelled {
                    let asked = clock.now
                    await MainActor.run {}
                    let gap = clock.now - asked
                    worst = max(worst, gap)
                    if gap > .milliseconds(16) { over16 += 1 }
                    if gap > .milliseconds(50) { over50 += 1 }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                return (worst, over16, over50)
            }
            let end = clock.now + .seconds(seconds)
            var strokes = 0
            while clock.now < end {
                let start = ProcessInfo.processInfo.systemUptime
                for i in 0..<60 {
                    let phase: UInt8 = i == 0 ? 0 : i == 59 ? 2 : 1
                    engine.push([
                        MnotePenSample(
                            time_s: start + Double(i) / 120, x: 40 + Double(i) * 8,
                            y: 40 + Double(strokes % 40) * 14 + sin(Double(i)) * 4, pressure: 0.5,
                            tilt_x: 0, tilt_y: 0, phase: phase, tool: 0, modifiers: 0)
                    ])
                    try? await Task.sleep(for: .milliseconds(8))
                }
                strokes += 1
            }
            watch.cancel()
            let gaps = await watch.value
            return "stream strokes=\(strokes) maxGap=\(gaps.max) "
                + "over16ms=\(gaps.over16) over50ms=\(gaps.over50)"
        }

        /// Strokes and background of the engine's current content.
        static func describe(_ session: DocumentSession) async -> String {
            do {
                let result = try await session.engine.saveBytes(fileName: "x")
                let document = JSONObject(try await session.engine.documentConfigJSON())
                let background = BackgroundSettings(document ?? JSONObject())
                return "strokes=\(strokeCount(result.data)) pattern=\(background.pattern)"
                    + String(
                        format: " bg=%.2f,%.2f,%.2f patternColor=%.2f", background.color.red,
                        background.color.green, background.color.blue, background.patternColor.red)
                    + " dirty=\(session.isDirty) locked=\(session.gate.isLocked)"
                    + " status=\(session.status)"
            } catch {
                return "error=\(error.localizedDescription)"
            }
        }

        /// Brush strokes in gzipped `.rnote` bytes.
        static func strokeCount(_ data: Data) -> Int {
            // Raw deflate between the 10 byte header and the 8 byte trailer.
            guard data.count > 18,
                let json = try? (Data(data.dropFirst(10).dropLast(8)) as NSData)
                    .decompressed(using: .zlib)
            else { return -1 }
            return String(decoding: json as Data, as: UTF8.self)
                .components(separatedBy: "\"brushstroke\"").count - 1
        }

        static func run(_ host: any ScriptHost) {
            guard let argument else { return }
            func log(_ line: String) {
                print("@ \(line)")
                fflush(stdout)
            }
            Task {
                log("pid \(getpid())")
                for line in argument.split(separator: ";") {
                    let words = line.split(separator: " ").map(String.init)
                    guard let command = words.first else { continue }
                    do {
                        try await run(command, Array(words.dropFirst()), host, log)
                        log("ok \(command)")
                    } catch {
                        log("failed \(command): \(error.localizedDescription)")
                    }
                }
                log("END")
            }
        }

        private static func run(
            _ command: String, _ args: [String], _ host: any ScriptHost, _ log: (String) -> Void
        ) async throws {
            func session() throws -> DocumentSession {
                guard let session = host.currentSession else { throw CocoaError(.featureUnsupported) }
                return session
            }
            switch command {
            case "new": try await host.scriptNew()
            case "open": try await host.scriptOpen(url(args[0]))
            case "draw": drawStrokes(Int(args[0]) ?? 1, in: try session())
            case "save": try await host.scriptSave()
            case "saveAs": try await host.scriptSaveAs(url(args[0]))
            case "close": try await host.scriptClose()
            case "sleep": try await Task.sleep(for: .seconds(Double(args[0]) ?? 1))
            case "report": log("report \(await describe(try session()))")
            case "undo": try session().undo()
            case "canvases": log("canvases \(CanvasSeam.built)")
            case "prompt":
                log("prompt \(prompt.map { "\($0.title) \($0.buttons.map(\.title))" } ?? "none")")
            // Press a button of the waiting question.
            case "click":
                let title = args.joined(separator: " ")
                guard let button = prompt?.buttons.first(where: { $0.title == title })
                else { throw CocoaError(.featureUnsupported) }
                prompt = nil
                button.action()
                try await Task.sleep(for: .seconds(1))
            // clickThenDraw <n> <button>: strokes drawn while the choice is still being carried out.
            case "clickThenDraw":
                let title = args.dropFirst().joined(separator: " ")
                guard let button = prompt?.buttons.first(where: { $0.title == title })
                else { throw CocoaError(.featureUnsupported) }
                prompt = nil
                let drawing = try session()
                button.action()
                await Task.yield()
                drawStrokes(Int(args[0]) ?? 1, in: drawing)
                try await Task.sleep(for: .seconds(3))
            // panel <path>: the answer of the next save panel. Without a path it is cancelled.
            case "panel": panelAnswer = args.first.map(url)
            case "revert", "duplicate": try await host.scriptCommand(command)
            case "move": try await host.scriptMove(to: url(args[0]))
            // setDefaults <background grey> <pattern grey> <pattern>
            case "setDefaults":
                DefaultsStore.shared.update { document in
                    var settings = BackgroundSettings(document)
                    let bg = Float(args[0]) ?? 1
                    let fg = Float(args[1]) ?? 0
                    settings.color = Color.Resolved(red: bg, green: bg, blue: bg)
                    settings.patternColor = Color.Resolved(red: fg, green: fg, blue: fg)
                    settings.pattern = args[2]
                    settings.apply(to: &document)
                }
            case "useAsDefault": await (try session()).useAsDefault()
            // The test hands in a file on standard input.
            case "stdin":
                try AtomicFile.write(FileHandle.standardInput.readDataToEndOfFile(), to: url(args[0]))
            // Hashes of all files of a folder.
            case "hash":
                let folder = url(args[0])
                for name in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
                {
                    let data = try Data(contentsOf: folder.appending(path: name))
                    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    log("hash \(hash.prefix(16)) \(name)")
                }
            case "stream": log(await stream(Double(args[0]) ?? 60, into: try session()))
            // One stroke per second, so that the autosave never gets an idle pause.
            case "drawFor":
                for n in 1...(Int(args[0]) ?? 1) {
                    drawStrokes(1, in: try session())
                    log("drawn \(n)")
                    try await Task.sleep(for: .seconds(1))
                }
            case "resetDefaults": DefaultsStore.shared.reset()
            case "windows": log("windows \(host.windowSummary)")
            case "newTab": host.scriptNewTab()
            case "screenshot":
                log("png \(try await host.scriptScreenshot().base64EncodedString())")
            // Load every .rnote below a folder of the temporary folder.
            case "verify":
                let folder = url(args[0])
                var good = 0
                var bad: [String] = []
                for name in try FileManager.default.contentsOfDirectory(atPath: folder.path)
                where name.hasSuffix(".rnote") {
                    do {
                        let data = try Data(contentsOf: folder.appending(path: name))
                        _ = try await EngineDocument.open(data: data)
                        good += 1
                    } catch { bad.append(name) }
                }
                for draft in DraftStore().all() {
                    do {
                        _ = try await EngineDocument.open(data: draft.data)
                        good += 1
                    } catch { bad.append("draft \(draft.info.name)") }
                }
                log("verify good=\(good) bad=\(bad)")
            case "mkdir":
                try FileManager.default.createDirectory(
                    at: url(args[0]), withIntermediateDirectories: true)
            case "remove": try? FileManager.default.removeItem(at: url(args[0]))
            case "clearDrafts":
                for draft in DraftStore().all() { DraftStore().remove(draft.id) }
            // Another application writes the file: copy one file over another.
            // external <file> <source> [write|replace|merge]: without the last argument, a plain
            // write which tells nobody; else through a file coordinator, as other apps do.
            case "external":
                let data = try Data(contentsOf: url(args[1]))
                if args.count > 2 {
                    try await write(data, coordinatedTo: url(args[0]), args[2])
                } else {
                    try data.write(to: url(args[0]))
                }
            case "strokes":
                let file = url(args.joined(separator: " "))
                let data = try Data(contentsOf: file)
                log("strokes \(file.lastPathComponent) \(strokeCount(data))")
            #if os(macOS)
                // The earlier contents under Revert To.
                case "versions":
                    let file = url(args.joined(separator: " "))
                    let counts = (NSFileVersion.otherVersionsOfItem(at: file) ?? [])
                        .compactMap { try? strokeCount(Data(contentsOf: $0.url)) }.sorted()
                    log("versions \(file.lastPathComponent) \(counts)")
            #endif
            #if os(iOS)
                // Where this app puts copies, on a simulator only.
                case "clearDocuments":
                    let manager = FileManager.default
                    for file in (try? manager.contentsOfDirectory(
                        at: URL.documentsDirectory, includingPropertiesForKeys: nil)) ?? []
                    {
                        try? manager.removeItem(at: file)
                    }
            #endif
            case "all":
                for session in host.allSessions { log("all \(await describe(session))") }
            case "name": log("name \(try session().name)")
            case "panic": (try session().engine as? EngineDocument)?.debugPanic()
            case "second":
                if let line = try await host.scriptSecond(args) { log("second \(line)") }
            // What the system tells the app when it loses the screen.
            case "leave":
                #if os(macOS)
                    NotificationCenter.default.post(
                        name: NSApplication.didResignActiveNotification, object: NSApp)
                #else
                    let name =
                        args.first == "background"
                        ? UIApplication.didEnterBackgroundNotification
                        : UIApplication.willResignActiveNotification
                    NotificationCenter.default.post(name: name, object: UIApplication.shared)
                #endif
            // What becoming the active application does.
            case "activate": host.scriptActivate()
            case "clearAutosave":
                let folder = URL.libraryDirectory.appending(path: "Autosave Information")
                for file in (try? FileManager.default.contentsOfDirectory(
                    at: folder, includingPropertiesForKeys: nil)) ?? []
                {
                    try? FileManager.default.removeItem(at: file)
                }
            // race <target> <source>: the source is renamed over the target during the next save.
            case "race":
                let (target, source) = (url(args[0]).path, url(args[1]).path)
                race.value = { _ = rename(source, target) }
            // delete <path> [coordinated]
            case "delete":
                let target = url(args[0])
                if args.count > 1 {
                    await Task.detached {
                        var error: NSError?
                        NSFileCoordinator().coordinate(
                            writingItemAt: target, options: .forDeleting, error: &error
                        ) { try? FileManager.default.removeItem(at: $0) }
                    }.value
                } else {
                    try FileManager.default.removeItem(at: target)
                }
            // As a backup or a preview reads it.
            case "read":
                let target = url(args[0])
                await Task.detached {
                    var error: NSError?
                    NSFileCoordinator().coordinate(readingItemAt: target, error: &error) {
                        _ = try? Data(contentsOf: $0)
                    }
                }.value
            // As with a full disk.
            case "lockDrafts":
                let drafts = DraftStore().directory.path
                if args.first == "1" {
                    try FileManager.default.createDirectory(
                        atPath: drafts, withIntermediateDirectories: true)
                    try FileManager.default.setAttributes(
                        [.posixPermissions: 0o500], ofItemAtPath: drafts)
                } else {
                    // Nothing to unlock if it is not there.
                    try? FileManager.default.setAttributes(
                        [.posixPermissions: 0o700], ofItemAtPath: drafts)
                }
            case "readonly":
                try FileManager.default.setAttributes(
                    [.posixPermissions: Int(args[1]) == 1 ? 0o500 : 0o700],
                    ofItemAtPath: url(args[0]).path)
            case "error": log("error \(host.currentSession?.errorMessage ?? lastError ?? "none")")
            case "quit": host.scriptQuit()
            case "drafts":
                let drafts = DraftStore().all()
                log("drafts \(drafts.map { "\($0.info.name):\(strokeCount($0.data))" }.sorted())")
            // Draw and save until killed.
            case "stress":
                while true {
                    drawStrokes(1, in: try session())
                    try await host.scriptSave()
                    try await session().writeDraft()
                }
            default: throw CocoaError(.featureUnsupported)
            }
        }

        @concurrent nonisolated private static func write(
            _ data: Data, coordinatedTo url: URL, _ kind: String
        ) async throws {
            let options: NSFileCoordinator.WritingOptions =
                kind == "replace" ? .forReplacing : kind == "merge" ? .forMerging : []
            var coordination: NSError?
            var failure: (any Error)?
            NSFileCoordinator().coordinate(
                writingItemAt: url, options: options, error: &coordination
            ) { url in
                do { try data.write(to: url, options: .atomic) } catch { failure = error }
            }
            if let error = coordination ?? failure { throw error }
        }
    }

    struct TestStatusView: View {
        let session: DocumentSession
        @State private var status = ""

        var body: some View {
            Text(status)
                .font(.caption.monospaced())
                .accessibilityIdentifier("status")
                .task(id: "\(session.generation) \(session.contentRevision) \(session.isDirty)") {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard !Testing.isTiming else { return }
                    status = await Testing.describe(session)
                }
        }
    }
#endif
