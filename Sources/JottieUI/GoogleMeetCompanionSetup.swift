import AppKit
import JottieModels
import JottieLibrary

enum GoogleMeetCompanionSetup {
    enum Browser: String, CaseIterable, Identifiable {
        case brave = "Brave"
        case chrome = "Chrome"
        case edge = "Edge"

        var id: Self { self }
        var bundleIdentifier: String {
            switch self {
            case .brave: "com.brave.Browser"
            case .chrome: "com.google.Chrome"
            case .edge: "com.microsoft.edgemac"
            }
        }
        var extensionsURL: URL { URL(string: "\(rawValue.lowercased())://extensions/")! }
        var supportDirectory: String {
            switch self {
            case .brave: "BraveSoftware/Brave-Browser"
            case .chrome: "Google/Chrome"
            case .edge: "Microsoft Edge"
            }
        }
    }

    /// Invoked by the user's setup button. Does not load an extension, enable
    /// announcements, access Google, or launch a meeting.
    static func prepare(for browser: Browser, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                        executable: URL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath(),
                        resources: URL? = Bundle.module.url(forResource: "GoogleMeetCompanion", withExtension: nil)) throws -> URL {
        guard let resources else { throw JottieError.unavailable("The browser companion is missing from this build.") }
        let root = home.appendingPathComponent("Library/Application Support/Jottie")
        let destination = root.appendingPathComponent("GoogleMeetCompanion")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        // Updating files in place preserves Chrome's unpacked-extension identity.
        for file in try FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil) {
            try Data(contentsOf: file).write(to: destination.appendingPathComponent(file.lastPathComponent), options: .atomic)
        }
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: resources.appendingPathComponent("manifest.json"))) as? [String: Any]
        guard let key = manifest?["key"] as? String, let data = Data(base64Encoded: key) else {
            throw JottieError.invalid("The browser companion has no extension identity.")
        }
        let extensionID = Codec.hash(data).prefix(32).map { String(UnicodeScalar(97 + Int(String($0), radix: 16)!)!) }.joined()
        let launcher = root.appendingPathComponent("google-meet-host")
        let quoted = "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        try Data("#!/bin/sh\nexec \(quoted) google-meet-host \"$@\"\n".utf8).write(to: launcher, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let host: [String: Any] = ["name": "com.jottie.google_meet", "description": "Jottie local recording notices",
                                   "path": launcher.path, "type": "stdio", "allowed_origins": ["chrome-extension://\(extensionID)/"]]
        let hostData = try JSONSerialization.data(withJSONObject: host, options: [.prettyPrinted, .sortedKeys])
        let directory = home.appendingPathComponent("Library/Application Support/\(browser.supportDirectory)/NativeMessagingHosts")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try hostData.write(to: directory.appendingPathComponent("com.jottie.google_meet.json"), options: .atomic)
        return destination
    }
}
