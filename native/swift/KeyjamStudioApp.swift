// KeyjamStudioApp.swift
// Native SwiftUI port of Keyjam (LetterOrchestra). Targets iOS 16+ and macOS 13+.
// Licensed under the MIT License. See ../../LICENSE.
//
// Letters a-z play pentatonic synth notes, digits 0-9 trigger drum hits,
// "!" is a crash, "?" a blip, "." a click. Text is a multi-line sequencer:
// each line is a track, each character is one eighth-note step.
//
// Studio name: the title shown in the header, the window title, and the VoiceOver
// heading all follow the user's studio name, stored in UserDefaults under "studio_name".

import SwiftUI
import AVFoundation

// MARK: - Studio name

enum StudioName {
    static let key = "studio_name"
    static let defaultName = "Keyclack Studio"
    static let maxLength = 40

    /// Trims whitespace, caps length, and falls back to the default when blank.
    static func normalized(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultName : String(trimmed.prefix(maxLength))
    }
}

// MARK: - Theme (FL Studio inspired dark palette)

enum Theme {
    static let charcoal = Color(red: 0.12, green: 0.12, blue: 0.14)
    static let panel    = Color(red: 0.17, green: 0.17, blue: 0.20)
    static let padOff   = Color(red: 0.24, green: 0.24, blue: 0.28)
    static let neonGreen = Color(red: 0.22, green: 1.0, blue: 0.08)
    static let neonOrange = Color(red: 1.0, green: 0.62, blue: 0.11)
    static let neonCyan = Color(red: 0.0, green: 0.90, blue: 1.0)
    static let text     = Color(red: 0.95, green: 0.95, blue: 0.97)
}

// MARK: - Music theory and sound mapping

enum Keymap {
    static let penta = [0, 2, 4, 7, 9]

    /// Same mapping as the web app: a-z spread across pentatonic steps, starting at MIDI 48.
    static func letterFrequency(_ ch: Character) -> Double? {
        guard let a = ch.lowercased().unicodeScalars.first?.value, a >= 97, a <= 122 else { return nil }
        let i = Int(a) - 97
        let step = Int((Double(i) * 14.0 / 25.0).rounded())
        let midi = 48 + (step / 5) * 12 + penta[step % 5]
        return 440.0 * pow(2.0, Double(midi - 69) / 12.0)
    }

    static func isVowel(_ ch: Character) -> Bool { "aeiou".contains(ch.lowercased()) }
}

enum Drum: CaseIterable, Hashable {
    case kick, snare, hat, openHat, clap, tomHigh, tomLow

    var label: String {
        switch self {
        case .kick: return "Kick"
        case .snare: return "Snare"
        case .hat: return "Hi-hat"
        case .openHat: return "Open hi-hat"
        case .clap: return "Claps"
        case .tomHigh: return "High tom"
        case .tomLow: return "Low tom"
        }
    }
}

/// Digit to drum hits, mirroring the web app's DRUMS table.
func drumsFor(digit: Character) -> [Drum] {
    switch digit {
    case "0": return [.kick, .openHat]
    case "1": return [.kick]
    case "2": return [.snare]
    case "3": return [.hat]
    case "4": return [.openHat]
    case "5": return [.tomHigh]
    case "6": return [.tomLow]
    case "7": return [.kick, .snare]
    case "8": return [.kick, .hat]
    case "9": return [.snare, .openHat]
    default: return []
    }
}

// MARK: - Procedural audio engine (AVAudioEngine + PCM buffers, no assets)

final class SynthEngine {
    static let shared = SynthEngine()

    private let engine = AVAudioEngine()
    private let format: AVAudioFormat
    private var players: [AVAudioPlayerNode] = []
    private var nextPlayer = 0
    private var cache: [String: AVAudioPCMBuffer] = [:]
    private var noiseCache: [Int: [Float]] = [:]
    private(set) var isRunning = false

    private init() {
        format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let mixer = engine.mainMixerNode
        for _ in 0..<16 {
            let p = AVAudioPlayerNode()
            engine.attach(p)
            engine.connect(p, to: mixer, format: format)
            players.append(p)
        }
    }

