# settings.json のマージと配線

`./setup.sh <env>` を走らせると、Claude Code の設定が層ごとにマージされて `~/.claude/settings.json` から読めるようになる。同時に、Bash の確認を自動で通す hook が使う safe-prefix の一覧が `permissions.allow` から作り直される。

## Sub-features

- `merge-layers`: `settings.json` → `settings.local/common.json` → 自作 mod の marketplace → spinner の語彙 → `settings.local/<env>.json` → `settings.private.json` の順にマージする。配列は結合し、スカラーは後ろの層が勝つ
- `merge-link`: `~/.claude/settings.json` を `.claude/settings.merged.json` へのリンクにする
- `prefixes`: `permissions.allow` の `Bash(<語>)` と `Bash(<語> *)` から `~/.claude/hooks/segment-allow.prefixes` を作る

## How to get to it (user POV)

- `./setup.sh <env>` を走らせる
- `./setup.sh <env> --only claude-settings,prefixes` を走らせる

## Driving it with verify-dotfiles.sh

Preconditions:

- Baseline のとおり launch 済みで、doctor が全行 `OK`

- **マージする.** `.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh launch` が配線する。`grep '^設定をマージしました' .local/verify-dotfiles/latest/setup.log` が、マージした層の名前を `+` でつないだ 1 行を返す。層を足す変更なら、その層の名前がこの行に並ぶ
- **リンクを張る.** `grep '^\./\.claude/settings\.json ' .local/verify-dotfiles/latest/links.txt` が `<sandbox>/dotfiles/.claude/settings.merged.json` を指す 1 行を返す
- **変えた値が入る.** 変えたキーを `jq '<キーのパス>' .local/verify-dotfiles/latest/generated/settings.merged.json` で引き、期待した層の値になっていることを見る。配列に足した要素は、たとえば common の ask なら `jq -n --slurpfile m .local/verify-dotfiles/latest/generated/settings.merged.json --slurpfile c .claude/settings.local/common.json '$c[0].permissions.ask - $m[0].permissions.ask'` が `[]` を返す
- **safe-prefix を作る.** `Bash(<語> *)` を allow に足したなら、`grep -Fx '<語> *' .local/verify-dotfiles/latest/generated/segment-allow.prefixes` が 1 行を返す
- **safe-prefix が効く.** 足した形のコマンドを gh api とつないで hook に渡す。`.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh hook PreToolUse Bash '{"command":"<足した形のコマンド> && gh api repos/foo/bar/pulls/1/comments"}'` で、`segment-allow.sh` の行が `allow` になる

## Gotchas

- mod と spinner の層は、sandbox の HOME に置いた dotfiles 外のリポへのリンクから読む。marketplace のパスが `<sandbox>/home/projects/...` になるので、sandbox の merged を本物の merged と丸ごと比べない
- `generated/` は launch 時点の写し。作業ツリーを直したら cleanup して launch し直す
- 配列は結合するだけで重複を除かない。同じ要素が 2 回並んでも、マージの失敗ではない
