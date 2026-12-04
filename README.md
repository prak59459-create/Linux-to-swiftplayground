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

| Xubuntu 26.04 ライブデスクトップ（Xfce） | Xubuntu 26.04 インストーラ |
|---|---|
| ![Xubuntu](docs/xubuntu-desktop.png) | ![Xubuntu installer](docs/xubuntu-installer.png) |

## できること

- **本物の Linux** が動きます（同梱: Linux 6.18 LTS + Alpine Linux 3.24）。`apk add` で何でも追加できます。
- **JIT で高速**: RISC-V の命令を WebAssembly に変換し、iPad の WebKit にネイティブコードへコンパイルさせて実行します
  （下の「速度の目安」）。
- **マルチコア**: 仮想 CPU を複数にでき（JIT エンジンは 1〜7 コア、ネイティブエンジンは 1〜8 コア）、
  iPad の複数のコアで並列に動きます。
- **自作 UEFI**: Swift で実装した UEFI 2.10 ファームウェア。GPT/MBR/El Torito(ISO)、FAT、GOP、
  ブートマネージャ（起動直後に `Esc` でメニュー）、UEFI 変数（NVRAM、`efibootmgr` 対応）、
  ランタイムサービス（時計・変数・リセット）を備え、GRUB や Linux の EFI スタブをそのまま起動できます。
  公式の Alpine Linux 3.24 riscv64 ISO（ログインまで）と Debian 13 riscv64 netinst ISO
  （GRUB のグラフィカルメニュー → インストーラの言語選択画面まで）が無改造で起動することを確認しています。
  さらに Alpine の ISO から仮想ディスクへインストール（`setup-alpine`／`setup-disk -m sys`）し、
  ISO を外して再起動すると、インストールされた GRUB 2.14 → Alpine の LTS カーネルで起動することも確認済みです。
- **好きな OS を入れる**: アプリ内から Alpine / Debian / Ubuntu / Xubuntu / openSUSE の公式インストーラ ISO を
  ダウンロードして仮想ディスクにインストールできます。ファイルアプリから ISO やディスクイメージを
  読み込むこともできます（RISC-V 64bit / UEFI 起動対応のもの）。
- **軽量デスクトップをすぐ使う**: openSUSE の RISC-V 版のインストール済みイメージ（IceWM・Xfce・LXQt・
  Enlightenment）をダウンロードするだけで、GUI デスクトップの仮想マシンができます（下の「デスクトップ OS」）。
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
| `SwiftLinux.swiftpm` | 追加のコンパイラフラグなし。Swift Playgrounds で確実に開けます。Swift Playgrounds は最適化なしでビルドしますが、既定の JIT エンジンは最適化済みの WebAssembly なので高速です（ネイティブエンジンを選ぶと低速）。 |
| `SwiftLinuxFast.swiftpm` | 同じソースを `-Ounchecked` 最適化でビルドする版。ネイティブエンジン（マルチコア・ファイル共有）も高速になります。Swift Playgrounds のバージョンによっては `unsafeFlags` を受け付けず開けない可能性があります。その場合は通常版を使うか、Mac の Xcode で開いてください。 |

2 つは別アプリ（別のバンドル ID）としてインストールされ、仮想マシンのデータも別々です。

### 速度の目安（JIT エンジン）

iPadOS ではアプリ自身が機械語を生成して実行すること（JIT）はできませんが、**WebKit（WKWebView）は
JIT を使えます**。SwiftLinux はエミュレータを WebAssembly にコンパイルしたもの（`Resources/engine.svmz`）を
見えない WKWebView の中で動かし、さらに実行中の RISC-V の命令列を **WebAssembly に変換（JIT）** して
WebKit にネイティブコードへコンパイルさせます。仮想マシンは既定でこの **JIT エンジン** で動きます。

Linux 上で計測した値（x86-64 Xeon 2.1GHz、参考値）。ゲスト内ベンチマーク（`Tools/bench`）1 回分の時間です。
JIT エンジンは iPad の WKWebView と同じ系統の JavaScriptCore（WebKitGTK 2.52 の `jsc`）で計測しました。

