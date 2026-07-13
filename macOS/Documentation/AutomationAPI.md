# Local Automation API

Gargantuaアプリとstandalone `gargantua-agent-server` は、既定で `127.0.0.1` のephemeral portにHTTP/WebSocket gatewayを起動する。endpoint、process ID、instance IDは各data rootのowner-only `automation.json` にatomicに公開する。CLI/MCPの既定探索はアプリ内gatewayを対象とする。別rootのstandalone serverへは、起動時に表示されるendpoint/instance IDとtoken fileを明示する。固定portが必要な開発時だけ `GARGANTUA_API_PORT` または `--port` を使う。

## Transport

- `GET /v1/status`: 認証済みserver status
- `POST /v1/rpc`: JSON-RPC 2.0 request/response
- `GET /v1/ws`: RFC 6455 upgrade後、1 text frameにつき1 JSON-RPC message
- `gargantua-mcp`: stdio MCP server。localhost APIへ認証付きでbridgeする

すべての実行routeは `Authorization: Bearer <token>` と、discoveryに含まれる `X-Gargantua-Instance: <uuid>` を要求する。listenerはIPv4 loopbackだけにbindし、peer address、`Host`、`Origin`、header/body/frame上限を検査する。tokenは32 bytes以上、constant-time比較、principalごとのscope/resource/origin boundaryに解決される。WebSocketも各messageでcredentialを再評価するため、失効とscope縮小が既存接続へ反映される。query string、Cookie、logへtokenを載せない。

現在の時間制限はHTTP assembly、WebSocket idle、connection lifetimeに対するもの。handler実行deadline/cancellationとprincipal/operation別rate quotaはrelease hardening項目であり、現buildをuntrusted multi-tenant serviceとして扱わない。

```sh
TOKEN_FILE="/path/shown-in-Gargantua-settings/automation-token"
curl --fail-with-body \
  -H "Authorization: Bearer $(tr -d '\n' < "$TOKEN_FILE")" \
  -H "X-Gargantua-Instance: $GARGANTUA_INSTANCE_ID" \
  -H 'Content-Type: application/json' \
  --data '{"jsonrpc":"2.0","id":1,"method":"profile.list","params":{}}' \
  "$GARGANTUA_API_URL/v1/rpc"
```

## Command vocabulary

| Family | Methods | Scope |
|---|---|---|
| server | `server.status`, `server.stop` | `server.read/control` |
| profile | `profile.list/get/create/update/delete/select` | `profile.read/write`（`select`はglobal external default変更のためunbounded human-owner + live Core grantも必須） |
| tab/open | `tab.list/get/open/close/activate/navigate`, `open` | `tab.read/write` |
| page | `page.get/interact/screenshot/devtools` | `page.read/interact/capture/devtools` |
| data | `data.get/list/query/put/delete` | `data.read/write` |
| workspace grants | `workspace.grant.list`, `workspace.register/update/revoke` | `workspace.read/manage` |
| workspace files | `workspace.list/tree/read/search/diff/write/terminal` | `workspace.read/write/terminal` |
| workspace editor | `workspace.editor.status/start/stop` | `workspace.read/manage` |
| audit | `audit.list` | `audit.read` + live Core owner grant |

scopeを持っていても、profile ID set、tab ID set、origin set、data namespace set、workspace root/path setのresource boundaryを越えるrequestは拒否される。`data.list/query`はCoreのnamespace denyを曖昧にしないため`namespace`必須。`open`でprofileを省略した場合、明示default/URL ruleがなければAPIは `profile-selection-required` を返し、アプリ内gatewayではchooserへ送る。standalone headless serverにはchooser UIがないためprofileを明示する。

## CLI

```sh
swift run gargantua profile list
swift run gargantua open https://example.com
swift run gargantua open https://example.com --profile <uuid> --engine org.gargantua.engine.chromium
swift run gargantua page screenshot <tab-uuid> --output screenshot.png
swift run gargantua audit list --profile <uuid> --limit 100
swift run gargantua workspace register /absolute/user-selected/project --profile <uuid> --permissions list,read,search,write
swift run gargantua workspace roots --profile <uuid>
swift run gargantua workspace tree src --workspace <workspace-id> --depth 4
swift run gargantua workspace diff src/main.swift 'replacement text' --workspace <workspace-id>
```

`workspace.register` はowner CLIまたはnative UIの明示操作に限定され、dashboard、extension、MCP principalからは拒否される。security-scoped bookmarkとabsolute pathはowner-only broker内に保持し、grant一覧とMCP responseにはroot path、bookmark、OpenVSCode endpoint/tokenを含めない。MCPは既存grantの範囲内でのみfile/tree/search/diff/terminal/editor操作を要求できる。

## MCP

`gargantua-mcp` は `initialize`、`tools/list`、`tools/call` を実装し、profile/tab/open/data/workspace/page toolを公開する。

```sh
swift run gargantua-mcp
```

MCPは別のread-only principal/tokenを使い、mutating toolを既定の`tools/list`から除外する。`--allow-mutations true`はtool列挙を許すだけで、tokenのscope/Core grantを増やさない。現buildには短期step-up token発行UIがないため、mutationはユーザーが明示的に渡した適切なcredentialがある場合だけ成功する。tool argumentがmodel生成であることはconsentにならない。dispatcherは毎回scopeとresource boundaryを再評価し、開始、完了、拒否、失敗をSQLite監査logへ追記する。

`audit.list` は通常のread-only MCP tokenには含めない。専用 `audit.read` scopeに加え、Core側のlive application grantも必要で、profile-bound principalはprofile指定も必須。request bodyやBearer tokenは監査payloadへ保存しない。現在の自動記録はphase、command、principal ID、remoteを保持するが、Runtimeが解決したprofile/resource/transportとのcanonical correlationは未実装なので、action/resource/profile filterの完全性はrelease gateである。
