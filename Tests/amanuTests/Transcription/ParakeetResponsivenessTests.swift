import AVFoundation
import FluidAudio
import Foundation
import Testing
@testable import amanu

/// Supply the same generated speech file to both builds. Model loading and
/// warm transcription have different lifetimes in the recorder.
@Test(.enabled(if: ProcessInfo.processInfo.environment["JOTTIE_BENCH_SYNTHETIC_SPEECH"] != nil),
      .freshHome(config: #"{"transcription":{"language":"en"}}"#))
func syntheticParakeetResponsiveness() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["JOTTIE_BENCH_SYNTHETIC_SPEECH"])
    let audio = URL(fileURLWithPath: path)
    let source = try AVAudioFile(forReading: audio)
    let cache = AsrModels.defaultCacheDirectory(for: .v3)
    try #require(AsrModels.modelsExist(at: cache, version: .v3), "Install the local v3 model before timing.")
    let engine = ParakeetEngine(version: .v3)
    let start = DispatchTime.now().uptimeNanoseconds
    try await engine.prepare()
    let prepareMS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    print("JOTTIE_BENCH parakeet_model_prepare [\(prepareMS)]")

    var samples: [Double] = []
    for iteration in 0...3 {
        let start = DispatchTime.now().uptimeNanoseconds
        let transcript = try await engine.transcribe(audio)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        let text = transcript.map(\.text).joined(separator: " ").lowercased()
        #expect(text.contains("meeting") && text.contains("friday"))
        if iteration > 0 { samples.append(elapsed) }
    }
    await engine.release()
    print("JOTTIE_BENCH parakeet_warm_transcription \(samples)")
    print("Synthetic speech duration in seconds: \(Double(source.length) / source.processingFormat.sampleRate)")
}