| エンジン | ベンチマーク | 起動（カーネル→ベンチ開始） |
|---|---|---|
| ネイティブ・最適化なし（通常版のネイティブエンジン） | 16.9 秒 | 7.5 秒 |
| ネイティブ・`-Ounchecked`（高速版のネイティブエンジン） | 1.8〜2.4 秒 | 1.3〜2.3 秒 |
| **JIT エンジン**（通常版・高速版とも） | **0.53〜0.6 秒**（2 回目以降。1 回目は約 1.0 秒） | 1.3〜1.6 秒 |

- ベンチマーク 1 回は約 8.5 億命令で、JIT エンジンでは **約 1,400〜1,600 MIPS**（この Xeon での値）です。
  iPad（Apple M シリーズ）は 1 コアの性能がこの Xeon の約 1.6〜2.6 倍なので、**約 2,300〜4,000 MIPS**
  が目安です（推定値）。
- JIT エンジンはあらかじめ最適化してビルドした WebAssembly なので、**通常版（`SwiftLinux.swiftpm`）でも
  約 30 倍速く**なり、高速版のネイティブエンジンよりも約 3 倍速くなります。2 回目以降は実行した命令の
  99% 以上が JIT で変換されたコードで動きます。
- 変換は、よく通る経路をまとめて 1 つの関数にします（関数呼び出しの展開、ループ、分岐先の取り込み）。
  レジスタは WebAssembly のローカル変数に置き、メモリアクセスはソフトウェア TLB とページごとの
  キャッシュで確認し、浮動小数点の演算も変換します。

**マルチコア（JIT エンジン）**: 仮想 CPU ごとに WebKit の Worker を 1 つ使い、全員で 1 つの
WebAssembly メモリ（共有メモリ）を使って並列に実行します。同じ環境（Xeon・4 コア、Chromium）での計測値:

| 処理（仮想 CPU 4 コア、各コアで 1 つずつ実行） | 合計 MIPS | 1 コアのときとの比 |
|---|---|---|
| ゲスト内ベンチマーク（`Tools/bench`）を 4 つ同時に | 約 3,300（最大） | 約 3.1 倍 |
| `sha256sum /dev/zero` を 4 つ同時に | 約 16,000〜17,000 | 約 4 倍 |
| シェルの空ループ（`while :; do :; done`）を 4 つ同時に | 約 2,000〜2,300 | 約 3.5 倍 |

- 合計の MIPS は「コマンド」→「システム」→「**全CPUに負荷 (20秒, MIPS測定)**」で確かめられます
  （CPU の数だけ `sha256sum` を 20 秒動かします。右上に合計の MIPS が出ます）。
  1 つのプログラムしか動いていないときは 1 コア分の速さです。
- 共有メモリにはページの「クロスオリジン分離」が必要です。アプリは `swiftlinux:` スキームの応答に
  そのためのヘッダを付け、WebKit が分離しない場合は端末内の `127.0.0.1` の HTTP サーバから
  ページを読み込み直します。それもできないときは 1 コアで動きます（ログに表示）。
- iPad の CPU は高性能コアと高効率コアの組み合わせ（A16 は 2 + 4 コア）なので、コア数を増やすほど
  1 コアあたりの伸びは小さくなります。
- **負荷をかけても止まらない**: Swift のコードを動かすためのロック（GIL）は順番待ちのロック（チケットロック）で、
  待っている CPU には頼んだ順に必ず回ってきます（1 つの CPU が取り直し続けてほかの CPU や画面が止まることはありません）。
  待ちにはすべて時間の上限があり、合図を取りこぼしても止まったままにはなりません。画面の転送も、アプリの応答が
  来なければ 3 秒でやり直します。
- **メモリを使いすぎない**: 変換したコード（WebAssembly のモジュールと、WebKit がそこから作る機械語）は
  CPU ごとに上限（6〜32 MB。ゲストのメモリが大きいほど小さくする）を超えると、しばらく使われていないものから捨てます
  （よく使うコードは残るので速さはほぼ変わりません）。捨てたコードがすぐまた必要になるときは、よく通るコードだけを
  変換します。WebKit は Worker のメモリ（ゲストのメモリを含む）と同じくらい新しく確保するまでゴミを回収しないので、
  頻繁に通る処理ではゴミを作らず（時計に BigInt を使わない、など）、ゴミがたまる前に回収させています。
  WebKit（WebKitGTK）で 4〜5 分の高負荷テストをしたときのプロセスのメモリ:

  | ゲストのメモリ・CPU | 変更前 | 変更後 |
  |---|---|---|
  | 512 MB・2 コア | 1.0〜2.2 GB（増減を繰り返す） | 0.8〜1.0 GB |
  | 2 GB・2 コア | — | 0.79〜0.88 GB（一定） |
  | 2 GB・4 コア | — | 0.84〜0.92 GB（一定） |

