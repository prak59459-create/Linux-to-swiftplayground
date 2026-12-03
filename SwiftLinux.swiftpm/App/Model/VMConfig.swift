// VMConfig.swift
// Persistent description of a virtual machine.

import Foundation

struct VMDiskConfig: Codable, Identifiable, Hashable {
    var id = UUID()
    /// File name inside the VM folder.
    var fileName: String
    var readOnly: Bool = false
    var isCDROM: Bool = false
}

struct PortForward: Codable, Identifiable, Hashable {
    var id = UUID()
    var hostPort: Int
    var guestPort: Int
}

enum VMBootKind: String, Codable, CaseIterable, Identifiable {
    case uefi
    case linux
    case firmware
    var id: String { rawValue }
    var label: String {
        switch self {
        case .uefi: return "UEFI (自作ファームウェア)"
        case .linux: return "Linuxカーネル直接起動"
        case .firmware: return "カスタムファームウェア (OpenSBI等)"
        }
    }
}

/// Which emulator runs the machine.
enum VMEngineKind: String, Codable, CaseIterable, Identifiable {
    /// The JIT engine when the app has it, otherwise native.
    case auto
    /// WebAssembly engine with a RISC-V -> WebAssembly JIT, run by WebKit.
    case jit
    /// The emulator compiled into the app (multi-core, shared folder).
    case native
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "自動（JIT優先）"
        case .jit: return "JIT（高速・マルチコア）"
        case .native: return "ネイティブ（マルチコア・共有フォルダ）"
        }
    }
}

struct VMConfig: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var memoryMB: Int = 512
    /// Virtual CPUs (nil in configurations saved before this setting existed: 1).
    var cpus: Int? = nil
    var boot: VMBootKind = .uefi
    var kernelFile: String? = nil
    var initrdFile: String? = nil
    var firmwareFile: String? = nil
    var cmdline: String = "console=ttyS0 root=/dev/vda rw"
    var disks: [VMDiskConfig] = []
    var network: Bool = true
    var portForwards: [PortForward] = []
    var display: Bool = false
    var displayWidth: Int = 1024
    var displayHeight: Int = 768
    var shareEnabled: Bool = true
    /// Bookmark of a user-picked folder; nil = the app's "Shared" folder.
    var shareBookmark: Data? = nil
    var shareName: String? = nil
    var icon: String = "server.rack"
    /// Emulator choice (nil in configurations saved before this setting existed: auto).
    var engine: VMEngineKind? = nil
    var created: Date = Date()

    init(name: String) {
        self.name = name
    }

    /// Number of virtual CPUs to run.
    var cpuCount: Int { return max(1, min(VMConfig.maxCPUs, cpus ?? 1)) }

    static let maxCPUs = 8

    var engineKind: VMEngineKind { return engine ?? .auto }

    /// Whether to run with the JIT engine when it is `available`.
    func usesJIT(available: Bool) -> Bool {
        switch engineKind {
        case .auto, .jit: return available
        case .native: return false
        }
    }

    /// Suggested CPU count for new machines: half of the host cores, at most 4.
    static var defaultCPUs: Int {
        return max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
    }
}

/// Built-in list of operating systems that can be downloaded and installed.
struct OSCatalogEntry: Identifiable, Hashable {
    var id: String
    var name: String
    var detail: String
    /// Direct URL of the image, or a directory URL when `checksumFile` is set.
    var url: String
    /// Name of a checksum list in `url` used to discover the current file name.
    var checksumFile: String? = nil
    /// Suffix that identifies the wanted file in the checksum list.
    var match: String? = nil
    var recommendedMemoryMB: Int = 1024
    var recommendedDiskGB: Int = 16
    var display: Bool = false
    /// The file is an .xz compressed disk image with the OS already
    /// installed: it becomes the machine's disk instead of an installer CD.
    var diskImage: Bool = false

    /// Ready-made openSUSE Tumbleweed images for RISC-V (UEFI) with a desktop.
    static func openSUSEDesktop(_ id: String, _ flavor: String, name: String, detail: String,
                                memoryMB: Int) -> OSCatalogEntry {
        return OSCatalogEntry(id: id, name: name,
                              detail: detail + "\nインストール不要で、ダウンロード後すぐ起動します（約2GBのダウンロード、展開後 約6GB）。ログイン: root　パスワード: linux",
                              url: "https://download.opensuse.org/ports/riscv/tumbleweed/appliances/openSUSE-Tumbleweed-RISC-V-\(flavor)-efi.riscv64.raw.xz",
                              recommendedMemoryMB: memoryMB, recommendedDiskGB: 16, display: true, diskImage: true)
    }

