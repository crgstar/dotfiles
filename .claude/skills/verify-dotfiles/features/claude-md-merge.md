# CLAUDE.md の結合と配線

`./setup.sh <env>` を走らせると、全環境共通の `.claude/CLAUDE.md` と環境別の `.claude/CLAUDE.local/<env>.md` が 1 つにつながり、`~/.claude/CLAUDE.md` から読めるようになる。CLAUDE.md が import する `FABLE.md` も同じディレクトリに並ぶ。

## Sub-features

- `concat`: `CLAUDE.md`、空行、`CLAUDE.local/<env>.md` の順につないで `.claude/CLAUDE.merged.md` にする
- `link`: `~/.claude/CLAUDE.md` を merged へ、`~/.claude/FABLE.md` を `.claude/FABLE.md` へのリンクにする
- `no-local`: `CLAUDE.local/<env>.md` が無い env では、`~/.claude/CLAUDE.md` を `.claude/CLAUDE.md` へ直接リンクする

## How to get to it (user POV)

- `./setup.sh <env>` を走らせる
- `./setup.sh <env> --only claude-md` を走らせる

## Driving it with verify-dotfiles.sh

Preconditions:

- Baseline のとおり launch 済みで、doctor が全行 `OK`

- **つなぐ.** `.claude/skills/verify-dotfiles/scripts/verify-dotfiles.sh launch` が配線する。`grep 'CLAUDE.md をマージしました' .local/verify-dotfiles/latest/setup.log` が `CLAUDE.md + CLAUDE.local/<env>.md` の 1 行を返す
- **中身が一致する.** `{ cat .claude/CLAUDE.md; echo; cat .claude/CLAUDE.local/<env>.md; } | cmp - .local/verify-dotfiles/latest/generated/CLAUDE.merged.md` が何も出さずに 0 で終わる
- **リンクを張る.** `grep -E '^\./\.claude/(CLAUDE|FABLE)\.md ' .local/verify-dotfiles/latest/links.txt` が 2 行を返す。`CLAUDE.md` は `<sandbox>/dotfiles/.claude/CLAUDE.merged.md` を、`FABLE.md` は `<sandbox>/dotfiles/.claude/FABLE.md` を指す

## Gotchas

- Claude Code が CLAUDE.md を読み込むことと、`@FABLE.md` の import が解決されることは、この手順では確かめられない。確かめられるのは、import 元と同じディレクトリに `FABLE.md` のリンクがあるところまで
- `no-local` を確かめるには、`.claude/settings.local/` にはあって `.claude/CLAUDE.local/` には無い env が要る。そういう env が無いなら未確認として報告する
