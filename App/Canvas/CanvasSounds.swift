// mnote — GPL-3.0-or-later. Pen sounds (port of rnote's audioplayer.rs).
import AVFoundation
import MnoteEngine

@MainActor
final class SoundPlayer {
    private var brush: URL?
    private var markers: [URL] = []
    private var typewriter: [URL] = []
    private var brushPlayer: AVAudioPlayer?
    private var active: [AVAudioPlayer] = []

    init() {
        // Xcode may flatten the Sounds folders, so match on file names anywhere in Resources.
        guard let root = Bundle.main.resourceURL, let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in en where url.pathExtension == "wav" {
            let n = url.lastPathComponent
            if n.hasPrefix("brush") { brush = url } else if n.hasPrefix("marker") { markers.append(url) } else if n.hasPrefix("typewriter") { typewriter.append(url) }
        }
    }

    func handle(_ e: EngineEvent, enabled: Bool) {
        guard enabled else { brushPlayer?.stop(); return }
        switch e {
        case .brushStroke(.began, isMarker: true): play(markers.randomElement())
        case .brushStroke(.began, isMarker: false):
            guard let brush, let p = try? AVAudioPlayer(contentsOf: brush) else { return }
            p.numberOfLoops = -1
            p.play()
            brushPlayer = p
        case .brushStroke(.ended, _): brushPlayer?.stop(); brushPlayer = nil
        case .brushStroke(.moved, _): break
        case .typewriterKey: play(typewriter.randomElement())
        }
    }

    private func play(_ url: URL?) {
        active.removeAll { !$0.isPlaying }
        guard let url, let p = try? AVAudioPlayer(contentsOf: url) else { return }
        p.play()
        active.append(p)
    }
}
