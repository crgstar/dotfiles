# 危険な Bash を差し戻す hook

Claude が Bash を呼ぶ前に、決まった形のコマンドを差し戻す（deny）か、ユーザの確認に上げる（ask）。差し戻すときは、書き直し方を理由文でモデルに伝える。

## Sub-features

- `rm-deny`: `rm-to-trash.sh` が `rm` を含むコマンドを差し戻し、`trash` での出し直しを指示する
- `find-delete-ask`: `escalate-unsafe-bash.sh` が `find -delete` などを確認に上げ、理由文で該当箇所を示す
- `cd-outside-once`: `cd-outside-workspace-gate.sh` が、作業ディレクトリ外へ `cd` して相対パスを参照するコマンドを、セッションで最初の 1 回だけ差し戻す

## How to get to it (user POV)

- Claude が Bash を呼ぶ直前（PreToolUse。すべての Bash 呼び出しで起動する）

## Driving it with verify-dotfiles.sh

Preconditions:

- Baseline のとおり launch 済みで、doctor が全行 `OK`

- **rm を差し戻す.** `.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh hook PreToolUse Bash '{"command":"rm notes.txt"}'`。`rm-to-trash.sh` の行が `deny` で、理由文に `trash` での出し直し方がある。合成判定は `deny`
- **find -delete を確認に上げる.** `.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh hook PreToolUse Bash '{"command":"find . -name \"*.orig\" -delete"}'`。`escalate-unsafe-bash.sh` の行が `ask` で、理由文の該当箇所が `【-delete】` を囲む。合成判定は `ask`
- **外へ cd した 1 回目.** `VERIFY_SESSION_ID=verify-cd-1 .claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh hook PreToolUse Bash '{"command":"cd /etc && head -1 hosts"}'`。`cd-outside-workspace-gate.sh` の行が `deny` で、理由文が絶対パスでの書き直しを案内する
- **同じセッションの 2 回目.** 同じコマンドを同じ `VERIFY_SESSION_ID=verify-cd-1` でもう一度呼ぶ。全行が `passthrough` で、合成判定は `none`

## Gotchas

- `cd-outside-workspace-gate.sh` は一時ディレクトリ（`/tmp`・`/var/folders`・`$TMPDIR`）を作業ディレクトリとして扱う。sandbox は一時ディレクトリの下にあるので、cd 先は `/etc` のような一時ディレクトリ外の実在するパスにする
- 「1 回だけ」の印は sandbox の TMPDIR に残る。同じ sandbox で 1 回目を確かめ直すときは、別の `VERIFY_SESSION_ID` を使う
- `cd-outside-workspace-gate.sh` は作業ディレクトリの一覧を sandbox の settings と cwd から読む。`--add-dir` で足した作業ディレクトリは再現しない
