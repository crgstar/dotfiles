---
name: baton
description: 現在の会話を引き継ぎ書に圧縮し、新規に立てた Claude セッションへ渡して続きを再開させる。bb のスレッド内で呼ばれたら、同じ作業ツリーに新しい bb スレッドを立てて渡す。`/baton <新セッションの名前>` の明示呼出で起動。
argument-hint: "<新セッションの名前> [partial <引き継ぐ範囲>]"
disable-model-invocation: true
---

宛先は既存セッションから探さず、新規に立てる。`printenv BB_THREAD_ID` が値を返したら「bb のスレッドへ渡す」へ、返さなければ「cmux のワークスペースへ渡す」へ進む。

## 名前と範囲を決める

引数に `partial` があればその手前までが名前。引数が無ければ会話の主題から、`ListAgents` やスレッド一覧に並んだとき他と見分けが付く短い名前を作る。名前から `'` は落とす。下記の `'<name>'` の引用が壊れるため。

`partial` の後ろの自由テキストを「引き継ぐ範囲」として読む。名前そのものは「次セッションの焦点」としても読む。

## cmux のワークスペースへ渡す

1. `ListAgents` に同名の生存セッションがあれば、末尾に連番を足して一意にする。同名が 2 行あると `SendMessage` の宛先が一意に決まらないため。
2. `<name>` を決めた名前に、`<cwd>` を `git rev-parse --show-toplevel 2>/dev/null || pwd` の出力に置いて実行する。

```bash
cmux ping >/dev/null 2>&1 || { echo "cmux に接続できない。宛先を立てられないので中止" >&2; exit 1; }
out=$(CMUX_QUIET=1 cmux new-workspace --name '<name>' --cwd '<cwd>' --env 'BATON_NAME=<name>' --command 'claude -n "$BATON_NAME"' --focus false 2>&1) || {
  echo "ワークスペースを立てられないので中止: $out" >&2; exit 1
}
echo "$out" | grep -oE 'workspace:[0-9]+' || { echo "ref が読めないので中止: $out" >&2; exit 1; }
```

名前を `--command` に直接埋め込まず `--env` 経由で渡すのは、cmux が `--command` の非 ASCII 文字を二重に UTF-8 化して端末へ打ち込み、日本語のセッション名が化けるため。

3. `ListAgents` を呼び、`<name>` が peer に並ぶのを確認してから送る。並ばなければ呼び直す（ツール往復そのものが待ち時間になるので `sleep` は挟まない）。それでも並ばなければ `cmux read-screen --workspace workspace:<n> --lines 25` で画面を見て、その内容と ref をユーザに報告して止まる。信頼ダイアログ等で起動が止まっていることがあり、その解除は画面の持ち主に委ねる。
4. 引き継ぎ書は `SendMessage` の `message` に全文を載せて送る。送信後はユーザに宛先名と cmux のワークスペース ref を報告する。`--focus false` で立てているので画面は移らない。

## bb のスレッドへ渡す

1. `echo "$HOME/.local/state/baton/$(date +baton-%Y%m%d-%H%M%S).md"` の出力を `<path>` とし、引き継ぎ書を Write ツールで `<path>` に書く。本文を Bash のコマンドに埋め込まない。
2. `<name>` を決めた名前に、`<path>` を手順 1 のパスに置いて実行する。送り手と同じ作業ツリー・モデル・推論レベル・権限モードでスレッドが立つ。

```bash
e=$(bb thread log "$BB_THREAD_ID" --json --all | jq -ec '[.[] | select(.type == "client/turn/requested")] | last | .data.execution') || { echo "送り手の実行設定が読めないので中止" >&2; exit 1; }
out=$(bb thread spawn --project "$BB_PROJECT_ID" --environment "$BB_ENVIRONMENT_ID" --provider claude-code --model "$(jq -r .model <<<"$e")" --reasoning-level "$(jq -r .reasoningLevel <<<"$e")" --permission-mode "$(jq -r .permissionMode <<<"$e")" --title '<name>' --json --prompt-file '<path>')
id=$(jq -er .id <<<"$out") || { echo "スレッドを作れないので中止: $out" >&2; exit 1; }
echo "$id"
bb thread wait "$id" --event turn/started --timeout 60s >/dev/null && exit 0
bb thread show "$id" --json | jq -c '.thread | {status, title}'
bb thread log "$id" --json --all | jq -c '.[] | select(.type == "system/error") | .data'
exit 1
```

`--parent-self` は付けない。付けると送り手のアーカイブに受け手が巻き込まれ、共有している作業ツリーが消えるため。

3. 失敗したら出力をそのままユーザに報告して止まる。成功したらタイトルとスレッド ID を報告する。画面は移らない。

## 引き継ぎ書の冒頭

1 行目は受け手側で最初に目に入る行なので、`<ctx>: <焦点かひとこと要約>` の形で単体で意味が通る 1 文にする（`ctx` は `git rev-parse --show-toplevel 2>/dev/null || pwd` の末尾セグメント）。

2 行目に「read-baton スキルのスタンスで扱ってほしい」と書く。受け手には本文がメッセージとして届くので、read-baton が受け手側で自力発動しない。

bb のスレッドへ渡すときは、3 行目に元のスレッドへのリンクとして `引き継ぎ元: @thread:<BB_THREAD_ID の値>` と書く。

## 本文

PRD・plan・ADR・issue・commit・diff など、既に他の成果物に書かれている内容は転写しない。パスや URL で参照する。

git repo なら冒頭に branch・HEAD SHA・dirty ファイルの有無を記録する。受け手が「送信後に repo が動いたか」を機械的に検知する基準点になる。

主張には確認手段 (コマンド・パス・行番号) を添える。受け手は主張を一次情報で verify してから使うため、verify が 1 手で済む書き方が引き継ぎの速度を決める。

ユーザと合意済みの決定には「合意済み」と明記し、著者の判断・推測と区別する。受け手が確認すべき箇所を後者だけに絞れる。

`/tmp` または `$TMPDIR` 配下（macOS では `/var/folders/` を含む）のパスを本文に書くときは、送る前に移動先をユーザに確認する。移動したらパスを更新する。

未検証の進捗・完了状態は断定形で書かない。受け手がそのまま信じると実態との食い違いが生じるため、確認が必要な状態は「未確認」と明記するか確認手段を添える。

セッション内ツール（タスク管理等）の状態は宛先セッションへ引き継がれない。登録内容はタスク内容ごと本文に転写し「再登録が必要」と明示する。

「引き継ぐ範囲」が渡されていれば、範囲外の文脈は書かない（受け手が自分のスコープ外に手を出すのを防ぐため）。範囲が曖昧なら送る前に確認する。