- エンジンは仮想マシンの設定（⚙︎ →「エンジン」）で選べます。

| エンジン | 内容 |
|---|---|
| 自動（JIT優先） | 既定。JIT エンジンで動かします |
| JIT（高速・マルチコア） | 仮想 CPU は 1〜7 コア（8 を選んでも 7）、メモリは最大 2016 MB（多い設定でも 2016 MB で起動。複数コアでは共有メモリの上限に合わせてさらに減ることがあります）。iPad とのファイル共有（9P）は使えません |
| ネイティブ（マルチコア・共有フォルダ） | アプリに組み込んだエミュレータ。1〜8 コア、ファイル共有あり。高速版なら 4 コアで合計 約 1,300 MIPS |

- JIT エンジンでもディスク・ネットワーク（NAT・ポート転送）・GUI 画面・起動メニューのタップ・
  キーボード／タッチ操作はそのまま使えます。
- **ロックダウンモード**では WebKit の WebAssembly が無効なので、JIT エンジンは使えません（メッセージが出ます）。
  ネイティブを選んでください。
- 初回の起動時に JIT エンジン（約 54MB）をキャッシュに展開します（数秒）。
- マルチコアのネイティブエンジン（高速版）は複数のプログラムが同時に動く処理（ビルドなど）で有利です。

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

### デスクトップ OS（Xubuntu と、Lubuntu / Puppy Linux の代わり）

**Xubuntu 26.04 LTS**（Xfce デスクトップ）は公式の RISC-V 版 minimal ISO をそのまま使えます。
＋ →「OSをダウンロードしてインストール」→「Xubuntu 26.04 LTS」を選ぶと、約 3.1 GB の ISO と空のディスク
（24 GB、スパース）が用意され、起動するとライブのデスクトップが出ます。デスクトップの「Install Xubuntu」で
ディスクへインストールしてください。重いのでメモリ 3 GB 以上・CPU 4 コアがおすすめです。
Ubuntu Server 26.04 / 24.04 LTS をインストールしてから `sudo apt install xubuntu-desktop-minimal` で
Xfce を追加することもできます。

Lubuntu・Puppy Linux には RISC-V 版がないので、同じデスクトップを使える openSUSE Tumbleweed の
RISC-V 版イメージ（公式、UEFI 起動、インストール済み）もカタログに入れています。

| カタログの名前 | デスクトップ | ダウンロード / 展開後 |
|---|---|---|
| openSUSE IceWM デスクトップ (最軽量) | IceWM（いちばん軽い。Puppy Linux の代わりに） | 約 1.8 GB / 約 5.6 GB |
| openSUSE Xfce デスクトップ | Xfce（Xubuntu と同じ） | 約 2.0 GB / 約 6.4 GB |
| openSUSE LXQt デスクトップ | LXQt（Lubuntu と同じ） | 約 1.9 GB / 約 5.8 GB |
| openSUSE Enlightenment デスクトップ | Enlightenment (E20) | 約 2.2 GB / 約 6.3 GB |

1. ＋ →「OSをダウンロードしてインストール」で上のどれかを選んで「作成」。ダウンロードした `.raw.xz` を
   仮想マシンのディスクに展開します（インストール作業は不要。空き部分は容量を使いません）。
2. 起動すると自作 UEFI → GRUB → Linux の順に起動し、画面にログイン画面が出ます。
   初回はディスクの拡張などで数分かかります。
3. ユーザー名 `root`、パスワード `linux` でログインします（ログインしたら `passwd` で変更してください）。

Ubuntu は 25.10 から RISC-V 版のプログラムが RVA23 プロファイル（ベクトル命令 RVV 1.0 など）向けに
作られています。この CPU はそれらの命令（下の「しくみ」）を実装しているので、Ubuntu 25.10 / 26.04 や
Xubuntu 26.04 もそのまま動きます。

