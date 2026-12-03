// VMStore.swift
// The list of virtual machines, their folders on disk, and VM creation helpers.
//
// Layout inside the app's Documents folder:
//   VMs/<uuid>/config.json     machine settings
//   VMs/<uuid>/*.img, *.iso     disks
//   VMs/<uuid>/nvram.bin        UEFI variables
//   Shared/                     default folder shared with the guest (9p)

import Foundation
#if canImport(VMCore)
import VMCore
#endif
#if canImport(Combine)
import Combine
#endif

final class VMStore: ObservableObject {
    @Published private(set) var vms: [VMConfig] = []
    @Published var busyMessage: String? = nil
    @Published var busyProgress: Double = 0
    @Published var errorMessage: String? = nil

    private var sessions: [UUID: VMSession] = [:]
    let documents: URL
    let downloader = Downloader()

    var vmsDirectory: URL { return documents.appendingPathComponent("VMs", isDirectory: true) }
    var sharedDirectory: URL { return documents.appendingPathComponent("Shared", isDirectory: true) }

    init(documents: URL? = nil) {
        let docs = documents ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.documents = docs
        try? FileManager.default.createDirectory(at: vmsDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: sharedDirectory, withIntermediateDirectories: true)
        let readme = sharedDirectory.appendingPathComponent("README.txt")
        if !FileManager.default.fileExists(atPath: readme.path) {
            let text = "このフォルダは仮想マシンの /mnt/host と共有されています。\nThis folder is shared with the virtual machine at /mnt/host.\n"
            try? text.data(using: .utf8)?.write(to: readme)
        }
        load()
    }

    // MARK: - Persistence

    func folder(for id: UUID) -> URL {
        return vmsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func load() {
        var list = [VMConfig]()
        let dirs = (try? FileManager.default.contentsOfDirectory(at: vmsDirectory, includingPropertiesForKeys: nil)) ?? []
        for d in dirs {
            let cfg = d.appendingPathComponent("config.json")
            if let data = try? Data(contentsOf: cfg), let vm = try? JSONDecoder().decode(VMConfig.self, from: data) {
                list.append(vm)
            }
        }
        vms = list.sorted { $0.created < $1.created }
    }

    func save(_ vm: VMConfig) {
        let dir = folder(for: vm.id)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(vm) {
            try? data.write(to: dir.appendingPathComponent("config.json"), options: .atomic)
        }
        if let i = vms.firstIndex(where: { $0.id == vm.id }) { vms[i] = vm } else { vms.append(vm) }
    }

    func config(_ id: UUID) -> VMConfig? {
        return vms.first { $0.id == id }
    }

    func delete(_ id: UUID) {
        if let s = sessions[id] { s.powerOff() }
        sessions.removeValue(forKey: id)
        try? FileManager.default.removeItem(at: folder(for: id))
        vms.removeAll { $0.id == id }
    }

    func session(for id: UUID) -> VMSession {
        if let s = sessions[id] { return s }
        let s = VMSession(id: id)
        sessions[id] = s
        return s
    }

    func start(_ id: UUID) {
        guard let vm = config(id) else { return }
        do {
            try session(for: id).start(config: vm, folder: folder(for: id), defaultShare: sharedDirectory)
        } catch {
            errorMessage = "起動できませんでした: \(error.localizedDescription)"
        }
    }

    // MARK: - Resources

    /// Test hooks: explicit path of the bundled image, and a folder with the
    /// other resources.
    static var resourceOverride: String? = nil
    static var resourceDirectory: String? = nil

    /// Locate a bundled resource (works for SwiftPM resource bundles and the main bundle).
    static func bundledResource(_ name: String, _ ext: String) -> URL? {
        if name == "alpine", let o = resourceOverride { return URL(fileURLWithPath: o) }
        if let dir = resourceDirectory {
            let u = URL(fileURLWithPath: dir).appendingPathComponent(name + "." + ext)
            return FileManager.default.fileExists(atPath: u.path) ? u : nil
        }
        var bundles = [Bundle.main] + Bundle.allBundles + Bundle.allFrameworks
        if let resURL = Bundle.main.resourceURL,
           let items = try? FileManager.default.contentsOfDirectory(at: resURL, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "bundle" {
                if let b = Bundle(url: item) { bundles.append(b) }
            }
        }
        for b in bundles {
            if let u = b.url(forResource: name, withExtension: ext) { return u }
            if let u = b.url(forResource: name, withExtension: ext, subdirectory: "Resources") { return u }
        }
        return nil
    }

    // MARK: - Creating machines

    private func runInBackground(_ message: String, _ work: @escaping (@escaping (Double) -> Void) throws -> Void,
                                 completion: @escaping (Error?) -> Void) {
        busyMessage = message
        busyProgress = 0
        DispatchQueue.global(qos: .userInitiated).async {
            var err: Error? = nil
            do {
                try work { p in DispatchQueue.main.async { self.busyProgress = p } }
            } catch {
                err = error
            }
            DispatchQueue.main.async {
                self.busyMessage = nil
                if let e = err, !(e is CancellationError) { self.errorMessage = e.localizedDescription }
                completion(err)
            }
        }
    }

    /// Create a VM from the bundled Alpine Linux image.
    func createBundledAlpine(name: String = "Alpine Linux", memoryMB: Int = 512, display: Bool = false,
                             diskGB: Int = 4, cpus: Int = VMConfig.defaultCPUs,
                             completion: @escaping (UUID?) -> Void = { _ in }) {
        guard let src = VMStore.bundledResource("alpine", "svmz") else {
            errorMessage = "同梱のAlpineイメージが見つかりません (Resources/alpine.svmz)"
            completion(nil)
            return
        }
        var vm = VMConfig(name: name)
        vm.memoryMB = memoryMB
        vm.cpus = cpus
        vm.display = display
        vm.icon = "mountain.2"
        vm.disks = [VMDiskConfig(fileName: "alpine.img")]
        let dir = folder(for: vm.id)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent("alpine.img").path
        runInBackground("Alpine Linux を展開しています…", { progress in
            try SVMZ.unpack(from: src.path, to: dst, progress: progress)
            let wanted = UInt64(max(diskGB, 4)) << 30
            if let attrs = try? FileManager.default.attributesOfItem(atPath: dst),
               let size = attrs[.size] as? UInt64, size < wanted {
                let fd = open(dst, O_RDWR)
                if fd >= 0 { _ = ftruncate(fd, off_t(wanted)); close(fd) }
            }
        }, completion: { err in
            if err == nil {
                self.save(vm)
                completion(vm.id)
            } else {
                try? FileManager.default.removeItem(at: dir)
                completion(nil)
            }
        })
    }

    /// Create an empty VM with a blank disk (optionally with an installer to download).
    func createEmptyVM(name: String, memoryMB: Int, diskGB: Int, display: Bool, cpus: Int = VMConfig.defaultCPUs) -> VMConfig {
        var vm = VMConfig(name: name)
        vm.memoryMB = memoryMB
        vm.cpus = cpus
        vm.display = display
        if diskGB > 0 {
            let file = "disk0.img"
            if createSparseFile(folder(for: vm.id).appendingPathComponent(file), bytes: UInt64(diskGB) << 30) {
                vm.disks.append(VMDiskConfig(fileName: file))
            }
        }
        save(vm)
        return vm
    }

    @discardableResult
    func createSparseFile(_ url: URL, bytes: UInt64) -> Bool {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_RDWR | O_CREAT, 0o644)
        if fd < 0 { return false }
        defer { close(fd) }
        return ftruncate(fd, off_t(bytes)) == 0
    }

