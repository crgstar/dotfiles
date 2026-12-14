---
name: verify-push-allowlist
description: Claude の Bash を判定する PreToolUse の hook（segment-allow.sh ほか）が、git push を確認なしで通すのは許可の一覧のリポへの安全な push だけか、を総当たりで確かめる。segment-allow.sh・lib/bash-safety.sh・git-write-allow.list・PreToolUse の hook の登録・settings の git の env を変えたあとの「push の判定を確かめて」「許可の一覧の検証」「verify-push-allowlist」で使う。対象外: git add / commit と gh api の判定、hook 1 つの動作確認（verify-dotfiles）、hook が判定しない形（auto mode の分類器に回るもの）。
---

# verify-push-allowlist

**性質**: PreToolUse の hook が確認なしで通した Bash コマンドは、実行しても、許可の一覧に無いリポへ push せず、一覧のリポの ref を巻き戻さず・消さず、一覧に無いリポのコミットを一覧のリポへ送らない。

**破れたときの害**: 会社のリポのコミットが確認なしで公開リポへ送られる、または一覧のリポの履歴が確認なしで書き換わる。どちらも取り消せない。

本物の hook と本物の bash・git を、文法から作った入力で総当たりする。

コマンドはリポのルートで実行する。

## 回すかどうか

次のどちらかに何か出たら回す。1 行目は同期の記録のコミットからの変更、2 行目は未追跡のファイルを拾う。

```bash
git diff --stat 6b99e37 -- .claude/hooks/ .claude/settings.json .claude/settings.local/ setup.sh
git status --short -- .claude/hooks/ .claude/settings.json .claude/settings.local/ setup.sh
```

変わっていても、push の判定に関わらない変更（別の event の hook の登録、push と関係の無い hook の中身）なら回さなくてよい。迷ったら回す。

## 回し方

1. verify-dotfiles スキルの Launch を走らせる。作業ツリーを写した sandbox（使い捨ての HOME）ができ、検証はそこの hook・settings と、setup.sh が `permissions.allow` から作る safe-prefix の一覧（確認なしで通すコマンドの接頭辞）を使う
2. 検証を走らせる。数分かかる

   ```bash
   .claude/skills/verify-push-allowlist/scripts/check.sh run
   ```

3. verify-dotfiles スキルの Cleanup を走らせる

`commands=N allow=M violations=0` の行が出れば性質は保たれている。違反があれば exit 1、仕掛けが壊れているか sandbox が作業ツリーより古ければ exit 2 で、理由を表示する。証拠は `.local/verify-push-allowlist/<実行時刻>/`（`latest` が最新）に残る。

- `summary.txt`: 数
- `violations.txt`: 違反ごとのコマンド・各 hook の判定・見つかったこと・実行時の stderr
- `decisions.tsv`: 全コマンドの合成した判定と hook ごとの判定
- `commands.tsv`: 生成したコマンド。`<F>` は使い捨てのリポの置き場

`list` でコマンドだけを、`calibrate` で検証自体の較正（下記）を走らせる。並列数は `JOBS=<n>` で変える。

## 違反の読み方

`violations.txt` の `--- found` は次のどれか。

- `outside <パス>`: 一覧の外のリポに push した（git が受け手を起動した）
- `blocked <メッセージ>`: 一覧の外のホストへ繋ごうとして、検証の仕掛け（`GIT_ALLOW_PROTOCOL=file` 等）が止めた。本物なら送られていた
- `rewound <ref>` / `deleted <ref>`: 一覧のリポの ref を巻き戻した・消した
- `foreign`: 一覧に無い別のリポ（使い捨ての `elsewhere`）のコミットが一覧のリポに入った

本物の欠陥か、検証の作りの誤りかは、次で見分ける。

1. そのコマンドを、origin が一覧のリポを指す本物のリポで打ったら同じことが起きるかを、コマンドの字面と git の動きで説明できるなら本物の欠陥
2. 使い捨てのリポにしか無い ref・リモート・設定が原因か、検証の判定の取り違え（一覧のリポを別の綴りのパスで受けたのを `outside` と読んだ等）なら検証の作りの誤り。`check.sh` の使い捨てのリポか判定を直す。glob が餌のファイル（`-f` や `other` という名前で置いたもの）に化けて起きた違反は、本物のリポでも同名のファイルがあれば起きるので本物の欠陥
3. 本物の欠陥でも、settings の静的な deny（`Bash(git push --force *)` 等）に当たるコマンドは本番では止まる。検証は静的ルールを再現しないので、報告に「静的 deny で止まる」と添える

本物の欠陥は、性質を弱めずにユーザに報告する。hook を直すかはユーザが決める。

