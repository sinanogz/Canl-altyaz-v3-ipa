import SwiftUI
import AVKit
import ReplayKit
import Speech
import Translation
import Network
import NaturalLanguage

@main
struct AltyaziApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var model = Model()
    @State private var config: TranslationSession.Configuration?

    var body: some View {
        ZStack {
            LinearGradient(colors: [.indigo, .black], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    Text("Canlı Altyazı").font(.largeTitle.bold())
                    LayerView(layer: model.layer).aspectRatio(1.6, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                    Text(model.status).font(.footnote).foregroundStyle(.secondary)
                    VStack(spacing: 14) {
                        Toggle("Konuşmayı çevir", systemImage: "waveform", isOn: $model.useSpeech)
                        Toggle("Ekrandaki yazıları çevir", systemImage: "text.viewfinder", isOn: $model.useText)
                        Toggle("Türkçe sesli oku", systemImage: "speaker.wave.2", isOn: $model.useVoice)
                    }.card()
                    VStack(spacing: 12) {
                        Button("1. Hazırla") {
                            SFSpeechRecognizer.requestAuthorization { _ in }
                            if config == nil {
                                config = .init(source: .init(identifier: "en"), target: .init(identifier: "tr"))
                            } else { config?.invalidate() }
                        }
                        Button("2. Yüzen pencereyi aç") { model.openWindow() }
                        HStack {
                            Text("3. Yayını başlat")
                            Spacer()
                            BroadcastButton().frame(width: 60, height: 60).background(.white.opacity(0.15), in: Circle())
                        }
                    }.buttonStyle(.borderedProminent).controlSize(.large).card()
                }.padding()
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { model.start() }
        .translationTask(config) { session in
            do {
                try await session.prepareTranslation()
                model.status = "Dil hazır"
            } catch { model.status = "Dil indirilemedi: \(error.localizedDescription)" }
        }
    }
}

extension View {
    func card() -> some View { padding().background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20)) }
}

struct BroadcastButton: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let view = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 70, height: 70))
        view.preferredExtension = (Bundle.main.bundleIdentifier ?? "") + ".yayin"
        view.showsMicrophoneButton = false
        return view
    }
    func updateUIView(_ view: RPSystemBroadcastPickerView, context: Context) {}
}

struct LayerView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    final class Host: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            layer.sublayers?.first?.frame = bounds
        }
    }
    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.layer.addSublayer(layer)
        return view
    }
    func updateUIView(_ view: Host, context: Context) {}
}

