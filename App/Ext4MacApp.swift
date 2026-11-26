//
//  Ext4MacApp.swift — container app for the ext4 FSKit extension
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  macOS discovers FSKit modules through an installed application bundle, so
//  the extension has to ship inside one. This app deliberately does very
//  little: it reports whether the extension is registered and enabled, and
//  points the user at the System Settings pane where they turn it on.
//

import Foundation
import AppKit
import ServiceManagement
import FSKit

@main
struct Ext4MacApp {
    static func main() {
        var arguments = Array(CommandLine.arguments.dropFirst())

        // With no arguments this is either someone typing `Ext4Mac`, who wants
        // to know whether the extension is working, or Finder opening the app,
        // which means they want the agent. The parent process tells them
        // apart: LaunchServices hands an app to launchd, so a Finder launch is
        // reparented to pid 1, while anything started from a shell or a script
        // keeps that shell as its parent.
        //
        // Deliberately not `isatty`, which was tried and is wrong: it makes
        // any script that captures the output get the agent instead, and the
        // agent never returns. scripts/check_extension.sh hung on exactly that.
        let launchedByLaunchServices = getppid() == 1
        let command = arguments.isEmpty
            ? (launchedByLaunchServices ? "menu" : "status")
            : arguments.removeFirst()

        // `Ext4Mac <verb> --help`. Only `setup` read its own flags; for every
        // other verb "--help" was taken for the verb's argument -- `unlock
        // --help` tried to open a device of that name, and `selftest --help`
        // ran the keychain round trip.
        if ["--help", "-h"].contains(arguments.first ?? ""),
           !["help", "-h", "--help"].contains(command) {
            verbHelp(command)
        }

        switch command {
        case "status":
            // 0 when the extension is enabled, 1 when it is not: a script
            // asking "is it working?" can read the answer from the exit
            // status. It was 0 whatever the answer.
            exit(statusSynchronously())

        // Watch for encrypted volumes and ask when one turns up. Never
        // returns; this is the app's main run loop.
        case "menu", "watch":
            Ext4MenuBar.run()

        case "menu-bar":
            exit(Ext4MenuVisibility.command(arguments))

        // Encrypted volumes. The passphrase is handled here and nowhere else:
        // the extension is sandboxed, cannot prompt, and would pay for the key
        // derivation once per resource load.
        case "unlock":
            guard let device = arguments.first else { usage(2) }
            exit(Ext4Unlock.unlock(devicePath: device))
        case "forget":
            guard let which = arguments.first else { usage(2) }
            if which == "--all" {
                exit(Ext4Unlock.forgetAll(confirmed: arguments.contains("--yes")))
            }
            exit(Ext4Unlock.forget(which))
        case "list":
            exit(Ext4Unlock.list())

        // What the extension had to say about a volume. It cannot say it
        // itself: no window, no notification, and one FSKit sentence for every
        // way a mount can fail.
        case "last-error":
            exit(Ext4Events.lastError(arguments))
        case "events":
            exit(Ext4Events.events(arguments))
        case "mount":
            guard let device = arguments.first else { usage(2) }
            exit(Ext4Mount.command(device))
        case "disks":
            exit(Ext4DiskList.command(arguments))

        // Whether the app starts at login, which is what keeps the FILE SYSTEM
        // EXTENSION registered.
        //
        // An ExtensionKit extension is registered by its containing app
        // running -- not by installing it, and not by pluginkit, which
        // reports success and registers it somewhere FSKit never looks. So a
        // reboot leaves the module absent from System Settings entirely (not
        // switched off: absent) until something launches the app. Making the
        // app a login item is the only fix that survives a restart, and it
        // was reachable solely from the menu bar, which is no use to a script
        // or to anyone whose extension has just vanished.
        case "login-item":
            let action = arguments.first ?? "status"
            switch action {
            case "on":
                do {
                    try SMAppService.mainApp.register()
                    print("Ext4Mac will start at login; the extension stays registered across reboots")
                } catch {
                    FileHandle.standardError.write(
                        "Ext4Mac: could not enable: \(error.localizedDescription)\n".data(using: .utf8)!)
                    exit(1)
                }
            case "off":
                do {
                    try SMAppService.mainApp.unregister()
                    print("Ext4Mac will no longer start at login")
                    print("Note: after a reboot the extension will be missing until the app runs")
                } catch {
                    FileHandle.standardError.write(
                        "Ext4Mac: could not disable: \(error.localizedDescription)\n".data(using: .utf8)!)
                    exit(1)
                }
            case "status":
                let on = SMAppService.mainApp.status == .enabled
                print(on ? "enabled — starts at login" : "disabled — the extension will be missing after a reboot")
                exit(on ? 0 : 1)
            default:
                usage(2)
            }
            exit(0)

        // The first-run checklist, without a window. Every fact it reads can
        // be given instead (`--given registered=1 enabled=0`), which is how
        // the suite produces states -- an unapproved extension, a second ext
        // driver -- that would otherwise mean breaking this Mac to see.
        case "setup":
            // Without --check this opens the window, which needs the agent's
            // status item to exist for the tour to point at -- so it runs the
            // agent and asks it to open the assistant, rather than putting up
            // a window of its own beside a menu bar with nothing in it.
            if arguments.isEmpty || arguments == ["--open"] {
                // A second agent would be a second identical menu-bar icon
                // watching the same disks, so an agent that is already there
                // is asked to open the window instead.
                let others = NSRunningApplication
                    .runningApplications(withBundleIdentifier: Ext4Agent.bundleIdentifier)
                    .filter { $0.processIdentifier != getpid() }
                switch SetupChecklist.openRoute(otherInstances: others.count) {
                case .askRunningAgent:
                    Ext4Agent.requestSetupAssistant()
                    others.first?.activate()
                    print("asked the running Ext4Mac to open the Setup Assistant")
                    exit(0)
                case .startAgent:
                    // From a terminal, hand the agent to LaunchServices
                    // rather than becoming it: run here, the menu-bar agent
                    // lived in the shell -- tied to the terminal window,
                    // gone with it, and holding the prompt meanwhile.
                    if getppid() != 1 && !arguments.contains("--in-place") {
                        exit(relaunchAgentForSetup())
                    }
                    Ext4MenuBar.openAssistantOnLaunch = true
                    Ext4MenuBar.run()
                }
            }
            // The relaunch's own way in: an agent with nothing to ask.
            if arguments == ["--in-place"] {
                Ext4MenuBar.openAssistantOnLaunch = true
                Ext4MenuBar.run()
            }
            exit(setupCommand(arguments))

        // Checks this build can make about itself, with no disk, no volume
        // and nothing installed. Today that is one thing, and it is one thing
        // worth being able to ask: is key material actually locked into
        // memory on this machine, or did the kernel decline and nobody
        // noticed? mlock is best-effort by design, so "it is supposed to be"
        // and "it is" are different statements.
        //
        // Documented rather than hidden. A diagnostic somebody has to be told
        // about is a diagnostic nobody runs.
        case "selftest":
            // `--mount` is the variant that touches a disk: it attaches the
            // bundled sample volume, reads a file off it and ejects it, which
            // is the whole install proven end to end. The default selftest
            // stays offline so it can run anywhere.
            exit(arguments.contains("--mount") ? selftestMount() : selftest())

        case "version", "--version", "-v":
            // Which source the installed bundles were built from. The point is
            // to answer "is the thing on disk today's code?" without inference:
            // a stale extension has cost three debugging sessions, once via a
            // log line that read exactly like the new build and was not.
            let appID = Bundle.main.object(forInfoDictionaryKey: "Ext4BuildID")
                        as? String ?? "unknown"
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                          as? String ?? "0.0.0"
            let buildNo = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion")
                          as? String ?? "0"
            // Three numbers, three questions. The version is what a release is
            // called; the build number is how many commits it is on; the build
            // id is which commit, and whether the tree was dirty. 0.0.0 means
            // the bundle was copied out of the source tree and never built.
            print("version:   \(version) (build \(buildNo))")
            print("app:       \(appID)")
            print("bundle:    \(Bundle.main.bundleURL.path)")

            // ExtensionKit puts the appex under Contents/Extensions, not
            // Contents/PlugIns, so builtInPlugInsURL does not find it.
            let extDir = Bundle.main.bundleURL
                .appendingPathComponent("Contents/Extensions")
            let appexes = (try? FileManager.default.contentsOfDirectory(
                                at: extDir, includingPropertiesForKeys: nil)) ?? []
            if appexes.isEmpty {
                print("extension: none found in \(extDir.path)")
            }
            for appex in appexes where appex.pathExtension == "appex" {
                let id = Bundle(url: appex)?
                            .object(forInfoDictionaryKey: "Ext4BuildID")
                         as? String ?? "unknown"
                print("extension: \(id)  (\(appex.lastPathComponent))")
            }
            print("")
            print("A running extension keeps serving a mounted volume from the")
            print("binary it started with, so installing a new bundle does not")
            print("replace it until the volume is ejected and re-attached.")
            exit(0)

        case "help", "-h", "--help":
            usage(0)
        default:
            FileHandle.standardError.write("Ext4Mac: unknown command '\(command)'\n".data(using: .utf8)!)
            usage(2)
        }
    }

