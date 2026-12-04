import Foundation

extension Bundle {
    /// A CLI symlink into Jottie.app runs the same build as a Finder launch.
    package static var jottieApplication: Bundle? {
        if Bundle.main.bundleURL.pathExtension == "app" { return .main }
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let app = executable.deletingLastPathComponent()  // MacOS
            .deletingLastPathComponent()                 // Contents
            .deletingLastPathComponent()                 // Jottie.app
        guard app.pathExtension == "app" else { return nil }
        return Bundle(url: app)
    }
}

package struct AppBuild: Sendable {
    package static let current = Self(bundle: .jottieApplication)
    package let version: String?
    package let number: String?

    package init(bundle: Bundle?) {
        version = bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        number = bundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }

    package var displayValue: String {
        switch (version, number) {
        case let (version?, number?): "\(version) (build \(number))"
        case let (version?, nil): version
        case let (nil, number?): "Build \(number)"
        case (nil, nil): "Development build"
        }
    }
}
