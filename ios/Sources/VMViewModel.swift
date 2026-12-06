// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import Foundation
import SafariServices
import SwiftUI
import UIKit

struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

struct SafariSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let vc = SFSafariViewController(url: url)
        vc.preferredBarTintColor = UIColor(red: 0.045, green: 0.058, blue: 0.096, alpha: 1.0)
        vc.preferredControlTintColor = UIColor(red: 0.82, green: 0.90, blue: 1.0, alpha: 1.0)
        vc.dismissButtonStyle = .done
        return vc
    }
    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

enum PostureMode: String, CaseIterable {
    case auto = "Auto"
    case laptop = "Laptop"
    case fullScreen = "Studio"

    var iconName: String {
        switch self {
        case .auto: return "sparkles"
        case .laptop: return "laptopcomputer"
        case .fullScreen: return "ipad.landscape"
        }
    }
}

enum DeckLayout: String, CaseIterable {
    case split = "Split"
    case trackpad = "Trackpad"
    case keyboard = "Keyboard"

    var iconName: String {
        switch self {
        case .split: return "laptopcomputer"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        case .keyboard: return "keyboard"
        }
    }

    var next: DeckLayout {
        switch self {
        case .split: return .trackpad
        case .trackpad: return .keyboard
        case .keyboard: return .split
        }
    }
}

@MainActor
final class VMViewModel: ObservableObject {
    @Published var isJITLive: Bool = false
    @Published var isDebuggerAttached: Bool = false
    @Published var isVMRunning: Bool = false
    @Published var isUnpacking: Bool = false
    @Published var unpackProgress: Double = 0
    @Published var jitStatusText: String = "Checking JIT..."
    @Published var vmStatusText: String = "Initializing..."
    @Published var fbWidth: UInt32 = 0
    @Published var fbHeight: UInt32 = 0
    @Published var presentedFrames: UInt64 = 0
    @Published var availableMemoryMB: UInt64 = 0

    @Published var usbKeyboardReady: Bool = false
    @Published var usbTabletReady: Bool = false
    @Published var usbEventsDelivered: UInt64 = 0

    // iOS 27.1 UIHinge state (0 = unknown, 1 = closed, 2 = partiallyOpen, 3 = fullyOpen)
    @Published var hingeStatusRaw: Int = 0
    @Published var hingeAngleDegrees: Double? = nil

    @Published var postureMode: PostureMode = .auto
    @Published var deckLayout: DeckLayout = .split
    @Published var controlBarVisible: Bool = true
    @Published var trackpadMode: Bool = false
    @Published var rightClickArmed: Bool = false
    @Published var systemKeyboardVisible: Bool = false
    @Published var activeSafariURL: IdentifiableURL? = nil
    @Published var useSafariForOAuth: Bool = WinIOSBridge.shared.useSafariForGuestLinks
    @Published var ipadTrackpadVisible: Bool = false
    /// Height covered by the on-screen keyboard, so the Windows desktop can be
    /// moved above it instead of hiding behind it.
    @Published var keyboardBottomInset: CGFloat = 0
    @Published var gpuAutoDisabled: Bool = WinIOSBridge.shared.gpuAutoDisabled
    @Published var gpuScanoutEnabled: Bool = WinIOSBridge.shared.gpuScanoutEnabled {
        didSet { WinIOSBridge.shared.gpuScanoutEnabled = gpuScanoutEnabled }
    }
    @Published var gpuMSIXEnabled: Bool = WinIOSBridge.shared.gpuMSIXEnabled {
        didSet { WinIOSBridge.shared.gpuMSIXEnabled = gpuMSIXEnabled }
    }
    @Published var gpu2DEnabled: Bool = WinIOSBridge.shared.gpu2DEnabled {
        didSet { WinIOSBridge.shared.gpu2DEnabled = gpu2DEnabled }
    }
    @Published var nativeTouchEnabled: Bool = {
        let d = UserDefaults.standard
        if d.object(forKey: "winios.nativeTouch") == nil { return true } /* touch works out of the box */
        return d.bool(forKey: "winios.nativeTouch")
    }() {
        didSet { UserDefaults.standard.set(nativeTouchEnabled, forKey: "winios.nativeTouch") }
    }
    @Published var requestedRAMMB: Int = 0 {
        didSet { WinIOSBridge.shared.requestedRAMMB = UInt64(max(0, requestedRAMMB)) }
    }
    @Published var toolbarActions: [WorkspaceAction] = VMViewModel.savedToolbarActions() {
        didSet { UserDefaults.standard.set(toolbarActions.map(\.rawValue), forKey: "winios.toolbarOrder") }
    }
    @Published var visibleActions: Set<WorkspaceAction> = VMViewModel.savedVisibleActions() {
        didSet {
            UserDefaults.standard.set(toolbarActions.filter { visibleActions.contains($0) }.map(\.rawValue),
                                      forKey: "winios.toolbarVisible")
        }
    }
    @Published var importedFilesMessage: String? = nil

