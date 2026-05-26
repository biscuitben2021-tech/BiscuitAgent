// AgentOSMenuBar.swift — Optional macOS menu-bar status item for AgentOS.
// Location: Sources/Biscuits/v2/
//
// Adds a small cpu-chip icon to the menu bar showing at-a-glance whether
// AgentOS is ready. Click it for a popover with: status, disk usage,
// reveal-in-Finder, open health view, quit.
//
// Wired up from BiscuitsApp at launch. Cheap to build; uses native
// NSStatusItem so it shows even when the main window is closed.

import SwiftUI
import AppKit

@MainActor
final class AgentOSMenuBar {
    private var statusItem: NSStatusItem?
    private weak var vmState: VMState?

    func install(vmState: VMState) {
        self.vmState = vmState
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "cpu", accessibilityDescription: "AgentOS")
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(onClick)
        }
        self.statusItem = item
    }

    @objc private func onClick() {
        guard let item = statusItem else { return }
        let menu = NSMenu()

        let ready = vmState?.linuxBridge?.isReady == true
        let statusLabel = ready ? "AgentOS — Ready" : "AgentOS — Not ready"
        let statusMI = NSMenuItem(title: statusLabel, action: nil, keyEquivalent: "")
        statusMI.isEnabled = false
        menu.addItem(statusMI)
        menu.addItem(.separator())

        let revealMI = NSMenuItem(
            title: "Reveal AgentOS folder in Finder",
            action: #selector(reveal),
            keyEquivalent: "r"
        )
        revealMI.target = self
        menu.addItem(revealMI)

        let activateMI = NSMenuItem(
            title: "Bring Biscuits to front",
            action: #selector(activate),
            keyEquivalent: "b"
        )
        activateMI.target = self
        menu.addItem(activateMI)

        menu.addItem(.separator())

        let quitMI = NSMenuItem(
            title: "Quit Biscuits",
            action: #selector(quit),
            keyEquivalent: "q"
        )
        quitMI.target = self
        menu.addItem(quitMI)

        item.menu = menu
        item.button?.performClick(nil)
        // Detach the menu after the click so subsequent clicks rebuild a
        // fresh menu with up-to-date status.
        DispatchQueue.main.async { [weak item] in item?.menu = nil }
    }

    @objc private func reveal() {
        if !FileManager.default.fileExists(atPath: AgentOSPaths.root.path) {
            try? AgentOSBootstrap.provision()
        }
        NSWorkspace.shared.activateFileViewerSelecting([AgentOSPaths.root])
    }

    @objc private func activate() {
        NSApp.activate(ignoringOtherApps: true)
        for w in NSApp.windows where w.canBecomeMain { w.makeKeyAndOrderFront(nil) }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
