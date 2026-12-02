import Foundation
import JottieModels
import JottieLibrary

struct SettingsCheckedRunner: StructuredRunner {
    let runner: any StructuredRunner
    let store: LibraryStore
    let expectedRevision: String
    var expectedContextRevision: String? = nil
    var ledger: WorkLedger? = nil
    var jobID: String? = nil
    func run(prompt: String, schema: Data) async throws -> Data {
        let settings = try await store.settings()
        guard settings.analysisEnabled, settings.analysisRevision == expectedRevision,
              expectedContextRevision == nil || settings.contextRevision == expectedContextRevision else {
            throw JottieError.conflict("analysis_settings_changed")
        }
        if let jobID { try await ledger?.phase(jobID, "provider") }
        try Task.checkCancellation()
        return try await runner.run(prompt: prompt, schema: schema)
    }
}

/// Validated sections survive interruption. A user-requested new run has a new
/// token; an ordinary retry resumes the prior run's completed sections.
struct ValidatedModelCall: Sendable {
    let runner: any StructuredRunner
    var ledger: WorkLedger?
    var jobID: String?
    var runID = ""
    var configuration = ""
    func run<Value: Codable & Sendable>(prompt: String, schema: Data, as type: Value.Type,
                                       validate: @Sendable (Value) throws -> Void) async throws -> Value {
        let key = Codec.hash(runID + configuration + prompt + Codec.hash(schema))
        if let data = try await ledger?.checkpoint(key), let saved = try? Codec.decode(Value.self, from: data),
           (try? validate(saved)) != nil { return saved }
        var feedback = ""
        for attempt in 0...1 {
            try Task.checkCancellation()
            if let jobID { try await ledger?.phase(jobID, "provider") }
            let data = try await runner.run(prompt: prompt + feedback, schema: schema)
            try Task.checkCancellation()
            if let jobID { try await ledger?.phase(jobID, "validating") }
            do {
                let value: Value
                do { value = try Codec.decode(type, from: data) }
                catch { throw JottieError.invalid("response_decode") }
                try validate(value)
                try await ledger?.saveCheckpoint(key, output: Codec.encode(value), owner: runID)
                return value
            } catch let error as JottieError {
                guard case .invalid = error else { throw error }
                PerformanceDiagnostics.shared.measure(.modelValidationFailure) { }
                try await ledger?.recordValidationFailure(ProcessingFailure.classify(error), jobID: jobID)
                guard attempt == 0 else { throw error }
                feedback = "\nThe previous section response failed local validation: \(error.localizedDescription). Return a complete corrected response for this section. Preserve the original constraints and source IDs. If a claim cannot be supported, omit it rather than inventing evidence."
            }
        }
        throw JottieError.invalid("section_validation_failed")
    }
}