    static let all: [OSCatalogEntry] = [
        OSCatalogEntry(id: "alpine", name: "Alpine Linux 3.24 (インストーラISO)",
                       detail: "軽量。setup-alpine でディスクにインストール。setup-desktop で Xfce / LXQt なども入れられます", url:
                        "https://dl-cdn.alpinelinux.org/alpine/v3.24/releases/riscv64/alpine-standard-3.24.4-riscv64.iso",
                       recommendedMemoryMB: 512, recommendedDiskGB: 8),
        openSUSEDesktop("opensuse-icewm", "X11", name: "openSUSE IceWM デスクトップ (最軽量)",
                        detail: "いちばん軽いデスクトップ（IceWM）。Puppy Linux のような軽さ重視の方に",
                        memoryMB: 1536),
        openSUSEDesktop("opensuse-xfce", "XFCE", name: "openSUSE Xfce デスクトップ (Xubuntu と同じ Xfce)",
                        detail: "Xubuntu と同じ Xfce デスクトップ。軽くて使いやすい定番",
                        memoryMB: 2048),
        openSUSEDesktop("opensuse-lxqt", "LXQT", name: "openSUSE LXQt デスクトップ (Lubuntu と同じ LXQt)",
                        detail: "Lubuntu と同じ LXQt デスクトップ。軽量な Qt 製デスクトップ",
                        memoryMB: 2048),
        openSUSEDesktop("opensuse-e20", "E20", name: "openSUSE Enlightenment デスクトップ",
                        detail: "見た目が凝った軽量デスクトップ（Enlightenment）",
                        memoryMB: 2048),
        OSCatalogEntry(id: "debian", name: "Debian 13 (netinst)",
                       detail: "定番ディストリ。インストール中に Xfce / LXQt / LXDE などのデスクトップも選べます（非常に時間がかかります）",
                       url: "https://cdimage.debian.org/debian-cd/current/riscv64/iso-cd/",
                       checksumFile: "SHA256SUMS", match: "riscv64-netinst.iso",
                       recommendedMemoryMB: 1536, recommendedDiskGB: 16, display: true),
        OSCatalogEntry(id: "xubuntu", name: "Xubuntu 26.04 LTS (Xfce デスクトップ)",
                       detail: "軽い Xfce デスクトップの Ubuntu（公式の RISC-V 版 minimal ISO、約3.1GB）。ライブ起動したデスクトップの「Install Xubuntu」でディスクへインストールします。重いのでメモリ 3GB 以上・CPU 4 コアがおすすめ",
                       url: "https://cdimage.ubuntu.com/xubuntu/releases/26.04/release/",
                       checksumFile: "SHA256SUMS", match: "minimal-riscv64.iso",
                       recommendedMemoryMB: 3072, recommendedDiskGB: 24, display: true),
        OSCatalogEntry(id: "ubuntu", name: "Ubuntu Server 26.04 LTS",
                       detail: "Ubuntu サーバー版（最新の LTS）。インストール後に sudo apt install xubuntu-desktop-minimal で Xfce デスクトップにもできます",
                       url: "https://cdimage.ubuntu.com/ubuntu/releases/26.04/release/",
                       checksumFile: "SHA256SUMS", match: "live-server-riscv64.iso",
                       recommendedMemoryMB: 2048, recommendedDiskGB: 16),
        OSCatalogEntry(id: "ubuntu2404", name: "Ubuntu Server 24.04 LTS",
                       detail: "ひとつ前の LTS。インストール後に sudo apt install xubuntu-desktop-minimal（または lubuntu-desktop）で Xubuntu / Lubuntu のデスクトップにできます",
                       url: "https://cdimage.ubuntu.com/ubuntu/releases/24.04/release/",
                       checksumFile: "SHA256SUMS", match: "live-server-riscv64.iso",
                       recommendedMemoryMB: 2048, recommendedDiskGB: 16),
        OSCatalogEntry(id: "opensuse", name: "openSUSE Tumbleweed (NET)",
                       detail: "ローリングリリース。ネットワークインストール",
                       url: "https://download.opensuse.org/ports/riscv/tumbleweed/iso/openSUSE-Tumbleweed-NET-riscv64-Current.iso",
                       recommendedMemoryMB: 2048, recommendedDiskGB: 16),
    ]
}
