// CommandPanel.swift
// Ready-made commands: everything common can be done by tapping.

import SwiftUI
import UIKit

struct CommandPanel: View {
    @ObservedObject var session: VMSession
    @ObservedObject var custom: CustomCommandStore = CustomCommandStore.shared
    /// Switch the screen to the graphical display (for commands that start a desktop).
    var onShowDisplay: () -> Void
    /// Shown as a close button when the panel is presented as a sheet.
    var onClose: (() -> Void)? = nil
    @State private var editing: QuickCommand? = nil

    private func runCommand(_ c: QuickCommand) {
        session.run(c.command, enter: c.run)
        if c.showsDisplay { onShowDisplay() }
        if c.run, let close = onClose { close() }
    }

    private func commandRow(_ c: QuickCommand) -> some View {
        Button {
            runCommand(c)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: c.icon)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.title)
                        .foregroundColor(.primary)
                    Text(c.command)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if !c.run {
                    Image(systemName: "keyboard")
                        .foregroundColor(.secondary)
                }
            }
        }
        .disabled(!session.isRunning)
    }

    private func packageRow(_ i: Int) -> some View {
        let p = CommandLibrary.packages[i]
        return Button {
            session.run("apk add \(p.name)")
            if let close = onClose { close() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus.circle")
                    .frame(width: 24)
                Text(p.title)
                    .foregroundColor(.primary)
                Spacer()
            }
        }
        .disabled(!session.isRunning)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("コマンド")
                .font(.headline)
            Spacer()
            Button {
                session.fitTerminal()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
            .accessibilityLabel(Text("端末サイズを合わせる"))
            .disabled(!session.isRunning)
            if let close = onClose {
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 20))
                }
                .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// Shown while a full-screen program (editor, pager, mc...) owns the terminal.
    private var busyBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("全画面のプログラムが動いています。終了してからコマンドを使ってください。")
                .font(.caption)
                .foregroundColor(.secondary)
            HStack(spacing: 8) {
                Button("q で終了") { session.run("q", enter: false) }
                Button("Ctrl-C") { session.send([0x03]) }
                Button("Esc") { session.sendSpecial(.escape) }
            }
            .font(.callout)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if session.fullScreenApp && session.isRunning {
                busyBanner
            }
            List {
                Section {
                    ForEach(custom.commands) { c in
                        commandRow(c)
                            .contextMenu {
                                Button {
                                    editing = c
                                } label: {
                                    Label("編集", systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    custom.remove(c.id)
                                } label: {
                                    Label("削除", systemImage: "trash")
                                }
                            }
                    }
                    Button {
                        editing = QuickCommand(title: "", command: "")
                    } label: {
                        Label("コマンドを登録", systemImage: "plus.circle")
                    }
                } header: {
                    Label("マイコマンド (長押しで編集)", systemImage: "person.crop.square")
                }
                ForEach(CommandLibrary.sections) { sec in
                    Section {
                        ForEach(sec.commands) { c in
                            commandRow(c)
                        }
                    } header: {
                        Label(sec.title, systemImage: sec.icon)
                    }
                }
                Section {
                    ForEach(0..<CommandLibrary.packages.count, id: \.self) { i in
                        packageRow(i)
                    }
                } header: {
                    Label("ソフトを追加 (apk add)", systemImage: "plus.app")
                }
            }
        }
        .background(Color(UIColor.systemBackground))
        .sheet(item: $editing) { c in
            CommandEditor(initial: c) { saved in
                var s = saved
                if s.title.isEmpty { s.title = s.command }
                if custom.commands.contains(where: { $0.id == s.id }) {
                    custom.update(s)
                } else {
                    custom.add(s)
                }
            }
        }
    }
}

/// Create or edit one of "my commands".
struct CommandEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var command: QuickCommand
    let isNew: Bool
    let onSave: (QuickCommand) -> Void

    init(initial: QuickCommand, onSave: @escaping (QuickCommand) -> Void) {
        _command = State(initialValue: initial)
        isNew = initial.command.isEmpty
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("名前") {
                    TextField("例: ログを見る", text: $command.title)
                }
                Section("コマンド") {
                    TextField("例: tail -f /var/log/messages", text: $command.command)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 15, design: .monospaced))
                }
                Section {
                    Toggle("タップしたらすぐ実行 (Enter も送る)", isOn: $command.run)
                    Toggle("実行後に画面 (GUI) を表示", isOn: $command.showsDisplay)
                }
            }
            .navigationTitle(isNew ? "コマンドを登録" : "コマンドを編集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(command)
                        dismiss()
                    }
                    .disabled(command.command.isEmpty)
                }
            }
        }
    }
}
