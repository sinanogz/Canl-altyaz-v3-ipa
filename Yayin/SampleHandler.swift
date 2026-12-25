import ReplayKit
import AVFoundation
import Network
import Vision

class SampleHandler: RPBroadcastSampleHandler {
    let link = NWConnection(host: "127.0.0.1", port: 50555, using: .udp)
    let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    var converter: AVAudioConverter?
    var lastScan = Date.distantPast

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        link.start(queue: .global())
    }

    override func broadcastFinished() { link.cancel() }

    func scan(_ sample: CMSampleBuffer) {
        guard Date().timeIntervalSince(lastScan) > 2, let image = CMSampleBufferGetImageBuffer(sample) else { return }
        lastScan = Date()
        let raw = (CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber)?.uint32Value
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.recognitionLanguages = ["en-US"]
        let orientation = CGImagePropertyOrientation(rawValue: raw ?? 1) ?? .up
        try? VNImageRequestHandler(cvPixelBuffer: image, orientation: orientation).perform([request])
        let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        link.send(content: Data([1]) + Data(String(text.prefix(1500)).utf8), completion: .idempotent)
    }

    override func processSampleBuffer(_ sample: CMSampleBuffer, with type: RPSampleBufferType) {
        if type == .video { scan(sample); return }
        guard type == .audioApp, let description = CMSampleBufferGetFormatDescription(sample) else { return }
        let input = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))
        guard let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: frames) else { return }
        source.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames),
                into: source.mutableAudioBufferList) == noErr else { return }
        if converter?.inputFormat != input { converter = AVAudioConverter(from: input, to: output) }
        let size = AVAudioFrameCount(Double(frames) * 16000 / input.sampleRate) + 32
        guard let target = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: size) else { return }
        var given = false
        converter?.convert(to: target, error: nil) { _, status in
            status.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : source
        }
        guard let samples = target.int16ChannelData else { return }
        let data = Data(bytes: samples[0], count: Int(target.frameLength) * 2)
        for start in stride(from: 0, to: data.count, by: 4000) {
            link.send(content: Data([0]) + data.subdata(in: start..<min(start + 4000, data.count)), completion: .idempotent)
        }
    }
}
