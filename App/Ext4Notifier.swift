//
//  Ext4Notifier.swift — the part that notices the extension had something to say
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  The extension writes a VolumeEvent when it refuses, degrades, locks or
//  fails a volume (Shared/VolumeEvent.swift). It cannot show anybody: it has
//  no window and FSKit's own vocabulary reaches the user as "The disk you
//  inserted was not readable by this computer." This watches the directory
//  those files land in and turns a new one into a notification -- the one
//  place a sentence like "this volume is encrypted and locked, not broken"
//  can appear at the moment the disk is plugged in.
//
//  No IPC, on purpose. A directory watch on the file the extension already
//  writes is the same channel LUKSKeyStore proved, and it keeps working when
//  the agent was not running at the time: the file is still there, and
//  `Ext4Mac status` and `Ext4Mac last-error` read it.
//

import AppKit
import UserNotifications

@MainActor
/// Lets a notification show while Ext4Mac is the frontmost app.
///
/// Without a delegate that says so, macOS does not present a notification to
/// a foreground app at all -- and this app is frontmost exactly when it has
/// something to say: right after the passphrase prompt, and for as long as
/// the Setup Assistant is open. "Mounted read-only", "could not be mounted"
/// and "key rejected" were dropped at those moments.
private final class ForegroundPresenter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    nonisolated override init() { super.init() }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler:
                                    @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let key = info["key"] as? String, let device = info["device"] as? String {
            DispatchQueue.main.async { Ext4Notifier.onClick?(key, device) }
        }
        completionHandler()
    }
}

final class Ext4Notifier {

    /// The delegate is held weakly by the notification center.
    fileprivate static let presenter = ForegroundPresenter()

    /// What a click on one of these does: (event key, device). Set by the
    /// menu-bar agent, called on the main queue.
    nonisolated(unsafe) static var onClick: ((String, String) -> Void)?

    /// The key a click carries for the notice below, which is about the
    /// extension and not about any one volume's record.
    static let extensionOffKey = "extension-off"

    /// A Linux disk was plugged in while the extension is switched off.
    /// Nothing probes it, so the extension writes no record and the watch
    /// above has nothing to announce: macOS says "not readable", and that
    /// was all anybody heard.
    static func notifyExtensionOff(name: String, device: String) {
        let content = UNMutableNotificationContent()
        content.title = "Ext4Mac cannot mount “\(name)” yet"
        content.body = "The ext4 extension is switched off. Click to open System Settings "
                     + "and turn on open_ext4 (ext2/3/4), then unplug the disk and plug it in again."
        content.userInfo = ["key": extensionOffKey, "device": device]
        let request = UNNotificationRequest(identifier: "\(extensionOffKey)-\(device)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                appLog.error("extension-off notice for \(device, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        appLog.info("\(device, privacy: .public) looks like Linux and the extension is off")
    }

    private let directory: URL
    private var watched: URL?
    private var fd: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    /// The newest event already shown, so a re-arm or a DiskArbitration
    /// callback does not show the same one twice.
    private var shownUpTo: Double
    /// Called after a new event is noticed, so the menu can be rebuilt.
    var onChange: (() -> Void)?

    init(directory: URL) {
        self.directory = directory
        // Whatever is already there was there before this agent started:
        // history, not news. Only what arrives from now on is announced.
        self.shownUpTo = VolumeEventStore.all(in: directory).first?.time ?? 0
    }

    /// `requestAuthorization: false` when the Setup Assistant is about to
    /// open. Two prompts arriving together -- macOS's own notification dialog
    /// and a window explaining that it will -- is the interruption this whole
    /// wizard exists to remove; there the wizard asks, on its own step.
    func start(requestAuthorization: Bool = true) {
        UNUserNotificationCenter.current().delegate = Ext4Notifier.presenter
        if requestAuthorization {
            Task { _ = await Ext4Notifier.requestAuthorization() }
        }
        watch()
    }

    /// Ask for permission and say whether it was given. Used by the Setup
    /// Assistant's notifications step, which shows the answer either way.
    @discardableResult
    static func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
        } catch {
            appLog.error("notifications: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// The directory may not exist yet -- an extension that has never had to
    /// refuse anything never creates it -- so watch the nearest existing
    /// ancestor and move down when it appears. A rename inside a directory
    /// fires `.write` on the directory, which is what an atomic event write is.
    private func watch() {
        source?.cancel(); source = nil
        if fd >= 0 { close(fd); fd = -1 }

        var target = directory
        while !FileManager.default.fileExists(atPath: target.path) {
            let parent = target.deletingLastPathComponent()
            guard parent.path != target.path else { return }
            target = parent
        }
        fd = open(target.path, O_EVTONLY)
        guard fd >= 0 else {
            appLog.error("cannot watch \(target.path, privacy: .public): \(String(cString: strerror(errno)), privacy: .public)")
            return
        }
        watched = target
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                          eventMask: [.write, .rename, .delete],
                                                          queue: .main)
        s.setEventHandler { [weak self] in
            guard let self else { return }
            if self.watched != self.directory,
               FileManager.default.fileExists(atPath: self.directory.path) {
                self.watch()
            }
            self.check()
        }
        s.resume()
        source = s
    }

    /// Look for anything newer than what has been shown. Also called from
    /// the DiskArbitration callbacks: a disk appearing is exactly when an
    /// event is about to be written, and a watch can be re-arming.
    func check() {
        let fresh = VolumeEventStore.all(in: directory)
            .filter { $0.time > shownUpTo }
            .sorted { $0.time < $1.time }
        guard !fresh.isEmpty else { return }
        for event in fresh { notify(event) }
        shownUpTo = fresh.last!.time
        onChange?()
    }

    private func notify(_ e: VolumeEvent) {
        let content = UNMutableNotificationContent()
        content.title = Ext4Notifier.title(for: e)
        var body = e.reason
        // FSKit presents one volume per device: the person who expected
        // another logical volume is told which ones were left, and as what.
        if let passed = e.passedOver, !passed.isEmpty {
            body += "\nNot mounted: " + passed.joined(separator: ", ") + "."
        }
        // By the event, not its kind: the reason decides which advice is true
        // (see Ext4Events.advice), and the kind alone told the owner of a
        // disk that is not ext at all about "an ext4 feature".
        if let advice = Ext4Events.advice(for: e) {
            body += "\n" + advice.replacingOccurrences(of: "\n  ", with: " ")
        }
        content.body = body
        content.userInfo = ["key": e.key, "device": e.device]
        // One notification per volume: a stick refused at every probe
        // replaces its own notice rather than stacking ten of them.
        let request = UNNotificationRequest(identifier: "volume-\(e.key)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                appLog.error("notification for \(e.device, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        appLog.info("event on \(e.device, privacy: .public): \(e.kind.rawValue, privacy: .public) — \(e.reason, privacy: .public)")
    }

    static func title(for e: VolumeEvent) -> String {
        let name = e.label ?? e.device
        switch e.kind {
        case .locked:           return "\(name) is locked"
        case .keyRejected:      return "\(name): the stored key was rejected"
        case .refused:          return "\(name) was not mounted"
        case .degradedReadOnly: return "\(name) mounted read-only"
        case .replayRefused:    return "\(name): journal not replayed"
        case .mountFailed:      return "\(name) could not be mounted"
        case .unmountFailed:    return "\(name): unmount did not finish cleanly"
        case .unformatted:      return "\(name) has no filesystem"
        }
    }
}
