# ハーネスとモデル

ハーネスは PC で会話とツールを実行するプログラムです。まず Codex、Grok Build、OpenCode のいずれかを選び、その設定画面でモデルを選びます。Google AI Studio（Gemini API）、Groq、OpenRouter などは OpenCode の「接続先」で設定します。

## 導入とアップデート

管理 PC の通常プロフィールで `gargantua://settings/providers` を開きます。PC の共通 UI では「設定」→「グローバル」→「エージェントハーネス」からも開けます。[設定タブ内](../../../02-bridges/03-ui/README.md#設定タブ内の移動)で設定を確認でき、会話タブは増えません。インストール・認証・更新は PC で行います。

| PC での状態 | 操作 |
|---|---|
| オフ（初期状態） | 使いたいハーネスのスイッチをオンにします。PC 上で確認すると、選んだ CLI の検出が始まります。 |
| 未インストール | 「インストール…」で実行内容を確認します。すでにある CLI が見つからないときは「実行ファイル」で指定します。 |
| 未ログイン | Codex と Grok Build は「ログイン…」からブラウザで認証します。OpenCode は[接続先](#opencode-の接続先と利用条件)を設定します。 |
| 設定済み | 「再確認」でバージョンとモデル一覧を更新します。「チャットを開く」で[エージェントタブ](../README.md)へ進みます。 |
| 更新したい | 「アップデート…」から既存の CLI を更新します。Mac アプリ付属の CLI は付属元のアプリを開いて更新します。 |

Gargantua に CLI 本体や個人のアカウント、モデル設定、会話履歴は含まれません。有効にしたハーネスだけが、この PC にある本人の設定と履歴を使います。オフの間は CLI を自動検出・起動せず、「自分の端末」からも利用できません。オフにしても設定と履歴は残ります。

設定画面を開くだけでインストールや更新が始まることはありません。公式インストーラーを検証できない場合や OS の制限がある場合は「公式のセットアップ手順」を確認してください。

## ハーネス別の設定

### Codex

`codex` CLI の [App Server](https://developers.openai.com/codex/app-server/) を起動し、`model/list` から候補と初期の非表示指定を取得します。モデルに応じて推論の強さとサービス階層を選べます。[推論の要約とウェブ検索](https://developers.openai.com/codex/config-reference/)も設定できます。高速処理では使用量が増える場合があります。

### Grok Build

`grok` CLI の[エージェントモード](https://github.com/xai-org/grok-build/blob/main/crates/codegen/xai-grok-pager/docs/user-guide/15-agent-mode.md)で[モデルの候補](https://github.com/xai-org/grok-build/blob/main/crates/codegen/xai-grok-shell/src/agent/handlers/models.rs)を取得します。推論の強さ、複数の選択肢がある場合のコンテキスト容量、新しい会話への追加指示を設定できます。追加指示に秘密情報を含めないでください。

### OpenCode

対応する `opencode` CLI は 2.7 以降の 2.x です。[CLI の一覧](https://opencode.ai/docs/cli/)にある接続済みモデルを利用し、[ACP](https://opencode.ai/docs/cli/acp/) で会話します。新しい会話の作業モードは Build（実装）と Plan（計画）から選びます。

「接続先」と「モデル」はどちらも OpenCode の設定にあります。既定のモデルを選ぶと、OpenCode がそのモデル向けに返した推論の強さや思考モードを選べます。候補は接続先、利用中のアカウント、CLI のバージョンによって変わります。選択肢がなければ CLI の設定を使います。

**無料・有料のモデルを同じ一覧から選べます。** どちらも検索、表示・非表示、既定の指定ができます。Gargantua は料金によって表示順や既定値を変えません。残高不足や利用上限で送信できない場合も、ほかのモデルに自動で切り替えません。

## モデルの選択と設定

PC 版では「グローバル」→「エージェントハーネス」で、Mac は「モデルの設定」、Windows・Linux は「モデルと会話」を開きます。

1. 既定のモデルを選ぶと、そのモデルで変更できる項目が表示されます。指定しない項目は CLI に任せます。モデルを変えると、以前のモデルに固有の推論の強さ、サービス階層、コンテキスト容量はリセットされます。
2. 「モデル」で名前や ID を検索し、チャットから選べるモデルを切り替えます。検索中の一括操作は一致する項目に限ります。既定にしたモデルを隠すと既定値も解除されます。既存の会話や CLI 本体の設定は残ります。
3. Codex と Grok Build では、CLI で使えるモデルが一覧にないときに「カスタムモデルを追加」から ID を登録します。接続先や認証は [Codex](https://developers.openai.com/codex/config-reference/) または [Grok Build](https://github.com/xai-org/grok-build/blob/main/crates/codegen/xai-grok-pager/docs/user-guide/11-custom-models.md) で設定してください。ID を追加してもアカウントの利用範囲は変わりません。
4. 「保存」を押します。設定は管理 PC の全プロフィールで共通です。別の PC には同期しません。実行中の処理や承認待ちの操作には影響しません。

チャットでモデルを変えるには、入力欄のそばにあるモデル名を選びます。PC の共通 UI では実行中や承認待ちの会話のモデルは変更できません。既定値は新しい会話に適用します。既存の会話は選び直すまでそのセッションの設定を使います。OpenCode の新しい会話に既定値がない場合は、送信前にモデルを選んでください。

## OpenCode で同名モデルを選ぶ

提供元の見出しの下にモデルが並びます。提供元をまたぐ一つの一覧からモデルを直接選べます。たとえば `20b` で絞り込むと `120b` は除外され、`groq 20b` なら Groq の候補に絞れます。PC の共通 UI では提供元とモデル名を並べて表示します。

| 提供元 | モデル名 |
|---|---|
| Groq | GPT-OSS 20B |
| OpenRouter | GPT-OSS 20B |

たとえば、Groq が提供する GPT-OSS 20B を新しい会話の既定にし、特定のセッションだけで OpenRouter の同名モデルを選べます。一方の候補を隠しても、もう一方の表示やセッションは変わりません。同じ提供元の中で表示名が重なったときは、名前空間も表示します。

OpenRouter で通常版と [`:free` 版](https://openrouter.ai/docs/guides/routing/model-variants/free)の両方がある場合は、別々の候補です。末尾の `:free` はモデル ID の一部で、検索にも使えます。たとえば通常版を既定にして、特定の会話だけ `:free` 版を選ぶことも、その逆もできます。

## OpenCode の接続先と利用条件

1. PC の「エージェントハーネス」で OpenCode を有効にします。ほかの OpenCode クライアントと同じアカウントやセッションを使います。プロジェクトごとの接続設定と、シェルでだけ設定した API キーは読み込みません。
2. 「OpenCode の接続先」には接続状況が表示されます。接続済みなら手順 4 に進みます。新しく接続する場合は「接続先を追加」を開き、「接続先の検索」に名前や ID を入力して絞り込みます。たとえば `Gemini API` で Google AI Studio が見つかります。
3. 「キーを登録…」を選び、発行元、利用条件と実行ファイルを確認します。本人の API キーを使い、登録のたびに利用条件に同意してください。Mac は登録画面でチェックを入れ、Windows・Linux は確認してから専用の入力欄にキーを入れます。キーは PC の OpenCode に保存され、クラウド同期やモバイルには渡りません。
4. 「モデル」で提供元やモデル名を検索し、表示と既定値を設定して「保存」を押します。既定値を設定せず、会話ごとに選ぶこともできます。キーが実際に使えるかどうかは最初の送信時に分かります。

**「接続手順」が表示される場合**は、PC の OpenCode で [`/connect` を実行](https://opencode.ai/docs/cli/providers/)します。接続先と認証方法を選び、OAuth や追加項目の入力を済ませてから Gargantua で「再確認」を押します。独自のエンドポイントを使う場合は [OpenCode の設定](https://opencode.ai/docs/providers/)に追加してください。

「キーを削除…」で、この PC の Gargantua から登録したキーを OpenCode から外せます。同じ OpenCode を使うほかのクライアントにも影響します。発行元でのキーの失効や、特定のモバイルの登録解除はそれぞれ別の操作です。

**会話の途中で提供元を変えると、新しい提供元に会話履歴や作業中のコードが送信されることがあります。** プロジェクトとセッションは OpenCode のままです。送信してよい内容かを確認してください。料金、利用上限、データの扱いは、モデルと契約に応じて各サービスで確認してください。

この機能は本人の PC と登録端末から使います。アカウントやキーの第三者への貸し出し・再販売、VPN による地域制限の回避には使わないでください。OpenCode 自身のサービスを利用する場合は [OpenCode の利用規約](https://opencode.ai/legal/terms-of-service)も確認してください。

### Groq

[規約](https://console.groq.com/docs/legal/services-agreement)は 18 歳以上の開発者・事業者向けの API 連携を認めています。一般消費者としての利用は対象外です。[利用ポリシー](https://console.groq.com/docs/legal/ai-policy)とモデルごとの利用条件も適用されます。[料金](https://console.groq.com/docs/models)と[利用上限](https://console.groq.com/docs/rate-limits)はモデルとプランによって異なります。出力の上限には OpenCode と提供元の設定を使います。

[Groq を OpenCode に接続する](https://console.groq.com/docs/coding-with-groq/opencode)

Groq は Groq LLC またはその関連会社の商標です。掲載は同社との提携や推奨を意味しません。

### OpenRouter

[規約](https://openrouter.ai/terms)に従い、18 歳以上の本人が自分のアカウントで利用します。[料金](https://openrouter.ai/pricing)と、利用するモデルの条件を確認してください。転送先により[データの取り扱い](https://openrouter.ai/docs/guides/privacy/data-collection)やモデルの条件が異なります。

[OpenRouter を OpenCode に接続する](https://openrouter.ai/docs/cookbook/coding-agents/opencode-integration)

### Google AI Studio

[Google AI Studio で Gemini API キーを発行](https://aistudio.google.com/apikey)して「Google AI Studio」に登録します。OpenCode の接続先 ID は `google` です。モデル一覧では「Google」の見出しから Gemini を選べます。Google Vertex AI や OpenRouter 経由のモデルは別の接続先です。

- [Google API 規約](https://developers.google.com/terms)と [Gemini API 追加規約](https://ai.google.dev/gemini-api/terms)を確認してください。[提供地域](https://ai.google.dev/gemini-api/docs/available-regions)内で、18 歳以上の開発者が業務・専門用途に利用できます。18 歳未満を対象とする、またはその利用が見込まれるアプリには使えません。
- EEA・英国・スイスの利用者にアプリを提供する場合、有料サービスが必要です。[モデル別の料金と利用条件](https://ai.google.dev/gemini-api/docs/pricing)を確認してください。
- 無料サービスでは、送信した会話・コードや生成された回答が改善や人による確認に使われる場合があります。個人情報や機密情報は送らないでください。[キーの管理方法](https://ai.google.dev/gemini-api/docs/api-key)も確認してください。
- 新しいキーが有効になるまで最大 1 分かかることがあります。登録直後に認証エラーが出た場合は少し待ってから再試行してください。

## アーキテクチャ図

![「ハーネスとモデル提供元の関係」のアーキテクチャ図](architecture.svg)

PC は各 CLI からモデル候補を取得します。OpenCode では `integration.list` から接続先と認証方法、`model.list` から接続済みのモデルと推論設定を取得します。詳細情報を取得できない場合は `opencode models --standalone` のモデル ID を使い、推論設定は CLI に委ねます。接続先一覧を取得できない場合も、対応する CLI では Google AI Studio・Groq・OpenRouter のキーを登録できます。ほかの接続先は `/connect` で設定してください。モバイルに渡す一覧には表示を許可したモデルと既定値を含め、CLI の認証情報や追加指示は含めません。

## シーケンス図

![「画面で選んだモデルへの送信」のシーケンス図](sequence.svg)

[モデル候補](../../../02-bridges/README.md#エージェントの操作)の `llmProvider` は提供元、`name` はモデル名、`namespace` は重複時の補足です。既定値、表示設定、送信には元の `id` を使います。たとえば次の 2 件は異なる送信先です。

```json
[
  {
    "id": "groq/openai/gpt-oss-20b",
    "llmProvider": { "id": "groq", "name": "Groq" },
    "name": "GPT-OSS 20B"
  },
  {
    "id": "openrouter/openai/gpt-oss-20b",
    "llmProvider": { "id": "openrouter", "name": "OpenRouter" },
    "name": "GPT-OSS 20B"
  }
]
```

PC の既定値が後から変わっても、OpenCode への送信には画面上のモデルの ID を指定します。新しく選んだ候補が PC 側で無効になっていたら送信を止めます。接続先を確認し、一覧を更新して選び直してください。
