//
//  KeyboardShortcutsView.swift
//  Volume Control
//
//  The contents of the Keyboard Shortcuts window, in the grouped form style
//  of macOS's settings windows. KeyboardShortcutsWindowController (Objective-C)
//  owns the window, checks the shortcuts and saves them; this file draws the
//  form and records the keys.
//

import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem
import SwiftUI

/// What the form shows, set by KeyboardShortcutsWindowController, and what
/// the user does in it, passed back through the closures.
@objc(KeyboardShortcutsModel) @MainActor
public final class KeyboardShortcutsModel: NSObject, ObservableObject {
    @objc public var respondsToVolumeKeys = true { willSet { objectWillChange.send() } }
    /// Why the volume keys may not reach Volume Control; empty when nothing
    /// takes them.
    @objc public var warning = "" { willSet { objectWillChange.send() } }
    /// The web page that explains how to solve it; empty when there is none.
    @objc public var warningHelpURL = "" { willSet { objectWillChange.send() } }
    /// The reason the last shortcut was refused; empty when there is none.
    @objc public var status = "" { willSet { objectWillChange.send() } }
    private var texts: [Int32: String] = [:]

    /// The user ticked or unticked "Respond to the volume keys".
    @objc public var onRespondsToVolumeKeysChanged: ((Bool) -> Void)?
    /// Keys recorded for an action (nil removes its shortcut), as
    /// @{@"keyCode", @"modifiers"} with Carbon modifiers. Returns YES when
    /// they are accepted.
    @objc public var onShortcut: ((NSDictionary?, Int32) -> Bool)?
    /// YES while a field records.
    @objc public var onRecordingChanged: ((Bool) -> Void)?

    private var recordingKeys: Set<Int32> = []

    /// The shortcut of an action as text, e.g. "⌃⌘↑"; nil for none.
    @objc public func setShortcutText(_ text: String?, forKey key: Int32) {
        objectWillChange.send()
        texts[key] = text
    }

    func text(forKey key: Int32) -> String? { texts[key] }

    func setRecording(_ recording: Bool, forKey key: Int32) {
        let before = !recordingKeys.isEmpty
        if recording { recordingKeys.insert(key) } else { recordingKeys.remove(key) }
        if before != !recordingKeys.isEmpty { onRecordingChanged?(!recordingKeys.isEmpty) }
    }

    /// The form inside a view controller, for the window's content.
    @objc public func makeViewController() -> NSViewController {
        let controller = NSHostingController(rootView: KeyboardShortcutsView(model: self))
        controller.sizingOptions = .preferredContentSize
        return controller
    }
}

struct KeyboardShortcutsView: View {
    @ObservedObject var model: KeyboardShortcutsModel

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { model.respondsToVolumeKeys },
                                     set: { model.onRespondsToVolumeKeysChanged?($0) })) {
                    Text("Respond to the volume keys")
                    Text("When off, macOS handles the volume keys, and Volume Control responds only to the shortcuts below.")
                }
                if !model.warning.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(model.warning, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        if let url = URL(string: model.warningHelpURL) {
                            Link("Learn how...", destination: url)
                        }
                    }
                }
            }

            Section {
                row("Volume up", key: Int32(NX_KEYTYPE_SOUND_UP))
                row("Volume down", key: Int32(NX_KEYTYPE_SOUND_DOWN))
                row("Mute", key: Int32(NX_KEYTYPE_MUTE))
            } header: {
                Text("Shortcuts")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if !model.status.isEmpty {
                        Text(model.status).foregroundColor(.red)
                    }
                    Text("Click a field and press the keys. A shortcut needs ⌘, ⌥ or ⌃, unless its key is a function key. Escape cancels; Delete removes the shortcut. Holding a shortcut changes the volume continuously, as holding a volume key does.")
                        .foregroundColor(.secondary)
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        // The window grows to fit the form instead of scrolling it.
        .scrollDisabled(true)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }

    // An HStack centred vertically rather than LabeledContent, which aligns
    // the title with the field's first text baseline; the field has none.
    private func row(_ title: String, key: Int32) -> some View {
        HStack(spacing: 6) {
            Text(title)
            Spacer()
            ShortcutRecorder(text: model.text(forKey: key),
                             onShortcut: { model.onShortcut?($0, key) ?? false },
                             onRecordingChanged: { model.setRecording($0, forKey: key) })
                .frame(width: 150, height: 22)
            Button {
                _ = model.onShortcut?(nil, key)
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tertiary)
            .help("Remove shortcut")
            .disabled(model.text(forKey: key) == nil)
        }
    }
}

