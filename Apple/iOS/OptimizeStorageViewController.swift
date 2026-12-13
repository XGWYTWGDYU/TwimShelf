import UIKit

/// Optimize Storage settings: toggle offloading role, configure space policy, run manually,
/// and inspect which sync devices keep all originals.
final class OptimizeStorageViewController: FormViewController {
    private var observers: [NSObjectProtocol] = []
    /// The counts change without a notification (a pass after a sync, another device fetching):
    /// read them again every few seconds while the page is on screen.
    private var refresh: Timer?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L("offload.title")
        navigationItem.largeTitleDisplayMode = .never
        let nc = NotificationCenter.default
        observers = [SyncService.changed, OffloadSupport.changed, .libraryChanged].map {
            nc.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in self?.build() }
        }
        build()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        build()
        refresh?.invalidate()
        refresh = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.build() }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        refresh?.invalidate(); refresh = nil
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver); refresh?.invalidate() }

    private func build() {
        let status = Core.offloadStatus()
        let isOn = status?.offloading == true
        var s: [Section] = []

        var mainRows: [Row] = [
            .toggle(L("offload.toggle"), isOn, icon: .init("icloud.and.arrow.down", .systemBlue), id: "t:offload") { [weak self] on in
                self?.switchRole(on)
            },
        ]
        if let warning = OffloadSupport.fewFullWarning(status) {
            mainRows.append(.value(warning, nil, icon: .init("exclamationmark.triangle.fill", .systemOrange), id: "v:fewFull"))
        }
        s.append(Section(id: "main", footer: L("offload.footer"), rows: mainRows))

        if let status, isOn {
            let isTarget: Bool
            let currentBytes: UInt64
            switch status.policy {
            case .lowDisk(let minFree):
                isTarget = false
                currentBytes = minFree
            case .target(let bytes):
                isTarget = true
                currentBytes = bytes
            }

            let modeRow = Row.menu(
                L("offload.policy.mode"),
                value: isTarget ? L("offload.policy.target") : L("offload.policy.lowDisk"),
                icon: .init("slider.horizontal.3", .systemIndigo),
                id: "m:offloadMode"
            ) { [weak self] in
                UIMenu(children: [
                    UIAction(title: L("offload.policy.lowDisk"), state: !isTarget ? .on : .off) { [weak self] _ in
                        self?.applyPolicy(.lowDisk(minFree: OffloadSupport.lowDiskPresets[1]))
                    },
                    UIAction(title: L("offload.policy.target"), state: isTarget ? .on : .off) { [weak self] _ in
                        self?.applyPolicy(.target(bytes: OffloadSupport.targetPresets[2]))
                    },
                ])
            }

            var policyRows = [modeRow]
            // the limit belongs to 原图总量上限 only: free space on the device needs no number
            if isTarget {
                policyRows.append(Row.menu(
                    L("offload.policy.maxBytes"),
                    value: OffloadSupport.formatBytes(currentBytes),
                    icon: .init("externaldrive", .systemOrange),
                    id: "m:offloadBytes"
                ) { [weak self] in
                    UIMenu(children: OffloadSupport.targetPresets.map { bytes in
                        UIAction(title: OffloadSupport.formatBytes(bytes), state: bytes == currentBytes ? .on : .off) { [weak self] _ in
                            self?.applyPolicy(.target(bytes: bytes))
                        }
                    })
                })
            }

            // (no 立即整理: a pass runs on its own after syncing)
            s.append(Section(id: "policy", header: L("offload.section.policy"), rows: policyRows))
        }

        // Devices keeping originals
        var deviceRows: [Row] = []
        let meSymbol = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let myRole = isOn ? L("offload.role.offloading") : L("offload.role.full")
        deviceRows.append(.value(
            L("offload.thisDeviceNamed", SyncService.shared.status?.deviceName ?? SyncService.deviceName),
            myRole,
            icon: .init(meSymbol, isOn ? .systemBlue : .systemGreen),
            id: "d:self"
        ))
        let peers = SyncService.shared.status?.peers ?? []
        for p in peers {
            let kind = SyncService.shared.kinds[p.device]
            let symbol = p.server == true ? "server.rack" : SyncService.Peer.symbol(for: kind)
            let keeps = p.keepsOriginals == true || p.server == true
            let detail = OffloadSupport.roleText(keepsOriginals: p.keepsOriginals, server: p.server)
            deviceRows.append(.value(
                p.name,
                detail,
                icon: .init(symbol, keeps ? .systemGreen : .systemGray),
                id: "d:\(p.device)"
            ))
        }
        s.append(Section(id: "devices", header: L("offload.section.devices"), footer: L("offload.devices.footer"), rows: deviceRows))

        sections = s
        reloadForm()
    }

    private func switchRole(_ on: Bool) {
        do {
            let res = try Core.offloadSwitch(on)
            if let refusal = OffloadSupport.refusalMessage(for: res) {
                alert(refusal.title, refusal.message)
                // the switch goes back to what the device really is
                redraw(row: "t:offload", in: "main")
                build()
                return
            }
            if res.didSwitch {
                SyncService.shared.reannounceRole()
                NotificationCenter.default.post(name: OffloadSupport.changed, object: nil)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                if on {
                    OffloadSupport.runPassSoon()
                }
            }
            build()
        } catch {
            alert(L("common.notDone"), error.localizedDescription)
            redraw(row: "t:offload", in: "main")
            build()
        }
    }

    private func applyPolicy(_ policy: Core.OffloadPolicy) {
        do {
            try Core.offloadSetPolicy(policy)
            NotificationCenter.default.post(name: OffloadSupport.changed, object: nil)
            build()
            OffloadSupport.runPassSoon()
        } catch {
            alert(L("common.notDone"), error.localizedDescription)
        }
    }
}
