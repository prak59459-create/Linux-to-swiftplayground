// NewVMView.swift
// Create a new virtual machine from a template.

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct NewVMView: View {
    @EnvironmentObject var store: VMStore
    @Environment(\.dismiss) private var dismiss
    let onCreated: (UUID) -> Void

    enum Template: String, CaseIterable, Identifiable {
        case bundledAlpine
        case download
        case importImage
        case empty
        var id: String { rawValue }
        var title: String {
            switch self {
            case .bundledAlpine: return "Alpine Linux（内蔵・すぐ起動）"
            case .download: return "OSをダウンロードしてインストール"
            case .importImage: return "ISO / ディスクイメージから"
            case .empty: return "空の仮想マシン"
            }
        }
        var icon: String {
            switch self {
            case .bundledAlpine: return "mountain.2"
            case .download: return "icloud.and.arrow.down"
            case .importImage: return "opticaldisc"
            case .empty: return "square.dashed"
            }
        }
    }

    @State private var template: Template = .bundledAlpine
    @State private var name = "Alpine Linux"
    @State private var memoryMB = 512
    @State private var cpus = VMConfig.defaultCPUs
    @State private var diskGB = 8
    @State private var display = false
    @State private var catalogIndex = 0
    @State private var importAsCD = true
    @State private var showImporter = false

    init(onCreated: @escaping (UUID) -> Void) {
        self.onCreated = onCreated
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("テンプレート") {
                    Picker("テンプレート", selection: $template) {
                        ForEach(Template.allCases) { t in
                            Label(t.title, systemImage: t.icon).tag(t)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                if template == .download {
                    Section("OS") {
                        Picker("OS", selection: $catalogIndex) {
                            ForEach(0..<OSCatalogEntry.all.count, id: \.self) { i in
                                Text(OSCatalogEntry.all[i].name).tag(i)
                            }
                        }
                        Text(OSCatalogEntry.all[catalogIndex].detail)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
                if template == .importImage {
                    Section("イメージの種類") {
                        Picker("種類", selection: $importAsCD) {
                            Text("インストールCD (ISO)").tag(true)
                            Text("起動ディスク (.img/.raw/.svmz)").tag(false)
                        }
                        .pickerStyle(.segmented)
                    }
                }
                Section("仮想マシン") {
                    TextField("名前", text: $name)
                    Picker("メモリ", selection: $memoryMB) {
                        ForEach(VMSettingsView.memoryChoices, id: \.self) { mb in
                            Text(mb >= 1024 ? String(format: "%.1f GB", Double(mb) / 1024) : "\(mb) MB").tag(mb)
                        }
                    }
                    Stepper("CPU: \(cpus) コア", value: $cpus, in: 1...VMConfig.maxCPUs)
                    Stepper("ディスク: \(diskGB) GB", value: $diskGB, in: template == .bundledAlpine ? 4...512 : 1...512)
                    Toggle("グラフィック画面", isOn: $display)
                }
                Section {
                    Text(helpText)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("新しい仮想マシン")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("作成") { create() }
                }
            }
            .onChange(of: template) { t in
                applyDefaults(t)
            }
            .onChange(of: catalogIndex) { _ in
                applyDefaults(template)
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [UTType.item], allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    let vm = store.createEmptyVM(name: name, memoryMB: memoryMB, diskGB: importAsCD ? diskGB : 0, display: display, cpus: cpus)
                    store.importFile(url, to: vm.id, kind: importAsCD ? .cdrom : .disk)
                    onCreated(vm.id)
                    dismiss()
                }
            }
        }
    }

    private var helpText: String {
        switch template {
        case .bundledAlpine:
            return "アプリに同梱された Alpine Linux をすぐに起動できます。apk add で何でも追加できます。"
        case .download:
            if OSCatalogEntry.all[catalogIndex].diskImage {
                return "公式サイトからインストール済みのディスクイメージをダウンロードして展開します。終わったらすぐ起動でき、初回だけ起動に数分かかります。RISC-V 版がない Lubuntu / Puppy Linux の代わりに、同じデスクトップの openSUSE を使えます。"
            }
            return "公式サイトからインストーラISOをダウンロードし、空のディスクと一緒に仮想マシンを作ります。起動後はインストーラの指示に従ってディスクへインストールしてください。"
        case .importImage:
            return "ファイルアプリから RISC-V 64bit 用の ISO やディスクイメージを読み込みます。UEFI で起動できるものに対応しています。"
        case .empty:
            return "空のディスクだけを持つ仮想マシンを作ります。あとから設定でISOやカーネルを追加できます。"
        }
    }

    private func applyDefaults(_ t: Template) {
        switch t {
        case .bundledAlpine:
            name = "Alpine Linux"
            memoryMB = 512
            diskGB = max(diskGB, 4)
        case .download:
            let e = OSCatalogEntry.all[catalogIndex]
            name = e.name.components(separatedBy: " (").first ?? e.name
            memoryMB = e.recommendedMemoryMB
            diskGB = e.recommendedDiskGB
            display = e.display
        case .importImage:
            name = "Linux"
            memoryMB = 1024
            diskGB = 16
        case .empty:
            name = "Linux"
        }
    }

    private func create() {
        switch template {
        case .bundledAlpine:
            store.createBundledAlpine(name: name, memoryMB: memoryMB, display: display, diskGB: diskGB, cpus: cpus) { id in
                if let id = id { onCreated(id) }
            }
            dismiss()
        case .download:
            let entry = OSCatalogEntry.all[catalogIndex]
            let vm = store.createEmptyVM(name: name, memoryMB: memoryMB, diskGB: diskGB, display: display, cpus: cpus)
            store.downloadInstaller(entry, to: vm.id)
            onCreated(vm.id)
            dismiss()
        case .importImage:
            showImporter = true
        case .empty:
            let vm = store.createEmptyVM(name: name, memoryMB: memoryMB, diskGB: diskGB, display: display, cpus: cpus)
            onCreated(vm.id)
            dismiss()
        }
    }
}
