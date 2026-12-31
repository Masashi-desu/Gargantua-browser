# Gargantua for Linux and Windows

[親プロセス](supervisor/src/main.rs) が Rust コア、データディレクトリ、URL 振り分けとホストの寿命を管理します。プロフィールごとに起動する [CEF ホスト](host/entry.cc) がネイティブウィンドウ、タブ表示、入力、ファイル選択、Chromium のサイトデータを持ちます。CEF Views と Alloy を使い、描画は Chromium 内で完結します。対応 CPU は x86_64 と ARM64 です。

- [操作の許可範囲](supervisor/src/core.rs) は接続に割り当てられたプロフィールから決めます。パイプを介したホスト向けメソッドは [コア全体の契約](../core/README.md) と区別します。
- [多重起動の処理](supervisor/src/activation.rs) は同じ保存先を管理する既存の親プロセスへ外部 URL を引き渡します。ネットワーク向けのリスナーを作りません。
- [保存領域](supervisor/src/storage.rs) は Linux が `$XDG_DATA_HOME/Gargantua/Browser-v2`（未設定の場合は `~/.local/share/Gargantua/Browser-v2`）、Windows が `%LOCALAPPDATA%\Gargantua\Browser-v2` です。検証には専用の空ディレクトリの絶対パスを `GARGANTUA_HOME` で指定できます。Linux では所有者だけがアクセスできるモード 0700 を使います。
- 既定で外部リンクは開く先を選択します。通常プロフィールだけを候補とし、確認時には送信先のオリジンを表示します。明示的な起動は `gargantua --profile UUID https://example.org/` です。
- プライベートウィンドウの論理状態はメモリ上だけに置きます。CEF ホスト用の一時ディレクトリは閉じたときに削除し、異常終了で残った管理対象は次回起動時に回収します。通常ホストの異常終了時は 1 度だけ起動し直し、再取得が許された URL だけを復元します。

## ローカルファイル

Ctrl+L でアドレス欄にパスを入力します。ローカルタブでは Alt+↑ または「戻る」の左の「↑」で親フォルダに移動できます。表示中のタブに合わせてナビゲーションバーが変わり、下部にパンくずが表示されます。「設定」の「隠しファイルを表示」はこの端末に保存します。ファイルの外部表示は右クリックから選びます。

[一覧とプレビュー](host/local_files.cc) は [Web 閲覧から分離した静的なビュー](host/static_view.cc) に描画します。ファイルのパスと移動履歴はホストが管理します。表示用のリンクはその一覧だけで有効な識別子です。

## クラウド同期

通常ウィンドウで `Ctrl+Shift+S` を押し、OS で同期している専用フォルダを追加します。複数のフォルダを登録できます。同期をオンにして「QRコードを表示…」を選びます。モバイルから登録を申請したら、ダイアログを閉じてメニューを開き直し、端末名と確認コードを照合して承認します。「キーを削除」でその端末の同期と共有許可を一括で取り消せます。同期がオフの状態で起動したときは「端末ごとの同期キーを確認」を押してメニューを開き直します。別の PC に参加するときは同期をオンにする前にその PC の登録コードを入力します。同期済みのタブは対象のプロフィールを開いて選択してください。`Ctrl+Shift+D` はお気に入り、`Ctrl+D` はブックマークを切り替えます。[同期の流れと範囲](../docs/04-data/04-handoff/README.md)を参照してください。