    func start() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        if !engine.isRunning {
            do { try engine.start(); isRunning = true } catch { isRunning = false }
        }
        players.forEach { if !$0.isPlaying { $0.play() } }
    }

    // Wave generators

    private func buffer(frames: Int, _ sample: (Double) -> Float) -> AVAudioPCMBuffer {
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buf.frameLength = AVAudioFrameCount(frames)
        let data = buf.floatChannelData![0]
        let sr = format.sampleRate
        for i in 0..<frames { data[i] = sample(Double(i) / sr) }
        return buf
    }

    /// Pitched voice: a sine blend with a fast attack and exponential decay.
    private func tone(freq: Double, duration: Double, vowel: Bool) -> AVAudioPCMBuffer {
        let key = "n:\(freq.rounded()):\(vowel):\(duration)"
        if let c = cache[key] { return c }
        let frames = Int(format.sampleRate * duration)
        let b = buffer(frames: frames) { t in
            let env = Float(exp(-t * (vowel ? 2.5 : 4.5))) * min(1, Float(t) * 200)
            let s1 = sin(2 * .pi * freq * t)
            let s2 = 0.35 * sin(2 * .pi * freq * 2 * t)
            return Float(s1 + Double(s2)) * env * 0.35
        }
        cache[key] = b
        return b
    }

    /// Kick: sine with a pitch drop from 150 Hz to 40 Hz.
    private func kickBuffer() -> AVAudioPCMBuffer {
        if let c = cache["kick"] { return c }
        let b = buffer(frames: Int(format.sampleRate * 0.35)) { t in
            let phase = 2 * .pi * (40 * t + 110 * (1 - exp(-t * 14)) / 14)
            return Float(sin(phase)) * Float(exp(-t * 9)) * 0.9
        }
        cache["kick"] = b
        return b
    }

    private func noiseSamples(frames: Int) -> [Float] {
        if let n = noiseCache[frames] { return n }
        var out = [Float](repeating: 0, count: frames)
        for i in 0..<frames { out[i] = Float.random(in: -1...1) }
        noiseCache[frames] = out
        return out
    }

    /// Snare: high-passed noise burst mixed with a short triangle body near 190 Hz.
    private func snareBuffer() -> AVAudioPCMBuffer {
        if let c = cache["snare"] { return c }
        let frames = Int(format.sampleRate * 0.18)
        let noise = noiseSamples(frames: frames)
        var prev: Float = 0
        let b = buffer(frames: frames) { t in
            let idx = Int(t * self.format.sampleRate)
            let n = noise[min(idx, frames - 1)]
            let hp = n - prev; prev = n
            let body = Float(sin(2 * .pi * 190 * t))
            return (hp * 0.5 + body * 0.3) * Float(exp(-t * 22)) * 0.6
        }
        cache["snare"] = b
        return b
    }

    /// Hi-hat: bright high-passed noise, very short; open hat decays longer.
    private func hatBuffer(open: Bool) -> AVAudioPCMBuffer {
        let key = open ? "openhat" : "hat"
        if let c = cache[key] { return c }
        let dur = open ? 0.25 : 0.05
        let frames = Int(format.sampleRate * dur)
        let noise = noiseSamples(frames: frames)
        var prev: Float = 0
        let b = buffer(frames: frames) { t in
            let idx = Int(t * self.format.sampleRate)
            let n = noise[min(idx, frames - 1)]
            let hp = n - prev; prev = n
            return hp * Float(exp(-t * (open ? 10 : 80))) * 0.35
        }
        cache[key] = b
        return b
    }

    /// Clap: three rapid noise bursts followed by a decaying tail.
    private func clapBuffer() -> AVAudioPCMBuffer {
        if let c = cache["clap"] { return c }
        let frames = Int(format.sampleRate * 0.2)
        let noise = noiseSamples(frames: frames)
        let b = buffer(frames: frames) { t in
            let burst = (t < 0.03 || (t > 0.035 && t < 0.065) || (t > 0.07 && t < 0.1)) ? 1.0 : 0.0
            let idx = min(Int(t * self.format.sampleRate), frames - 1)
            return noise[idx] * Float(burst * 0.5 + exp(-t * 18) * 0.4) * 0.4
        }
        cache["clap"] = b
        return b
    }

    /// Tom: sine with pitch drop from f to 0.6f.
    private func tomBuffer(f: Double) -> AVAudioPCMBuffer {
        let key = "tom:\(f)"
        if let c = cache[key] { return c }
        let b = buffer(frames: Int(format.sampleRate * 0.3)) { t in
            let freq = f * (1 - 0.4 * min(1, t / 0.2))
            return Float(sin(2 * .pi * freq * t) * exp(-t * 12)) * 0.6
        }
        cache[key] = b
        return b
    }

    /// Crash ("!") and blip ("?") and click (".") from the web app.
    private func crashBuffer() -> AVAudioPCMBuffer {
        if let c = cache["crash"] { return c }
        let frames = Int(format.sampleRate * 1.2)
        let noise = noiseSamples(frames: frames)
        let b = buffer(frames: frames) { t in
            noise[min(Int(t * self.format.sampleRate), frames - 1)] * Float(exp(-t * 3.5)) * 0.3
        }
        cache["crash"] = b
        return b
    }

    private func blipBuffer() -> AVAudioPCMBuffer {
        if let c = cache["blip"] { return c }
        let b = buffer(frames: Int(format.sampleRate * 0.25)) { t in
            let f = 400 + (1600 - 400) * min(1, t / 0.18)
            return Float(t < 0.25 ? (sin(2 * .pi * f * t) > 0 ? 1 : -1) : 0) * Float(exp(-t * 12)) * 0.1
        }
        cache["blip"] = b
        return b
    }

    // Playback

    private func schedule(_ buf: AVAudioPCMBuffer) {
        start()
        let p = players[nextPlayer]
        nextPlayer = (nextPlayer + 1) % players.count
        p.scheduleBuffer(buf, at: nil, options: [], completionHandler: nil)
    }

    func playDrum(_ d: Drum) {
        switch d {
        case .kick: schedule(kickBuffer())
        case .snare: schedule(snareBuffer())
        case .hat: schedule(hatBuffer(open: false))
        case .openHat: schedule(hatBuffer(open: true))
        case .clap: schedule(clapBuffer())
        case .tomHigh: schedule(tomBuffer(f: 220))
        case .tomLow: schedule(tomBuffer(f: 140))
        }
    }

    func playCharacter(_ ch: Character) {
        if let f = Keymap.letterFrequency(ch) {
            schedule(tone(freq: f, duration: 0.5, vowel: Keymap.isVowel(ch)))
        } else if let d = ch.wholeNumberValue, (0...9).contains(d) {
            drumsFor(digit: ch).forEach { playDrum($0) }
        } else if ch == "!" {
            schedule(crashBuffer())
        } else if ch == "?" {
            schedule(blipBuffer())
        } else if ch == "." {
            schedule(hatBuffer(open: false))
        }
    }
}