    /// `selftest --mount` — the bundled sample volume, mounted and ejected.
    ///
    /// 77 (the suites' SKIP) when the extension is not approved or this build
    /// carries no sample: neither is a failure of the code under test, and a
    /// red cell nobody can act on is worse than an honest skip.
    static func selftestMount() -> Int32 {
        print("Ext4Mac selftest --mount")
        print("")
        let done = DispatchSemaphore(value: 0)
        var code: Int32 = 1
        Task {
            defer { done.signal() }
            let result = await Ext4SampleVolume.mount(reveal: false) { phase in
                print("  ....  \(phase.rawValue)")
            }
            switch result {
            case .failure(let failure):
                switch failure {
                case .notApproved, .imageMissing:
                    print("  ----  \(Ext4SampleVolume.advice(for: failure))")
                    print("")
                    print("SKIPPED")
                    code = 77
                default:
                    print("  FAIL  \(Ext4SampleVolume.advice(for: failure))")
                    code = 1
                }
            case .success(let handle):
                var failed = 0
                print("  ok    mounted \(handle.device) at \(handle.mountPoint.path)")
                let readme = handle.mountPoint.appendingPathComponent("README.txt")
                if let text = try? String(contentsOf: readme, encoding: .utf8), !text.isEmpty {
                    print("  ok    read README.txt through the driver (\(text.utf8.count) bytes)")
                } else {
                    print("  FAIL  README.txt could not be read from the mounted sample")
                    failed += 1
                }
                // The eject is part of what is being tested, not cleanup after
                // it: a demonstration that leaves a device attached has failed
                // at the thing this app asks users to do.
                if let stuck = await Ext4SampleVolume.detach(handle) {
                    print("  FAIL  \(stuck)")
                    failed += 1
                } else {
                    print("  ok    ejected and detached, nothing left attached")
                }
                code = failed == 0 ? 0 : 1
            }
        }
        done.wait()
        return code
    }

