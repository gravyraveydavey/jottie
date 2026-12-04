import Foundation
import JottieLibrary

/// Index one published ledger snapshot. A summary is specific to both inputs,
/// while any running cleanup preview belongs to its meeting.
struct MeetingWorkStatus {
    private var summaries: [UUID: [String: WorkStatus]] = [:]
    private var cleanups: [UUID: WorkStatus] = [:]

    init(_ jobs: [WorkStatus]) {
        for job in jobs {
            let parts = job.id.split(separator: ":", maxSplits: 2)
            guard parts.count == 3, let meetingID = UUID(uuidString: String(parts[1])) else { continue }
            switch parts[0] {
            case "analysis":
                summaries[meetingID, default: [:]][job.id] = job
            case "cleanup" where job.state == "running":
                if cleanups[meetingID] == nil { cleanups[meetingID] = job }
            default: continue
            }
        }
    }

    func summary(for id: UUID, processingRevision: @autoclosure () -> String, promptRevision: String) -> WorkStatus? {
        // Computing a prepared transcript's revision can hash thousands of assignments.
        guard let jobs = summaries[id] else { return nil }
        return jobs[WorkLedger.analysisJobID(for: id, processingRevision: processingRevision(), promptRevision: promptRevision)]
    }

    func runningCleanup(for id: UUID) -> WorkStatus? { cleanups[id] }
}
