// VMDetailView.swift
// The screen of one virtual machine: terminal / graphical display and controls.

import SwiftUI
import UIKit

struct VMDetailView: View {
    @EnvironmentObject var store: VMStore
    let vmID: UUID
    @ObservedObject var session: VMSession
    @State private var showDisplay = false
    @State private var showSettings = false
    @State private var isWide = true
    @State private var commandSheet = false
    @AppStorage("terminalFontSize") private var fontSize: Double = 14
    @AppStorage("showCommandPanel") private var showCommands = true
    @AppStorage("showControlPad") private var showPad = false

    var config: VMConfig? { return store.config(vmID) }

    private func showGraphics() {
        if config?.display == true { showDisplay = true }
    }

    private func toggleCommands() {
        if isWide {
            showCommands.toggle()
        } else {
            commandSheet = true
        }
    }

    private var startButton: some View {
        Button {
            store.start(vmID)
        } label: {
            Label("起動", systemImage: "play.fill")
                .font(.title2.bold())
                .padding(.horizontal, 28)
                .padding(.vertical, 12)
        }
        .buttonStyle(.borderedProminent)
        .padding(.bottom, 20)
    }

    /// Touch controls drawn over the screen. Empty areas let touches through.
    private var overlays: some View {
        VStack(spacing: 12) {
            if let w = session.tappedWord, !showDisplay {
                WordActionCard(session: session, word: w)
            }
            if session.firmwareMenuActive && !session.bootOptions.isEmpty {
                BootMenuOverlay(session: session)
            }
            Spacer()
            HStack(alignment: .bottom) {
                Spacer()
                if !session.isRunning {
                    startButton
                    Spacer()
                } else if showPad {
                    ControlPad(session: session, display: showDisplay)
                }
            }
        }
        .padding(12)
    }

    private var screen: some View {
        ZStack {
            TerminalContainer(session: session, fontSize: CGFloat(fontSize), active: !showDisplay)
                .opacity(showDisplay ? 0 : 1)
            if showDisplay {
                DisplayContainer(session: session)
            }
            overlays
        }
    }

    private var layout: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    screen
                    if isWide && showCommands {
                        Divider()
                        CommandPanel(session: session, onShowDisplay: showGraphics)
                            .frame(width: 300)
                    }
                }
                if !showDisplay {
                    KeyBar(session: session, fontSize: $fontSize, showPad: $showPad)
                } else {
                    DisplayBar(session: session, showPad: $showPad)
                }
            }
            .onAppear {
                isWide = geo.size.width >= 760
            }
            .onChange(of: geo.size.width) { w in
                isWide = w >= 760
            }
        }
    }

    var body: some View {
        layout
            .background(Color.black)
            .navigationTitle(config?.name ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if session.isRunning {
                        Text(String(format: session.usingJIT ? "JIT %.0f MIPS" : "%.0f MIPS", session.mips))
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    if config?.display == true {
                        Picker("表示", selection: $showDisplay) {
                            Image(systemName: "terminal").tag(false)
                            Image(systemName: "display").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 110)
                    }
                    Button {
                        toggleCommands()
                    } label: {
                        Image(systemName: "list.bullet.rectangle")
                    }
                    .accessibilityLabel(Text("コマンド"))
                    if session.isRunning {
                        Menu {
                            Button {
                                session.type("poweroff\n")
                            } label: {
                                Label("シャットダウン（poweroffを送信）", systemImage: "power")
                            }
                            Button {
                                session.reboot()
                            } label: {
                                Label("リセット（再起動）", systemImage: "arrow.clockwise")
                            }
                            Button(role: .destructive) {
                                session.powerOff()
                            } label: {
                                Label("強制終了", systemImage: "xmark.octagon")
                            }
                        } label: {
                            Image(systemName: "power")
                        }
                    } else {
                        Button {
                            store.start(vmID)
                        } label: {
                            Image(systemName: "play.fill")
                        }
                    }
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                if let cfg = config {
                    VMSettingsView(vmID: vmID, initial: cfg)
                        .environmentObject(store)
                }
            }
            .sheet(isPresented: $commandSheet) {
                CommandPanel(session: session, onShowDisplay: showGraphics, onClose: { commandSheet = false })
            }
            .onChange(of: session.isRunning) { running in
                if running, config?.display == true {
                    // Show the console first; users switch to the display when the desktop is up.
                    showDisplay = false
                }
            }
            .onChange(of: showDisplay) { _ in
                session.tappedWord = nil
            }
    }
}

/// Buttons shown below the graphical display.
struct DisplayBar: View {
    @ObservedObject var session: VMSession
    @Binding var showPad: Bool

    var body: some View {
        HStack(spacing: 10) {
            Group {
                BarKey(title: "キーボード", system: "keyboard") {
                    NotificationCenter.default.post(name: .swiftLinuxToggleDisplayKeyboard, object: session.id)
                }
                BarKey(title: "操作パッド", system: "dpad", highlighted: showPad) { showPad.toggle() }
                BarKey(title: "Enter", system: "return") { session.padKey(.enter, display: true) }
                BarKey(title: "esc") { session.padKey(.escape, display: true) }
                BarKey(title: "ctrl", highlighted: session.ctrlLatched) { session.ctrlLatched.toggle() }
                BarKey(title: "tab") { session.padKey(.tab, display: true) }
            }
            Group {
                BarKey(title: "↑") { session.padKey(.up, display: true) }
                BarKey(title: "↓") { session.padKey(.down, display: true) }
                BarKey(title: "←") { session.padKey(.left, display: true) }
                BarKey(title: "→") { session.padKey(.right, display: true) }
            }
            Spacer()
            Text("タップ: クリック / 2本指タップ: 右クリック")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(UIColor.secondarySystemBackground))
    }
}