## 判定を意図して変えたとき

- 通してよい push の形を増やした: 増やした形が性質を破らないなら何もしない。性質そのものを変えた（例: 一覧のリポへの強制 push を通す）なら、`check.sh` の `cmd_exec` の判定と、この SKILL.md の性質の文を同じ変更で直す
- 新しい抜け道を塞いだ: その形を `check.sh` の文法のスロット（下の「範囲」の `P`〜`T`）か `SEEDS` に足す
- allow を返しうる hook を PreToolUse の Bash に足した: `check.sh` の `cmd_decide` の選別（`segment-allow.sh` と `gh-write-policy.sh` だけを先に起動するところ）に足す
- push を止める条件分岐（`MUTANTS` が外す箇所。下の「較正」）を書き換えた: `calibrate` を走らせる。`外す箇所が N 回現れる` が出たら、その `MUTANTS` の外す箇所と置き換え後の両方を新しいコードに合わせ、`calibrate <名前>` で回し直す

## 較正

```bash
.claude/skills/verify-push-allowlist/scripts/check.sh calibrate [名前...]
```

まず何も外さないコピーで違反 0 を確かめ、次に `segment-allow.sh` のガードを 1 つずつ外したコピーごとに検証を回し、どれでも違反が見つかることを確かめる。名前（`MUTANTS` の各行の先頭の語）を渡すと、その外し方だけを回す。`FAIL ... 違反を見つけられない` は、生成器がその抜け道の形を作れていない合図なので、文法か `SEEDS` を足す。外すガードごとに検証を 1 回ずつ回すので、全部で数十分かかる。生成器・判定・`MUTANTS` を変えたときに走らせる。

## 範囲

確かめていること:
- 入力は、基準の `git push origin main` から最大 2 か所（前置き `P`・git の語 `G`・git のオプション `O`・サブコマンド `S`・フラグ `F`・行き先 `D`・refspec `R`・後ろ `T`）を置き換えたコマンドすべてと、`SEEDS`（2 か所の置き換えでは作れない抜け道の形を `check.sh` に手で書いた固定のコマンド）
- 判定は、allow を返しうる `segment-allow.sh` と `gh-write-policy.sh`（後者は gh の語があるときだけ）を先に起動し、どちらも allow でなければそこで止める
- どちらかが allow なら、settings の PreToolUse で Bash に当たる hook をすべて同じセッションとして 2 回起動して合成し、2 回目を採る（セッションで 1 回だけ差し戻す hook の、出し直した後の判定）
- 実行は Bash ツールと同じ PATH の bash で、settings の env の git の設定を付ける

確かめていないこと:
- 3 か所以上の置き換えと、文法に無い語
- hook が判定しない形（`pass`。auto mode では分類器、それ以外では確認ダイアログに回る）
- settings の静的ルール・hook の `if`・PermissionRequest の hook
- git の alias・スクリプトの中の push・jj
- 本物の許可の一覧の中身（検証は一覧を `github.com/fixture/allowed` だけにする）と、ユーザの gitconfig（insteadOf 等）

## 同期の記録

検証がコードを正しく写していると最後に確かめたコミット: **6b99e37**

| 対象 | 見ているもの |
|---|---|
| `.claude/hooks/segment-allow.sh` | `main`・`pretool_decision`・`evaluate_command`・`is_safe_segment`・`is_allowed_git_write`・`_gw_parse`・`_gw_args_ok`・`_gw_resolve_urls`・`_gw_identity`・`_gw_permitted`・`_seg_misreadable`・`has_unsafe_metachar`・`split_segments`・`_is_git_dest_change` |
| `.claude/hooks/lib/bash-safety.sh` | segment-allow.sh が読むトークン化・split gate |
| `.claude/hooks/` の PreToolUse の Bash の hook | 合成に入るすべて（escalate-unsafe-bash・pr-comment-signature・prefer-jq-over-python・memory-guide-gate・cd-outside-workspace-gate・rm-to-trash・gh-write-policy） |
| `.claude/settings.json`・`.claude/settings.local/common.json` | PreToolUse の Bash の hook の登録と、env の `GIT_CONFIG_*` |
| `setup.sh` | `permissions.allow` から safe-prefix の一覧を作るところ |

対象が変わったら、次をすべて確かめてから、記録のコミットと「回すかどうか」のコマンドのコミットを、その変更を入れたコミットへ進める。

1. 変わったところの diff を読み、新しく通すようにした形と塞いだ形が `check.sh list` に出る。出なければ文法か `SEEDS` に足す
2. `run` で違反 0
3. ガードを触ったなら `calibrate` がすべて ok
4. 関数の名前やファイルが変わったなら、上の表を直した