    private var didAutoLaunchAttempt = false
    private var oauthPollTimer: Timer? = nil

    init() {
        let bridge = WinIOSBridge.shared
        requestedRAMMB = Int(bridge.requestedRAMMB)
        bridge.installTrapGuard()
        bridge.onStateChanged = { [weak self] in
            Task { @MainActor in
                self?.syncFromBridge()
            }
        }
        syncFromBridge()
        startOAuthPoller()
        observeKeyboard()
        Task { @MainActor [weak self] in
            self?.onAppBecameActive()
        }
    }

    private func observeKeyboard() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification,
                           object: nil, queue: .main) { [weak self] note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let window = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.keyWindow }
                .first
            let bounds = window?.bounds ?? UIScreen.main.bounds
            let overlap = max(0, bounds.maxY - frame.minY)
            self?.keyboardBottomInset = overlap
        }
        center.addObserver(forName: UIResponder.keyboardWillHideNotification,
                           object: nil, queue: .main) { [weak self] _ in
            self?.keyboardBottomInset = 0
        }
    }

    private static func savedToolbarActions() -> [WorkspaceAction] {
        let saved = (UserDefaults.standard.stringArray(forKey: "winios.toolbarOrder") ?? [])
            .compactMap(WorkspaceAction.init(rawValue:))
        let unique = saved.reduce(into: [WorkspaceAction]()) { actions, action in
            if !actions.contains(action) { actions.append(action) }
        }
        return unique + WorkspaceAction.allCases.filter { !unique.contains($0) }
    }

    private static func savedVisibleActions() -> Set<WorkspaceAction> {
        if let saved = UserDefaults.standard.stringArray(forKey: "winios.toolbarVisible") {
            return Set(saved.compactMap(WorkspaceAction.init(rawValue:)))
        }
        return [.start, .explorer, .keyboard, .trackpad, .nativeTouch, .rightClick, .importFiles]
    }

    func setToolbarAction(_ action: WorkspaceAction, visible: Bool) {
        if visible { visibleActions.insert(action) }
        else { visibleActions.remove(action) }
    }

    func moveToolbarActions(from source: IndexSet, to destination: Int) {
        toolbarActions.move(fromOffsets: source, toOffset: destination)
    }

    func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else {
            importedFilesMessage = "未选择文件"
            return
        }
        let shared = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Shared", isDirectory: true)
        // The picker was asked for copies, so these URLs live in the app's own
        // container and need no security-scoped access.
        let files = urls
        Task.detached(priority: .userInitiated) { [weak self] in
            var imported = 0
            var failure: String?
            do { try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true) }
            catch { failure = error.localizedDescription }
            for url in files {
                guard failure == nil else { break }
                let destination = shared.appendingPathComponent(url.lastPathComponent)
                do {
                    if FileManager.default.fileExists(atPath: destination.path) {
                        failure = "已存在同名文件：\(url.lastPathComponent)"
                        continue
                    }
                    try FileManager.default.copyItem(at: url, to: destination)
                    imported += 1
                } catch {
                    failure = "\(url.lastPathComponent)：\(error.localizedDescription)"
                }
            }
            let names = files.prefix(4).map { $0.lastPathComponent }.joined(separator: "、")
            let more = files.count > 4 ? " 等 \(files.count) 个" : ""
            let message = failure ?? "已导入 \(imported) 个文件：\(names)\(more)"
            await MainActor.run { self?.importedFilesMessage = message }
        }
    }

    private func startOAuthPoller() {
        oauthPollTimer?.invalidate()
        oauthPollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let b = WinIOSBridge.shared
                if b.takeGuestOAuthDone() {
                    if self.activeSafariURL != nil {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        self.activeSafariURL = nil
                    }
                }
                if let urlStr = b.takeGuestOpenURL(), let u = URL(string: urlStr) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    self.activeSafariURL = IdentifiableURL(url: u)
                }
            }
        }
    }

    func toggleOAuthBrowserMode() {
        useSafariForOAuth.toggle()
        WinIOSBridge.shared.useSafariForGuestLinks = useSafariForOAuth
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func isLaptopLayoutActive(for size: CGSize) -> Bool {
        // iPad has no foldable hinge. Keep Windows full-screen in Auto mode instead of
        // dropping into the Duo's two-panel clamshell on portrait.
        if DeviceProfile.isPad && postureMode == .auto {
            return false
        }
        switch postureMode {
        case .laptop:
            return true
        case .fullScreen:
            return false
        case .auto:
            // Hardware hinge folded into laptop posture (partiallyOpen == 2, or live hinge angle 30°..166°)
            if hingeStatusRaw == 2 {
                return true
            }
            if let deg = hingeAngleDegrees {
                return deg >= 30.0 && deg <= 166.0
            }
            // Fallback when UIHinge hasn't reported yet: portrait inner screen defaults to Laptop
            let isUnfoldedInner = max(size.width, size.height) > 780 && min(size.width, size.height) > 580
            if hingeStatusRaw == 0 && isUnfoldedInner && size.height > size.width {
                return true
            }
            return false
        }
    }

    func updateHinge(statusRaw: Int, angleDegrees: Double?, viewportSize: CGSize) {
        // No hinge on iPad — never let a stray status flip the layout.
        guard DeviceProfile.supportsHinge else { return }
        let wasPartiallyOpen = (hingeStatusRaw == 2)
        hingeStatusRaw = statusRaw
        hingeAngleDegrees = angleDegrees
        if postureMode == .auto && statusRaw == 2 && !wasPartiallyOpen {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            SceneOrientationController.alignForLaptopPostureIfLandscape(size: viewportSize)
        }
    }

    func cyclePostureMode(viewportSize: CGSize) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch postureMode {
        case .auto:
            postureMode = .laptop
            SceneOrientationController.alignForLaptopPostureIfLandscape(size: viewportSize)
        case .laptop:
            postureMode = .fullScreen
        case .fullScreen:
            postureMode = .auto
        }
    }

    func launchGuestEdgeBrowser() {
        // Win+R -> "msedge" -> Enter
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            let msedgeHids: [UInt8] = [0x10, 0x16, 0x08, 0x07, 0x0a, 0x08, 0x28] // m s e d g e Enter
            for (idx, code) in msedgeHids.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.045) {
                    WinIOSBridge.shared.tapKeyHid(code)
                }
            }
        }
    }

    func launchGuestAntigravity() {
        // Win+R -> "antigravity" -> Enter (registered in HKCU\...\App Paths\antigravity.exe)
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            // a n t i g r a v i t y Enter
            let agHids: [UInt8] = [0x04, 0x11, 0x17, 0x0c, 0x0a, 0x15, 0x04, 0x19, 0x0c, 0x17, 0x1c, 0x28]
            for (idx, code) in agHids.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.040) {
                    WinIOSBridge.shared.tapKeyHid(code)
                }
            }
        }
    }

    func launchGuestPaint() {
        // Win+R -> "mspaint" -> Enter
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            // m s p a i n t Enter
            let paintHids: [UInt8] = [0x10, 0x16, 0x13, 0x04, 0x0c, 0x11, 0x17, 0x28]
            for (idx, code) in paintHids.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.042) {
                    WinIOSBridge.shared.tapKeyHid(code)
                }
            }
        }
    }

    func syncFromBridge() {
        let b = WinIOSBridge.shared
        isJITLive = b.isJITLive
        isDebuggerAttached = b.isDebuggerAttached
        isVMRunning = b.isVMRunning
        isUnpacking = b.isUnpacking
        unpackProgress = b.unpackProgress
        jitStatusText = b.jitStatusText
        vmStatusText = b.vmStatusText
        fbWidth = b.framebufferWidth
        fbHeight = b.framebufferHeight
        presentedFrames = b.presentedFrames
        availableMemoryMB = b.availableMemoryMB
        usbKeyboardReady = b.usbKeyboardReady
        usbTabletReady = b.usbTabletReady
        usbEventsDelivered = b.usbEventsDelivered
    }

    func onAppBecameActive() {
        let b = WinIOSBridge.shared
        if !b.isJITLive && b.isDebuggerAttached {
            _ = b.tryAcquireJIT(true)
        }
        syncFromBridge()
        if b.isJITLive && !b.isVMRunning && !b.isUnpacking && b.hasProvisionedMachine() && !didAutoLaunchAttempt {
            didAutoLaunchAttempt = true
            b.prepareAndStart(with: nil)
            syncFromBridge()
        }
    }

    func startOrRetry() {
        didAutoLaunchAttempt = true
        WinIOSBridge.shared.prepareAndStart(with: nil)
        syncFromBridge()
    }

    func requestStikDebugJIT() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        var urlStr = "stikjit://enable-jit?bundle-id=\(bundleID)&pid=\(getpid())"
        if let scriptPath = Bundle.main.path(forResource: "henge-jit", ofType: "js"),
           let script = try? String(contentsOfFile: scriptPath, encoding: .utf8),
           let data = script.data(using: .utf8) {
            let b64 = data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .trimmingCharacters(in: CharacterSet(charactersIn: "="))
            if let encoded = b64.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                urlStr += "&script-data=\(encoded)"
            }
        }
        if let url = URL(string: urlStr) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }
}