// MARK: - 16-step drum sequencer

final class Sequencer: ObservableObject {
    static let rows: [Drum] = [.kick, .snare, .hat, .clap]
    static let steps = 16

    @Published var grid: [[Bool]] = Array(repeating: Array(repeating: false, count: 16), count: 4)
    @Published var bpm: Double = 120
    @Published var isPlaying = false
    @Published var currentStep = -1

    private var timer: Timer?

    func toggle(row: Int, step: Int) { grid[row][step].toggle() }

    func start() {
        guard !isPlaying else { return }
        SynthEngine.shared.start()
        isPlaying = true
        currentStep = -1
        scheduleTimer()
    }

    func stop() {
        isPlaying = false
        timer?.invalidate(); timer = nil
        currentStep = -1
    }

    func toggle() { isPlaying ? stop() : start() }

    private func scheduleTimer() {
        timer?.invalidate()
        let interval = 60.0 / bpm / 4.0 // sixteenth notes
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    func setBPM(_ value: Double) {
        bpm = min(200, max(60, value.rounded()))
        if isPlaying { scheduleTimer() }
    }

    private func tick() {
        let next = (currentStep + 1) % Sequencer.steps
        currentStep = next
        for (row, drum) in Sequencer.rows.enumerated() where grid[row][next] {
            SynthEngine.shared.playDrum(drum)
        }
    }
}

// MARK: - Pinned phrases

final class PhraseStore: ObservableObject {
    private let key = "keyjam.pins.v1"
    @Published var pins: [String]

    init() {
        let saved = UserDefaults.standard.stringArray(forKey: "keyjam.pins.v1")
        pins = saved ?? ["hello world!", "boots and cats 1234", "la la la. la la la?", "bonk 1 bonk 2 bonk 3!"]
    }

