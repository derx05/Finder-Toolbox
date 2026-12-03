import AppKit
import Combine
import OSLog
import ServiceManagement

/// Wraps `SMAppService.mainApp` so the General settings toggle has something to
/// bind against. Source of truth is launchd — we don't mirror state into
/// `UserDefaults`, otherwise the toggle would drift from reality whenever the
/// user changes Login Items in System Settings.
@MainActor
final class LoginItemManager: ObservableObject {
    static let shared = LoginItemManager()

    private let service = SMAppService.mainApp

    @Published private(set) var status: SMAppService.Status
    @Published var lastError: String?

    var isEnabled: Bool { status == .enabled }

    private init() {
        status = SMAppService.mainApp.status
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    /// Pick up out-of-band changes (user toggled the entry directly in
    /// System Settings → General → Login Items).
    @objc private func applicationDidBecomeActive() {
        refresh()
    }

    func refresh() {
        let current = service.status
        if current != status { status = current }
    }

    func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                if service.status != .enabled {
                    try service.register()
                }
            } else {
                if service.status != .notRegistered {
                    try service.unregister()
                }
            }
            lastError = nil
        } catch {
            DebugLog.log("login-item", "toggle to \(enabled) failed: \(error) — app at \(Bundle.main.bundlePath)", level: .error)
            lastError = Self.message(for: error)
        }
        status = service.status
        DebugLog.log("login-item", "toggle to \(enabled) → status \(Self.describe(status)) — app at \(Bundle.main.bundlePath)")
    }

    /// Turns the framework's terse errors into an instruction. The only
    /// case worth special wording is "no such app/bundle", which in
    /// practice means macOS resolved the bundle ID to a different copy.
    private static func message(for error: Error) -> String {
        let ns = error as NSError
        if ns.code == Int(kSMErrorInvalidSignature) {
            return "macOS rejected this copy's signature. Reinstall Finder Toolbox from the latest DMG."
        }
        if ns.code == Int(kSMErrorJobNotFound) {
            return "macOS couldn't find this copy of Finder Toolbox. If other copies exist (old DMGs, a Downloads copy, a build folder), delete them, keep the one in Applications, and try again."
        }
        return error.localizedDescription
    }

    private static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered:    "notRegistered"
        case .enabled:          "enabled"
        case .requiresApproval: "requiresApproval"
        case .notFound:         "notFound"
        @unknown default:       "unknown(\(status.rawValue))"
        }
    }
}
