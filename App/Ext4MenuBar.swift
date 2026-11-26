//
//  Ext4MenuBar.swift — the part that notices a disk was plugged in
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  An encrypted volume cannot prompt for its own passphrase: the extension is
//  sandboxed, draws no UI, and is handed the device only after macOS has
//  already decided to mount it. So something outside has to be watching, and
//  this is it -- a menu-bar agent that sees the volume appear, asks, derives
//  the master key, and then lets the mount proceed.
//
//  The app bundle is already LSUIElement, because it exists to host the FSKit
//  extension rather than to be looked at. Adding a status item costs nothing
//  and changes no manifest, which matters here: Info.plist edits are what have
//  deregistered this module before.
//

import AppKit
import DiskArbitration
import os
import ServiceManagement
import UserNotifications

/// The agent runs with no window and no terminal, so this is the only way to
/// find out what it did. Follow along with:
///
///     log stream --predicate 'subsystem == "dev.h3ct0r.ext4"'
///
/// Never logs key material, a passphrase, or anything derived from one.
let appLog = Logger(subsystem: "dev.h3ct0r.ext4", category: "app")

/// The one name the command line and the running agent share. A distributed
/// notification rather than a socket or a file: it is a doorbell, it carries
/// nothing, and the only thing that can go wrong is that nobody answers.
enum Ext4Agent {
    static let bundleIdentifier = "dev.h3ct0r.ext4mac"
    static let openSetupAssistant = Notification.Name("dev.h3ct0r.ext4mac.openSetupAssistant")

    static func requestSetupAssistant() {
        DistributedNotificationCenter.default()
            .postNotificationName(openSetupAssistant, object: nil, userInfo: nil,
                                  deliverImmediately: true)
    }
}

/// A LUKS container macOS currently knows about.
private struct EncryptedVolume {
    let bsdName: String          // "disk6"
    let displayName: String      // "LUKS2 Encrypted Volume"
    var uuid: String?            // nil when the header could not be read
    var isMounted: Bool
}

@MainActor
final class Ext4MenuBar: NSObject, NSApplicationDelegate, NSMenuDelegate {

    /// Set by the `setup` verb: open the Setup Assistant as soon as there is
    /// a status item for its tour to point at.
    static var openAssistantOnLaunch = false

    private var statusItem: NSStatusItem!
    private var session: DASession!
    /// Keyed by BSD name, which is the one thing DiskArbitration always gives
    /// us and the one thing `mount` takes.
    private var volumes: [String: EncryptedVolume] = [:]
    /// Every disk DiskArbitration has told us about, for the Disks section:
    /// plain ext disks are listed from here, encrypted ones from `volumes`.
    private var allDisks: [String: Ext4DiskList.Disk] = [:]
    /// Volumes we have already offered to unlock, so that a disk which
    /// reappears -- or a mount attempt that fails and retries -- does not put
    /// the same panel up again and again.
    private var asked: Set<String> = []
    private var panelIsUp = false
    /// What the extension wrote about volumes it would not, or could not,
    /// mount. Started once the menu exists; its notifications are the only
    /// way "encrypted and locked, not broken" reaches a person in time.
    private var notifier: Ext4Notifier?
    /// What FSKit last said about our module, refreshed when the menu opens.
    /// The header used to read this off a file existing in /Applications,
    /// which answers "was it installed" and not "does it work" -- a bundle
    /// sitting there unapproved reported itself as ready.
    private var extensionState: (registered: Bool, enabled: Bool)?
    /// A tour is running: the menu was opened by the wizard, not by a person.
    private var tourResume: (() -> Void)?
    /// When this agent started. A disk that was already attached is not news:
    /// only one plugged in from now on gets the extension-is-off notice.
    private let launchedAt = Date().timeIntervalSince1970
    /// Disks already given that notice, until they are unplugged.
    private var toldExtensionOff: Set<String> = []