    func togglePin(_ phrase: String) {
        if let i = pins.firstIndex(of: phrase) { pins.remove(at: i) } else { pins.append(phrase) }
        UserDefaults.standard.set(pins, forKey: key)
    }

    func isPinned(_ phrase: String) -> Bool { pins.contains(phrase) }
}

// MARK: - Views

struct PadButton: View {
    let title: String
    let color: Color
    let active: Bool
    let hint: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(.body, design: .monospaced).weight(.bold))
                .frame(minWidth: 44, minHeight: 44)
                .padding(6)
                .foregroundColor(active ? Theme.charcoal : Theme.text)
                .background(RoundedRectangle(cornerRadius: 6).fill(active ? color : Theme.padOff))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(color, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(hint)
        .accessibilityAddTraits(.isButton)
    }
}

struct StepGridView: View {
    @ObservedObject var seq: Sequencer

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Sequencer.rows.enumerated()), id: \.offset) { row, drum in
                HStack(spacing: 4) {
                    Text(drum.label)
                        .font(.caption.weight(.semibold))
                        .frame(width: 84, alignment: .leading)
                        .foregroundColor(Theme.text)
                    ForEach(0..<Sequencer.steps, id: \.self) { step in
                        let on = seq.grid[row][step]
                        let isNow = seq.currentStep == step
                        Button { seq.toggle(row: row, step: step) } label: {
                            Rectangle()
                                .fill(on ? Theme.neonGreen : (isNow ? Theme.padOff.opacity(0.6) : Theme.padOff))
                                .frame(width: 20, height: 26)
                                .cornerRadius(3)
                                .overlay(RoundedRectangle(cornerRadius: 3).stroke(isNow ? Theme.neonCyan : .clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(drum.label), step \(step + 1)")
                        .accessibilityValue(on ? "on" : "off")
                        .accessibilityHint("Double tap to toggle this step")
                        .accessibilityAddTraits(.isButton)
                    }
                }
            }
        }
    }
}

