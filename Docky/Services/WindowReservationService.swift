//
//  WindowReservationService.swift
//  Docky
//
//  Watches for app windows that get maximized to a screen's visibleFrame
//  and shrinks them via the Accessibility API to leave room for Docky.
//  The macOS 26 system Dock no longer reserves screen space, so apps think
//  visibleFrame is theirs to fill. This service makes Docky behave as if
//  it reserved space — only when the user opts into resizeWindow mode.
//
//  Activation gates: maximizedWindowBehavior == .resizeWindow AND
//  accessibility permission granted. The service piggybacks on
//  WindowRegistry's AX observers (which already track every app's window
//  resizes) rather than spinning up a parallel observer set.
//

import AppKit
import ApplicationServices
import Combine
import Foundation
import os

final class WindowReservationService {
    static let shared = WindowReservationService()

    private let preferences = DockyPreferences.shared
    private let permissions = PermissionsService.shared
    private let registry = WindowRegistry.shared

    private var cancellables: Set<AnyCancellable> = []
    private var registrySubscription: AnyCancellable?
    private var windowCooldowns: [WindowID: DispatchTime] = [:]
    /// AX-space targets that have not yet been observed in the registry.
    private var pendingTargets: [WindowID: CGRect] = [:]
    /// AX-space frame a window settled at after a resize that didn't land.
    /// The window is left alone while it stays there, so an app that refuses
    /// to move isn't shrunk again on every pass.
    private var stuckFrames: [WindowID: CGRect] = [:]
    private let cooldownInterval: TimeInterval = 0.25
    private let matchTolerance: CGFloat = 1
    private let edgeTolerance: CGFloat = 2

    private let logger = Logger(subsystem: "gt.quintero.Docky", category: "Reservation")
    private var dragMonitor: Any?
    private var dragged = false
    private var snapCheck: DispatchWorkItem?

    private var events: [String] = []
    private var changes = 0
    private var drops = 0
    private var probe: DispatchWorkItem?

    private func record(_ message: String) {
        if events.last == message { return }
        events.append(message)
        if events.count > 12 { events.removeFirst() }
    }

    var report: String {
        let trusted = AXIsProcessTrusted()
        let active = registrySubscription != nil
        var lines = [
            "Docky snap test v3 • \(preferences.windowDisplayTarget.title) • \(NSScreen.screens.count) screens",
            "Accessibility: \(trusted ? "Granted" : "Denied") • Resize Windows: \(preferences.maximizedWindowBehavior == .resizeWindow ? "on" : "off")",
            "Service: \(active ? "active" : "inactive") • Mouse monitor: \(dragMonitor != nil ? "on" : "off")",
            "Windows: \(registry.windows.count) • Updates: \(changes) • Top drops: \(drops)"
        ]
        if let main = NSApp.windows.compactMap({ $0 as? MainWindow }).first {
            lines.append("Dock: " + (main.currentReservationFrame.map { NSStringFromRect($0) } ?? "hidden"))
            lines.append("Usable screen: " + (main.screen.map { NSStringFromRect($0.visibleFrame) } ?? "missing"))
        } else {
            lines.append("Dock window missing")
        }
        return (lines + events).joined(separator: "\n")
    }

