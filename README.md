# SwiftLinux — Swift Playgrounds で本物の Linux を動かす

SwiftLinux は、**Swift だけで書いた RISC-V 64bit 仮想マシン**の上で、無改造の Linux カーネルと
Linux ディストリビューションを iPad の Swift Playgrounds から起動するアプリです。
ファームウェア（UEFI）も Swift で自作しているので、ISO から好きなディストリをインストールしたり、
GUI デスクトップを動かしたりできます。

```
┌──────────────────────── iPad / Swift Playgrounds ────────────────────────┐
│  SwiftUI アプリ: VM 一覧・ターミナル・画面表示・設定・OS ダウンロード    │
├──────────────────────────────────────────────────────────────────────────┤
│  自作 UEFI ファームウェア (Swift)  │  SBI v2.0 (Swift, M モード不要)      │
├──────────────────────────────────────────────────────────────────────────┤
│  RV64GC CPU (M/S/U, Sv39/Sv48, F/D, A, C, Zba/Zbb/Zbs/Zicond/Zicboz, Sstc) │
│  PLIC / CLINT / 16550 UART / Goldfish RTC / virtio-mmio                    │
│  virtio: blk・net(NAT)・rng・9p(ファイル共有)・input(キーボード/タブレット)  │
│  simple-framebuffer / UEFI GOP (グラフィック画面)                          │
└──────────────────────────────────────────────────────────────────────────┘
          ↓ 起動するもの: Linux 6.18 + Alpine Linux（同梱）, Debian, Ubuntu …
```

## スクリーンショット（エミュレータの画面出力）

| 同梱 Alpine（フレームバッファ） | X11 デスクトップ（`setup-desktop`） | Debian 13 インストーラ（自作UEFI→GRUB） |
|---|---|---|
| ![Alpine](docs/alpine-framebuffer.png) | ![X11](docs/x11-desktop.png) | ![Debian](docs/debian-installer.png) |

## できること

- **本物の Linux** が動きます（同梱: Linux 6.18 LTS + Alpine Linux 3.24）。`apk add` で何でも追加できます。
- **マルチコア**: 仮想 CPU を 1〜8 コアにでき、iPad の複数のコアで並列に動きます。
- **自作 UEFI**: Swift で実装した UEFI 2.10 ファームウェア。GPT/MBR/El Torito(ISO)、FAT、GOP、
  ブートマネージャ（起動直後に `Esc` でメニュー）、UEFI 変数（NVRAM、`efibootmgr` 対応）、
  ランタイムサービス（時計・変数・リセット）を備え、GRUB や Linux の EFI スタブをそのまま起動できます。
  公式の Alpine Linux 3.24 riscv64 ISO（ログインまで）と Debian 13 riscv64 netinst ISO
  （GRUB のグラフィカルメニュー → インストーラの言語選択画面まで）が無改造で起動することを確認しています。
  さらに Alpine の ISO から仮想ディスクへインストール（`setup-alpine`／`setup-disk -m sys`）し、
  ISO を外して再起動すると、インストールされた GRUB 2.14 → Alpine の LTS カーネルで起動することも確認済みです。
- **好きな OS を入れる**: アプリ内から Alpine / Debian / Ubuntu / openSUSE の公式インストーラ ISO を
  ダウンロードして仮想ディスクにインストールできます。ファイルアプリから ISO やディスクイメージを
  読み込むこともできます（RISC-V 64bit / UEFI 起動対応のもの）。
- **永続ディスク**: 仮想ディスクはアプリ内に保存され、再起動後も残ります（スパースファイル）。
- **ネットワーク**: ユーザーモード NAT（DHCP・DNS・TCP・UDP・ping）。`apk add` や `curl` が使えます。
  iPad 側のポートをゲストへ転送することもできます（例: iPad:2222 → ゲスト:22）。
- **GUI 画面**: フレームバッファ表示と virtio キーボード／タブレット（タッチ操作、トラックパッド、
  2 本指タップで右クリック）。同梱 Alpine では `setup-desktop` で X11 デスクトップを導入できます。
- **ホストとのファイル共有**: 9P (virtio-9p) で、設定の「フォルダを選択…」でファイルアプリから選んだ
  任意のフォルダ（例: 「このiPad内」に作ったフォルダや iCloud Drive）をゲストの `/mnt/host` に共有します。
  フォルダを選ばない場合はアプリ内の `Shared` フォルダが共有されます。
