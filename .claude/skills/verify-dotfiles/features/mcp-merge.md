# MCP サーバー設定のマージ

`./setup.sh <env>` を走らせると、`.claude/settings.local/<env>.json` の `mcpServers` が `~/.claude.json` に入る。dotfiles にあるサーバーはエントリごと置き換わり、dotfiles の管理外のサーバーはそのまま残る。

## Sub-features

- `replace-per-server`: dotfiles にあるサーバーは、`~/.claude.json` の既存のエントリを丸ごと置き換える。dotfiles から消した項目は残らない
- `keep-unmanaged`: dotfiles に無いサーバーは残る
- `helper-links`: `mcpServers` が呼ぶ `~/.claude/mcp/*.sh` をリンクする

## How to get to it (user POV)

- `./setup.sh <env>` を走らせる
- `./setup.sh <env> --only mcp` を走らせる

## Driving it with verify-dotfiles.sh

Preconditions:

- Baseline のとおり launch 済みで、doctor が全行 `OK`
- launch が置いた `~/.claude.json` には、管理外のサーバー `verify-unmanaged` と、古い項目 `headers` を持つ `github` が入っている

- **マージする.** `.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh launch` が配線する。`grep 'MCP サーバー設定をマージしました' .local/verify-dotfiles/latest/setup.log` が 1 行を返す
- **置き換える.** `jq -n --slurpfile got .local/verify-dotfiles/latest/generated/claude.json --slurpfile want .claude/settings.local/<env>.json '[$want[0].mcpServers | to_entries[] | $got[0].mcpServers[.key] == .value] | all'` が `true` を返す。`jq '.mcpServers.github.headers' .local/verify-dotfiles/latest/generated/claude.json` が `null` を返す
- **管理外を残す.** `jq '.mcpServers | has("verify-unmanaged")' .local/verify-dotfiles/latest/generated/claude.json` が `true` を返す
- **ヘルパーをリンクする.** `grep '^\./\.claude/mcp/' .local/verify-dotfiles/latest/links.txt` が、`<sandbox>/dotfiles/.claude/mcp/` の下を指す行を返す

## Gotchas

- `<env>.json` に `github` が無い env では、`github` も管理外として残る。そのときは `headers` が残っていても失敗ではない。置き換わったことは、全サーバーの一致を見る `jq` で確かめる
- 本物の `~/.claude.json` の他の内容（会話の履歴やプロジェクトごとの状態）は再現しない。MCP サーバーに実際に接続できるかも確かめられない
