import Foundation

/// Controlled categories can be retained/exported without retaining model responses.
public enum ProcessingFailure: String, Codable, Sendable {
    case validation = "validation_failed", inputsChanged = "inputs_changed", provider = "provider_unavailable", cancelled
    case decode = "response_decode", section = "section_validation_failed"
    case identityScope = "identity_target_scope", identityConfidence = "identity_confidence_or_name"
    case identityBasis = "identity_basis", identityEvidence = "identity_evidence", identityLimit = "identity_output_limit"
    case identityChunk = "identity_chunk_limit"
    case cleanupScope = "cleanup_target_scope", cleanupTarget = "cleanup_unknown_target", cleanupKind = "cleanup_operation_kind"
    case cleanupDuplicate = "cleanup_duplicate_not_eligible", cleanupEmpty = "cleanup_empty_wording"
    case cleanupReference = "cleanup_wording_has_duplicate_reference", cleanupEvidence = "cleanup_evidence_absent"
    case cleanupUnknownEvidence = "cleanup_unknown_evidence", cleanupAggressive = "cleanup_wording_too_aggressive"
    case cleanupNegation = "cleanup_removed_negation", cleanupNumber = "cleanup_changed_number"
    case summaryEvidence = "summary_evidence", summaryFinding = "summary_finding", summaryStructure = "summary_structure"
    case transcriptEditScope = "transcript_edit_scope", transcriptEditSpeaker = "transcript_edit_protected_speaker", transcriptEditWording = "transcript_edit_wording"
    case settingsChanged = "analysis_settings_changed", preparationChanged = "preparation_inputs_changed"
    case checkpointSize = "checkpoint_size_limit"
    public static func classify(_ error: Error) -> ProcessingFailure {
        if error is CancellationError { return .cancelled }
        switch error {
        case JottieError.invalid(let message):
            if let code = Self(rawValue: message) { return code }
            if message == "Analysis cites text absent from the transcript." { return .summaryEvidence }
            if message == "Unsupported finding status or missing evidence." { return .summaryFinding }
            if message == "Incomplete analysis." { return .summaryStructure }
            return .validation
        case JottieError.conflict(let message): return Self(rawValue: message) ?? .inputsChanged
        default: return .provider
        }
    }
    public var message: String {
        switch self {
        case .cleanupEmpty, .cleanupReference, .cleanupKind:
            "The wording proposal contained a contradictory edit. The original transcript is retained."
        case .cleanupDuplicate:
            "A duplicate removal could not be verified against nearby retained speech. The original is retained."
        case .cleanupAggressive, .cleanupNegation, .cleanupNumber:
            "The wording proposal would remove important wording or change a number. The original is retained; try fewer changes."
        case .inputsChanged, .preparationChanged:
            "The transcript or speaker inputs changed during processing. Retry using the current version."
        case .settingsChanged:
            "Analysis settings changed during processing. No further AI request was made under the previous settings."
        case .identityScope, .identityConfidence, .identityBasis, .identityEvidence, .identityLimit, .identityChunk:
            "Some speaker suggestions could not be validated. Unsupported identities remain unknown."
        case .summaryEvidence:
            "The summary cited a passage that was unavailable to that section. Retry Meeting analysis."
        case .summaryFinding, .summaryStructure:
            "The AI summary had missing evidence or unsupported fields. Retry Meeting analysis."
        case .transcriptEditScope, .transcriptEditSpeaker, .transcriptEditWording:
            "The transcript edit could not be verified against the source passages."
        case .cancelled: "Processing was cancelled. The previous result is retained."
        default: "The AI result could not be validated. The previous result is retained."
        }
    }
}
