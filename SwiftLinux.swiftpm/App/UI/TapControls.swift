// TapControls.swift
// On-screen controls for using a machine by touch alone: a control pad,
// a tappable UEFI boot menu and actions for words tapped in the terminal.

import SwiftUI
import UIKit

struct PadButton: View {
    let title: String
    var system: String? = nil
    let action: () -> Void

    init(title: String, system: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.system = system
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Group {
                if let s = system {
                    Image(systemName: s)
                        .font(.system(size: 18, weight: .semibold))
                } else {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold, design: .monospaced))
                }
            }
            .frame(width: 48, height: 42)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(Color(UIColor.tertiarySystemBackground).opacity(0.92))
            )
            .foregroundColor(.primary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
    }
}

/// Arrow keys, Enter and the keys menus and pagers ask for.
struct ControlPad: View {
    @ObservedObject var session: VMSession
    var display: Bool

    private func press(_ k: VMSession.PadKey) {
        session.padKey(k, display: display)
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                PadButton(title: "esc") { press(.escape) }
                PadButton(title: "上", system: "arrowtriangle.up.fill") { press(.up) }
                PadButton(title: "tab") { press(.tab) }
            }
            HStack(spacing: 6) {
                PadButton(title: "左", system: "arrowtriangle.left.fill") { press(.left) }
                PadButton(title: "決定 (Enter)", system: "return") { press(.enter) }
                PadButton(title: "右", system: "arrowtriangle.right.fill") { press(.right) }
            }
            HStack(spacing: 6) {
                PadButton(title: "スペース", system: "space") { press(.space) }
                PadButton(title: "下", system: "arrowtriangle.down.fill") { press(.down) }
                PadButton(title: "1文字削除", system: "delete.left") { press(.backspace) }
            }
            HStack(spacing: 6) {
                PadButton(title: "y") { press(.char("y")) }
                PadButton(title: "n") { press(.char("n")) }
                PadButton(title: "q") { press(.char("q")) }
            }
            HStack(spacing: 6) {
                PadButton(title: "前のページ", system: "chevron.up.2") { press(.pageUp) }
                PadButton(title: "^C") { press(.ctrlC) }
                PadButton(title: "次のページ", system: "chevron.down.2") { press(.pageDown) }
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.black.opacity(0.45))
        )
    }
}

/// The firmware's boot choices as buttons.
struct BootMenuOverlay: View {
    @ObservedObject var session: VMSession

    static func icon(_ title: String) -> String {
        let t = title.lowercased()
        if t.hasPrefix("reboot") { return "arrow.clockwise" }
        if t.hasPrefix("power off") { return "power" }
        if t.contains("cd") || t.contains("dvd") || t.contains("iso") { return "opticaldisc" }
        if t.contains("linux kernel") { return "cpu" }
        return "internaldrive"
    }

    private func optionRow(_ i: Int) -> some View {
        let title = session.bootOptions[i]
        let selected = i == session.bootSelection
        return Button {
            session.chooseBootOption(i)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: BootMenuOverlay.icon(title))
                    .frame(width: 24)
                Text(title)
                    .lineLimit(1)
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(selected ? Color.accentColor.opacity(0.25) : Color(UIColor.tertiarySystemBackground))
            )
            .foregroundColor(.primary)
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "power.circle")
                Text("起動するものをタップしてください")
                    .font(.headline)
                Spacer()
            }
            ForEach(0..<session.bootOptions.count, id: \.self) { i in
                optionRow(i)
            }
            Button {
                session.openFirmwareMenu()
            } label: {
                Label("自動起動を止める", systemImage: "pause.circle")
                    .font(.callout)
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
        }
        .padding(16)
        .frame(maxWidth: 560)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(UIColor.secondarySystemBackground).opacity(0.97))
        )
        .shadow(radius: 10)
    }
}

/// Suggested actions for a word tapped in the terminal.
struct WordActionCard: View {
    @ObservedObject var session: VMSession
    let word: TappedWord

    private func actionButton(_ a: TappedWord.Action) -> some View {
        Button {
            if let u = a.hostURL {
                UIApplication.shared.open(u)
            }
            session.perform(a)
        } label: {
            Text(a.title)
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 9)
                        .fill(Color.accentColor.opacity(0.22))
                )
                .foregroundColor(.primary)
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: word.icon)
                Text(word.text)
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                Text(word.kindTitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    session.tappedWord = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 22))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .accessibilityLabel(Text("閉じる"))
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(word.actions) { a in
                        actionButton(a)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 680)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(UIColor.secondarySystemBackground).opacity(0.97))
        )
        .shadow(radius: 8)
    }
}