### 他のディストリをインストールする

1. ＋ →「OSをダウンロードしてインストール」で OS を選ぶ（空のディスク＋インストーラ ISO が用意されます）。
2. 起動するとファームウェアが ISO の `\EFI\BOOT\BOOTRISCV64.EFI`（GRUB など）を起動します。
3. インストーラの指示に従ってディスク（`/dev/vda`）へインストールします。インストーラが UEFI 変数に
   ブートエントリを登録するので、次回からはディスクから起動します。設定で ISO を取り外しても構いません。
4. 起動直後に表示されるボタン（または `Esc`）で自作 UEFI のブートメニューを開き、起動するデバイスを選べます。

## しくみ（技術メモ）

- **CPU** (`Core/CPU`): RV64IMAFDCV + Zicsr/Zifencei/Zicntr/Zihintpause/Zihintntl/Zba/Zbb/Zbc/Zbs/Zicond/Zicboz/
  Zfa/Zfhmin/Zcb/Zimop/Zcmop/Zawrs/Zkt/Sstc と、ベクトル拡張 V（RVV 1.0、VLEN=128、ELEN=64）+ Zvbb/Zvkb/Zvkt/Zvfhmin。
  RVA23 プロファイル向けにビルドされた Ubuntu 25.10 以降のプログラムが使う命令をそろえてあります
  （ベクトル命令はインタプリタで実行し、レジスタ状態は Linux の VS ビットの仕組みでプロセスごとに保存されます）。
  ベクトル・浮動小数点の命令はランダムに作った 5,000 件以上のテストで QEMU と結果（レジスタ・メモリ・例外フラグ）が
  一致することを確かめています。
  M/S/U の 3 モード、Sv39/Sv48 のページング（ハードウェア A/D 更新）、ソフトウェア TLB。
  圧縮命令は 64Ki エントリの展開表で 32bit 命令に変換して実行します。浮動小数点は IEEE 754 の
  丸めモードと例外フラグを誤差なし変換（TwoSum / FMA）で再現しています。
  最適化ビルドでは、実行したコードを 4KiB ページごとに 16 バイトのスロット（2 バイト単位）へ解読して保存し、
  以後はそこから実行します（`Decoded.swift` / `HartRun.swift`）。分岐のない部分はスロットを一定の幅で
  たどるので（圧縮命令は別の処理に分けてある）、次の命令の位置がメモリの読み出しを待たずに決まります。ページへの書き込み（CPU のストア、DMA、
  ファームウェア）や FENCE.I で解読結果を捨てるので、自己書き換えコードも正しく動きます。
- **JIT エンジン** (`Wasm/Engine`, `Core/CPU/JIT.swift`, `Resources/engine-*.js`, `App/Model/WebEngineCore.swift`,
  `App/UI/JITEngine.swift`): エミュレータを Swift の WebAssembly SDK でビルドし、見えない WKWebView の
  Web Worker で動かします。1,000 回以上実行された入口（変換したコードを捨て続けるときは最大 8 倍まで上げる）から、分岐の先まで含めた命令列（最大 160 命令、
  ページ内の直接ジャンプは先までたどる）を WebAssembly の関数に変換します。ゲストのレジスタは
  WebAssembly のローカル変数に置き、ロード／ストアはソフトウェア TLB を関数内で直接引き、
  先頭へ戻る分岐はループに、関数内の後ろの命令への分岐（if 文・else の飛び越し）は WebAssembly の
  ブロックからの脱出にして、関数の外へ出ずに処理します。変換した関数は 32 個ずつ 1 つのモジュールにまとめて
  WebKit にコンパイルさせ（モジュールごとの固定費が大きいため）、ジャンプキャッシュ付きの
  ディスパッチャが関数から関数へ直接つなぎます。翻訳結果は物理ページごとに持ち、ページへの書き込みで破棄します。
  変換したコードの量には CPU ごとの上限があり、超えると最近使っていないモジュールと表から捨てます（LRU）。
  TLB に見つからなかったときの処理や `rdtime` はディスパッチャの関数にまとめ、各関数のコードを小さくしています。
  ディスクなどのファイルは WASI の呼び出しを `swiftlinux:` スキームへの同期リクエストに変えてアプリが答え
  （`EngineFileServer`、読み出しは 256KB 単位でキャッシュ）、ネットワークはアプリ側の NAT（`NATHost`）が
  別スレッドで処理し、画面は変化した行だけを圧縮して送ります。
  複数の CPU では、CPU ごとの Worker が同じエンジン（共有メモリの WebAssembly）を動かします。
  Swift のランタイムは 1 スレッド用なので、Swift のコードは共有メモリ上のロック（GIL）を持つ Worker
  だけが実行し、変換したコードはロックなしで並列に走ります（TLB の補充や一部の命令の処理のときだけ
  ロックを取ります）。ロックはチケットロック（頼んだ順に回る）で、どの待ちにも時間の上限があります。CSR の多くや浮動小数点の変換も変換したコードの中で処理してロックの回数を減らし、
  ジャンプキャッシュと TLB は 2 ウェイにして、プログラムとライブラリのアドレスがぶつかっても
  追い出し合わないようにしています。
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
- `Tools/uicheck/check.sh` — iOS 用 UI コードを Linux 上でスタブに対して型チェック。
  `OLD_SWIFTC=<Swift 6.0 のツールチェーン>/usr/bin/swiftc` を付けると `Core` を古いコンパイラでも型チェックします
  （iPad の Swift Playgrounds のコンパイラは古いことがあり、新しいコンパイラでは通る長い式で
  「unable to type-check this expression in reasonable time」になることがあるため）
