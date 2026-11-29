#if os(macOS)
import AppKit
import Core
import PlayerKit
import SwiftUI

/// The player's options on the Mac, as a native menu built when it opens (#354). As a SwiftUI
/// `Menu`, its items were applied again during the player's updates while a video played
/// (about twice a second on some videos), and each time AppKit closed the open submenu: Speed,
/// Quality, Subtitles and Sleep Timer showed for a moment and went. Built here, nothing changes
/// the menu while it's open; it shows the state as it opens, as Mac menus do.
@MainActor enum NativeOptionsMenu {
    static func make(_ model: PlaybackModel) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        menu.addItem(submenu("Speed", PlaybackModel.speeds.map { speed in
            item(model, speed == 1 ? "Normal" : String(format: "%g×", speed), checked: abs(model.engine.speed - speed) < 0.001) {
                model.chooseSpeed(speed)
            }
        }))
        let audio = model.audioTracks
        if audio.count > 1 {
            menu.addItem(submenu("Audio", audio.map { track in
                item(model, PlaybackModel.describe(language: track.language, title: track.title), checked: track.isSelected) {
                    model.chooseAudio(track)
                }
            }))
        }
        if model.hasEnglish || model.showsEnglish {
            menu.addItem(item(model, "English Subtitles", checked: model.showsEnglish) { model.perform(.english) })
        }
        if model.canChooseQuality {
            menu.addItem(submenu("Quality", PlayerSettings.streamQualities.map { quality in
                item(model, quality.name, checked: model.look.maxStreamBitrate == quality.bitrate) { model.chooseQuality(quality.bitrate) }
            }))
        }
        if !model.chapters.isEmpty {
            menu.addItem(item(model, "Previous Chapter", symbol: "backward.end") { model.perform(.previousChapter) })
            menu.addItem(item(model, "Next Chapter", symbol: "forward.end") { model.perform(.nextChapter) })
        }
        menu.addItem(subtitleLook(model))
        menu.addItem(sleep(model))
        let condensed = item(model, "Condensed", checked: model.condensed) { model.setCondensed(!model.condensed) }
        condensed.isEnabled = model.subtitles != nil
        menu.addItem(condensed)
        menu.addItem(item(model, "Pause After Each Line", checked: model.pausesAfterLines) {
            model.setPausesAfterLines(!model.pausesAfterLines)
        })
        return menu
    }

    /// The subtitles' size and height, hiding them until tapped, pausing under the pointer.
    private static func subtitleLook(_ model: PlaybackModel) -> NSMenuItem {
        let look = model.look
        return submenu("Subtitles", [
            submenu("Size", PlayerSettings.subtitleScales.map { size in
                item(model, size.name, checked: look.subtitleScale == size.scale) { model.setLook { $0.subtitleScale = size.scale } }
            }),
            submenu("Position", PlayerSettings.subtitleLifts.map { lift in
                item(model, lift.name, checked: look.subtitleLift == lift.lift) { model.setLook { $0.subtitleLift = lift.lift } }
            }),
            item(model, "Hide Until Tapped", checked: look.concealsSubtitles) { model.setLook { $0.concealsSubtitles.toggle() } },
            item(model, "Pause Under the Pointer", checked: look.pausesOnHover) { model.setLook { $0.pausesOnHover.toggle() } },
        ])
    }

    private static func sleep(_ model: PlaybackModel) -> NSMenuItem {
        let title = switch model.sleepTimer {
        case .minutes(_, let ends)?: "Sleep Timer · \(ends.formatted(date: .omitted, time: .shortened))"
        case .endOfEpisode?: "Sleep Timer · End of Episode"
        case nil: "Sleep Timer"
        }
        var items = [15, 30, 45, 60].map { minutes in item(model, "\(minutes) Minutes") { model.setSleepTimer(minutes: minutes) } }
        items.append(item(model, model.item?.isEpisode == true ? "End of Episode" : "End of Movie") { model.setSleepTimer(.endOfEpisode) })
        if model.sleepTimer != nil {
            items.append(.separator())
            items.append(item(model, "Turn Off") { model.setSleepTimer(nil) })
        }
        return submenu(title, items)
    }

    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        items.forEach(menu.addItem)
        parent.submenu = menu
        return parent
    }

    /// A choice that does nothing once the player has closed (playback ended or the window
    /// closed while the menu was still open).
    private static func item(_ model: PlaybackModel, _ title: String, checked: Bool = false, symbol: String? = nil,
                             _ action: @escaping @MainActor () -> Void) -> NSMenuItem {
        let target = ActionTarget { if !model.isClosed { action() } }
        let item = NSMenuItem(title: title, action: #selector(ActionTarget.run), keyEquivalent: "")
        item.target = target
        // The item holds its target (an item's target is weak).
        item.representedObject = target
        item.state = checked ? .on : .off
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    /// Runs a menu item's closure.
    private final class ActionTarget: NSObject {
        private let action: @MainActor () -> Void

        init(_ action: @escaping @MainActor () -> Void) {
            self.action = action
        }

        @objc func run() { action() }
    }
}

/// The options button on the Mac: the same round button, opening `NativeOptionsMenu` below it.
struct NativeOptionsButton: View {
    let model: PlaybackModel
    @State private var anchor = MenuAnchor.Box()

    var body: some View {
        Button {
            open()
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.title3.weight(.semibold))
                .frame(width: 48, height: 48)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .background { MenuAnchor(box: anchor) }
        .glassEffect(in: .circle)
        .accessibilityLabel("Playback Options")
        .accessibilityIdentifier("player.options")
    }

    /// Opened in the button's action (not dispatched later): the menu runs its own event loop
    /// until it closes, and inside a main-queue block that loop would hold up everything else
    /// on the main actor (mpv's updates, timers) meanwhile.
    private func open() {
        guard let view = anchor.view, view.window != nil else { return }
        let menu = NativeOptionsMenu.make(model)
        // The controls stay up meanwhile: popUp returns once the menu has closed, and the timer
        // that hides them still runs while it's open.
        model.optionsMenuOpen = true
        defer { model.optionsMenuOpen = false }
        // Below the button's left edge.
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.height + 6 : -6), in: view)
    }
}

/// An AppKit view under the button, for placing the menu.
private struct MenuAnchor: NSViewRepresentable {
    final class Box { weak var view: NSView? }
    let box: Box

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        box.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { box.view = view }
}
#endif
