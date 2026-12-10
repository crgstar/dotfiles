---
name: verify-dotfiles
description: dotfiles リポの Claude Code まわり（setup.sh による配線、settings.json と CLAUDE.md のマージ、.claude/hooks の hook、~/.claude.json への MCP サーバー設定のマージ）を、本物の HOME から切り離した使い捨ての HOME で動かし、変更が効いたことを証拠付きで確かめる。hook・settings・permissions・setup.sh・CLAUDE.md・スキルの配線を変えたあとの「動作確認して」「効くか確かめて」「setup.sh を試走して」「この hook がどう判定するか見て」「verify して」で使う。対象外: launchd の常駐（reflect・cmux-pill・cc-voice-ptt）と cmux の設定の反映、ヘッドレスの claude による通しの確認、cmux のサイドバー・Ghostty・Karabiner の画面上の挙動、Nix / Homebrew による CLI の導入。
---

# verify-dotfiles

作業ツリーのコピーを sandbox（使い捨ての HOME）で `setup.sh` に配線させ、Claude Code が hook を起動するときと同じ JSON を hook に渡して確かめる。本物の `~/.claude`・dotfiles の生成物・launchd には触れない。

コマンドはリポのルートで実行する。

## Launch

```bash
.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh launch
```

env は `~/.zshrc.local` のリンク先から決まる。別の env を確かめるときは `launch home` のように渡す。`ready:` の行が出たら使える。

止まったとき:
- `前回の sandbox が残っています`: Cleanup してからやり直す
- `知らないターゲット`: `setup.sh` に増えたターゲットが HOME の外（launchctl・起動中のアプリ・ネットワーク）に触れるかを読み、スクリプト冒頭の `SAFE_TARGETS` か `EXCLUDED_TARGETS` に足す
- `setup.sh が exit N`: 表示された `setup.log` の末尾が原因。作業ツリーの変更が壊したなら、それが検証の結論になる

## Doctor

```bash
.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh doctor
```

読むだけの確認で、Drive の前と、結果がおかしいときに走らせる。`NG` が 1 行でもあれば Drive しない。
- `コピーが作業ツリーより古い`: launch のあとに作業ツリーを編集した。Cleanup して launch し直す
- `本物の配線か作業ツリーが launch 時と違う`: 続けて表示される差分を読む。`git-status:` の下だけの差分なら作業ツリーの編集なので、上と同じ対応。本物のリンク・生成物の sha・mcpServers・launchd の行が変わっていたら、検証が本物に触れた疑いがある。作業を止めてユーザに報告する

## Drive

まず [features/README.md](features/README.md) を読み、該当する機能のファイルを手順として使う。配線（setup.sh）は、機能ファイルの手順に従って Launch が残した証拠を読んで確かめる。hook は次で起動する。

```bash
.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh hook <Event> [<ツール名>] ['<JSON>'] [<cwd>]
```

- sandbox の `settings.json` から、その event と matcher に当たる hook を登録順に取り出し、sandbox の HOME と TMPDIR で 1 つずつ起動して判定を出す。PreToolUse では、全 hook の判定を合成した結果も出す。合成結果の `none` は、どの hook も判定せず静的ルール（`permissions.allow` / `ask` / `deny`）に任せるという意味
- JSON は、PreToolUse と PermissionRequest では `tool_input`、それ以外の event では入力に足すフィールド（例: `hook SessionStart compact '{"source":"compact"}'`。matcher の無い event は `hook Stop '' '{...}'` のように 2 つ目を空にする）
- cwd の既定は sandbox のコピーで、`.git` を持たない。git のリポの状態を読む判定（push の行き先など）を確かめるときは、4 つ目の引数にリポのパスを渡す
- 表示される理由文は 160 字で切ってある。全文は、出力の最後の `evidence:` 行が示すディレクトリの `<n>.stdout` を読む
- 「セッションで 1 回だけ」の判定は、`VERIFY_SESSION_ID=<任意の id>` を同じ値で付けて 2 回呼ぶ

Claude Code を通さずに起動しているので、次の 2 つは確かめられない。報告に未確認として書く。
- `if` による絞り込み。出力に `[if: ...]` が付いた hook は、Claude Code では条件に当たらなければ起動しない。ヘルパーは条件を評価せず全部起動する
- 静的ルールとの合成と、PermissionRequest と確認ダイアログの競合

## Evidence

証拠はリポの `.local/verify-dotfiles/<実行時刻>/` に残り、`.local/verify-dotfiles/latest` が最新の実行を指す。非公開の設定の中身を含むので、コミット・共有しない。

証明の基準:
- 変えたものを、ユーザが通る経路で動かす。hook は `hook` サブコマンドで settings の登録から起動し、hook のスクリプトを直接叩かない。各 hook の `--self-test` は証明に数えない
- 操作と結果を対で示す。hook なら payload と判定と理由文、配線なら `setup.log` の該当行とリンク・生成物の該当箇所
- 機能ファイルが入口を複数挙げていたら全部を動かす。動かさなかった入口は、試したコマンドと満たせなかった前提を添えて未確認として報告する

## Cleanup

```bash
.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh cleanup
```

sandbox をゴミ箱へ移し、証拠は残す。失敗した Launch のあとにも走らせる。

`isolation:` の行が `launch 前と同じ` でなければ `isolation.diff` を読む。`git-status:` の下だけの差分なら、検証中の作業ツリーの編集で起きたもの。それ以外の差分は、検証が本物に触れた疑いとして、作業を止めてユーザに報告する。

## Helpers

`scripts/verify-dotfiles.sh` を直したら、自己テストを走らせる。

```bash
.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh --self-test
```