- **ターミナル**: xterm 互換（256 色・代替画面・マウス・日本語の全角表示）。Esc / Ctrl / 矢印などの
  補助キーバー、ハードウェアキーボード、コピー＆ペースト、スクロールバック対応。
- **タップだけで操作**: キーボードがなくても、コマンドパネル・単語タップの候補・操作パッド・
  起動メニューのボタンで、起動からパッケージ追加・ファイル操作・デスクトップの起動までできます。

## iPad での使い方

1. iPad の Safari でこのリポジトリを開き、**Code → Download ZIP** でダウンロードします。
2. ファイルアプリで ZIP を展開します。
3. `SwiftLinux.swiftpm`（または高速版 `SwiftLinuxFast.swiftpm`）をタップして Swift Playgrounds で開きます。
4. ▶︎（実行）を押します。初回は同梱の Alpine Linux が展開され、仮想マシンが作られます。
5. 「起動」を押すと UEFI → Linux の順に起動し、ターミナルに `root@swiftlinux:~#` が表示されます。

### 2 つのパッケージ

| パッケージ | 内容 |
|---|---|
| `SwiftLinux.swiftpm` | 追加のコンパイラフラグなし。Swift Playgrounds で確実に開けます。Swift Playgrounds は最適化なしでビルドするため速度は控えめです。 |
| `SwiftLinuxFast.swiftpm` | 同じソースを `-Ounchecked` 最適化でビルドする版。数倍〜10 倍程度高速です。Swift Playgrounds のバージョンによっては `unsafeFlags` を受け付けず開けない可能性があります。その場合は通常版を使うか、Mac の Xcode で開いてください。 |

2 つは別アプリ（別のバンドル ID）としてインストールされ、仮想マシンのデータも別々です。

### 速度の目安

Linux 上で計測した値（x86-64 Xeon 2.1GHz × 4 コア、参考値）です。iPad では機種によって変わります。
ゲスト内ベンチマーク（`Tools/bench`）の 1 回分の時間と、そのときの命令実行速度です。

| ビルド | 1 コア | 4 コア（4 本並列の合計） |
|---|---|---|
| 最適化なし（通常版） | 約 40 MIPS（22 秒） | 約 150〜200 MIPS |
| `-Ounchecked`（高速版） | 約 350〜500 MIPS（2.4 秒） | 約 1,300 MIPS |

- **CPU の数**は仮想マシンの設定（⚙︎ →「CPU」）で 1〜8 コアから選べます。新しい仮想マシンは
  iPad のコア数の半分（最大 4）になります。複数のプログラムが同時に動く処理（ビルド、サーバー、
  パッケージのインストールなど）が速くなります。1 つのプログラム単体の速さは変わりません。
- 高速版は命令を 1 度だけ解読して覚えておく方式（デコード済み命令キャッシュ）で動き、
  従来の方式より 1 コアあたり約 2.3 倍速くなっています（ベンチマーク 5.6 秒 → 2.4 秒）。
  iPad のコアはこの計測に使った PC より速いので、8 コアにすると合計 2,000 MIPS 以上が見込めます。
- iPadOS ではアプリが実行中に機械語を生成して実行すること（JIT）も、仮想化機能も使えないため、
  命令を 1 つずつ解釈する方式になります。そのため本物の CPU 並みの速さ（数千〜1 万 MIPS）にはなりません。
  Debian などの大きなディストリのインストールや GUI デスクトップは時間がかかります。高速版をおすすめします。

## 仮想マシンの操作

- **ターミナル**: 下の補助キーバーの ⌨︎ でソフトウェアキーボードを表示／非表示。`Enter` `⌫` `esc` `tab`
  `ctrl`（次の 1 文字に Ctrl）`alt` 矢印 `^C` なども入力できます。`A-`/`A+` ボタンで文字サイズを変更します。
  画面サイズをゲストに伝えるには ⤢ ボタン（`stty cols … rows …` を送信）を押します。
- **画面**（設定で「グラフィック画面」を有効にした場合）: ツールバーで端末と画面を切り替えます。
  タッチ＝左クリック／ドラッグ、2 本指タップ＝右クリック、トラックパッドのスクロール＝ホイール。

### キーボードなし（タップだけ）で使う