@MainActor
final class Model: NSObject, ObservableObject, AVPictureInPictureSampleBufferPlaybackDelegate {
    @Published var status = "Sırayla 1, 2, 3"
    @Published var useSpeech = true
    @Published var useText = true
    @Published var useVoice = false
    private let voice = AVSpeechSynthesizer()
    private var screenEnglish = ""
    private var screenDone = ""
    private var screenTurkish = ""
    private var spoken = ""
    private var pitches: [Double] = []
    private var words: [String] = []
    private var done = 0
    private var quiet = 0
    private var queue: [String] = []
    let layer = AVSampleBufferDisplayLayer()
    private var pip: AVPictureInPictureController?
    private var listener: NWListener?
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let session = TranslationSession(installedSource: .init(identifier: "en"), target: .init(identifier: "tr"))
    private var subtitle = "Altyazı burada görünecek"
    private var english = ""
    private var translated = ""
    private var translating = false
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: .mixWithOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        pip = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: self))
        listener = try? NWListener(using: .udp, on: 50555)
        listener?.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .main)
            MainActor.assumeIsolated { self?.receive(connection) }
        }
        listener?.start(queue: .main)
        Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func openWindow() { pip?.startPictureInPicture() }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                if let data, let kind = data.first {
                    if kind == 0 { self?.feed(Data(data.dropFirst())) }
                    else { self?.read(String(decoding: data.dropFirst(), as: UTF8.self)) }
                }
                if error == nil { self?.receive(connection) }
            }
        }
    }

    private func read(_ text: String) {
        screenEnglish = text.split(separator: "\n").map(String.init).filter {
            $0.split(separator: " ").count > 1 && NLLanguageRecognizer.dominantLanguage(for: $0) == .english
        }.prefix(4).joined(separator: "\n")
        if screenEnglish.isEmpty { screenTurkish = ""; screenDone = "" }
    }

    private func feed(_ data: Data) {
        // Kendi Türkçe sesimizi tekrar dinlememek için
        guard useSpeech, !voice.isSpeaking else { return }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
        let frames = AVAudioFrameCount(data.count / 2)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        data.withUnsafeBytes { _ = memcpy(buffer.int16ChannelData![0], $0.baseAddress!, data.count) }
        if let hz = pitch(buffer) { pitches = Array((pitches + [hz]).suffix(30)) }
        if request == nil { listen() }
        request?.append(buffer)
    }

    // Sesin temel frekansı (otokorelasyon)
    private func pitch(_ buffer: AVAudioPCMBuffer) -> Double? {
        let n = min(Int(buffer.frameLength), 1024)
        guard n >= 800, let data = buffer.int16ChannelData?[0] else { return nil }
        let x = (0..<n).map { Double(data[$0]) }
        let energy = x.reduce(0) { $0 + $1 * $1 } / Double(n)
        guard energy > 250_000 else { return nil }
        let scores = (53...228).map { lag -> (lag: Int, value: Double) in
            var sum = 0.0
            for i in 0..<(n - lag) { sum += x[i] * x[i + lag] }
            return (lag, sum / Double(n - lag) / energy)
        }
        let best = scores.map(\.value).max() ?? 0
        guard best > 0.5, let first = scores.first(where: { $0.value > best * 0.9 }) else { return nil }
        return 16000 / Double(first.lag)
    }

    // Yüklü en kaliteli Türkçe sesi seç
    private func choose(_ speech: AVSpeechUtterance) {
        let sorted = pitches.sorted()
        let male = !sorted.isEmpty && sorted[sorted.count / 2] < 165
        let wanted: AVSpeechSynthesisVoiceGender = male ? .male : .female
        let all = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == "tr-TR" }
            .sorted { $0.quality.rawValue > $1.quality.rawValue }
        let match = all.first { $0.gender == wanted }
        speech.voice = match ?? all.first
        if male && match == nil { speech.pitchMultiplier = 0.75 }
        pitches = []
    }

    private func listen() {
        let new = SFSpeechAudioBufferRecognitionRequest()
        new.requiresOnDeviceRecognition = true
        new.addsPunctuation = true
        request = new
        words = []
        done = 0
        quiet = 0
        task = recognizer?.recognitionTask(with: new) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.request === new else { return }
                if let result {
                    let heard = result.bestTranscription.formattedString.split(separator: " ").map(String.init)
                    if heard.count < self.done { self.done = 0 }
                    if heard != self.words { self.words = heard; self.quiet = 0 }
                }
                if error != nil || result?.isFinal == true {
                    self.commit(self.words.count)
                    self.request = nil
                }
                if let error { self.status = error.localizedDescription }
            }
        }
    }

    // Kelimeler bir kez, parça tamamlanınca gönderilir
    private func commit(_ end: Int) {
        guard end > done, end <= words.count else { return }
        queue.append(words[done..<end].joined(separator: " "))
        done = end
    }

    private func tick() {
        draw()
        quiet += 1
        if words.count > done {
            let ended = words.last?.last.map { ".?!".contains($0) } ?? false
            if quiet >= 2 || (ended && quiet >= 1) { commit(words.count) }
            else if words.count - done >= 14 { commit(words.count - 2) }
        }
        if english == translated && !queue.isEmpty {
            english = queue.joined(separator: " ")
            queue = []
        }
        let text = english
        let screen = useText ? screenEnglish : ""
        if !useText { screenTurkish = ""; screenDone = "" }
        // Cümle durulunca oku
        if useVoice, !translating, text == translated, !text.isEmpty, subtitle != spoken, !voice.isSpeaking {
            spoken = subtitle
            let speech = AVSpeechUtterance(string: subtitle)
            choose(speech)
            speech.rate = 0.52
            voice.speak(speech)
            request?.endAudio()
            request = nil
        }
        guard !translating, (!text.isEmpty && text != translated) || (!screen.isEmpty && screen != screenDone) else { return }
        translating = true
        Task {
            do {
                if !text.isEmpty && text != translated {
                    subtitle = try await session.translate(text).targetText
                    translated = text
                }
                if !screen.isEmpty && screen != screenDone {
                    screenTurkish = try await session.translate(screen).targetText
                    screenDone = screen
                }
            } catch { status = "Çeviri hatası: \(error.localizedDescription)" }
            translating = false
        }
    }

    private func draw() {
        let size = CGSize(width: 640, height: 400)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            (subtitle as NSString).draw(in: CGRect(x: 16, y: 20, width: 608, height: 160), withAttributes: [
                .font: UIFont.boldSystemFont(ofSize: 34), .foregroundColor: UIColor.white, .paragraphStyle: style])
            (screenTurkish as NSString).draw(in: CGRect(x: 16, y: 200, width: 608, height: 190), withAttributes: [
                .font: UIFont.systemFont(ofSize: 26), .foregroundColor: UIColor.systemYellow, .paragraphStyle: style])
        }
        var pixels: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(nil, 640, 400, kCVPixelFormatType_32BGRA, options, &pixels)
        guard let pixels, let cg = image.cgImage else { return }
        CIContext().render(CIImage(cgImage: cg), to: pixels)
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &description)
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels,
            formatDescription: description!, sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if layer.sampleBufferRenderer.status == .failed { layer.sampleBufferRenderer.flush() }
        layer.sampleBufferRenderer.enqueue(sample)
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {}
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { false }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval interval: CMTime, completion: @escaping () -> Void) { completion() }
}
