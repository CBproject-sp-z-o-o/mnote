#if os(iOS)
    import MnoteCanvas
    import MnoteEngine
    import SwiftUI

    /// What the gesture tests drive and read (`--harness`): finger drawing, an undo button, a status line
    /// about the saved document, and interruptions some time after the pen went down.
    ///
    ///   --save PATH       keep the saved document there too
    ///   --sheet-after S   present a sheet S seconds after the first pen down
    ///   --shrink-after S  narrow the canvas then
    struct Harness: View {
        let controller: CanvasController
        let document: EngineDocument
        private let arguments = Arguments()

        @State private var status = ""
        @State private var sheet = false
        @State private var narrow = false
        /// The pen was down when the interruption came.
        @State private var midStroke = false
        @State private var lastDown = Date.distantPast
        @Environment(\.scenePhase) private var phase

        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Button("Undo") { _ = document.handle.undo() }
                    Text(status).monospaced().accessibilityIdentifier("status")
                }
                .frame(height: 44)
                CanvasView(controller: controller)
                    .onGeometryChange(for: CGFloat.self, of: \.size.width) { _, _ in if wasDown { midStroke = true } }
                    .padding(.trailing, narrow ? 300 : 0)
                    .accessibilityElement()
                    .accessibilityIdentifier("canvas")
            }
            .sheet(isPresented: $sheet) {
                Button("Close") { sheet = false }.accessibilityIdentifier("close")
            }
            .onChange(of: phase) { if phase != .active, wasDown { midStroke = true } }
            .task {
                while !Task.isCancelled {
                    if controller.isPenDown { lastDown = .now }
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
            .task {
                controller.drawWithTouch = true
                await interrupt()
            }
            .task {
                while !Task.isCancelled {
                    status = (try? await describe()) ?? "no status"
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        }

        private func interrupt() async {
            let sheetAfter = arguments.value("--sheet-after").flatMap(Double.init)
            let shrinkAfter = arguments.value("--shrink-after").flatMap(Double.init)
            guard let delay = sheetAfter ?? shrinkAfter else { return }
            while !controller.isPenDown, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
            try? await Task.sleep(for: .seconds(delay))
            // Said in the status: the test needs to know that the pen was still down.
            midStroke = controller.isPenDown
            if sheetAfter != nil { sheet = true } else { narrow = true }
        }

        /// Down a moment ago: the canvas may have ended the stroke for the interruption already.
        private var wasDown: Bool { Date.now.timeIntervalSince(lastDown) < 0.5 }

        private func describe() async throws -> String {
            let data = try await document.handle.save(fileName: "harness.rnote").data
            if let path = arguments.value("--save") { try data.write(to: URL(filePath: path)) }
            let camera = controller.camera
            return String(
                format: "strokes=%d undo=%@ down=%@ midStroke=%@ zoom=%.2f x=%.0f y=%.0f width=%.0f",
                try strokes(in: data), "\(try document.handle.uiState().canUndo)", "\(controller.isPenDown)",
                "\(midStroke)", camera.zoom, camera.offset.x, camera.offset.y, camera.size.x)
        }

        /// The strokes in a `.rnote`: gzip around JSON.
        private func strokes(in data: Data) throws -> Int {
            let deflate = Data(data.dropFirst(10).dropLast(8)) as NSData
            let json = try JSONSerialization.jsonObject(with: deflate.decompressed(using: .zlib) as Data)
            let snapshot = ((json as? [String: Any])?["data"] as? [String: Any])?["engine_snapshot"] as? [String: Any]
            let components = snapshot?["stroke_components"] as? [[String: Any]] ?? []
            return components.filter { !($0["value"] is NSNull) && $0["value"] != nil }.count
        }
    }
#endif
