import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let controller = ThermalController.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.title = " --.-°C"
            button.imagePosition = .imageLeading
            if let img = NSImage(systemSymbolName: "thermometer.medium", accessibilityDescription: "TempGuard") {
                img.isTemplate = true
                button.image = img
            }
        }

        popover.contentSize = NSSize(width: 390, height: 550)
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(rootView: TempGuardPopoverView(controller: controller))

        controller.onStatusBarUpdate = { [weak self] temp, status, limit in
            self?.updateStatusItem(temp: temp, status: status, limit: limit)
        }
        controller.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutdown()
    }

    private func updateStatusItem(temp: Double, status: GuardThermalStatus, limit: Double) {
        guard let button = statusItem.button else { return }

        let symbolName: String
        let textColor: NSColor

        switch status {
        case .emergencyCooling:
            symbolName = "flame.fill"
            textColor = .systemRed
        case .throttling:
            symbolName = "shield.lefthalf.filled"
            textColor = .systemOrange
        case .warning:
            symbolName = "thermometer.high"
            textColor = .systemOrange
        case .normal:
            symbolName = "thermometer.medium"
            textColor = temp >= limit - 5.0 ? .systemOrange : .labelColor
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: status.isActiveProtection ? .bold : .medium)
        let titleText = String(format: " %.1f°C", temp)
        button.attributedTitle = NSAttributedString(
            string: titleText,
            attributes: [
                .font: font,
                .foregroundColor: textColor
            ]
        )

        if let baseImg = NSImage(systemSymbolName: symbolName, accessibilityDescription: "CPU Temperature") {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            if status.isActiveProtection || status == .warning {
                let colored = baseImg.withSymbolConfiguration(config.applying(.init(paletteColors: [textColor])))
                colored?.isTemplate = false
                button.image = colored ?? baseImg
            } else {
                let configured = baseImg.withSymbolConfiguration(config)
                configured?.isTemplate = true
                button.image = configured ?? baseImg
            }
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

@main
struct TempGuardAppMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