- **コマンドパネル**（ツールバーの ☰）: よく使う操作・共有フォルダ・パッケージ管理・デスクトップ・システム操作を
  タップで実行。「ソフトを追加」からは Python や Git などを 1 タップで `apk add` できます。
  よく使うコマンドは「マイコマンド」に登録（長押しで編集・削除）。iPad が縦向きなど幅が狭いときはシートで開きます。
- **単語をタップ**: `ls` の結果のフォルダ・ファイル・リンクや Web アドレスをタップすると、
  「このフォルダへ移動」「内容を見る」「編集する」「実行する」「Safari で開く」などの候補が出ます。
- **全画面のプログラム**: `htop` や `mc` などマウス対応のプログラムはタップ＝クリック、スワイプ＝ホイール。
  `less` や `man` はスワイプでスクロールします。
- **操作パッド**（キーバーの ✛）: 矢印・決定（Enter）・esc・tab・スペース・削除・y / n / q・ページ送り・^C。
  メニュー形式のインストーラ（Debian など）もタップだけで進められます。画面（GUI）側でも使えます。
- **起動メニュー**: UEFI が起動先を選んでいる間は、選択肢がボタンで表示されます（タップで起動、
  「自動起動を止める」でメニューを開いたままにできます）。
- **電源**: ⏻ メニューから「シャットダウン（poweroff を送信）」「リセット」「強制終了」。
- **設定**（⚙︎）: メモリ、起動方式（UEFI / Linux 直接起動 / カスタムファームウェア）、ディスクの追加・作成、
  ISO のダウンロード、ネットワークとポート転送、画面解像度、共有フォルダ。

### 同梱 Alpine Linux のヒント

```sh
apk add python3 gcc musl-dev   # パッケージの追加
ls /mnt/host                   # iPad と共有されたフォルダ
setup-desktop && startx        # X11 デスクトップ（画面を有効にして「画面」側で startx）
resize-rootfs                  # 仮想ディスクを大きくしたあとにルートを拡張
```

### 他のディストリをインストールする

1. ＋ →「OSをダウンロードしてインストール」で OS を選ぶ（空のディスク＋インストーラ ISO が用意されます）。
2. 起動するとファームウェアが ISO の `\EFI\BOOT\BOOTRISCV64.EFI`（GRUB など）を起動します。
3. インストーラの指示に従ってディスク（`/dev/vda`）へインストールします。インストーラが UEFI 変数に
   ブートエントリを登録するので、次回からはディスクから起動します。設定で ISO を取り外しても構いません。
4. 起動直後に表示されるボタン（または `Esc`）で自作 UEFI のブートメニューを開き、起動するデバイスを選べます。

## しくみ（技術メモ）

- **CPU** (`Core/CPU`): RV64IMAFDC + Zicsr/Zifencei/Zicntr/Zihintpause/Zba/Zbb/Zbc/Zbs/Zicond/Zicboz/Sstc。
  M/S/U の 3 モード、Sv39/Sv48 のページング（ハードウェア A/D 更新）、ソフトウェア TLB。
  圧縮命令は 64Ki エントリの展開表で 32bit 命令に変換して実行します。浮動小数点は IEEE 754 の
  丸めモードと例外フラグを誤差なし変換（TwoSum / FMA）で再現しています。
  最適化ビルドでは、実行したコードを 4KiB ページごとに 16 バイトのスロット（2 バイト単位）へ解読して保存し、
  以後はそこから実行します（`Decoded.swift` / `HartRun.swift`）。分岐のない部分はスロットを一定の幅で
  たどるので（圧縮命令は別の処理に分けてある）、次の命令の位置がメモリの読み出しを待たずに決まります。ページへの書き込み（CPU のストア、DMA、
  ファームウェア）や FENCE.I で解読結果を捨てるので、自己書き換えコードも正しく動きます。
- **マルチコア** (`Core/CPU/HartSMP.swift`): 仮想 CPU ごとにホストのスレッドで並列に実行します。
  AMO と LR/SC はホストの CAS（比較交換）で原子的に実行し、FENCE はメモリバリアに対応させています。
  SBI の IPI・リモートフェンス（相手の CPU が処理を終えるまで待つ）・HSM（CPU の起動停止）を実装し、
  PLIC は CPU ごとのコンテキストを持ちます。デバイスへのアクセスはロックで直列化しています。