- `swift build && .build/debug/rvemu apptest /tmp/docs SwiftLinux.swiftpm/Resources/alpine.svmz` —
  アプリのモデル層（VM 作成 → 起動メニューをタップ → ターミナルでコマンド実行 → `ls` の結果のフォルダを
  タップして移動 → `htop` でマウス対応を確認）を通しテスト
- `.build/debug/rvemu taptest` — 単語タップの判定とマウス報告のエンコードの単体テスト
- `scripts/build-wasm-engine.sh` — JIT エンジン（WebAssembly）をビルドして `Resources/engine.svmz` を作る
  （Swift の WebAssembly SDK が必要）
- `node Wasm/host/browser-test.cjs <rvemu> <engine.wasm> <disk.img>` — JIT エンジンのページを Chromium で
  動かし、アプリ側（ファイル・ネットワーク）を `rvemu engineserver` / `rvemu natbridge` が担当して、
  起動 → ログイン → コマンド → ゲストからホストへの HTTP 通信 → 電源オフまでを確認
  （`CPUS=4` で 4 コア）
- `node Wasm/host/browser-bench.cjs <rvemu> <engine.wasm> <Image> <initrd> [cpus]` — カーネルと initramfs を
  JIT エンジンのページで起動して MIPS を表示（`SHOW_MIPS=1` で 1 秒ごとの CPU ごとの MIPS とロックの回数）
- `RVJIT=1 rvemu apptest ...` — アプリのモデル層の通しテストを JIT エンジン（Chromium 上）で実行
- `jsc Wasm/host/jsc-run.js -- <engine.wasm> '<設定JSON>'` — JavaScriptCore で JIT エンジンを実行（速度計測）
- `Tools/bench/run.sh <rvemu> <Image> <rootfs> [-smp 4]` — カーネルと initramfs を起動してゲスト内ベンチマーク
  （結果のチェックサム付き）とマルチコアのテスト（`rvsmp`: アトミック操作・ミューテックス・条件変数）を実行。
  `Tools/bench/compare.sh` で複数のエミュレータを複数回ずつ比較。`RVMIPS=1` で 1 秒ごとの MIPS を表示

## 同梱バイナリについて

`Resources/engine.svmz` は このリポジトリのエミュレータ（`Wasm/Engine` + `Core`）を
`scripts/build-wasm-engine.sh` で WebAssembly にビルドしたものです。Swift の標準ライブラリと
Foundation（Apache-2.0）、ICU のデータ（Unicode License）を含みます。

`Resources/alpine.svmz` には次のものが含まれます。

- Linux カーネル 6.18.66（GPL-2.0）: <https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.66.tar.xz> を
  `guest/kernel/swiftvm.config` で設定してビルドしたもの（無改造）。
- Alpine Linux 3.24 のパッケージ（各パッケージのライセンスに従います）: ソースは
  <https://gitlab.alpinelinux.org/alpine/aports> から入手できます。