[親プロセス](supervisor/src/cloud/)がコアを呼び出し、フォルダは専用スレッドで読み書きします。[ネイティブの確認画面](sync/dialog.cc)は Web コンテンツと独立し、キーは Windows の [資格情報マネージャー](https://learn.microsoft.com/en-us/windows/win32/api/wincred/nf-wincred-credwritew) または Linux の [Secret Service](https://gnome.pages.gitlab.gnome.org/libsecret/libsecret-c-examples.html) で保管します。Linux で同期するにはデスクトップセッションの鍵保管庫が必要です。確認したホームは、専用の一時領域を持つ CEF ビューでスクリプトと外部通信を無効にして表示します。

`Ctrl+Shift+S` の「外部操作（ファイル・エージェント）」で相手の確認コードを照合します。「自分の端末として登録…」でホームの読み書きと有効なエージェントの操作を次回起動後も許可できます。「一時共有」では選択フォルダまたはホーム全体を、終了するまで読み取りのみ・読み書きで共有できます。読み書きには名前変更・移動・PC のゴミ箱への移動も含まれます。許可は PC のネイティブ画面で確認します。CEF から任意のパスや認証情報を指定することはできません。

## エージェントタブ

通常ウィンドウで `Ctrl+Shift+J` を押すか、アドレス欄に `gargantua://agents` と入力します。メニューの「エージェントハーネス」または `gargantua://settings/providers` で、[Codex・Grok Build・OpenCode の設定](host/agent_providers.cc) を開けます。初期状態はすべてオフです。使うハーネスを有効にすると CLI の検出が始まります。インストール、認証、更新は PC の確認画面から開始します。OpenCode の[接続先](host/agent_connections.cc)には設定済みの提供元を表示し、「接続先を追加」から名前や ID で検索できます。料金にかかわらず、モデルごとに既定値と表示を設定できます。キーの登録には利用条件への同意が必要です。OAuth や追加設定が必要な接続先では OpenCode の `/connect` で認証してから「再確認」を押します。実行ファイルは自動検出するか、ネイティブの入力欄で絶対パスを指定します。「[モデルと会話](host/agent_models.cc)」で検索、表示の切り替え、ハーネスごとの既定値の保存ができます。Codex と Grok Build はカスタム ID に対応します。OpenCode は CLI のモデルを提供元ごとに区切って表示します。会話欄の上部で送信時のモデルを選べます。「追加」からプロジェクトの絶対パスを指定し、「＋ 新規」で会話を開始します。既存の会話は左の一覧から開けます。[タブの描画](host/agent_tab.cc) にはスクリプトを無効化した静的ビューを使い、入力はネイティブのテキスト欄で受け取ります。認証情報、実行ファイルや各引数をページから指定することはできません。[操作の詳細と権限](../docs/05-integrations/04-agents/README.md) を参照してください。

## ビルドの前提

Git、Rust stable、CMake 3.24 以上、Python 3 と C++20 コンパイラが必要です。以下のコマンドはリポジトリ直下で実行します。[マニフェスト](cef.version.json) に対応する公式 CEF の minimal アーカイブを CMake が取得し、SHA-256 を検証します。`CEF_ROOT` を手動指定する場合は、同じ版の検証済み SDK だけを指定します。展開後のディレクトリ全体がアプリです。利用者が書き込める共用ディレクトリからライブラリを読み込まないようにしてください。

### Linux

Ubuntu 24.04 の例です。専用環境でのみシステムインストールと AppArmor の設定を行います。

```sh
sudo apt-get install build-essential cmake ninja-build python3 libgtk-3-dev libsecret-1-dev pkg-config libx11-dev \
  libnss3 libasound2t64 libgbm1 libxss1 libxtst6 apparmor xvfb xauth xdotool xclip dbus-x11 gnome-keyring fonts-noto-cjk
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

[パッケージ検査](tests/verify.py) は ELF / PE の CPU、起動に必要なファイル、マニフェスト、ライセンスを確認します。実行試験の [smoke.py](tests/smoke.py) は一時保存先とループバック配信を使います。Linux では [専用 X サーバーと一時キーリング](tests/linux-session.sh) を使い、[画面の実行試験](tests/linux-smoke.sh) でタブ、別プロフィール、プライベート、ホスト停止と再起動、POST の再送防止も確認します。[同期の実行試験](tests/linux-sync.sh) は専用の鍵保管庫と一時データを使い、ホームを開いたときの自動通信がなく、明示操作によるリンクだけを開けることも検査します。Windows は専用 CI 上で実際のウィンドウ生成と再起動を検査します。クロスビルドの合格は実行試験の代用にはなりません。

[ハーネス設定の試験](tests/providers.py) は `python3 -B desktop/tests/providers.py target/debug/gargantua-core` で実行できます。テスト用のホームと CLI 応答を使い、認証情報を入力せずに導入済みの判定、ログインの取り消し、更新、実行ファイル指定、再起動を検証します。[OpenCode の試験](tests/open_providers.py)ではテスト用のキー登録・削除とセッション内でのモデルの切り替えも確認します。Linux の同期試験でも実行します。

[端末間の読み書き・ゴミ箱・登録解除試験](tests/device_files.py) は使い捨ての Linux 環境でリポジトリ直下から実行します。`iproute2` と `util-linux` が必要です。下記はネットワーク名前空間内のループバックにだけ試験用アドレスを割り当て、一般ユーザーに戻して実行します。VPN 用アドレスへの切り替えを試すための構成です。

```sh
cargo build --locked --bin gargantua-core
sudo unshare --net -- sh -ec '
  ip link set lo up
  ip addr add 192.168.56.17/32 dev lo
  ip addr add 100.108.22.35/32 dev lo
  exec runuser -u "$SUDO_USER" -- python3 -B desktop/tests/device_files.py target/debug/gargantua-core
'
```
