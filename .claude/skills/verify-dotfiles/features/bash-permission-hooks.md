# Bash の確認を自動で通す hook

Claude が Bash を呼ぶとき、安全と判定できるコマンドだけを確認なしで通す。gh api・git -C・git grep を含む複合コマンドは呼ぶ直前（PreToolUse）に、自セッションの scratchpad を消す `rm` は確認ダイアログが出る直前（PermissionRequest）に判定する。

## Sub-features

- `compound-allow`: `segment-allow.sh` が、区切り（`&&` `||` `;` `|` 改行）で分けたすべての部分が safe-prefix に当たり、gh api（書き込みなし）・`git -C <path> <許可済みのサブコマンド>`・git grep・git add / commit のどれかを含むコマンドを allow にする
- `compound-not-allowed`: 1 つでも safe-prefix に当たらない部分があれば allow にしない。gh api を含むコマンドは ask にする
- `scratchpad-rm`: `scratchpad-rm-allow.sh` が、自セッションの scratchpad 配下だけを消す単独の `rm` を allow にする

## How to get to it (user POV)

- Claude が Bash を呼ぶ直前（PreToolUse）。`compound-allow` と `compound-not-allowed`。gh api・git -C・git grep を含むコマンドはここで決まり、確認ダイアログまで進まない
- Claude が Bash を呼び、静的ルールで確認ダイアログが出る直前（PermissionRequest）。`scratchpad-rm`

## Driving it with verify-dotfiles.sh

Preconditions:

- Baseline のとおり launch 済みで、doctor が全行 `OK`

- **安全な複合コマンド.** `.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh hook PreToolUse Bash '{"command":"echo start && gh api repos/foo/bar/pulls/1/comments"}'`。`segment-allow.sh` の行が `allow` で、理由文が `読み取り` で始まる。合成判定は `allow`
- **許可リスト外の部分を含む複合コマンド.** `.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh hook PreToolUse Bash '{"command":"make build && gh api repos/foo/bar/pulls/1/comments"}'`。`segment-allow.sh` の行が `ask`。合成判定は `ask`
- **自セッションの scratchpad.** `VERIFY_SESSION_ID=verify-sp-1 .claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh hook PermissionRequest Bash "{\"command\":\"rm /private/tmp/claude-$(id -u)/p/verify-sp-1/scratchpad/a.txt\"}"`。`scratchpad-rm-allow.sh` の行が `allow` で、理由文が `session scratchpad 配下限定の rm`
- **他セッションの scratchpad.** 同じコマンドを `VERIFY_SESSION_ID=verify-sp-2` で呼ぶ。パスの session_id が呼び出しと違うので、全行が `passthrough`

## Gotchas

- `segment-allow.sh` は `if` 違いで 3 回登録されているので、出力に 3 行並ぶ。Claude Code では `if` に当たる登録だけが起動する
- hook の allow が Claude Code で効くかは、静的ルールとの合成（PreToolUse の allow は静的 ask / deny に負ける）と、PermissionRequest では確認ダイアログとの競合で決まる。この手順では確かめられないので、未確認として報告する
- safe-prefix は launch 時に sandbox で作った一覧から読む。`permissions.allow` を変えたら cleanup して launch し直す
