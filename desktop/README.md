# Gargantua for Linux and Windows

[親プロセス](supervisor/src/main.rs) が Rust コア、データディレクトリ、URL 振り分けとホストの寿命を管理します。プロフィールごとに起動する [CEF ホスト](host/entry.cc) がネイティブウィンドウ、タブ表示、入力、ファイル選択、Chromium のサイトデータを持ちます。CEF Views と Alloy を使い、描画は Chromium 内で完結します。対応 CPU は x86_64 と ARM64 です。

- [操作の許可範囲](supervisor/src/core.rs) は接続に割り当てられたプロフィールから決めます。パイプを介したホスト向けメソッドは [コア全体の契約](../core/README.md) と区別します。
- [多重起動の処理](supervisor/src/activation.rs) は同じ保存先を管理する既存の親プロセスへ外部 URL を引き渡します。ネットワーク向けのリスナーを作りません。
- [保存領域](supervisor/src/storage.rs) は Linux が `$XDG_DATA_HOME/Gargantua/Browser-v2`（未設定の場合は `~/.local/share/Gargantua/Browser-v2`）、Windows が `%LOCALAPPDATA%\Gargantua\Browser-v2` です。検証には専用の空ディレクトリの絶対パスを `GARGANTUA_HOME` で指定できます。Linux では所有者だけがアクセスできるモード 0700 を使います。
- 既定で外部リンクは開く先を選択します。通常プロフィールだけを候補とし、確認時には送信先のオリジンを表示します。明示的な起動は `gargantua --profile UUID https://example.org/` です。
- プライベートウィンドウの論理状態はメモリ上だけに置きます。CEF ホスト用の一時ディレクトリは閉じたときに削除し、異常終了で残った管理対象は次回起動時に回収します。通常ホストの異常終了時は 1 度だけ起動し直し、再取得が許された URL だけを復元します。

## クラウド同期

通常ウィンドウで `Ctrl+Shift+S` を押し、OS で同期している専用フォルダを追加します。複数のフォルダを登録できます。別の端末に参加するときはオンにする前に同じキーを入力します。同期済みのタブは対象のプロフィールを開いて選択してください。`Ctrl+Shift+D` はお気に入り、`Ctrl+D` はブックマークを切り替えます。[同期の流れと範囲](../docs/04-data/04-handoff/README.md)を参照してください。

[親プロセス](supervisor/src/cloud/)がコアを呼び出し、フォルダは専用スレッドで読み書きします。[ネイティブの確認画面](sync/dialog.cc)は Web コンテンツと独立し、キーは Windows の [資格情報マネージャー](https://learn.microsoft.com/en-us/windows/win32/api/wincred/nf-wincred-credwritew) または Linux の [Secret Service](https://gnome.pages.gitlab.gnome.org/libsecret/libsecret-c-examples.html) で保管します。Linux で同期するにはデスクトップセッションの鍵保管庫が必要です。確認したホームは、専用の一時領域を持つ CEF ビューでスクリプトと外部通信を無効にして表示します。

## ビルドの前提

Git、Rust stable、CMake 3.24 以上、Python 3 と C++20 コンパイラが必要です。以下のコマンドはリポジトリ直下で実行します。[マニフェスト](cef.version.json) に対応する公式 CEF の minimal アーカイブを CMake が取得し、SHA-256 を検証します。`CEF_ROOT` を手動指定する場合は、同じ版の検証済み SDK だけを指定します。展開後のディレクトリ全体がアプリです。利用者が書き込める共用ディレクトリからライブラリを読み込まないようにしてください。

### Linux

Ubuntu 24.04 の例です。専用環境でのみシステムインストールと AppArmor の設定を行います。

```sh
sudo apt-get install build-essential cmake ninja-build python3 libgtk-3-dev libsecret-1-dev pkg-config libx11-dev \
  libnss3 libasound2t64 libgbm1 libxss1 libxtst6 apparmor xvfb xauth xdotool dbus-x11 gnome-keyring fonts-noto-cjk
cmake -S desktop -B desktop/build -G Ninja
cmake --build desktop/build --parallel 4
sudo cmake --install desktop/build --prefix /opt/gargantua
python3 desktop/tests/verify.py /opt/gargantua linuxarm64
sudo apparmor_parser -r /opt/gargantua/share/apparmor/gargantua.apparmor
desktop/tests/linux-smoke.sh /opt/gargantua/gargantua
cargo build --target-dir desktop/build/cargo --locked --release --bin gargantua-core
desktop/tests/linux-sync.sh /opt/gargantua/gargantua desktop/build/cargo/release/gargantua-core
/opt/gargantua/gargantua
```

x86_64 では検査引数を `linux64` に変更します。AppArmor でユーザー名前空間が制限される場合に限り、管理者が所有する `/opt/gargantua` のホストに [専用のプロファイル](linux/gargantua.apparmor) を適用します。上記の読込みは現在の起動中の設定です。永続化は OS の [AppArmor 管理手順](https://documentation.ubuntu.com/server/how-to/security/apparmor/) に従います。CEF のサンドボックスや OS 全体の制限は無効にしません。アプリは一般ユーザーで実行します。[デスクトップエントリー](linux/gargantua.desktop) とアイコンはインストール先の `share/` に入ります。

### Windows

Visual Studio の C++ デスクトップ開発環境と Windows SDK を使います。PowerShell での x64 の例です。

```powershell
rustup target add x86_64-pc-windows-msvc
cmake -S desktop -B desktop/build -A x64 -DGARGANTUA_RUST_TARGET=x86_64-pc-windows-msvc
cmake --build desktop/build --config Release --parallel 4
cmake --install desktop/build --config Release --prefix desktop/build/dist
python desktop/tests/verify.py desktop/build/dist windows64
.\desktop\build\dist\gargantua.exe
```

ARM64 では順に `aarch64-pc-windows-msvc`、`-A ARM64`、`windowsarm64` を使います。子プロセスは同梱の CEF bootstrap とホスト DLL の組です。

インストール場所を決めてから、必要な場合に限り `gargantua.exe --register-browser` で現在のユーザーのブラウザ候補に登録できます。登録解除は同じ場所から `--unregister-browser` を指定します。既定のアプリは本人が Windows の設定で選択します。[登録処理](supervisor/src/registration.rs) は URL の既定アプリを直接変更しません。

## 試験

[パッケージ検査](tests/verify.py) は ELF / PE の CPU、起動に必要なファイル、マニフェスト、ライセンスを確認します。実行試験の [smoke.py](tests/smoke.py) は一時保存先とループバック配信を使います。Linux では [専用 X サーバー](tests/linux-smoke.sh) 内でタブ、別プロフィール、プライベート、ホスト停止と再起動、POST の再送防止も確認します。[同期の実行試験](tests/linux-sync.sh) は専用の鍵保管庫と一時データを使い、ホームを開いたときの自動通信がなく、明示操作によるリンクだけを開けることも検査します。Windows は専用 CI 上で実際のウィンドウ生成と再起動を検査します。クロスビルドの合格は実行試験の代用にはなりません。
