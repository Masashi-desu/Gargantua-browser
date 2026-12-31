# ハーネスとモデル提供元のアイコン

各社のサービスを識別するため、設定やチャットの名称の左側に表示します。Gargantua のアプリアイコンには使いません。掲載は各社との提携や推奨を意味しません。商標と原版の権利はそれぞれの権利者に帰属します。

| 表示先 | 原版 | 出典と使い方 |
|---|---|---|
| Codex | `codex_light.svg`、`codex_dark.svg` | [OpenAI のブランドガイド](https://openai.com/brand/)にある Blossom。原版に含まれる余白を維持します。 |
| Grok Build | `grok_light.svg`、`grok_dark.svg` | [Grok Build への名称変更](https://grok.com/news/cursor-is-now-grok-build)を確認し、[ブランドキット](https://cursor.com/brand)の Cube 2D を使用します。[SpaceXSI の指針](https://spacexsi.com/legal/brand-guidelines)に従います。 |
| OpenCode | `opencode_light.svg`、`opencode_dark.svg` | [OpenCode のブランドガイド](https://opencode.ai/brand)の公式シンボル。縦横比を維持して配置します。OpenCode とそのロゴは Anomaly の商標です。 |
| OpenRouter | `openrouter_light.svg`、`openrouter_dark.svg` | [公式素材](https://openrouter.ai/brand/)のシンボル。背景に合わせて Grape または Cloud を使います。 |
| Groq | `lightning.svg` | 汎用の稲妻です。[商標ポリシー](https://groq.com/trademark-policy)では UI でのロゴ利用に許諾が必要です。外部 URL から読み込む場合も同様です。Groq は Groq LLC またはその関連会社の商標です。 |
| Google AI Studio / Gemini API など公式素材のない接続先 | `chip.svg` | 汎用のチップです。[Google のブランド利用ガイド](https://partnermarketinghub.withgoogle.com/brands/google/branding-guidelines/how-to-show-googles-brand/)を踏まえ、公式アイコンは使用していません。 |

## 更新

[書き出しスクリプト](../../tools/export-icons.mjs)をリポジトリ直下の `npm run icons` で実行し、`npm run icons -- --check` で原版との一致を確認します。Apple 版は Swift パッケージのリソース、Android 版は昼夜別の drawable、Windows・Linux 版は CMake でホストに埋め込む PNG を使います。アプリの実行時にロゴ用の外部通信は発生しません。