    // MARK: - setup

    /// `setup --check [--json] [--given k=v …] [--skipped id,…]`
    ///
    /// Exit status is the checklist's: 0 when nothing is missing, 1 when
    /// something is, 2 when the command line itself is wrong. A `--given` key
    /// that is not understood is the third case on purpose -- a typo that
    /// quietly read this machine instead would make a test cell pass for a
    /// reason nobody chose.
    static func setupCommand(_ args: [String]) -> Int32 {
        var wantJSON = false
        var given: [String] = []
        var gaveAnything = false
        var skipped = Set<SetupCheckID>()

        func bad(_ message: String) -> Int32 {
            FileHandle.standardError.write("Ext4Mac setup: \(message)\n".data(using: .utf8)!)
            print(setupUsage)
            return 2
        }

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--check":
                break                      // the only mode there is, for now
            case "--json":
                wantJSON = true
            case "--given":
                gaveAnything = true
                // Every k=v that follows belongs to this flag, so a caller can
                // write one long list and then override a key at the end.
                while i + 1 < args.count, !args[i + 1].hasPrefix("--") {
                    given.append(args[i + 1]); i += 1
                }
            case "--skipped":
                guard i + 1 < args.count else { return bad("--skipped wants a check id") }
                for name in args[i + 1].split(separator: ",") {
                    guard let id = SetupCheckID(rawValue: String(name)) else {
                        return bad("--skipped does not know '\(name)'")
                    }
                    skipped.insert(id)
                }
                i += 1
            default:
                guard arg.contains("=") else { return bad("unexpected argument '\(arg)'") }
                gaveAnything = true
                given.append(arg)
            }
            i += 1
        }

        let env: SetupEnvironment
        if gaveAnything {
            do {
                env = try SetupEnvironment.parse(given: given)
            } catch let e as SetupEnvironment.GivenError {
                return bad(e.message)
            } catch {
                return bad(error.localizedDescription)
            }
        } else {
            // No facts given: read them off this Mac. FSKit is async and this
            // entry point is not; one wait, at the only point that needs it.
            let done = DispatchSemaphore(value: 0)
            var probed = SetupEnvironment()
            Task { probed = await Ext4Setup.probe(); done.signal() }
            done.wait()
            env = probed
            skipped.formUnion(Ext4Setup.skippedSteps())
        }

        let checks = SetupChecklist.evaluate(env, skipped: skipped)
        print(wantJSON ? SetupChecklist.json(checks) : SetupChecklist.text(checks))
        return SetupChecklist.exitCode(checks)
    }

    static let setupUsage = """
        usage: Ext4Mac setup --check [--json] [--given key=value …] [--skipped id,…]

          --given   state the facts instead of reading them off this Mac:
                    bundle=<path> registered=0|1 enabled=0|1 login=0|1
                    diskutil=0|1 sample=0|1 other=0|1
                    notify=authorized|provisional|denied|notDetermined|unknown
          --skipped steps the user chose to skip, by id:
                    \(SetupCheckID.allCases.map(\.rawValue).joined(separator: ", "))

        Exit status: 0 nothing missing, 1 something missing, 2 bad usage.
        """

    /// Returns 0 if everything this build can check about itself holds.
    static func selftest() -> Int32 {
        var failed = 0
        var passedCount = 0
        func check(_ what: String, _ passed: Bool, _ detail: String = "") {
            if passed {
                passedCount += 1
                print("  ok    \(what)")
            } else {
                failed += 1
                print("  FAIL  \(what)")
                if !detail.isEmpty { print("        \(detail)") }
            }
        }

        print("Ext4Mac selftest")
        print("")

        // Isolate preferences so selftest never hides the user's real agent.
        let visibilitySuite = "dev.h3ct0r.ext4mac.selftest.visibility.\(UUID().uuidString)"
        let visibilityDefaults = UserDefaults(suiteName: visibilitySuite)!
        defer { visibilityDefaults.removePersistentDomain(forName: visibilitySuite) }
        check("the menu bar icon is visible on first launch",
              Ext4MenuVisibility.isVisible(in: visibilityDefaults))
        Ext4MenuVisibility.save(false, in: visibilityDefaults)
        check("hiding the icon persists for the next launch",
              !Ext4MenuVisibility.isVisible(in: UserDefaults(suiteName: visibilitySuite)!))
        Ext4MenuVisibility.save(true, in: visibilityDefaults)
        check("showing the icon clears the hidden preference",
              Ext4MenuVisibility.isVisible(in: UserDefaults(suiteName: visibilitySuite)!))

        // What the menu's Disks section says, from made-up disks and records:
        // the rules, without a disk or a screen.
        do {
            let t0 = Date().timeIntervalSince1970
            func disk(_ bsd: String, kind: String? = "ext4", path: String? = nil, ro: Bool = false,
                      name: String? = nil) -> Ext4DiskList.Disk {
                Ext4DiskList.Disk(bsdName: bsd, volumeName: name, volumeUUID: nil, volumeKind: kind,
                                  mountPath: path, readOnly: ro, model: nil, size: nil, appeared: t0)
            }
            func event(_ kind: VolumeEvent.Kind, _ device: String, _ reason: String,
                       at time: Double) -> VolumeEvent {
                VolumeEvent(kind: kind, device: device, reason: reason, build: "test", time: time)
            }
            let rows = Ext4DiskList.rows(
                disks: [disk("disk2", path: "/Volumes/A", name: "A"),
                        disk("disk3", path: "/Volumes/B", ro: true, name: "B"),
                        disk("disk4", kind: nil),
                        disk("disk5", kind: nil),
                        disk("disk6", kind: "apfs", path: "/Volumes/Mac"),
                        disk("disk7", kind: nil),
                        disk("disk8", kind: nil)],
                events: [event(.degradedReadOnly, "disk3", "filesystem uses quotas", at: t0),
                         event(.refused, "disk4", "superblock geometry is impossible", at: t0 + 1),
                         event(.refused, "disk5", "an old refusal", at: t0 - 3600),
                         event(.unformatted, "disk7", "nothing recognisable", at: t0),
                         event(.refused, "disk8", "encrypted, listed elsewhere", at: t0)],
                excluding: ["disk8"])
            let by = Dictionary(uniqueKeysWithValues: rows.map { ($0.bsdName, $0) })
            check("the disk list: a mounted ext volume is \"mounted\"",
                  by["disk2"]?.title == "A — mounted" && by["disk2"]?.reason == nil)
            check("a read-only one says why, from the extension's record",
                  by["disk3"]?.state == .mountedReadOnly && by["disk3"]?.reason == "filesystem uses quotas")
            check("a refused one is listed as not mounted, with the extension's reason",
                  by["disk4"]?.state == .notMounted && by["disk4"]?.reason == "superblock geometry is impossible")
            check("a record from before the disk arrived is about an earlier disk",
                  by["disk5"] == nil)
            check("another filesystem's volume, a blank disk and an encrypted one are not listed here",
                  by["disk6"] == nil && by["disk7"] == nil && by["disk8"] == nil)

            // With the extension off nothing probes a disk, so nothing writes
            // a record: the partition type is all there is to go on.
            var linux = disk("disk9s1", kind: nil); linux.content = "0FC63DAF-8483-4772-8E79-3D69D8477DE4"
            var mbr = disk("disk10s1", kind: nil); mbr.content = "Linux"
            var apple = disk("disk11s1", kind: nil); apple.content = "Apple_HFS"
            let off = Ext4DiskList.rows(disks: [linux, mbr, apple], events: [], extensionEnabled: false)
            check("with the extension off, a Linux partition is listed as waiting for it",
                  off.map(\.bsdName) == ["disk10s1", "disk9s1"]
                  && off.allSatisfy { $0.needsExtension && $0.reason == Ext4DiskList.extensionOffReason })
            check("with it on, the same partition with no record is not listed",
                  Ext4DiskList.rows(disks: [linux, mbr, apple], events: []).isEmpty)
        }

        // A passphrase lives in one of these for as long as argon2id takes to
        // derive from it -- a second or two of deliberately heavy memory
        // traffic, which is exactly when something gets evicted to swap. A
        // swap file is on a disk and survives the machine being switched off,
        // and the wipe in deinit does nothing whatsoever for a copy the kernel
        // made while we were not looking.
        let secret = SecureBytes(utf8: "correct horse battery staple")
        // Asks, not granted. A build that never calls mlock is the regression
        // (red under -DLUKS_NO_MLOCK); a kernel that refuses is this machine's
        // RLIMIT_MEMLOCK, and the decision on record is that the volume opens
        // anyway -- so that is reported, not failed. The first version of this
        // cell went red under `ulimit -l 0` with the code entirely correct.
        check("key material asks to be locked into memory, not swappable",
              SecureBytes.lockAttempted,
              "this build never calls mlock (LUKS_NO_MLOCK)")
        if SecureBytes.lockAttempted && !secret.isLocked {
            print("        (asked, and this host refused: RLIMIT_MEMLOCK)")
        }
        check("and it holds what was put in it", secret.count == 28,
              "count is \(secret.count)")

        // Forgetting a key has to be checkable, because the verb that does it
        // used to report success without looking. A round trip on a UUID no
        // volume will ever have: store, see it, forget it, see it gone, and
        // then forget it again and get a different answer -- because "there
        // was nothing here" and "there was something and it is gone" are
        // different facts and only one of them is what the user asked for.
        //
        // Cleans up after itself even when it fails. This runs against the
        // real keychain; leaving a key behind is exactly the thing being
        // fixed.
        let probeUUID = "ffffffff-ffff-ffff-ffff-ffffffffffff"
        defer { _ = try? LUKSKeychain.remove(uuid: probeUUID) }
        do {
            let key = [UInt8](repeating: 0xA5, count: 64)
            try LUKSKeychain.store(masterKey: key, uuid: probeUUID, label: "Ext4Mac selftest")
            check("a key can be stored and read back", LUKSKeychain.hasKey(uuid: probeUUID))

            let first = try LUKSKeychain.remove(uuid: probeUUID)
            check("forgetting one that is there reports it deleted",
                  first == .deleted, "reported \(first.rawValue)")
            check("and it really is gone", !LUKSKeychain.hasKey(uuid: probeUUID))

            let second = try LUKSKeychain.remove(uuid: probeUUID)
            check("forgetting one that is not there does not claim to have deleted it",
                  second == .notVisible, "reported \(second.rawValue)")
        } catch {
            // An unsigned build has its own view of the keychain and may not
            // be allowed to write to it at all. That is a fact about this
            // binary, not a failure of the code under test, and saying so is
            // more useful than a red cell nobody can act on.
            print("  ----  the keychain round trip did not run: \(error.localizedDescription)")
            print("        (an unsigned build may not be permitted to store items)")
        }

        // The same last line every suite in this project prints, so the CI
        // summary counts these assertions instead of showing a dash.
        // `forget --all` deletes every key this build can see, in two places
        // that fail independently. The first time it ran it took nine key
        // files out of the extension's container while every keychain item
        // stayed put, and then printed "forgot 0 of 9" -- it had deleted
        // before it reported, and reported only the half that failed. The gate
        // is the fix, and a gate that has never been shown to hold is not one.
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ext4mac-selftest-\(getpid())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            for uuid in ["aaaa-1", "bbbb-2"] {
                try Data([0xDE, 0xAD]).write(to: tmp.appendingPathComponent("\(uuid).key"))
            }
            let listed = Ext4Unlock.forgetAll(confirmed: false, in: tmp, includeKeychain: false)
            let survivors = (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? []
            check("forget --all without --yes deletes nothing",
                  listed == 2 && survivors.count == 2,
                  "rc \(listed), \(survivors.count) file(s) left")

            let done = Ext4Unlock.forgetAll(confirmed: true, in: tmp, includeKeychain: false)
            let after = (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? []
            check("and with --yes the key files are gone",
                  done == 0 && after.isEmpty,
                  "rc \(done), \(after.count) file(s) left")
        } catch {
            check("the forget --all gate could be exercised", false,
                  error.localizedDescription)
        }


        // Closing the Setup Assistant before it is finished has to ask, and
        // has to ask only when there is something to ask about. This is the
        // decision behind that dialog, which is otherwise reachable only by
        // clicking a red close button at the right moment.
        let green = SetupEnvironment(bundlePath: "/Applications/Ext4Mac.app",
                                     registered: true, enabled: true, loginItem: true,
                                     notifications: .authorized, diskUtility: .current,
                                     otherDriver: nil, sample: true)
        let ready = SetupChecklist.evaluate(green)
        check("a finished setup closes without asking",
              SetupChecklist.closeDecision(ready) == .close,
              "\(SetupChecklist.closeDecision(ready))")

        var unapproved = green
        unapproved.enabled = false
        let notReady = SetupChecklist.evaluate(unapproved)
        if case .confirm(let missing, _, _) = SetupChecklist.closeDecision(notReady) {
            check("closing with the extension unapproved asks first, naming what is missing",
                  missing.contains("approve"), "named \(missing)")
        } else {
            check("closing with the extension unapproved asks first, naming what is missing",
                  false, "it closed silently")
        }

        var noLogin = green
        noLogin.loginItem = false
        check("a step the user skipped is not unfinished",
              SetupChecklist.closeDecision(
                  SetupChecklist.evaluate(noLogin, skipped: [.loginItem])) == .close)

        check("closing a setup nobody walked to the end asks, even with every check green",
              SetupChecklist.closeDecision(ready, walkFinished: false) != .close,
              "every check passed, so it closed silently on someone who was halfway through")
        check("and reopening a finished setup just closes again",
              SetupChecklist.closeDecision(ready, walkFinished: true) == .close)
        check("closing while the sample volume is mounted asks too",
              SetupChecklist.closeDecision(ready, sampleMounted: true) != .close,
              "the volume would be ejected underneath the Finder without a word")

        check("with no agent running, `setup` starts one",
              SetupChecklist.openRoute(otherInstances: 0) == .startAgent)
        check("with one already running, `setup` asks it instead of adding a second menu-bar icon",
              SetupChecklist.openRoute(otherInstances: 1) == .askRunningAgent,
              "two identical icons, and no way to tell which menu is which")

        // An accessory app has no Dock tile and no place in the app switcher,
        // and macOS applies that to its windows too -- so a wizard opened and
        // then clicked away from could not be found again.
        check("the assistant's window makes the app reachable from the Dock and ⌘-Tab",
              SetupActivation.wanted(assistantOpen: true) == .regular,
              "an accessory app's windows are excluded from the switcher")
        check("and closing it puts the agent back in the menu bar only",
              SetupActivation.wanted(assistantOpen: false) == .accessory)
        print("")
        print("passed: \(passedCount)   failed: \(failed)")
        return failed == 0 ? 0 : 1
    }

    static func usage(_ code: Int32) -> Never {
        print(usageText)
        exit(code)
    }

    static let usageText = """
        open_ext4_for_mac — ext2/ext3/ext4 for macOS via FSKit

        Ext4Mac                     is the extension installed and enabled?
                                    (exit status 0 when it is)
        Ext4Mac status              the same
        Ext4Mac <command> --help    the lines below about one command
        Ext4Mac unlock /dev/diskN   unlock an encrypted (LUKS) volume
        Ext4Mac forget <uuid|disk>  forget a volume's key again
        Ext4Mac forget --all        list every key this build can see;
                                    add --yes to actually forget them
        Ext4Mac version             which build the installed bundles are
        Ext4Mac list                which volumes are unlocked
        Ext4Mac last-error <uuid|disk>
                                    why the extension refused or degraded a
                                    volume, and what to do about it
        Ext4Mac events [n]          the last n volume events (default 10)
        Ext4Mac selftest            what this build can check about itself
        Ext4Mac selftest --mount    mount the bundled sample volume, read it and
                                    eject it — the install proven end to end
        Ext4Mac setup               open the Setup Assistant
        Ext4Mac setup --check       the first-run checklist: what is still
                                    missing before ext4 volumes will mount
        Ext4Mac disks               the ext disks attached now: mounted, mounted
                                    read-only, or not mounted -- and why
        Ext4Mac mount /dev/diskN    mount a volume whose key is stored
        Ext4Mac menu                watch for encrypted volumes and ask
        Ext4Mac menu-bar [show|hide|status]
                                    control the icon without stopping the agent
        Ext4Mac login-item [on|off] start at login, so the extension stays
                                    registered across reboots (default: status)

        Or mount anything ext4 with:
          mount -F -t ext4 <disk> <mountpoint>
        """

    /// `FSClient` is async and this entry point is not, because AppKit wants
    /// the main thread and its own run loop. One wait, at the only point that
    /// needs it, is simpler than making the whole program async around it.
    @discardableResult
    static func statusSynchronously() -> Int32 {
        let done = DispatchSemaphore(value: 0)
        final class Answer: @unchecked Sendable { var code: Int32 = 1 }
        let answer = Answer()
        Task { answer.code = await status(); done.signal() }
        done.wait()
        return answer.code
    }

    /// Open the Setup Assistant in an agent of its own, launched the way
    /// Finder launches the app, and return once it has started.
    static func relaunchAgentForSetup() -> Int32 {
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = ["setup", "--in-place"]
        config.activates = true
        config.createsNewApplicationInstance = true
        let done = DispatchSemaphore(value: 0)
        final class Failure: @unchecked Sendable { var error: Error? }
        let failure = Failure()
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL,
                                           configuration: config) { _, error in
            failure.error = error
            done.signal()
        }
        guard done.wait(timeout: .now() + 30) == .success else {
            FileHandle.standardError.write("Ext4Mac: the Setup Assistant did not start within 30 s\n".data(using: .utf8)!)
            return 1
        }
        if let error = failure.error {
            FileHandle.standardError.write("Ext4Mac: could not open the Setup Assistant: \(error.localizedDescription)\n".data(using: .utf8)!)
            return 1
        }
        print("opened the Setup Assistant (Ext4Mac is now running in the menu bar)")
        return 0
    }

    /// The lines of the usage text about one verb, or all of it.
    static func verbHelp(_ verb: String) -> Never {
        let lines = usageText.split(separator: "\n", omittingEmptySubsequences: false)
        var out: [Substring] = []
        var taking = false
        for line in lines {
            if line.hasPrefix("Ext4Mac ") || line == "Ext4Mac" {
                taking = line.split(separator: " ").dropFirst().first.map(String.init) == verb
            } else if !line.hasPrefix(" ") {
                taking = false
            }
            if taking { out.append(line) }
        }
        if out.isEmpty { usage(0) }
        print(out.joined(separator: "\n"))
        exit(0)
    }

    @discardableResult
    static func status() async -> Int32 {
        var code: Int32 = 1
        // Line by line, even into a pipe. Captured output is fully buffered
        // by default, so a status that stalled had shown its caller nothing
        // of what it already knew.
        setvbuf(stdout, nil, _IOLBF, 0)
        print("open_ext4_for_mac — ext2/ext3/ext4 for macOS via FSKit")
        print("")

        do {
            let installed = try await FSClient.shared.installedExtensions
            let ours = installed.filter { $0.bundleIdentifier.hasPrefix("dev.h3ct0r.ext4mac") }

            if ours.isEmpty {
                print("status: extension not registered")
                print("")
                print("Move Ext4Mac.app to /Applications and launch it once so macOS")
                print("registers the extension.")
            } else {
                for module in ours {
                    if module.isEnabled { code = 0 }
                    print("status: \(module.isEnabled ? "enabled" : "registered but DISABLED")")
                    print("  bundle: \(module.bundleIdentifier)")
                    print("  path:   \(module.url.path)")
                }
                if ours.allSatisfy({ !$0.isEnabled }) {
                    print("")
                    print("Enable it in System Settings > General >")
                    print("Login Items & Extensions > File System Extensions.")
                }
            }
        } catch {
            print("could not query installed extensions: \(error.localizedDescription)")
        }

        do {
            let unlocked = try LUKSKeychain.storedUUIDs()
            if !unlocked.isEmpty {
                print("")
                print("unlocked encrypted volumes: \(unlocked.count)")
                for uuid in unlocked { print("  \(uuid)") }
            }
        } catch {
            // Not fatal: the keychain has nothing to do with whether the
            // extension works, and an unentitled build simply has no items.
        }

        // What the extension last had to say about each volume it would not,
        // or could not, mount. Without the menu-bar agent running this is the
        // only place a locked container is reported at all.
        if let dir = VolumeEventStore.directory(insideSandbox: false),
           let events = Ext4Events.readWithDeadline(dir, { VolumeEventStore.all(in: dir) }) {
            if !events.isEmpty {
                print("")
                print("volumes with something to report (newest first):")
                for e in events.prefix(5) { print("  " + Ext4Events.oneLine(e)) }
                if events.count > 5 { print("  … and \(events.count - 5) more") }
                print("  Ext4Mac last-error <disk|uuid> shows the whole record")
            }
        }

        print("")
        print("Mount manually with:")
        print("  mount -F -t ext4 <disk> <mountpoint>")
        return code
    }
}
