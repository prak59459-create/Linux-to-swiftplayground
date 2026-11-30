// KeyBar.swift
// Extra keys for the software keyboard (Esc, Ctrl, arrows, symbols...).

import SwiftUI
import UIKit

struct BarKey: View {
    let title: String
    var system: String? = nil
    var highlighted: Bool = false
    let action: () -> Void

    init(title: String, system: String? = nil, highlighted: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.system = system
        self.highlighted = highlighted
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Group {
                if let s = system {
                    Image(systemName: s)
                        .font(.system(size: 15, weight: .medium))
                } else {
                    Text(title)
                        .font(.system(size: 14, weight: .medium, design: .monospaced))
                }
            }
            .frame(minWidth: 34, minHeight: 32)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(highlighted ? Color.accentColor : Color(UIColor.tertiarySystemBackground))
            )
            .foregroundColor(highlighted ? .white : .primary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
    }
}

struct KeyBar: View {
    @ObservedObject var session: VMSession
    @Binding var fontSize: Double
    @Binding var showPad: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Group {
                    BarKey(title: "キーボード", system: "keyboard") {
                        NotificationCenter.default.post(name: .swiftLinuxToggleKeyboard, object: session.id)
                    }
                    BarKey(title: "操作パッド", system: "dpad", highlighted: showPad) { showPad.toggle() }
                    BarKey(title: "Enter", system: "return") { session.padKey(.enter, display: false) }
                    BarKey(title: "1文字削除", system: "delete.left") { session.padKey(.backspace, display: false) }
                    BarKey(title: "スペース", system: "space") { session.padKey(.space, display: false) }
                }
                Group {
                    BarKey(title: "esc") { session.sendSpecial(.escape) }
                    BarKey(title: "tab") { session.sendSpecial(.tab) }
                    BarKey(title: "ctrl", highlighted: session.ctrlLatched) { session.ctrlLatched.toggle() }
                    BarKey(title: "alt", highlighted: session.altLatched) { session.altLatched.toggle() }
                }
                Group {
                    BarKey(title: "←") { session.sendSpecial(.left) }
                    BarKey(title: "↓") { session.sendSpecial(.down) }
                    BarKey(title: "↑") { session.sendSpecial(.up) }
                    BarKey(title: "→") { session.sendSpecial(.right) }
                    BarKey(title: "^C") { session.send([0x03]) }
                    BarKey(title: "^D") { session.send([0x04]) }
                    BarKey(title: "^Z") { session.send([0x1A]) }
                }
                Group {
                    BarKey(title: "|") { session.type("|") }
                    BarKey(title: "/") { session.type("/") }
                    BarKey(title: "-") { session.type("-") }
                    BarKey(title: "~") { session.type("~") }
                    BarKey(title: "$") { session.type("$") }
                    BarKey(title: "*") { session.type("*") }
                    BarKey(title: "&") { session.type("&") }
                    BarKey(title: ">") { session.type(">") }
                }
                Group {
                    BarKey(title: "home") { session.sendSpecial(.home) }
                    BarKey(title: "end") { session.sendSpecial(.end) }
                    BarKey(title: "pgup") { session.sendSpecial(.pageUp) }
                    BarKey(title: "pgdn") { session.sendSpecial(.pageDown) }
                    BarKey(title: "F2") { session.sendSpecial(.function(2)) }
                }
                Divider().frame(height: 24)
                Group {
                    BarKey(title: "コピー", system: "doc.on.doc") {
                        UIPasteboard.general.string = session.terminal.text()
                    }
                    BarKey(title: "ペースト", system: "doc.on.clipboard") {
                        if let s = UIPasteboard.general.string { session.paste(s) }
                    }
                    BarKey(title: "文字を小さく", system: "textformat.size.smaller") {
                        fontSize = max(8, fontSize - 1)
                    }
                    BarKey(title: "文字を大きく", system: "textformat.size.larger") {
                        fontSize = min(32, fontSize + 1)
                    }
                    BarKey(title: "端末サイズを通知", system: "arrow.up.left.and.arrow.down.right") {
                        let t = session.terminal
                        session.type("stty cols \(t.cols) rows \(t.rows)\n")
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(UIColor.secondarySystemBackground))
    }
}