/// Settings sheet where the user renames the studio. Stored in UserDefaults via @AppStorage.
struct StudioSettingsView: View {
    @AppStorage(StudioName.key) var studioName: String = StudioName.defaultName
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Studio name", text: $studioName)
                        .accessibilityLabel("Studio name")
                        .accessibilityHint("Changes the heading and window title. Leave blank to use \(StudioName.defaultName).")
                    Button("Reset to \(StudioName.defaultName)") {
                        studioName = StudioName.defaultName
                    }
                    .accessibilityHint("Restores the default studio name")
                } footer: {
                    Text("Your studio name appears in the header and is announced by VoiceOver as the heading.")
                }
            }
            .navigationTitle("Studio settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var seq = Sequencer()
    @StateObject private var phrases = PhraseStore()
    @AppStorage(StudioName.key) var studioName: String = StudioName.defaultName
    @State private var showSettings = false
    @State private var text = ""
    @State private var lastValue = ""
    @State private var volume: Double = 0.5
    @State private var lastPlayed = ""

    private var displayName: String { StudioName.normalized(studioName) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    textSection
                    transportSection
                    StepGridView(seq: seq)
                        .padding()
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.panel))
                    pinsSection
                    padGrid
                }
                .padding()
            }
            .background(Theme.charcoal.ignoresSafeArea())
            .foregroundColor(Theme.text)
            .navigationTitle(displayName)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("Studio settings", systemImage: "gearshape")
                    }
                    .accessibilityLabel("Studio settings")
                    .accessibilityHint("Change the studio name")
                }
            }
            .sheet(isPresented: $showSettings) {
                StudioSettingsView()
            }
        }
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack {
            Text(displayName)
                .font(.title2.weight(.heavy))
                .foregroundColor(Theme.neonGreen)
                .accessibilityLabel(displayName)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Text("Letters: notes  |  Digits: drums").font(.caption).foregroundColor(Theme.neonCyan)
        }
    }

    private var textSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Type to play. Each line is a track, each character is one eighth-note step.")
                .font(.caption)
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 90)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.panel))
                .accessibilityLabel("Beat text")
                .accessibilityHint("Each letter plays a note, each digit a drum hit")
                .onChange(of: text) { new in
                    let added = new.count > lastValue.count ? String(new.suffix(new.count - lastValue.count)) : ""
                    lastValue = new
                    if let last = added.last { SynthEngine.shared.playCharacter(last) }
                }
        }
    }

    private var transportSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(seq.isPlaying ? "Stop" : "Play") { seq.toggle() }
                    .buttonStyle(.borderedProminent)
                    .tint(seq.isPlaying ? Theme.neonOrange : Theme.neonGreen)
                    .accessibilityHint("Starts or stops the 16-step sequencer.")
                Spacer()
                Button("Play phrase") { playPhrase(text) }
                    .keyboardShortcut("p", modifiers: [.command])
                    .accessibilityHint("Plays the text in the editor as a loop. Shortcut: Command P")
            }
            HStack {
                Text("BPM \(Int(seq.bpm))").frame(width: 90, alignment: .leading)
                Slider(value: Binding(get: { seq.bpm }, set: { seq.setBPM($0) }), in: 60...200, step: 1)
                    .tint(Theme.neonCyan)
                    .accessibilityLabel("Tempo")
                    .accessibilityValue("\(Int(seq.bpm)) beats per minute")
                    .accessibilityHint("Swipe up or down to change tempo")
                    .accessibilityAdjustableAction { dir in
                        seq.setBPM(seq.bpm + (dir == .increment ? 1 : -1))
                    }
            }
            HStack {
                Text("Volume \(Int(volume * 100))%").frame(width: 90, alignment: .leading)
                Slider(value: $volume, in: 0...1)
                    .tint(Theme.neonOrange)
                    .accessibilityLabel("Volume")
                    .accessibilityValue("\(Int(volume * 100)) percent")
                    .accessibilityAdjustableAction { dir in
                        volume = min(1, max(0, volume + (dir == .increment ? 0.05 : -0.05)))
                    }
            }
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.panel))
    }

    private var pinsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pinned phrases")
                .font(.headline)
                .foregroundColor(Theme.neonOrange)
                .accessibilityAddTraits(.isHeader)
            ForEach(phrases.pins, id: \.self) { pin in
                HStack {
                    Button(pin) { text = pin; playPhrase(pin) }
                        .accessibilityLabel("Play pinned phrase \(pin)")
                        .accessibilityHint("Types and plays this phrase")
                        .accessibilityAddTraits(.isButton)
                    Spacer()
                    Button(phrases.isPinned(pin) ? "Unpin" : "Pin") { phrases.togglePin(pin) }
                        .accessibilityHint("Removes or keeps this phrase in your pinned list")
                }
            }
            if phrases.pins.isEmpty { Text("No pinned phrases yet.").font(.caption) }
            Button("Pin current text") { phrases.togglePin(text) }
                .disabled(text.isEmpty)
                .accessibilityHint("Adds the text in the editor to pinned phrases")
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.panel))
    }

    private var padGrid: some View {
        let letters = ["a", "e", "i", "o", "u", "k", "m", "s"]
        let digits = (0...9).map { String($0) }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Sound pads")
                .font(.headline)
                .foregroundColor(Theme.neonCyan)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64))], spacing: 8) {
                ForEach(letters, id: \.self) { l in
                    PadButton(title: l.uppercased(), color: Theme.neonGreen, active: lastPlayed == l,
                              hint: "Plays a pentatonic note") {
                        lastPlayed = l; SynthEngine.shared.playCharacter(Character(l))
                    }
                }
                ForEach(digits, id: \.self) { d in
                    PadButton(title: d, color: Theme.neonOrange, active: lastPlayed == d,
                              hint: "Triggers a drum hit") {
                        lastPlayed = d; SynthEngine.shared.playCharacter(Character(d))
                    }
                    .keyboardShortcut(KeyEquivalent(Character(d)), modifiers: [])
                }
            }
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.panel))
    }

    /// One character per eighth-note step, matching the web app track timing.
    private func playPhrase(_ phrase: String) {
        SynthEngine.shared.start()
        let stepSeconds = 60.0 / seq.bpm / 2
        for (i, ch) in phrase.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + stepSeconds * Double(i)) {
                SynthEngine.shared.playCharacter(ch)
            }
        }
    }
}

// MARK: - App entry

@main
struct KeyjamStudioApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
