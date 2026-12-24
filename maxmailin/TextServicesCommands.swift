//
//  TextServicesCommands.swift
//  maxmailin
//
//  5.0 A-02 (Apple-standards follow-up from 048028b): the app replaces the
//  Edit menu's `.textEditing` group so ⌘F opens the archive search, and that
//  replacement also removed the system's Spelling and Grammar, Substitutions,
//  Transformations and Speech submenus. They come back here as the standard
//  AppKit actions sent down the responder chain, so they act on whichever
//  text field or text view has focus (and are ignored when none does).
//  The system Find submenu stays out: its ⌘F would sit next to the archive's.
//

import SwiftUI
#if os(macOS)
import AppKit

enum TextServicesCommands {
    struct Item {
        let title: LocalizedStringResource
        let action: Selector
        let shortcut: KeyboardShortcut?
    }

    struct Submenu {
        let title: LocalizedStringResource
        let items: [Item]
    }

    /// The submenus and their AppKit actions, in the system's order.
    static let submenus: [Submenu] = [
        Submenu(title: "Spelling and Grammar", items: [
            Item(title: "Show Spelling and Grammar", action: #selector(NSText.showGuessPanel(_:)),
                 shortcut: KeyboardShortcut(":", modifiers: .command)),
            Item(title: "Check Document Now", action: #selector(NSText.checkSpelling(_:)),
                 shortcut: KeyboardShortcut(";", modifiers: .command)),
        ]),
        Submenu(title: "Substitutions", items: [
            Item(title: "Show Substitutions", action: #selector(NSTextView.orderFrontSubstitutionsPanel(_:)), shortcut: nil),
        ]),
        Submenu(title: "Transformations", items: [
            Item(title: "Make Upper Case", action: #selector(NSResponder.uppercaseWord(_:)), shortcut: nil),
            Item(title: "Make Lower Case", action: #selector(NSResponder.lowercaseWord(_:)), shortcut: nil),
            Item(title: "Capitalize", action: #selector(NSResponder.capitalizeWord(_:)), shortcut: nil),
        ]),
        Submenu(title: "Speech", items: [
            Item(title: "Start Speaking", action: #selector(NSTextView.startSpeaking(_:)), shortcut: nil),
            Item(title: "Stop Speaking", action: #selector(NSTextView.stopSpeaking(_:)), shortcut: nil),
        ]),
    ]

    @ViewBuilder
    static var menus: some View {
        ForEach(submenus.indices, id: \.self) { index in
            let submenu = submenus[index]
            Menu {
                ForEach(submenu.items.indices, id: \.self) { itemIndex in
                    let item = submenu.items[itemIndex]
                    Button {
                        NSApp.sendAction(item.action, to: nil, from: nil)
                    } label: {
                        Text(item.title)
                    }
                    .keyboardShortcut(item.shortcut)
                }
            } label: {
                Text(submenu.title)
            }
        }
    }
}
#endif
