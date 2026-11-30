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
    @AppStorage("terminalFontSize") private var fontSize: Double = 14

    var config: VMConfig? { return store.config(vmID) }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                TerminalContainer(session: session, fontSize: CGFloat(fontSize))
                    .opacity(showDisplay ? 0 : 1)
                if showDisplay {
                    DisplayContainer(session: session)
                }
                if !session.isRunning {
                    Button {
                        store.start(vmID)
                    } label: {
                        Label("起動", systemImage: "play.fill")
                            .font(.title2.bold())
                            .padding(.horizontal, 28)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.bottom, 32)
                }
            }
            if !showDisplay {
                KeyBar(session: session, fontSize: $fontSize)
            } else {
                DisplayBar(session: session)
            }
        }
        .background(Color.black)
        .navigationTitle(config?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if session.isRunning {
                    Text(String(format: "%.0f MIPS", session.mips))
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
        .onChange(of: session.isRunning) { running in
            if running, config?.display == true {
                // Show the console first; users switch to the display when the desktop is up.
                showDisplay = false
            }
        }
    }
}

/// Buttons shown below the graphical display.
struct DisplayBar: View {
    @ObservedObject var session: VMSession

    var body: some View {
        HStack(spacing: 10) {
            BarKey(title: "キーボード", system: "keyboard") {
                NotificationCenter.default.post(name: .swiftLinuxToggleDisplayKeyboard, object: session.id)
            }
            BarKey(title: "esc") { session.displayKey(1, down: true); session.displayKey(1, down: false) }
            BarKey(title: "ctrl", highlighted: session.ctrlLatched) { session.ctrlLatched.toggle() }
            BarKey(title: "tab") { session.displayKey(15, down: true); session.displayKey(15, down: false) }
            BarKey(title: "↑") { session.displayKey(103, down: true); session.displayKey(103, down: false) }
            BarKey(title: "↓") { session.displayKey(108, down: true); session.displayKey(108, down: false) }
            BarKey(title: "←") { session.displayKey(105, down: true); session.displayKey(105, down: false) }
            BarKey(title: "→") { session.displayKey(106, down: true); session.displayKey(106, down: false) }
            Spacer()
            Text("2本指タップ: 右クリック")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(UIColor.secondarySystemBackground))
    }
}
