# dotfiles verification map

dotfiles のうち Claude Code まわりの設定（setup.sh による配線と hook）を、ユーザの立場で確かめるための地図。この索引を読み、該当する機能のファイルを手順として使う。

## Baseline preconditions

- SKILL.md の Launch と Doctor が済んでいる（`ready:` が出て、`NG` が無い）
- `ready:` の行の `env=` の値を、各ファイルの `<env>` に入れる

## Driving conventions

- コマンドはリポのルートで、書かれたとおりに実行する
- 証拠は `.local/verify-dotfiles/latest/` から読む
- hook に渡す JSON はシングルクォートで包む。シェルに展開させる値（`$(id -u)` など）を入れるときだけダブルクォートにし、内側の `"` を `\"` にする

## Proof and skip reporting

SKILL.md の Evidence にある証明の基準に従う。

## Feature entry contract

各機能ファイルは H1 と、ユーザから見える振る舞いを書いた 1 段落で始まり、次の 4 つの H2 をこの順で持つ。

1. `Sub-features`: 短い ID と 1 行の説明
2. `How to get to it (user POV)`: ユーザがその機能に触れる入口をすべて
3. `Driving it with verify-dotfiles.sh`: `Preconditions:` で始め、操作・コマンド・観測できる結果を対にした箇条書き
4. `Gotchas`: 検証を無駄にしたり無効にしたりする罠

## Features

- [settings-merge.md](./settings-merge.md): settings.json の層のマージ、`~/.claude/settings.json` のリンク、`segment-allow.prefixes` の生成
- [claude-md-merge.md](./claude-md-merge.md): CLAUDE.md の結合と、CLAUDE.md・FABLE.md のリンク
- [bash-permission-hooks.md](./bash-permission-hooks.md): Bash の確認を自動で通す hook（PreToolUse の segment-allow と PermissionRequest の scratchpad-rm-allow）
- [bash-guard-hooks.md](./bash-guard-hooks.md): 危険な Bash を差し戻す・確認に上げる PreToolUse の hook
- [mcp-merge.md](./mcp-merge.md): `~/.claude.json` への MCP サーバー設定のマージ
