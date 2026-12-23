#if DEBUG
    import Foundation
    import MnoteCore
    import MnoteEngine
    import SwiftUI

    /// What a platform shell lets the scripted gate tests do.
    protocol ScriptHost: AnyObject {
        var currentSession: DocumentSession? { get }
        func scriptNew() async throws
        func scriptOpen(_ url: URL) async throws
        func scriptSaveAs(_ url: URL) async throws
        func scriptSave() async throws
        func scriptClose() async throws
        func scriptChoose(_ choice: SaveChoice, copy: URL?) async throws
    }

    /// Scripted tests inside the app process, so that no test takes over mouse or keyboard.
    ///
    /// `-mnoteScript <file>` (path inside the container, or relative to its temporary folder):
    /// one command per line, results are appended to `<file>.out`.
    enum Testing {
        static var argument: String? { UserDefaults.standard.string(forKey: "mnoteScript") }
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
                    let phase: MnotePenPhase =
                        i == 0 ? MnotePenPhase_Down : i == 20 ? MnotePenPhase_Up : MnotePenPhase_Move
                    let x = 40 + Double(i) * 10
                    let wave = sin(Double(i) / 3) * 8
                    return MnotePenSample(
                        time_s: now + Double(i) / 240, x: x, y: y + wave, pressure: 0.5,
                        tilt_x: 0, tilt_y: 0, phase: UInt8(phase.rawValue),
                        tool: UInt8(MnoteTool_Pen.rawValue), modifiers: 0)
                }
                engine.push(samples)
            }
            strokeCounter += count
        }
        private static var strokeCounter = 0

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
            let file = url(argument)
            guard let script = try? String(contentsOf: file, encoding: .utf8) else { return }
            let out = file.appendingPathExtension("out")
            try? Data().write(to: out)
            func log(_ line: String) {
                guard let handle = try? FileHandle(forWritingTo: out) else { return }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data((line + "\n").utf8))
                try? handle.close()
            }
            Task {
                for line in script.split(separator: "\n") {
                    let words = line.split(separator: " ").map(String.init)
                    guard let command = words.first, !command.hasPrefix("#") else { continue }
                    do {
                        try await run(command, Array(words.dropFirst()), host, log)
                        log("ok \(line)")
                    } catch {
                        log("failed \(line): \(error.localizedDescription)")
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
            case "choose":
                try await host.scriptChoose(
                    args[0] == "upgrade" ? .upgradeKeepingBackup : .saveCopy,
                    copy: args.count > 1 ? url(args[1]) : nil)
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
                    status = await Testing.describe(session)
                }
        }
    }
#endif
