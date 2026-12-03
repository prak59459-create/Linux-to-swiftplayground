// CommandLibrary.swift
// Ready-made commands so the machine can be used by tapping only.

import Foundation
#if canImport(Combine)
import Combine
#endif

struct QuickCommand: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var command: String
    var icon: String = "chevron.right.square"
    /// Send Enter after the command (otherwise it is only typed, for editing).
    var run: Bool = true
    /// The command shows something on the graphical display (switch to it).
    var showsDisplay: Bool = false
}

struct CommandSection: Identifiable {
    var id: String { return title }
    var title: String
    var icon: String
    var commands: [QuickCommand]
}

enum CommandLibrary {
    static func cmd(_ title: String, _ command: String, _ icon: String, run: Bool = true, display: Bool = false) -> QuickCommand {
        return QuickCommand(title: title, command: command, icon: icon, run: run, showsDisplay: display)
    }

    static let sections: [CommandSection] = [
        CommandSection(title: "よく使う", icon: "star", commands: [
            cmd("ファイル一覧", "ls -la", "list.bullet"),
            cmd("ひとつ上へ", "cd ..", "arrow.up.doc"),
            cmd("ホームへ", "cd ~", "house"),
            cmd("いまの場所", "pwd", "location"),
            cmd("画面を消去", "clear", "eraser"),
            cmd("システム情報", "fastfetch", "info.circle"),
            cmd("動作中のプロセス", "htop", "chart.bar"),
            cmd("ファイルマネージャ (mc)", "command -v mc >/dev/null || apk add mc; mc", "folder"),
        ]),
        CommandSection(title: "iPadとの共有フォルダ", icon: "externaldrive.connected.to.line.below", commands: [
            cmd("共有フォルダへ移動", "cd /mnt/host && ls -la", "folder.badge.person.crop"),
            cmd("共有フォルダを再マウント", "mkdir -p /mnt/host; mount -t 9p -o trans=virtio,version=9p2000.L hostshare /mnt/host; ls /mnt/host", "arrow.clockwise"),
        ]),
        CommandSection(title: "パッケージ", icon: "shippingbox", commands: [
            cmd("一覧を更新", "apk update", "arrow.triangle.2.circlepath"),
            cmd("すべて更新", "apk upgrade", "arrow.up.circle"),
            cmd("インストール済み", "apk info | sort | xargs", "checklist"),
            cmd("検索…", "apk search ", "magnifyingglass", run: false),
        ]),
        CommandSection(title: "デスクトップ (GUI)", icon: "macwindow", commands: [
            cmd("デスクトップを導入", "setup-desktop", "square.and.arrow.down"),
            cmd("デスクトップを起動", "(startx -- vt1 > /tmp/startx.log 2>&1 &)", "play.rectangle", display: true),
            cmd("デスクトップを終了", "pkill Xorg", "stop.circle"),
        ]),
        CommandSection(title: "システム", icon: "gearshape.2", commands: [
            cmd("ディスク使用量", "df -h", "internaldrive"),
            cmd("メモリ", "free -m", "memorychip"),
            cmd("ネットワーク", "ip addr; ip route", "network"),
            cmd("接続テスト", "ping -c 3 10.0.2.2 && wget -q --spider https://dl-cdn.alpinelinux.org && echo インターネット接続OK", "wifi"),
            cmd("カーネルログ", "dmesg | tail -30", "doc.text"),
            cmd("サービス一覧", "rc-status", "list.dash"),
            cmd("全CPUに負荷 (20秒, MIPS測定)", "n=$(nproc); echo \"${n}個のCPUで20秒間 sha256sum を動かします (MIPSの表示を見てください)\"; i=0; while [ $i -lt $n ]; do timeout 20 sha256sum /dev/zero & i=$((i+1)); done; wait; echo 終了", "speedometer"),
            cmd("ディスクを拡張", "resize-rootfs", "arrow.up.left.and.arrow.down.right"),
            cmd("再起動", "reboot", "arrow.clockwise"),
            cmd("シャットダウン", "poweroff", "power"),
        ]),
        CommandSection(title: "インストーラ (ISOから起動したとき)", icon: "opticaldisc", commands: [
            cmd("Alpine をインストール", "setup-alpine", "square.and.arrow.down.on.square"),
            cmd("rootでログイン", "root", "person.crop.circle"),
        ]),
    ]

