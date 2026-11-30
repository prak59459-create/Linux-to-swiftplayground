// ContentView.swift
// Main window: VM list (sidebar) and the selected VM (detail).

import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var store: VMStore
    @State private var selection: UUID?
    @State private var showNewVM = false
    @State private var didAutoCreate = false

    var body: some View {
        NavigationSplitView {
            VMListView(selection: $selection, showNewVM: $showNewVM)
        } detail: {
            if let id = selection, store.config(id) != nil {
                VMDetailView(vmID: id, session: store.session(for: id))
                    .id(id)
            } else {
                WelcomeView(showNewVM: $showNewVM)
            }
        }
        .sheet(isPresented: $showNewVM) {
            NewVMView { newID in
                selection = newID
            }
            .environmentObject(store)
        }
        .overlay {
            if let msg = store.busyMessage {
                BusyOverlay(message: msg, progress: store.busyProgress) {
                    store.cancelDownload()
                }
            }
        }
        .alert("エラー", isPresented: Binding(get: { store.errorMessage != nil },
                                             set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.errorMessage ?? "")
        }
        .onAppear {
            if store.vms.isEmpty && !didAutoCreate {
                didAutoCreate = true
                store.createBundledAlpine { id in
                    if let id = id { selection = id }
                }
            } else if selection == nil {
                selection = store.vms.first?.id
            }
        }
    }
}

struct VMListView: View {
    @EnvironmentObject var store: VMStore
    @Binding var selection: UUID?
    @Binding var showNewVM: Bool
    @State private var pendingDelete: VMConfig?

    var body: some View {
        List(selection: $selection) {
            Section("仮想マシン") {
                ForEach(store.vms) { vm in
                    VMRow(vm: vm, session: store.session(for: vm.id))
                        .contextMenu {
                            Button {
                                store.start(vm.id)
                                selection = vm.id
                            } label: {
                                Label("起動", systemImage: "play.fill")
                            }
                            Button(role: .destructive) {
                                pendingDelete = vm
                            } label: {
                                Label("削除", systemImage: "trash")
                            }
                        }
                }
            }
        }
        .navigationTitle("SwiftLinux")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showNewVM = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .confirmationDialog("仮想マシンを削除しますか？", isPresented: Binding(get: { pendingDelete != nil },
                                                                     set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("削除（ディスクも消去）", role: .destructive) {
                if let vm = pendingDelete {
                    if selection == vm.id { selection = nil }
                    store.delete(vm.id)
                }
                pendingDelete = nil
            }
            Button("キャンセル", role: .cancel) { pendingDelete = nil }
        }
    }
}

struct VMRow: View {
    let vm: VMConfig
    @ObservedObject var session: VMSession

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: vm.icon)
                .font(.title3)
                .foregroundColor(.accentColor)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(vm.name).font(.headline)
                Text("\(vm.memoryMB) MB ・ ディスク \(vm.disks.count) ・ \(vm.boot == .uefi ? "UEFI" : "Direct")")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Circle()
                .fill(session.isRunning ? Color.green : Color.gray.opacity(0.35))
                .frame(width: 10, height: 10)
        }
        .padding(.vertical, 4)
    }
}

struct WelcomeView: View {
    @Binding var showNewVM: Bool

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "cpu")
                .font(.system(size: 64))
                .foregroundColor(.accentColor)
            Text("SwiftLinux")
                .font(.largeTitle.bold())
            Text("Swiftで書かれたRISC-V仮想マシンで本物のLinuxを動かします。\n左のリストから仮想マシンを選ぶか、新しく作成してください。")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
            Button {
                showNewVM = true
            } label: {
                Label("新しい仮想マシン", systemImage: "plus.circle.fill")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(40)
    }
}

struct BusyOverlay: View {
    let message: String
    let progress: Double
    let cancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 16) {
                Text(message)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                ProgressView(value: max(0, min(1, progress)))
                    .frame(width: 260)
                Text("\(Int(progress * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                Button("キャンセル", action: cancel)
                    .font(.callout)
            }
            .padding(28)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color(UIColor.systemBackground)))
            .shadow(radius: 20)
        }
    }
}