    func scheduleProbe() {
        permissions.refreshAccessibility()
        probe?.cancel()
        events.removeAll()
        guard AXIsProcessTrusted(), preferences.maximizedWindowBehavior == .resizeWindow else {
            record("Check stopped. Enable Accessibility and Resize Windows.")
            return
        }
        record("Switch to the affected app and maximize it within 8 seconds.")
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.registrySubscription != nil, AXIsProcessTrusted(),
                  let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  pid != ProcessInfo.processInfo.processIdentifier else {
                self.record("Check stopped. No active service or another app was not focused.")
                return
            }
            guard let window = self.registry.refreshFocusedWindow(pid: pid),
                  let frame = window.frame, let height = NSScreen.screens.first?.frame.height else {
                self.record("No accessible focused window. Try a regular Finder window.")
                return
            }
            let rect = self.flipY(frame, primaryHeight: height)
            self.record("Focused window: " + NSStringFromRect(rect))
            guard let main = NSApp.windows.compactMap({ $0 as? MainWindow }).first,
                  let screen = main.screen, let dock = main.currentReservationFrame else {
                self.record("No visible dock reservation.")
                return
            }
            self.record("Same screen: \(self.screenContaining(rect)?.frame == screen.frame), overlaps: \(rect.intersects(dock)), flush edges: \(self.flushEdgeCount(of: rect, against: screen.visibleFrame))")
            if self.fillsVisibleFrame(rect, screen.visibleFrame), self.windowCooldowns[window.id] == nil {
                self.stuckFrames[window.id] = nil
                self.pendingTargets[window.id] = nil
            }
            self.scan(windows: [window])
            self.record("Check complete")
        }
        probe = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: task)
    }

    private init() {}

    func start() {
        // When Docky follows the pointer, its screen can change after the
        // final AX update. A stationary maximized window emits no new event.
        NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)
            .filter { $0.object is MainWindow }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.registrySubscription != nil else { return }
                self.record("Dock changed display")
                self.scan(windows: self.registry.windows)
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.preferences.maximizedWindowBehavior == .resizeWindow,
                      AXIsProcessTrusted() != (self.permissions.accessibility == .granted) else { return }
                self.permissions.refreshAccessibility()
            }
            .store(in: &cancellables)

        // `permissions.$accessibility` is still ObservableObject-based,
        // so re-derive both inputs every time either side fires. The
        // Observation read of `preferences.maximizedWindowBehavior`
        // re-runs the closure on its own changes; the Combine .sink
        // handles the permission side.
        observeChanges { [weak self] in
            let mode = DockyPreferences.shared.maximizedWindowBehavior
            let status = PermissionsService.shared.accessibility
            self?.updateActivation(mode: mode, status: status)
        }
        .store(in: &cancellables)

        permissions.$accessibility
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                let mode = DockyPreferences.shared.maximizedWindowBehavior
                self?.updateActivation(mode: mode, status: status)
            }
            .store(in: &cancellables)
    }

    private func updateActivation(mode: MaximizedWindowBehavior, status: PermissionStatus) {
        let shouldBeActive = (mode == .resizeWindow) && (status == .granted)
        logger.notice("Resize mode: \(mode == .resizeWindow), accessibility: \(status == .granted)")
        if shouldBeActive {
            attachIfNeeded()
        } else {
            detach()
        }
    }

    private func attachIfNeeded() {
        guard registrySubscription == nil else { return }
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self else { return }
            if event.type == .leftMouseDragged {
                if !self.dragged { self.snapCheck?.cancel() }
                self.dragged = true
            } else if self.dragged {
                self.dragged = false
                self.checkTopEdgeDrop()
            }
        }
        registrySubscription = registry.$windows
            .receive(on: DispatchQueue.main)
            .sink { [weak self] windows in
                self?.registryDidChange(windows)
            }
    }

    // The Window Manager can overwrite a resize while animating a top-edge
    // drop. Give the focused window one fresh check after the animation.
    private func checkTopEdgeDrop() {
        let point = NSEvent.mouseLocation
        guard NSScreen.screens.contains(where: {
            point.x >= $0.frame.minX && point.x < $0.frame.maxX &&
            point.y >= $0.visibleFrame.maxY - 16 && point.y <= $0.frame.maxY
        }), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }

        drops += 1
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.registrySubscription != nil,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            guard let window = self.registry.refreshFocusedWindow(pid: pid),
                  let frame = window.frame, let height = NSScreen.screens.first?.frame.height else {
                self.record("Drop: no focused window frame")
                self.logger.notice("Drop: no focused window frame")
                return
            }
            let rect = self.flipY(frame, primaryHeight: height)
            guard let destination = self.screenContaining(rect) else {
                self.record("Drop outside known screens")
                return
            }
            let visible = destination.visibleFrame
            self.record("Drop: " + NSStringFromRect(rect))
            let fills = self.fillsVisibleFrame(rect, visible)
            self.record("Drop screen: " + NSStringFromRect(visible) + ", fill: " + String(fills))
            self.logger.notice("Drop: window \(NSStringFromRect(rect), privacy: .public), visible \(NSStringFromRect(visible), privacy: .public), fill \(fills)")
            guard fills, self.windowCooldowns[window.id] == nil else { return }
            self.stuckFrames[window.id] = nil
            self.pendingTargets[window.id] = nil
            self.scan(windows: [window])
        }
        snapCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: check)
    }

    private func detach() {
        probe?.cancel()
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        dragMonitor = nil
        dragged = false
        snapCheck?.cancel()
        snapCheck = nil
        registrySubscription?.cancel()
        registrySubscription = nil
        windowCooldowns.removeAll()
        pendingTargets.removeAll()
        stuckFrames.removeAll()
    }

    private func registryDidChange(_ windows: [AppWindow]) {
        changes += 1
        // Drop bookkeeping for windows that no longer exist.
        let liveIDs = Set(windows.map(\.id))
        windowCooldowns = windowCooldowns.filter { liveIDs.contains($0.key) }
        pendingTargets = pendingTargets.filter { liveIDs.contains($0.key) }
        stuckFrames = stuckFrames.filter { liveIDs.contains($0.key) }

        scan(windows: windows)
    }

    private func scan(windows: [AppWindow]) {
        guard let mainWindow = NSApp.windows.compactMap({ $0 as? MainWindow }).first,
              let dockyScreen = mainWindow.screen,
              let dockyFrame = mainWindow.currentReservationFrame,
              let primaryScreenHeight = NSScreen.screens.first?.frame.height
        else { return }

        let visibleFrame = dockyScreen.visibleFrame
        // MainWindow anchors horizontal docks to screen.frame, which can
        // differ from visibleFrame by the menu bar or system Dock.
        let dockySide = preferences.windowPosition.resolved(systemOrientation: DockSettingsService.shared.orientation)

        let ownPID = ProcessInfo.processInfo.processIdentifier

        for window in windows where window.processIdentifier != ownPID {
            guard let axFrame = window.frame else { continue }

            // AX often reports success during the cooldown. Remember it now,
            // or the next user resize can be mistaken for a failed write.
            if let target = pendingTargets[window.id], rectsMatch(axFrame, target) {
                pendingTargets[window.id] = nil
            }
            if windowCooldowns[window.id] != nil { continue }

            // A window that didn't take our last resize stays untouched until
            // its frame changes (e.g. the user maximizes it again). Without
            // this, pushAway would work from the partial result and shrink
            // the window by Docky's width on every pass.
            if let stuck = stuckFrames[window.id] {
                if rectsMatch(axFrame, stuck) { continue }
                stuckFrames[window.id] = nil
            }
            if pendingTargets.removeValue(forKey: window.id) != nil {
                record("Resize did not settle at target. AX: " + NSStringFromRect(axFrame))
                stuckFrames[window.id] = axFrame
                continue
            }
            // WindowRegistry returns AX-space frames (flipped Y, origin at the
            // top-left of the primary display). Convert to NSScreen space
            // before any geometry comparison.
            let nsFrame = flipY(axFrame, primaryHeight: primaryScreenHeight)

            // Only act on windows on the same screen as Docky.
            guard let windowScreen = screenContaining(nsFrame), windowScreen.frame == dockyScreen.frame else { continue }

            // Tile/maximize signature: window intersects Docky AND is anchored
            // to ≥2 edges of the visible frame. This catches full maximize (4
            // flush edges), half tiles (3), and quarter tiles (2) without
            // resizing free-floating windows that happen to overlap Docky.
            guard nsFrame.intersects(dockyFrame) else { continue }
            guard flushEdgeCount(of: nsFrame, against: visibleFrame) >= 2 || fillsVisibleFrame(nsFrame, visibleFrame) else { continue }

            // Push the window off Docky's strip.
            let nsTarget = pushAway(nsFrame, from: dockyFrame, on: dockySide)
            // Don't issue redundant resizes.
            guard !rectsMatch(nsFrame, nsTarget) else { continue }
            // Don't shrink a window that has nothing left in the relevant axis.
            guard nsTarget.width > 0, nsTarget.height > 0 else { continue }

            // AX setters take flipped-Y coordinates; convert before applying.
            let axTarget = flipY(nsTarget, primaryHeight: primaryScreenHeight)
            let succeeded = registry.resize(window, to: axTarget)
            record("Resize to " + NSStringFromRect(nsTarget) + (succeeded ? " accepted" : " rejected"))
            logger.notice("Resize: target \(NSStringFromRect(axTarget), privacy: .public), accepted \(succeeded)")
            if succeeded {
                let id = window.id
                let deadline = DispatchTime.now() + cooldownInterval
                windowCooldowns[id] = deadline
                pendingTargets[id] = axTarget

                // A snap during cooldown may be the final AX event. Recheck
                // the latest frame even if the registry stops publishing.
                DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
                    guard let self, self.windowCooldowns[id] == deadline else { return }
                    self.windowCooldowns[id] = nil
                    guard let latest = self.registry.windows.first(where: { $0.id == id }) else { return }
                    self.scan(windows: [latest])
                }
            }
        }
    }

    /// Flips a rect between AX (top-left origin, Y grows down) and NSScreen
    /// (bottom-left origin, Y grows up) coordinate spaces. The transform is
    /// its own inverse.
    private func flipY(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    private func screenContaining(_ frame: CGRect) -> NSScreen? {
        // Match by largest intersection so a window straddling a display
        // boundary picks the screen it mostly lives on.
        var best: (screen: NSScreen, area: CGFloat)?
        for screen in NSScreen.screens {
            let intersection = screen.frame.intersection(frame)
            guard !intersection.isEmpty else { continue }
            let area = intersection.width * intersection.height
            if area > 0, area > (best?.area ?? 0) {
                best = (screen, area)
            }
        }
        return best?.screen
    }

    /// A macOS Fill with tiling margins has a small, nearly uniform inset
    /// on all four sides. Keep the tighter two-edge rule for smaller tiles.
    private func fillsVisibleFrame(_ frame: CGRect, _ visible: CGRect) -> Bool {
        let gaps = [frame.minX - visible.minX, visible.maxX - frame.maxX,
                    frame.minY - visible.minY, visible.maxY - frame.maxY]
        guard let low = gaps.min(), let high = gaps.max() else { return false }
        return low >= -edgeTolerance && high <= 16 && high - low <= edgeTolerance
    }

    /// Counts how many of `frame`'s edges sit flush against `visible`. macOS
    /// tile and maximize states leave windows snapped to visible-frame edges,
    /// so this is a cheap classifier for "the user committed this window to a
    /// system-managed slot."
    private func flushEdgeCount(of frame: CGRect, against visible: CGRect) -> Int {
        var count = 0
        if abs(frame.minX - visible.minX) < edgeTolerance { count += 1 }
        if abs(frame.maxX - visible.maxX) < edgeTolerance { count += 1 }
        if abs(frame.minY - visible.minY) < edgeTolerance { count += 1 }
        if abs(frame.maxY - visible.maxY) < edgeTolerance { count += 1 }
        return count
    }

    /// Shrinks `frame` so it no longer overlaps Docky, by advancing the side
    /// of the frame that touches Docky's strip. Other edges are preserved so
    /// half/quarter tiles keep their cross-axis anchoring.
    private func pushAway(_ frame: CGRect, from dock: CGRect, on side: ResolvedDockWindowPosition) -> CGRect {
        var result = frame
        switch side {
        case .left:
            let newMinX = max(frame.minX, dock.maxX)
            result.origin.x = newMinX
            result.size.width = max(0, frame.maxX - newMinX)
        case .right:
            let newMaxX = min(frame.maxX, dock.minX)
            result.size.width = max(0, newMaxX - frame.minX)
        case .bottom:
            let newMinY = max(frame.minY, dock.maxY)
            result.origin.y = newMinY
            result.size.height = max(0, frame.maxY - newMinY)
        case .top:
            let newMaxY = min(frame.maxY, dock.minY)
            result.size.height = max(0, newMaxY - frame.minY)
        }
        return result
    }

    private func rectsMatch(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < matchTolerance
            && abs(a.minY - b.minY) < matchTolerance
            && abs(a.width - b.width) < matchTolerance
            && abs(a.height - b.height) < matchTolerance
    }
}