    func addBlankDisk(to id: UUID, sizeGB: Int) {
        guard var vm = config(id) else { return }
        var n = vm.disks.count
        var name = "disk\(n).img"
        while FileManager.default.fileExists(atPath: folder(for: id).appendingPathComponent(name).path) {
            n += 1
            name = "disk\(n).img"
        }
        if createSparseFile(folder(for: id).appendingPathComponent(name), bytes: UInt64(sizeGB) << 30) {
            vm.disks.append(VMDiskConfig(fileName: name))
            save(vm)
        }
    }

    enum ImportKind {
        case cdrom, disk, kernel, initrd, firmware
    }

    /// Copy a file picked by the user into the VM folder.
    func importFile(_ url: URL, to id: UUID, kind: ImportKind, completion: @escaping () -> Void = {}) {
        #if !os(Linux)
        let scoped = url.startAccessingSecurityScopedResource()
        #else
        let scoped = false
        #endif
        var name = url.lastPathComponent
        let dir = folder(for: id)
        var n = 1
        while FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) {
            name = "\(n)-" + url.lastPathComponent
            n += 1
        }
        let dst = dir.appendingPathComponent(name)
        runInBackground("\(url.lastPathComponent) を取り込んでいます…", { _ in
            #if !os(Linux)
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            #endif
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if url.pathExtension.lowercased() == "svmz" {
                try SVMZ.unpack(from: url.path, to: dst.deletingPathExtension().appendingPathExtension("img").path)
            } else {
                try FileManager.default.copyItem(at: url, to: dst)
            }
        }, completion: { err in
            guard err == nil, var vm = self.config(id) else { completion(); return }
            let stored = url.pathExtension.lowercased() == "svmz" ? dst.deletingPathExtension().appendingPathExtension("img").lastPathComponent : name
            switch kind {
            case .cdrom: vm.disks.append(VMDiskConfig(fileName: stored, readOnly: true, isCDROM: true))
            case .disk: vm.disks.append(VMDiskConfig(fileName: stored))
            case .kernel: vm.kernelFile = stored
            case .initrd: vm.initrdFile = stored
            case .firmware: vm.firmwareFile = stored
            }
            self.save(vm)
            completion()
        })
    }

    func removeDisk(_ diskID: UUID, from id: UUID, deleteFile: Bool) {
        guard var vm = config(id), let d = vm.disks.first(where: { $0.id == diskID }) else { return }
        vm.disks.removeAll { $0.id == diskID }
        if deleteFile { try? FileManager.default.removeItem(at: folder(for: id).appendingPathComponent(d.fileName)) }
        save(vm)
    }

    func resetNVRAM(_ id: UUID) {
        try? FileManager.default.removeItem(at: folder(for: id).appendingPathComponent("nvram.bin"))
    }

    /// Size on disk (allocated) of a VM folder in bytes.
    func diskUsage(_ id: UUID) -> UInt64 {
        var total: UInt64 = 0
        let dir = folder(for: id)
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] {
            var st = stat()
            if stat(dir.appendingPathComponent(f).path, &st) == 0 { total += UInt64(st.st_blocks) * 512 }
        }
        return total
    }

    // MARK: - Downloads

    /// Download an OS from the catalog: an installer is attached as a CD-ROM,
    /// a ready-made disk image is unpacked into the machine's first disk.
    func downloadInstaller(_ entry: OSCatalogEntry, to id: UUID, completion: @escaping (Bool) -> Void = { _ in }) {
        busyMessage = "\(entry.name) をダウンロードしています…"
        busyProgress = 0
        downloader.resolve(entry) { [weak self] url in
            guard let self = self else { return }
            guard let url = url else {
                self.busyMessage = nil
                self.errorMessage = "ダウンロードURLを取得できませんでした"
                completion(false)
                return
            }
            let dst = self.folder(for: id).appendingPathComponent(url.lastPathComponent)
            self.downloader.download(url, to: dst, progress: { p in
                self.busyProgress = p
            }, completion: { err in
                self.busyMessage = nil
                if let e = err {
                    self.errorMessage = "ダウンロード失敗: \(e.localizedDescription)"
                    completion(false)
                    return
                }
                if entry.diskImage {
                    self.installDiskImage(dst, to: id, completion: completion)
                    return
                }
                if var vm = self.config(id) {
                    vm.disks.append(VMDiskConfig(fileName: dst.lastPathComponent, readOnly: true, isCDROM: true))
                    self.save(vm)
                }
                completion(true)
            })
        }
    }

    /// Unpack a downloaded .xz disk image into the machine's disk0.img (kept at
    /// least as large as the blank disk made for it) and delete the download.
    func installDiskImage(_ xz: URL, to id: UUID, completion: @escaping (Bool) -> Void = { _ in }) {
        let disk = folder(for: id).appendingPathComponent("disk0.img")
        let minimum = ((try? FileManager.default.attributesOfItem(atPath: disk.path))?[.size] as? UInt64) ?? 0
        unpackCancelled.value = false
        let cancelled = unpackCancelled
        runInBackground("ディスクイメージを展開しています…", { progress in
            defer { try? FileManager.default.removeItem(at: xz) }
            try XZ.unpack(from: xz.path, to: disk.path, minimumSize: minimum,
                          isCancelled: { cancelled.value }, progress: progress)
        }, completion: { err in
            if err != nil {
                // Leave a blank disk rather than a partial image.
                try? FileManager.default.removeItem(at: disk)
                self.createSparseFile(disk, bytes: max(minimum, 1 << 30))
                completion(false)
                return
            }
            if var vm = self.config(id) {
                if !vm.disks.contains(where: { $0.fileName == "disk0.img" }) {
                    vm.disks.insert(VMDiskConfig(fileName: "disk0.img"), at: 0)
                }
                if vm.display { vm.icon = "desktopcomputer" }
                self.save(vm)
            }
            completion(true)
        })
    }

    /// Set from the main thread, read by the unpacking thread.
    final class Flag {
        private let lock = NSLock()
        private var v = false
        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return v }
            set { lock.lock(); v = newValue; lock.unlock() }
        }
    }

    private let unpackCancelled = Flag()

    func cancelDownload() {
        downloader.cancel()
        unpackCancelled.value = true
        busyMessage = nil
    }
}
