import Foundation
import ArgumentParser
import JottieModels
import JottieLibrary

/// Chrome starts this small stdio command, never the GUI or recording engine.
struct GoogleMeetHost: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "google-meet-host", abstract: "Browser companion native messaging host.")
    @Argument var origin: String
    func run() throws {
        guard origin.range(of: #"^chrome-extension://[a-p]{32}/?$"#, options: .regularExpression) != nil else {
            throw ValidationError("A browser extension origin is required.")
        }
        guard let data = try NativeMessageFrame.read(from: .standardInput) else { return }
        let response: GoogleMeetBridgeResponse
        do {
            let request = try JSONDecoder().decode(GoogleMeetBridgeRequest.self, from: data)
            response = try GoogleMeetNoticeBridge(root: LibraryStore.defaultRoot).handle(request)
        } catch { response = .init(status: "unavailable") }
        try NativeMessageFrame.write(JSONEncoder().encode(response), to: .standardOutput)
    }
}

enum NativeMessageFrame {
    static let limit = 65_536
    static func read(from file: FileHandle) throws -> Data? {
        func exact(_ count: Int) throws -> Data {
            var data = Data()
            while data.count < count {
                guard let part = try file.read(upToCount: count - data.count), !part.isEmpty else { break }
                data.append(part)
            }
            return data
        }
        let header = try exact(4)
        if header.isEmpty { return nil }
        guard header.count == 4 else { throw JottieError.invalid("Incomplete native message header.") }
        let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        guard (1...limit).contains(length) else { throw JottieError.invalid("Native message too large or empty.") }
        let data = try exact(length)
        guard data.count == length else { throw JottieError.invalid("Incomplete native message.") }
        return data
    }
    static func write(_ data: Data, to file: FileHandle) throws {
        guard data.count <= limit else { throw JottieError.invalid("Native response too large.") }
        var length = UInt32(data.count)
        var frame = withUnsafeBytes(of: &length) { Data($0) }; frame.append(data)
        try file.write(contentsOf: frame)
    }
}