    /// Packages offered in the one-tap installer list (Alpine package names).
    static let packages: [(name: String, title: String)] = [
        ("python3 py3-pip", "Python 3"),
        ("git", "Git"),
        ("nodejs npm", "Node.js"),
        ("build-base", "C/C++ コンパイラ (gcc, make)"),
        ("go", "Go"),
        ("rust cargo", "Rust"),
        ("ruby", "Ruby"),
        ("lua5.4", "Lua"),
        ("sqlite", "SQLite"),
        ("vim", "Vim"),
        ("nano", "nano"),
        ("emacs-nox", "Emacs"),
        ("mc", "Midnight Commander (ファイル操作)"),
        ("htop", "htop"),
        ("tmux", "tmux"),
        ("w3m", "w3m (テキストWebブラウザ)"),
        ("lynx", "Lynx (テキストWebブラウザ)"),
        ("curl wget", "curl / wget"),
        ("openssh", "OpenSSH"),
        ("zsh", "zsh"),
        ("fish", "fish"),
        ("ffmpeg", "FFmpeg"),
        ("imagemagick", "ImageMagick"),
        ("cmatrix", "cmatrix"),
        ("sl", "sl"),
    ]

    /// Shell-quote a word if needed.
    static func quote(_ s: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-+~@%:,=")
        if !s.isEmpty && s.unicodeScalars.allSatisfy({ safe.contains($0) }) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// User-defined commands, stored in UserDefaults.
final class CustomCommandStore: ObservableObject {
    static let shared = CustomCommandStore()
    @Published private(set) var commands: [QuickCommand] = []
    private let key = "customCommands"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key), let list = try? JSONDecoder().decode([QuickCommand].self, from: data) {
            commands = list
        }
    }

    func add(_ c: QuickCommand) {
        commands.append(c)
        persist()
    }

    func update(_ c: QuickCommand) {
        if let i = commands.firstIndex(where: { $0.id == c.id }) {
            commands[i] = c
            persist()
        }
    }

    func remove(_ id: UUID) {
        commands.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(commands) {
            defaults.set(data, forKey: key)
        }
    }
}

/// A word the user tapped in the terminal, with what it looks like.
struct TappedWord: Identifiable, Equatable {
    enum Kind { case directory, executable, link, url, other }
    var id = UUID()
    var text: String
    var kind: Kind

    struct Action: Identifiable {
        var id: String { return title }
        var title: String
        var command: String
        var run: Bool
        /// Open this address on the iPad instead of sending a command.
        var hostURL: URL? = nil
    }

    var kindTitle: String {
        switch kind {
        case .directory: return "フォルダ"
        case .executable: return "実行ファイル"
        case .link: return "リンク"
        case .url: return "Webアドレス"
        case .other: return "ファイル / 文字"
        }
    }

    var icon: String {
        switch kind {
        case .directory: return "folder"
        case .executable: return "gearshape"
        case .link: return "link"
        case .url: return "globe"
        case .other: return "doc.text"
        }
    }

    /// Suggested actions for the word.
    var actions: [Action] {
        let q = CommandLibrary.quote(text)
        var list = [Action]()
        switch kind {
        case .directory:
            list.append(Action(title: "このフォルダへ移動 (cd)", command: "cd \(q) && ls -la", run: true))
            list.append(Action(title: "中身を見る (ls)", command: "ls -la \(q)", run: true))
        case .executable:
            let path = text.contains("/") ? q : "./" + q
            list.append(Action(title: "実行する", command: path, run: true))
            list.append(Action(title: "内容を見る (less)", command: "less \(q)", run: true))
        case .link:
            list.append(Action(title: "リンク先へ移動 (cd)", command: "cd \(q) && ls -la", run: true))
            list.append(Action(title: "リンク先を表示", command: "ls -la \(q); readlink -f \(q)", run: true))
        case .url:
            if let u = URL(string: text) {
                list.append(Action(title: "Safariで開く", command: "", run: false, hostURL: u))
            }
            list.append(Action(title: "ダウンロード (wget)", command: "wget \(q)", run: true))
            list.append(Action(title: "テキストブラウザで開く (w3m)", command: "command -v w3m >/dev/null || apk add w3m; w3m \(q)", run: true))
        case .other:
            list.append(Action(title: "内容を見る (less)", command: "less \(q)", run: true))
            list.append(Action(title: "編集する (nano)", command: "nano \(q)", run: true))
            list.append(Action(title: "ファイルの種類 (file)", command: "file \(q)", run: true))
        }
        list.append(Action(title: "文字として入力", command: text, run: false))
        return list
    }
}