- **ボード** (`Core/Machine`): QEMU の `virt` マシンと互換のメモリマップ（DRAM 0x8000_0000、
  UART 0x1000_0000、PLIC 0x0C00_0000、CLINT 0x0200_0000 …）。デバイスツリーは Swift で生成します。
- **SBI** (`Core/Firmware/SBI.swift`): BASE/TIME/IPI/RFENCE/HSM/SRST/DBCN を Swift で実装し、
  OpenSBI なしで S モードのカーネルを起動します。M モードも実装済みで、起動方式「カスタムファームウェア」では
  本物の OpenSBI (fw_jump) → Linux の起動も確認済みです（ペイロード=カーネル、initrd も指定可）。
- **UEFI** (`Core/UEFI`): サービステーブルやプロトコル構造体はゲストメモリ上に本物と同じ形で置き、
  関数ポインタだけを RAM 外の「ゲート」領域に向けています。ゲストがゲートへジャンプすると
  エミュレータが Swift の実装を呼び出し、`ra` へ戻ります。PE/COFF ローダ、FAT、GPT/MBR、El Torito、
  GOP、LoadFile2(initrd)、RNG、RISCV_EFI_BOOT_PROTOCOL、SetVirtualAddressMap を実装しています。
- **ネットワーク** (`Core/Net`): Ethernet/ARP/IPv4/TCP/UDP/ICMP/DHCP を Swift で処理し、
  TCP/UDP は iPad の BSD ソケットに中継します（特権不要）。DNS は iPad のリゾルバで解決します。
- **ディスクイメージ**: 同梱イメージは 1MiB ごとに DEFLATE 圧縮しゼロ領域を省いた独自の
  スパース形式 `.svmz`（`scripts/svmz.py`）です。展開は Swift の inflate 実装（iOS では Compression.framework）で行います。

## 開発者向け（Linux / macOS のコマンドライン）

```sh
swift build -c release
.build/release/rvemu -uefi -drive disk.img -m 512                     # UEFI で起動
.build/release/rvemu -kernel Image -initrd initrd.gz -append "console=ttyS0"   # 直接起動
.build/release/rvemu -uefi -cdrom alpine-standard-riscv64.iso -m 512   # ISO から起動
```

主なオプション: `-m MB`、`-drive file`、`-cdrom file`、`-nonet`、`-share dir`、`-display 1024x768`、
`-screenshot out.png`、`-nvram file`、`-bios fw.bin`（M モードファームウェア）。

- `guest/kernel/swiftvm.config` — 同梱カーネルの設定（riscv `defconfig` に追加するフラグメント）
- `guest/alpine/overlay` — 同梱 Alpine に追加するファイル
- `scripts/build-alpine-image.sh` — カーネルと Alpine から同梱ディスクを作る（エミュレータ自身でパッケージを導入）
- `scripts/make-fast-variant.sh` — `SwiftLinuxFast.swiftpm` を生成
- `Tools/uicheck/check.sh` — iOS 用 UI コードを Linux 上でスタブに対して型チェック
- `swift build && .build/debug/rvemu apptest /tmp/docs SwiftLinux.swiftpm/Resources/alpine.svmz` —
  アプリのモデル層（VM 作成 → 起動メニューをタップ → ターミナルでコマンド実行 → `ls` の結果のフォルダを
  タップして移動 → `htop` でマウス対応を確認）を通しテスト
- `.build/debug/rvemu taptest` — 単語タップの判定とマウス報告のエンコードの単体テスト
- `Tools/bench/run.sh <rvemu> <Image> <rootfs> [-smp 4]` — カーネルと initramfs を起動してゲスト内ベンチマーク
  （結果のチェックサム付き）とマルチコアのテスト（`rvsmp`: アトミック操作・ミューテックス・条件変数）を実行。
  `Tools/bench/compare.sh` で複数のエミュレータを複数回ずつ比較。`RVMIPS=1` で 1 秒ごとの MIPS を表示

## 同梱バイナリについて

`Resources/alpine.svmz` には次のものが含まれます。

- Linux カーネル 6.18.66（GPL-2.0）: <https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.66.tar.xz> を
  `guest/kernel/swiftvm.config` で設定してビルドしたもの（無改造）。
- Alpine Linux 3.24 のパッケージ（各パッケージのライセンスに従います）: ソースは
  <https://gitlab.alpinelinux.org/alpine/aports> から入手できます。
