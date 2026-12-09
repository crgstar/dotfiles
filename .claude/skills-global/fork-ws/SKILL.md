---
name: fork-ws
description: 今の Claude セッションを会話ごと複製（--fork-session）し、新しい cmux ワークスペースで起動する。元のセッションはそのまま続く。`/fork-ws <新セッションの名前> [最初の指示]` の明示呼出で起動。
argument-hint: "<新セッションの名前> [最初の指示]"
disable-model-invocation: true
---

引数の最初の空白までを名前、残りを最初の指示として読む。引数が無ければ会話の主題から、`ListAgents` に並んだとき他と見分けが付く短い名前を作る。名前から `'` は落とす。`ListAgents` に同名の生存セッションがあれば、末尾に連番を足して一意にする。

`<name>` を名前に、`<prompt>` を最初の指示（無ければ空）に置いて実行する。

```bash
cmux ping >/dev/null 2>&1 || { echo "cmux に接続できない。中止" >&2; exit 1; }
[ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || { echo "セッション ID が取れない。中止" >&2; exit 1; }
src=$(ls ~/.claude/projects/*/"$CLAUDE_CODE_SESSION_ID".jsonl 2>/dev/null | head -1)
[ -f "$src" ] || { echo "会話の記録が見つからない。中止: $CLAUDE_CODE_SESSION_ID" >&2; exit 1; }
cwd=$(jq -r 'select(.cwd) | .cwd' "$src" 2>/dev/null | head -1)
[ -d "$cwd" ] || { echo "起動ディレクトリが読めない。中止: $src" >&2; exit 1; }
prompt=$(cat <<'FORK_WS_PROMPT'
<prompt>
FORK_WS_PROMPT
)
out=$(CMUX_QUIET=1 cmux new-workspace --name '<name>' --cwd "$cwd" \
  --env "FORK_SRC=$CLAUDE_CODE_SESSION_ID" --env 'FORK_NAME=<name>' --env "FORK_PROMPT=$prompt" \
  --command 'claude --resume "$FORK_SRC" --fork-session -n "$FORK_NAME" ${FORK_PROMPT:+"$FORK_PROMPT"}' \
  --focus false 2>&1) || { echo "ワークスペースを立てられないので中止: $out" >&2; exit 1; }
echo "$out" | grep -oE 'workspace:[0-9]+' || { echo "ref が読めないので中止: $out" >&2; exit 1; }
```

`--cwd` は今の作業ディレクトリでなく、セッションを起動したディレクトリにする。`--resume` はそこから会話を探すため。名前と指示は `--command` に埋め込まず `--env` で渡す。cmux が `--command` の非 ASCII 文字を化けさせるため。

`ListAgents` を呼び、`<name>` が並ぶのを確認する。並ばなければ 1 回だけ呼び直す（`sleep` は挟まない）。それでも並ばなければ `cmux read-screen --workspace workspace:<n> --lines 25` で画面を見て、その内容と ref をユーザに報告して止まる。ワークスペースは閉じずに残す。

並んだら、名前とワークスペースの ref を報告する。複製した側では「このセッション中は許可」で通した操作をもう一度承認する必要があることを 1 行添える。
