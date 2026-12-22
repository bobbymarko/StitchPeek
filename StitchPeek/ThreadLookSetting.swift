import Foundation
import Observation
import StitchKit

/// 3D thread or thin lines, for everything the app draws: the viewer, index tiles, exports and
/// the markup picture. One setting for the whole app, remembered between launches. The Quick Look
/// extensions can't read it and always draw thread.
@MainActor
@Observable
final class ThreadLookSetting {
    static let shared = ThreadLookSetting()

    var look: ThreadLook = ThreadLook.preferred {
        didSet { UserDefaults.standard.set(look.rawValue, forKey: ThreadLook.key) }
    }

    var isRealistic: Bool {
        get { look == .realistic }
        set { look = newValue ? .realistic : .lines }
    }
}

extension ThreadLook {
    fileprivate static let key = "threadLook"

    /// The saved choice, readable from any thread.
    static var preferred: ThreadLook {
        UserDefaults.standard.string(forKey: key).flatMap(ThreadLook.init) ?? .realistic
    }
}