// MARK: - Recording field

private struct ShortcutRecorder: NSViewRepresentable {
    var text: String?
    var onShortcut: (NSDictionary?) -> Bool
    var onRecordingChanged: (Bool) -> Void

    func makeNSView(context: Context) -> ShortcutRecorderView {
        let view = ShortcutRecorderView()
        update(view)
        return view
    }

    func updateNSView(_ view: ShortcutRecorderView, context: Context) {
        update(view)
    }

    private func update(_ view: ShortcutRecorderView) {
        view.text = text
        view.onShortcut = onShortcut
        view.onRecordingChanged = onRecordingChanged
    }
}

/// Shows a shortcut; click it and press keys to record a new one. Escape
/// cancels, Delete removes the shortcut.
final class ShortcutRecorderView: NSView {
    var text: String? { didSet { needsDisplay = true } }
    var onShortcut: ((NSDictionary?) -> Bool)?
    var onRecordingChanged: ((Bool) -> Void)?

    private var recording = false
    private var liveModifiers: UInt32 = 0

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 150, height: 22) }

    override func becomeFirstResponder() -> Bool {
        recording = true
        liveModifiers = 0
        onRecordingChanged?(true)
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        recording = false
        onRecordingChanged?(false)
        needsDisplay = true
        return true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    private func endRecording() {
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
    }

    override func flagsChanged(with event: NSEvent) {
        liveModifiers = Self.carbonModifiers(event.modifierFlags)
        needsDisplay = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Shortcuts with Command arrive here rather than in keyDown(with:).
        guard recording else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { return super.keyDown(with: event) }
        let modifiers = Self.carbonModifiers(event.modifierFlags)
        let keyCode = Int(event.keyCode)
        if modifiers == 0 && keyCode == kVK_Escape {
            endRecording()
            return
        }
        if modifiers == 0 && (keyCode == kVK_Delete || keyCode == kVK_ForwardDelete) {
            if onShortcut?(nil) == true { endRecording() }
            return
        }
        let shortcut: NSDictionary = ["keyCode": NSNumber(value: event.keyCode),
                                      "modifiers": NSNumber(value: modifiers)]
        if onShortcut?(shortcut) == true { endRecording() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6)
        NSColor.controlBackgroundColor.setFill()
        path.fill()
        (recording ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        path.lineWidth = recording ? 2 : 1
        path.stroke()

        let string: String
        let color: NSColor
        if recording {
            string = liveModifiers != 0 ? Self.modifierSymbols(liveModifiers) : "Type the shortcut"
            color = .secondaryLabelColor
        } else if let text {
            string = text
            color = .labelColor
        } else {
            string = "Click to record"
            color = .tertiaryLabelColor
        }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
                                                         .foregroundColor: color,
                                                         .paragraphStyle: style]
        let height = (string as NSString).size(withAttributes: attributes).height
        (string as NSString).draw(in: NSRect(x: box.minX, y: box.midY - height / 2, width: box.width, height: height),
                                  withAttributes: attributes)
    }

    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var modifiers: UInt32 = 0
        if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        return modifiers
    }

    static func modifierSymbols(_ modifiers: UInt32) -> String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s
    }
}
