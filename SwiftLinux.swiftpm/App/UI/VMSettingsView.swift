// VMSettingsView.swift
// Edit a virtual machine: memory, boot method, disks, network, display, sharing.

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct VMSettingsView: View {
    @EnvironmentObject var store: VMStore
    @Environment(\.dismiss) private var dismiss
    let vmID: UUID
    @State private var vm: VMConfig
    @State private var showImporter = false
    @State private var pickFolder = false
    @State private var importKind: VMStore.ImportKind = .cdrom
    @State private var newDiskGB = 8
    @State private var showCatalog = false
    @State private var confirmDelete = false

    static let memoryChoices = [256, 512, 768, 1024, 1536, 2048, 3072, 4096]
    static let resolutions: [(Int, Int)] = [(640, 480), (800, 600), (1024, 768), (1280, 720), (1280, 800), (1600, 900), (1920, 1080)]

    init(vmID: UUID, initial: VMConfig) {
        self.vmID = vmID
        _vm = State(initialValue: initial)
    }

    private var disks: [VMDiskConfig] { return store.config(vmID)?.disks ?? [] }
    private var latest: VMConfig { return store.config(vmID) ?? vm }

    private var resolutionTag: Binding<Int> {
        Binding(get: {
            VMSettingsView.resolutions.firstIndex { $0.0 == vm.displayWidth && $0.1 == vm.displayHeight } ?? 2
        }, set: { i in
            let r = VMSettingsView.resolutions[max(0, min(i, VMSettingsView.resolutions.count - 1))]
            vm.displayWidth = r.0
            vm.displayHeight = r.1
        })
    }

    var body: some View {
        NavigationStack {
            Form {
                generalSection
                bootSection
                diskSection
                networkSection
                displaySection
                shareSection
                Section {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label("この仮想マシンを削除", systemImage: "trash")
                    }
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        save()
                        dismiss()
                    }
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: pickFolder ? [UTType.folder] : [UTType.item],
                          allowsMultipleSelection: false) { result in
                handleImport(result)
            }
            .sheet(isPresented: $showCatalog) {
                CatalogView { entry in
                    showCatalog = false
                    store.downloadInstaller(entry, to: vmID)
                }
            }
            .confirmationDialog("この仮想マシンとディスクを削除しますか？", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("削除", role: .destructive) {
                    store.delete(vmID)
                    dismiss()
                }
                Button("キャンセル", role: .cancel) {}
            }
        }
    }

    // MARK: Sections

    private var generalSection: some View {
        Section("基本") {
            TextField("名前", text: $vm.name)
            Picker("メモリ", selection: $vm.memoryMB) {
                ForEach(VMSettingsView.memoryChoices, id: \.self) { mb in
                    Text(mb >= 1024 ? String(format: "%.1f GB", Double(mb) / 1024) : "\(mb) MB").tag(mb)
                }
            }
            Picker("エンジン", selection: engineBinding) {
                ForEach(VMEngineKind.allCases) { k in
                    Text(k.label).tag(k)
                }
            }
            if vm.usesJIT(available: VMSession.remoteEngineFactory != nil) {
                Text("JIT: 命令をWebKitでネイティブコードに変換して実行します（最速）。CPUは1コアになり、iPadとのファイル共有は使えません。メモリは最大 2016 MB です（それより多い設定でも 2016 MB で起動します）。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else {
                Stepper("CPU: \(vm.cpuCount) コア", value: cpuBinding, in: 1...VMConfig.maxCPUs)
            }
            if store.session(for: vmID).isRunning {
                Text("変更は次回の起動から有効になります。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var engineBinding: Binding<VMEngineKind> {
        return Binding(get: { vm.engineKind }, set: { vm.engine = $0 })
    }

    private var cpuBinding: Binding<Int> {
        return Binding(get: { vm.cpuCount }, set: { vm.cpus = $0 })
    }

    private var bootSection: some View {
        Section {
            Picker("起動方式", selection: $vm.boot) {
                ForEach(VMBootKind.allCases) { k in
                    Text(k.label).tag(k)
                }
            }
            if vm.boot == .uefi {
                Text("ディスクやISOの \\EFI\\BOOT\\BOOTRISCV64.EFI、またはUEFI変数のブートエントリから起動します。起動直後に Esc でブートメニューを開けます。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Button("UEFI変数 (NVRAM) をリセット") { store.resetNVRAM(vmID) }
            } else {
                if vm.boot == .firmware {
                    fileRow("ファームウェア", latest.firmwareFile, kind: .firmware)
                }
                fileRow(vm.boot == .firmware ? "ペイロード (任意)" : "カーネル (Image)", latest.kernelFile, kind: .kernel)
                fileRow("initrd (任意)", latest.initrdFile, kind: .initrd)
                TextField("カーネルコマンドライン", text: $vm.cmdline)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
            }
        } header: {
            Text("起動")
        }
    }

    private func fileRow(_ title: String, _ file: String?, kind: VMStore.ImportKind) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(file ?? "未設定")
                .foregroundColor(.secondary)
                .lineLimit(1)
            Button("選択…") {
                importKind = kind
                pickFolder = false
                showImporter = true
            }
        }
    }

    private var diskSection: some View {
        Section {
            ForEach(disks) { d in
                HStack {
                    Image(systemName: d.isCDROM ? "opticaldisc" : "internaldrive")
                    Text(d.fileName).lineLimit(1)
                    Spacer()
                    if d.isCDROM {
                        Text("CD-ROM").foregroundColor(.secondary)
                    } else if d.readOnly {
                        Text("読み取り専用").foregroundColor(.secondary)
                    }
                }
                .swipeActions {
                    Button(role: .destructive) {
                        store.removeDisk(d.id, from: vmID, deleteFile: true)
                    } label: {
                        Label("削除", systemImage: "trash")
                    }
                    Button {
                        store.removeDisk(d.id, from: vmID, deleteFile: false)
                    } label: {
                        Label("取り外す", systemImage: "eject")
                    }
                }
            }
            Menu {
                Button("ISOイメージ (CD-ROMとして)") {
                    importKind = .cdrom
                    pickFolder = false
                    showImporter = true
                }
                Button("ディスクイメージ (.img / .raw / .svmz)") {
                    importKind = .disk
                    pickFolder = false
                    showImporter = true
                }
            } label: {
                Label("ファイルから追加…", systemImage: "square.and.arrow.down")
            }
            Button {
                showCatalog = true
            } label: {
                Label("OSインストーラをダウンロード…", systemImage: "icloud.and.arrow.down")
            }
            Stepper("新しいディスクのサイズ: \(newDiskGB) GB", value: $newDiskGB, in: 1...512)
            Button {
                store.addBlankDisk(to: vmID, sizeGB: newDiskGB)
            } label: {
                Label("空のディスクを作成", systemImage: "plus.square")
            }
        } header: {
            Text("ディスク")
        } footer: {
            Text("1台目のディスクが /dev/vda になります。ディスクは使用した分だけ容量を消費します。")
        }
    }

    private var networkSection: some View {
        Section {
            Toggle("ネットワーク (NAT)", isOn: $vm.network)
            ForEach($vm.portForwards) { $pf in
                HStack {
                    Text("iPad")
                    TextField("ホスト", value: $pf.hostPort, format: .number)
                        .keyboardType(.numberPad)
                        .frame(width: 70)
                    Image(systemName: "arrow.right")
                    Text("ゲスト")
                    TextField("ゲスト", value: $pf.guestPort, format: .number)
                        .keyboardType(.numberPad)
                        .frame(width: 70)
                }
            }
            .onDelete { idx in vm.portForwards.remove(atOffsets: idx) }
            Button {
                vm.portForwards.append(PortForward(hostPort: 2222, guestPort: 22))
            } label: {
                Label("ポート転送を追加", systemImage: "plus")
            }
        } header: {
            Text("ネットワーク")
        } footer: {
            Text("ゲストは 10.0.2.15、ゲートウェイ(iPad) は 10.0.2.2 です。ポート転送は iPad の localhost で待ち受けます。")
        }
    }

    private var displaySection: some View {
        Section {
            Toggle("グラフィック画面 (フレームバッファ)", isOn: $vm.display)
            if vm.display {
                Picker("解像度", selection: resolutionTag) {
                    ForEach(0..<VMSettingsView.resolutions.count, id: \.self) { i in
                        Text("\(VMSettingsView.resolutions[i].0) × \(VMSettingsView.resolutions[i].1)").tag(i)
                    }
                }
            }
        } header: {
            Text("画面")
        } footer: {
            Text("有効にするとUEFIのGOPと virtio キーボード/タブレットが使えます。GUIデスクトップの導入例: setup-desktop")
        }
    }

    private var shareSection: some View {
        Section {
            Toggle("iPadとのファイル共有", isOn: $vm.shareEnabled)
            HStack {
                Text("共有フォルダ")
                Spacer()
                Text(vm.shareName ?? "SwiftLinux/Shared")
                    .foregroundColor(.secondary)
            }
            Button("フォルダを選択…") {
                pickFolder = true
                showImporter = true
            }
            if vm.shareBookmark != nil {
                Button("既定の Shared フォルダに戻す") {
                    vm.shareBookmark = nil
                    vm.shareName = nil
                }
            }
        } header: {
            Text("ファイル共有 (9P)")
        } footer: {
            Text("ゲストでは /mnt/host にマウントされます: mount -t 9p -o trans=virtio,version=9p2000.L hostshare /mnt/host")
        }
    }

    // MARK: Actions

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            if pickFolder {
                let ok = url.startAccessingSecurityScopedResource()
                defer { if ok { url.stopAccessingSecurityScopedResource() } }
                if let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                    vm.shareBookmark = data
                    vm.shareName = url.lastPathComponent
                    vm.shareEnabled = true
                }
                pickFolder = false
            } else {
                save()
                store.importFile(url, to: vmID, kind: importKind)
            }
        case .failure(let e):
            store.errorMessage = e.localizedDescription
        }
    }

    private func save() {
        var cfg = latest
        cfg.name = vm.name.isEmpty ? "VM" : vm.name
        cfg.memoryMB = vm.memoryMB
        cfg.cpus = vm.cpus
        cfg.engine = vm.engine
        cfg.boot = vm.boot
        cfg.cmdline = vm.cmdline
        cfg.network = vm.network
        cfg.portForwards = vm.portForwards
        cfg.display = vm.display
        cfg.displayWidth = vm.displayWidth
        cfg.displayHeight = vm.displayHeight
        cfg.shareEnabled = vm.shareEnabled
        cfg.shareBookmark = vm.shareBookmark
        cfg.shareName = vm.shareName
        store.save(cfg)
    }
}

/// List of downloadable operating systems.
struct CatalogView: View {
    @Environment(\.dismiss) private var dismiss
    let onPick: (OSCatalogEntry) -> Void

    var body: some View {
        NavigationStack {
            List(OSCatalogEntry.all) { e in
                Button {
                    onPick(e)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(e.name).font(.headline)
                        Text(e.detail).font(.caption).foregroundColor(.secondary)
                        Text("推奨: メモリ \(e.recommendedMemoryMB) MB / ディスク \(e.recommendedDiskGB) GB")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("OSをダウンロード")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
    }
}