    static func run() -> Never {
        let app = NSApplication.shared
        let delegate = Ext4MenuBar()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
        exit(0)
    }

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        appLog.info("menu-bar agent started")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "externaldrive.badge.person.crop",
                                   accessibilityDescription: "ext4")
            button.image?.isTemplate = true
        }
        statusItem.isVisible = Ext4MenuVisibility.isVisible()
        DistributedNotificationCenter.default().addObserver(
            forName: Ext4MenuVisibility.changed, object: nil, queue: .main) { [weak self] note in
            guard let value = note.object as? String, ["show", "hide"].contains(value) else { return }
            MainActor.assumeIsolated { self?.setMenuBarVisible(value == "show") }
        }

        // Asked now, not when the menu first opens: the first open showed
        // "ext4 extension: checking…" every time, including on the tour that
        // says the header tells you whether the extension is enabled.
        Task { @MainActor in
            self.extensionState = await Ext4Setup.extensionState()
            self.rebuildMenu()
        }

        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            statusItem.button?.toolTip = "could not talk to DiskArbitration"
            rebuildMenu()
            return
        }
        self.session = session
        DASessionScheduleWithRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

        // Clicking a notification did nothing. A locked disk's opens the
        // passphrase prompt; any other opens the full record.
        Ext4Notifier.onClick = { [weak self] key, device in
            MainActor.assumeIsolated { self?.notificationClicked(key: key, device: device) }
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { disk, context in
            guard let context else { return }
            let me = Unmanaged<Ext4MenuBar>.fromOpaque(context).takeUnretainedValue()
            let snapshot = Ext4MenuBar.describe(disk)
            Task { @MainActor in me.diskAppeared(snapshot) }
        }, context)

        DARegisterDiskDisappearedCallback(session, nil, { disk, context in
            guard let context else { return }
            let me = Unmanaged<Ext4MenuBar>.fromOpaque(context).takeUnretainedValue()
            let name = Ext4MenuBar.describe(disk).bsdName
            Task { @MainActor in me.diskDisappeared(name) }
        }, context)

        // A volume already attached before this agent started still counts.
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, { disk, _, context in
            guard let context else { return }
            let me = Unmanaged<Ext4MenuBar>.fromOpaque(context).takeUnretainedValue()
            let snapshot = Ext4MenuBar.describe(disk)
            Task { @MainActor in me.diskChanged(snapshot) }
        }, context)

        DistributedNotificationCenter.default().addObserver(
            forName: Ext4Agent.openSetupAssistant, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.openAssistant() }
        }
        rebuildMenu()

        // The order matters. The status item exists by now, so the wizard's
        // tour has something to point at -- the old flow put its alerts up
        // before there was any menu bar icon at all, which is why the first
        // thing a new user saw was a dialog about an interface they could not
        // see. And when the wizard is about to open, the notifier does not ask
        // for permission: its step does.
        Task { @MainActor in
            let decision = Ext4MenuBar.openAssistantOnLaunch
                ? Ext4Setup.LaunchDecision.open(reason: "asked for")
                : await Ext4Setup.launchDecision()
            var willOpen = false
            if case .open(let reason) = decision {
                willOpen = true
                appLog.info("opening the setup assistant: \(reason, privacy: .public)")
            }
            if let dir = VolumeEventStore.directory(insideSandbox: false) {
                let n = Ext4Notifier(directory: dir)
                n.onChange = { [weak self] in self?.rebuildMenu() }
                n.start(requestAuthorization: !willOpen)
                self.notifier = n
            }
            // Never on top of a passphrase prompt: an unlock the user is in
            // the middle of answering outranks a first run.
            if willOpen && !self.panelIsUp { self.openAssistant() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Whatever the sample-volume step attached, gone before we are.
        // Detached, and it has to be. This type is @MainActor, so a plain
        // Task {} here inherits the main actor -- and the main thread is the
        // one about to block on the semaphore below. The task could never
        // start: every Quit waited out the full twenty seconds, and the
        // sample image it was waiting to detach stayed attached.
        let done = DispatchSemaphore(value: 0)
        Task.detached { await Ext4SampleVolume.detachAll(); done.signal() }
        _ = done.wait(timeout: .now() + 20)
    }

    /// Opening the app while the agent is already running -- a double-click in
    /// Applications, which is what a person does to "open Ext4Mac" -- used to
    /// do nothing visible at all. With the icon hidden it brings the icon
    /// back; otherwise it opens the Setup Assistant.
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        if !statusItem.isVisible {
            setMenuBarVisible(true)
        } else if !panelIsUp {
            openAssistant()
        }
        return false
    }

    private func setMenuBarVisible(_ visible: Bool) {
        Ext4MenuVisibility.save(visible)
        statusItem.isVisible = visible
        rebuildMenu()
    }

    @objc private func toggleMenuBarVisibility() {
        setMenuBarVisible(!statusItem.isVisible)
    }

    // MARK: - Setup Assistant

    @objc func openAssistant() {
        SetupAssistantWindowController.shared.show { [weak self] resume in
            self?.runTour(then: resume)
        }
    }

    private func runTour(then resume: @escaping () -> Void) {
        setMenuBarVisible(true)
        guard let button = statusItem.button else { resume(); return }
        Ext4StatusItemTour.run(on: button, openMenu: { [weak self] in
            // Armed here, when the menu is about to open for the tour -- not
            // before the callout, where a click away left it armed for the
            // next time anybody opened the menu. Opening the menu nests the
            // run loop, so it is asked for and not awaited; menuDidClose is
            // what carries on from here.
            self?.tourResume = resume
            self?.statusItem.button?.performClick(nil)
        }, skipped: resume)
    }

    func menuDidClose(_ menu: NSMenu) {
        guard let resume = tourResume else { return }
        tourResume = nil
        Ext4StatusItemTour.finish(on: statusItem.button, then: resume)
    }

    /// The menu is where the truth about the extension is shown, so it is read
    /// when the menu opens rather than cached from launch.
    func menuWillOpen(_ menu: NSMenu) {
        Task { @MainActor in
            let state = await Ext4Setup.extensionState()
            if state.registered != self.extensionState?.registered
                || state.enabled != self.extensionState?.enabled {
                self.extensionState = state
                self.rebuildMenu()
            }
        }
    }

    // MARK: - DiskArbitration

    /// What we need out of a `DADisk`, read on whatever thread the callback
    /// arrived on and then carried to the main actor as plain values.
    private struct Snapshot: Sendable {
        let bsdName: String
        let volumeName: String?
        let volumeUUID: String?
        let isMounted: Bool
        /// The same disk as the Disks section of the menu sees it.
        let disk: Ext4DiskList.Disk
    }

    private nonisolated static func describe(_ disk: DADisk) -> Snapshot {
        let description = DADiskCopyDescription(disk) as? [String: Any] ?? [:]
        let bsd = description[kDADiskDescriptionMediaBSDNameKey as String] as? String ?? ""
        let name = description[kDADiskDescriptionVolumeNameKey as String] as? String
        let path = description[kDADiskDescriptionVolumePathKey as String] as? URL

        // The container identifier our own probe reported, handed back by
        // DiskArbitration. This is how the agent learns which container it is
        // looking at without opening the device -- which on physical media it
        // cannot do at all, the node being root:operator.
        var uuid: String?
        if let raw = description[kDADiskDescriptionVolumeUUIDKey as String] {
            uuid = (CFUUIDCreateString(kCFAllocatorDefault, (raw as! CFUUID)) as String).lowercased()
        }
        return Snapshot(bsdName: bsd, volumeName: name, volumeUUID: uuid, isMounted: path != nil,
                        disk: Ext4DiskList.disk(from: description))
    }

    private func diskAppeared(_ snapshot: Snapshot) {
        guard !snapshot.bsdName.isEmpty else { return }
        allDisks[snapshot.bsdName] = snapshot.disk
        // Ours by name while it is locked -- the probe calls it "LUKSn
        // Encrypted Volume" -- and by UUID once it is not: with a key stored,
        // the probe names it after the filesystem inside, and a labelled one
        // vanished from this menu, and with it Forget Key. The UUID is still
        // the container's, so a stored key is the test.
        let named = LUKSVolumeName.matches(snapshot.volumeName)
        let keyed = !named && (snapshot.volumeUUID.map { Ext4Unlock.isUnlocked(uuid: $0) } ?? false)
        guard named || keyed else {
            // Not encrypted. If it is an ext disk the Disks section shows it.
            if Ext4DiskList.isExt(snapshot.disk.volumeKind) || snapshot.disk.mountPath == nil {
                rebuildMenu()
            }
            warnIfExtensionOff(snapshot.disk)
            return
        }

        var volume = EncryptedVolume(bsdName: snapshot.bsdName,
                                     displayName: keyed
                                        ? "\(snapshot.volumeName ?? "Encrypted Volume") (encrypted)"
                                        : snapshot.volumeName ?? "Encrypted Volume",
                                     uuid: snapshot.volumeUUID,
                                     isMounted: snapshot.isMounted)
        // DiskArbitration's UUID is the one the probe reported, so it is
        // already the right answer. Reading the header is only a fallback for
        // media where it is missing.
        if volume.uuid == nil,
           case .success(let container) = Ext4Unlock.inspect(devicePath: "/dev/\(snapshot.bsdName)") {
            volume.uuid = container.uuid
        }
        volumes[snapshot.bsdName] = volume
        rebuildMenu()
        appLog.info("encrypted volume on \(snapshot.bsdName, privacy: .public): \(volume.uuid ?? "unreadable header", privacy: .public)")

        // Ask, once, if it is locked. This is the whole point of the agent:
        // plugging a disk in should be enough.
        guard let uuid = volume.uuid,
              !volume.isMounted,
              !Ext4Unlock.isUnlocked(uuid: uuid),
              !asked.contains(uuid) else { return }
        asked.insert(uuid)
        appLog.info("asking for the passphrase for \(uuid, privacy: .public)")
        promptToUnlock(volume)
    }

    private func diskChanged(_ snapshot: Snapshot) {
        // A description change is what a probe's verdict looks like from
        // here, and the event it wrote may have landed between two watch
        // events.
        notifier?.check()
        if !snapshot.bsdName.isEmpty { allDisks[snapshot.bsdName] = snapshot.disk }
        guard var known = volumes[snapshot.bsdName] else {
            diskAppeared(snapshot)
            return
        }
        known.isMounted = snapshot.isMounted
        volumes[snapshot.bsdName] = known
        rebuildMenu()
    }

    /// A Linux partition just plugged in, nothing mounted it, and the switch
    /// is off: say so, once, with the way to fix it. Asked of FSKit afresh --
    /// the state cached for the menu may be from before the person turned
    /// the switch on.
    private func warnIfExtensionOff(_ disk: Ext4DiskList.Disk) {
        guard Ext4DiskList.looksLinux(disk), disk.mountPath == nil,
              disk.appeared >= launchedAt - 5,
              !toldExtensionOff.contains(disk.bsdName) else { return }
        toldExtensionOff.insert(disk.bsdName)
        Task { @MainActor in
            let state = await Ext4Setup.extensionState()
            self.extensionState = state
            self.rebuildMenu()
            guard !state.enabled else { return }
            let name = disk.volumeName ?? Ext4DiskList.describeHardware(disk) ?? "/dev/\(disk.bsdName)"
            Ext4Notifier.notifyExtensionOff(name: name, device: disk.bsdName)
        }
    }

    private func diskDisappeared(_ bsdName: String) {
        allDisks.removeValue(forKey: bsdName)
        toldExtensionOff.remove(bsdName)
        if let gone = volumes.removeValue(forKey: bsdName), let uuid = gone.uuid {
            // Ask again next time this volume turns up: a disk being unplugged
            // and plugged back in is exactly when someone expects to be asked.
            asked.remove(uuid)
        }
        rebuildMenu()
    }

    // MARK: - Unlocking

    private func promptToUnlock(_ volume: EncryptedVolume) {
        guard !panelIsUp else { return }
        panelIsUp = true
        defer { panelIsUp = false }

        // Which disk this is, in terms a person recognises -- the drive's model
        // and size -- and what saying yes will leave behind. It named the
        // volume by UUID and device node, and never said the key is kept.
        let hardware = allDisks[volume.bsdName].flatMap(Ext4DiskList.describeHardware)
        let alert = NSAlert()
        alert.messageText = hardware.map { "Unlock the encrypted disk “\($0)”?" }
            ?? "Unlock \(volume.displayName)?"
        alert.informativeText = """
            \(volume.displayName) on /dev/\(volume.bsdName).

            Ext4Mac keeps this disk's key in your keychain, so it mounts without \
            asking next time. Choose Forget Key in the Ext4Mac menu to undo that.
            """
        alert.addButton(withTitle: "Unlock")
        alert.addButton(withTitle: "Cancel")

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "Passphrase"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        // SecureBytes, not [UInt8]: a value-type array shared into the Task
        // below would leave an un-wiped copy-on-write buffer behind. This one
        // buffer is passed by reference and zeroed once, in its deinit, after
        // the Task is done with it.
        let passphrase = SecureBytes(utf8: field.stringValue)
        field.stringValue = ""
        guard !passphrase.isEmpty else { return }

        // Deriving takes seconds and a gigabyte, so it does not belong on the
        // main thread with the menu frozen behind it.
        let device = "/dev/\(volume.bsdName)"
        let progress = beginProgress("Deriving the key for \(volume.displayName)…")
        Task.detached(priority: .userInitiated) {
            let result = Ext4Unlock.store(passphrase: passphrase, devicePath: device)
            await MainActor.run {
                switch result {
                case .success(let (_, where_)):
                    appLog.info("unlocked \(volume.bsdName, privacy: .public); mounting")
                    // The window stays up through the mount, which replays the
                    // journal and can take a while: it closed after the key
                    // was derived, and then nothing at all happened on screen
                    // for up to a minute.
                    Self.setProgressMessage(progress, "Mounting \(volume.displayName)…")
                    self.mount(bsdName: volume.bsdName, uuid: volume.uuid) {
                        progress.close()
                        self.warnIfPlaintext(where_)
                    }
                    return
                case .failure(let why):
                    progress.close()
                    // The volume may simply have a different passphrase; let
                    // them try again rather than needing a replug.
                    if let uuid = volume.uuid { self.asked.remove(uuid) }
                    appLog.error("unlock failed: \(why.message, privacy: .public)")
                    // A wrong passphrase is the ordinary failure, and "no key
                    // slot accepted the passphrase" with an OK button left
                    // the person to find Unlock… again in a submenu.
                    if self.offerRetry("Could not unlock \(volume.displayName)", why.message) {
                        self.rebuildMenu()
                        self.promptToUnlock(volume)
                        return
                    }
                }
                self.rebuildMenu()
            }
        }
    }

    /// Say so, once, when the key could not go somewhere encrypted at rest.
    private func warnIfPlaintext(_ stored: Ext4Unlock.Stored) {
        guard case .containerFile(let directory) = stored else { return }
        report("Unlocked, but the key is not encrypted at rest",
               "This copy of Ext4Mac is not signed for the shared keychain, so "
               + "the master key was written to:\n\n\(directory.path)\n\n"
               + "See docs/SIGNING.md.")
    }

    /// Mount, off the main thread: DiskArbitration answers on a run loop and
    /// the reply can take as long as a journal replay does.
    private func mount(bsdName: String, uuid: String? = nil,
                       then done: (@MainActor () -> Void)? = nil) {
        Task.detached(priority: .userInitiated) {
            let outcome = Ext4Mount.mount(bsdName: bsdName)
            let path = Ext4DiskList.mountPoint(of: bsdName)
            await MainActor.run {
                done?()
                switch outcome {
                case .mounted:
                    appLog.info("mounted \(bsdName, privacy: .public)")
                    // Show it: a mount that succeeds silently looks exactly
                    // like one that did nothing.
                    if let path {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    }
                case .noSuchDisk:
                    appLog.error("no such disk: \(bsdName, privacy: .public)")
                    self.report("Could not mount the volume",
                                "/dev/\(bsdName) is no longer attached.")
                case .refused(let why):
                    appLog.error("mount refused: \(why, privacy: .public)")
                    // DiskArbitration's answer is a status code ("status
                    // 49232") or a sentence about some other layer. The
                    // extension wrote down its own reason; say that.
                    let event = VolumeEventStore.directory(insideSandbox: false).flatMap { dir in
                        VolumeEventStore.all(in: dir).first {
                            ($0.device == bsdName || ($0.uuid != nil && $0.uuid == uuid))
                            && $0.time > Date().timeIntervalSince1970 - 300
                        }
                    }
                    if let event {
                        self.report(Ext4Notifier.title(for: event),
                                    event.reason + (Ext4Events.advice(for: event).map { "\n\n" + $0 } ?? ""))
                    } else {
                        self.report("Could not mount the volume", why)
                    }
                }
                self.rebuildMenu()
            }
        }
    }

    // MARK: - Menu

    private func rebuildMenu() {
        let menu = NSMenu()

        let header: String
        if let state = extensionState {
            header = state.enabled ? "ext4 extension: enabled"
                   : (state.registered ? "ext4 extension: registered, not approved"
                                       : "ext4 extension: not registered")
        } else {
            header = "ext4 extension: checking…"
        }
        menu.addItem(withTitle: header, action: nil, keyEquivalent: "").isEnabled = false
        if let state = extensionState, !state.enabled {
            // Say what follows from it and give the way out. Without this an
            // ext4 disk plugged into an unapproved install produces macOS's
            // "not readable" dialog and a menu that explains nothing.
            let why = menu.addItem(withTitle: "ext4 disks will not mount until it is switched on",
                                   action: nil, keyEquivalent: "")
            why.isEnabled = false
            if state.registered {
                let fix = menu.addItem(withTitle: "Open System Settings to Switch It On…",
                                       action: #selector(openExtensionSettings), keyEquivalent: "")
                fix.target = self
            } else {
                let fix = menu.addItem(withTitle: "Open Setup Assistant…",
                                       action: #selector(openAssistant), keyEquivalent: "")
                fix.target = self
            }
        }
        menu.addItem(.separator())

        // Every ext disk attached, not only the encrypted ones: mounted,
        // mounted read-only and why, or not mounted and why. A plain ext4
        // stick used to be absent from this menu altogether -- no eject, no
        // word that it was read-only, and nothing but macOS's "not readable"
        // when the extension refused it.
        let events = VolumeEventStore.directory(insideSandbox: false)
            .map { VolumeEventStore.all(in: $0) } ?? []
        let plain = Ext4DiskList.rows(disks: Array(allDisks.values), events: events,
                                      excluding: Set(volumes.keys),
                                      extensionEnabled: extensionState?.enabled ?? true)
        for row in plain {
            let item = NSMenuItem(title: row.title, action: nil, keyEquivalent: "")
            item.submenu = submenu(for: row)
            menu.addItem(item)
        }

        if volumes.isEmpty {
            if plain.isEmpty {
                let item = menu.addItem(withTitle: "No ext disks attached",
                                        action: nil, keyEquivalent: "")
                item.isEnabled = false
            }
        } else {
            for volume in volumes.values.sorted(by: { $0.bsdName < $1.bsdName }) {
                let unlocked = volume.uuid.map { Ext4Unlock.isUnlocked(uuid: $0) } ?? false
                let state = volume.isMounted ? "mounted" : (unlocked ? "unlocked" : "locked")
                let item = NSMenuItem(title: "\(volume.displayName) — \(state)",
                                      action: nil, keyEquivalent: "")
                item.submenu = submenu(for: volume, unlocked: unlocked)
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let issues = NSMenuItem(title: "Recent Issues", action: nil, keyEquivalent: "")
        issues.submenu = recentIssuesMenu()
        menu.addItem(issues)

        menu.addItem(.separator())
        let assistant = NSMenuItem(title: "Setup Assistant…",
                                   action: #selector(openAssistant), keyEquivalent: "")
        assistant.target = self
        menu.addItem(assistant)

        let login = NSMenuItem(title: "Open at Login",
                               action: #selector(toggleOpenAtLogin), keyEquivalent: "")
        login.target = self
        login.state = Ext4Setup.loginItemEnabled() ? .on : .off
        menu.addItem(login)

        // Said as what it does. This menu is only reachable while the icon is
        // showing, so "Show Menu Bar Icon" was always ticked and clicking it
        // hid the icon; and the way back named a command that is not on
        // anybody's PATH.
        let visibility = NSMenuItem(title: "Hide Menu Bar Icon",
                                    action: #selector(toggleMenuBarVisibility), keyEquivalent: "")
        visibility.target = self
        visibility.toolTip = "Ext4Mac keeps watching for disks. Open Ext4Mac from Applications to show the icon again."
        menu.addItem(visibility)

        let quit = NSMenuItem(title: "Quit Ext4Mac", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        menu.delegate = self
        statusItem.menu = menu
    }

    private func submenu(for volume: EncryptedVolume, unlocked: Bool) -> NSMenu {
        let menu = NSMenu()
        if let uuid = volume.uuid {
            menu.addItem(withTitle: uuid, action: nil, keyEquivalent: "").isEnabled = false
        }
        menu.addItem(withTitle: "/dev/\(volume.bsdName)", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())

        if !unlocked {
            let unlock = NSMenuItem(title: "Unlock…", action: #selector(unlockChosen(_:)), keyEquivalent: "")
            unlock.target = self
            unlock.representedObject = volume.bsdName
            menu.addItem(unlock)
        } else {
            if !volume.isMounted {
                let mount = NSMenuItem(title: "Mount", action: #selector(mountChosen(_:)), keyEquivalent: "")
                mount.target = self
                mount.representedObject = volume.bsdName
                menu.addItem(mount)
            }
            let forget = NSMenuItem(title: "Forget Key", action: #selector(forgetChosen(_:)), keyEquivalent: "")
            forget.target = self
            forget.representedObject = volume.bsdName
            menu.addItem(forget)
        }
        return menu
    }

    /// One plain ext disk: what it is, why it is in the state it is in, and
    /// what can be done about it from here.
    private func submenu(for row: Ext4DiskList.Row) -> NSMenu {
        let menu = NSMenu()
        var heading = "/dev/\(row.bsdName)"
        if let disk = allDisks[row.bsdName], let hw = Ext4DiskList.describeHardware(disk) {
            heading += " — \(hw)"
        }
        menu.addItem(withTitle: heading, action: nil, keyEquivalent: "").isEnabled = false
        if let reason = row.reason {
            let line = menu.addItem(withTitle: Self.shortened(reason), action: nil, keyEquivalent: "")
            line.isEnabled = false
            line.toolTip = reason
        }
        menu.addItem(.separator())
        if let path = row.mountPath {
            let show = NSMenuItem(title: "Show in Finder", action: #selector(showInFinder(_:)), keyEquivalent: "")
            show.target = self
            show.representedObject = path
            menu.addItem(show)
        }
        if row.needsExtension {
            let fix = NSMenuItem(title: "Open System Settings to Switch It On…",
                                 action: #selector(openExtensionSettings), keyEquivalent: "")
            fix.target = self
            menu.addItem(fix)
        }
        if row.event != nil {
            let what = NSMenuItem(title: "What Happened…", action: #selector(whatHappened(_:)), keyEquivalent: "")
            what.target = self
            what.representedObject = row.bsdName
            menu.addItem(what)
        }
        let eject = NSMenuItem(title: "Eject", action: #selector(ejectChosen(_:)), keyEquivalent: "")
        eject.target = self
        eject.representedObject = row.bsdName
        menu.addItem(eject)
        return menu
    }

    private static func shortened(_ text: String, to limit: Int = 90) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }

    @objc private func showInFinder(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func whatHappened(_ sender: NSMenuItem) {
        guard let bsd = sender.representedObject as? String else { return }
        let events = VolumeEventStore.directory(insideSandbox: false)
            .map { VolumeEventStore.all(in: $0) } ?? []
        guard let row = Ext4DiskList.rows(disks: Array(allDisks.values), events: events)
                .first(where: { $0.bsdName == bsd }),
              let event = row.event else { return }
        showEvent(event)
    }

    /// One event, in full, with the advice -- and a way to copy it, because
    /// this is what goes into a bug report.
    private func showEvent(_ event: VolumeEvent) {
        let alert = NSAlert()
        alert.messageText = Ext4Notifier.title(for: event)
        alert.informativeText = Ext4Events.describe(event)
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Copy")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(Ext4Events.describe(event), forType: .string)
        }
    }

    /// Eject the whole disk the volume is on, and say who is holding it when
    /// that fails -- `diskutil` names the process, which is the one fact a
    /// person needs ("in use by Preview").
    @objc private func ejectChosen(_ sender: NSMenuItem) {
        guard let bsd = sender.representedObject as? String else { return }
        let whole = bsd.range(of: #"^disk[0-9]+"#, options: .regularExpression)
            .map { String(bsd[$0]) } ?? bsd
        Task.detached(priority: .userInitiated) {
            let out = Shell.run("/usr/sbin/diskutil", ["eject", whole], deadline: 60)
            await MainActor.run {
                if out.status != 0 {
                    let said = (out.stdout + "\n" + out.stderr)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    self.report("Could not eject /dev/\(whole)",
                                said.isEmpty ? "diskutil gave no reason." : said)
                }
                self.rebuildMenu()
            }
        }
    }

    /// The last ten things the extension had to say, newest first. Read
    /// from the file every time the menu is built: it is a few kilobytes,
    /// and a menu that caches it is a menu that is wrong after a replug.
    private func recentIssuesMenu() -> NSMenu {
        let menu = NSMenu()
        recentShown = []
        guard let dir = VolumeEventStore.directory(insideSandbox: false) else { return menu }
        // Clear hides what came before it; the history itself stays, for
        // `Ext4Mac events` and for the Disks section's reasons. Without a
        // Clear, one refusal from a disk long since reformatted sat in this
        // list until ten newer things had happened.
        let clearedAt = UserDefaults.standard.double(forKey: Self.recentClearedKey)
        let recent = VolumeEventStore.recent(VolumeEventStore.recentCount, in: dir)
            .reversed().filter { $0.time > clearedAt }
        if recent.isEmpty {
            menu.addItem(withTitle: "No recent issues", action: nil, keyEquivalent: "").isEnabled = false
            return menu
        }
        // In words, and each one opens: these rows were the raw log line --
        // "degradedReadOnly" -- greyed out, ending in a command that is not
        // on anybody's PATH.
        let stamp = DateFormatter()
        stamp.dateStyle = .short
        stamp.timeStyle = .short
        stamp.doesRelativeDateFormatting = true
        recentShown = Array(recent)
        for (i, event) in recent.enumerated() {
            let when = stamp.string(from: Date(timeIntervalSince1970: event.time))
            let item = NSMenuItem(title: "\(Ext4Notifier.title(for: event)) — \(when)",
                                  action: #selector(recentChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.toolTip = event.reason
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let clear = NSMenuItem(title: "Clear", action: #selector(clearRecent), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
        return menu
    }

    private static let recentClearedKey = "Ext4RecentIssuesClearedAt"

    /// Empties the list here and the notifications in Notification Center
    /// that say the same things.
    @objc private func clearRecent() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.recentClearedKey)
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        rebuildMenu()
    }

    /// What the Recent Issues submenu was built from, so a click can find it.
    private var recentShown: [VolumeEvent] = []

    private func notificationClicked(key: String, device: String) {
        if key == Ext4Notifier.extensionOffKey {
            if extensionState?.registered == false {
                openAssistant()
            } else {
                openExtensionSettings()
            }
            return
        }
        if let volume = volumes[device] ?? volumes.values.first(where: { $0.uuid == key }),
           let uuid = volume.uuid, !Ext4Unlock.isUnlocked(uuid: uuid) {
            promptToUnlock(volume)
            return
        }
        guard let dir = VolumeEventStore.directory(insideSandbox: false),
              let event = VolumeEventStore.latest(forKey: key, in: dir) else { return }
        showEvent(event)
    }

    @objc private func recentChosen(_ sender: NSMenuItem) {
        guard recentShown.indices.contains(sender.tag) else { return }
        showEvent(recentShown[sender.tag])
    }

    @objc private func unlockChosen(_ sender: NSMenuItem) {
        guard let bsd = sender.representedObject as? String,
              let volume = volumes[bsd] else { return }
        promptToUnlock(volume)
    }

    @objc private func mountChosen(_ sender: NSMenuItem) {
        guard let bsd = sender.representedObject as? String else { return }
        mount(bsdName: bsd)
    }

    @objc private func forgetChosen(_ sender: NSMenuItem) {
        guard let bsd = sender.representedObject as? String,
              let uuid = volumes[bsd]?.uuid else { return }
        // The result matters here too, but a menu is not a place to report
        // three outcomes: log the one that should not happen, and leave the
        // detailed answer to `Ext4Mac forget`, which a person can read.
        let result = Ext4Unlock.forget(uuid: uuid)
        if result.stillThere || result.keychainError != nil {
            NSLog("Ext4Mac: the key for %@ was not forgotten", uuid)
        }
        asked.remove(uuid)
        rebuildMenu()
    }

    @objc private func toggleOpenAtLogin() {
        do {
            try Ext4Setup.setLoginItem(!Ext4Setup.loginItemEnabled())
        } catch {
            report("Could not change the login item", "\(error.localizedDescription)")
        }
        rebuildMenu()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Small UI helpers

    private static func setProgressMessage(_ window: NSWindow, _ message: String) {
        (window.contentView?.subviews.first { $0 is NSTextField } as? NSTextField)?.stringValue = message
    }

    private func beginProgress(_ message: String) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 90),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Ext4Mac"
        // A window made in code is released by its own close() unless told
        // otherwise, and ARC releases it again when the last reference goes:
        // the agent crashed right after every unlock from the menu bar, as
        // the key derivation finished ("message sent to deallocated
        // instance"), and the menu-bar icon went with it.
        window.isReleasedWhenClosed = false
        let label = NSTextField(labelWithString: message)
        label.frame = NSRect(x: 20, y: 46, width: 300, height: 20)
        let spinner = NSProgressIndicator(frame: NSRect(x: 20, y: 18, width: 300, height: 20))
        spinner.style = .bar
        spinner.isIndeterminate = true
        spinner.startAnimation(nil)
        window.contentView?.addSubview(label)
        window.contentView?.addSubview(spinner)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return window
    }

    private func report(_ title: String, _ detail: String) {
        Ext4MenuBar.reportStatic(title, detail)
    }

    /// A failure the person can do something about on the spot. True when
    /// they chose to try again.
    private func offerRetry(_ title: String, _ detail: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail.contains("no key slot accepted")
            ? "That passphrase did not open this disk. Nothing was changed."
            : detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The header line, when the extension is not enabled: the one state in
    /// which nothing else in this menu can work, and it used to be a greyed
    /// out sentence with nothing to click.
    @objc private func openExtensionSettings() { Ext4Setup.openSettingsPane() }

    fileprivate static func reportStatic(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
