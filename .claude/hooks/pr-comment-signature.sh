#!/usr/bin/env bash
# PreToolUse hook: gh api / gh pr / gh issue で PR・issue・コメントの本文を送るとき、本文に
# Claude Code の署名が無ければ deny で差し戻す。判定は lib/gh-write-policy.sh。
#
# 背景:
#   respond-to-pr-review / review-comment などのスキルは、本文の末尾に空行 +
#     🤖 Generated with [Claude Code](https://claude.com/claude-code)
#   を付けることを必須としている。スキルを経由せず gh を直接叩くとこの規定を踏まずに
#   投稿できてしまい、実際に二度落とした。記憶・メモによる注意喚起では再発したため、機械的に止める。
#
# base (.claude/settings.json) に登録するので、クラウド routine でも動く。routine が確認待ちで
# 止まらないよう deny だけを返し、ask は返さない。確認なしで通す・確認に回すといった残りの判定は、
# 対話セッション専用の segment-allow.sh (gh api) と gh-write-policy.sh (gh pr / gh issue / MCP) が返す。
# 本文を hook が読めない形 (区切りを含むコマンド・クォート内の改行・本文ファイルが見つからない等) は
# ここでは素通しになる。
set -euo pipefail

# shellcheck source=lib/gh-write-policy.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/gh-write-policy.sh"

emit_deny() {
  jq -cn --arg r "$1" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
}

emit_pass() {
  printf '%s\n' '{}'
}

main() {
  local input cmd cwd bare
  input="$(cat)"
  cmd="$(jq -r '.tool_input.command // "" | tostring' <<<"$input" 2>/dev/null)" || { emit_pass; return 0; }
  cwd="$(jq -r '.cwd // "" | tostring' <<<"$input" 2>/dev/null)" || cwd=''
  # 全 Bash 呼び出しで起動するので、gh api / gh pr / gh issue の語が無ければ解析しない
  bare="$(printf '%s' "$cmd" | LC_ALL=C tr -d "\"'\\\\\`")"
  [[ "$bare" =~ [Gg][Hh][[:space:]]+(api|pr|issue) ]] || { emit_pass; return 0; }
  # deny を決めるのに GitHub への問い合わせ (下書きのレビューの確認) は要らない
  GHP_NO_REMOTE=1
  ghp_api_decide "$cmd" "$cwd"
  [ "$GHP_DECISION" = deny ] || ghp_cli_decide "$cmd" "$cwd"
  if [ "$GHP_DECISION" = deny ]; then
    emit_deny "$GHP_REASON"
  else
    emit_pass
  fi
}

# ---- self test --------------------------------------------------------------
# `bash pr-comment-signature.sh --self-test` で実行できる。
# 判定は stdin の JSON を読む main に対して行う（本番と同じ入口を通す）。判定の細部は gh-write-policy.sh の self-test。
run_self_test() {
  local fail=0 tmpdir
  tmpdir="$(mktemp -d "${TMPDIR:-/tmp/}pr-comment-sig-XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmpdir'" RETURN
  printf 'ok\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)\n' > "$tmpdir/signed.md"
  printf 'ok\n' > "$tmpdir/unsigned.md"

  _decide() {
    jq -cn --arg c "$1" --arg d "$tmpdir" '{tool_name:"Bash",tool_input:{command:$c},cwd:$d}' \
      | main \
      | jq -r '.hookSpecificOutput.permissionDecision // "pass"'
  }

  _assert() {
    local want="$1" name="$2" cmd="$3" got
    got="$(_decide "$cmd")"
    if [ "$got" = "$want" ]; then
      printf 'ok  : %s\n' "$name"
    else
      printf 'FAIL: %s (want %s, got %s)\n' "$name" "$want" "$got"
      fail=1
    fi
  }

  _assert pass '対象外: gh ではない'                'echo hello'
  _assert pass '対象外: コメントの GET'              'gh api repos/o/r/pulls/1/comments --paginate'
  _assert pass '対象外: gh pr view'                  'gh pr view 1'

  _assert deny 'スレッド返信に署名なし'              "gh api repos/o/r/pulls/1/comments/9/replies -X POST -f body='fixed'"
  _assert deny 'issue コメントに署名なし'            "gh api repos/o/r/issues/1/comments -X POST -f body='hi'"
  _assert deny 'PENDING レビュー (comments[][body]) に署名なし' \
    "gh api repos/o/r/pulls/1/reviews -f commit_id=abc -F 'comments[][path]=a.go' -F 'comments[][body]=nit'"
  _assert deny 'レビュー本文に署名なし (event 付きでも)' \
    "gh api repos/o/r/pulls/1/reviews -f body='summary' -f event=COMMENT"
  _assert deny 'GraphQL mutation に署名なし' \
    "gh api graphql -f query='mutation(\$b:String!){addComment(input:{subjectId:\"I_1\",body:\$b}){clientMutationId}}' -f b=x"
  _assert pass 'GraphQL の参照クエリ' \
    "gh api graphql -f query='query { repository(owner:\"o\",name:\"r\") { pullRequest(number:1) { comments(first:1) { nodes { body } } } } }'"

  # -F/--field の @ はファイル参照。中身を読んで判定する
  _assert pass '-F body=@署名ありファイル'  'gh api repos/o/r/issues/1/comments -F body=@signed.md'
  _assert deny '-F body=@署名なしファイル'  'gh api repos/o/r/issues/1/comments -F body=@unsigned.md'
  _assert pass '-F body=@解決できないパス (判定できないものは素通し)'  'gh api repos/o/r/issues/1/comments -F body=@/nope/none.md'
  # -f は @ を展開しない。リテラル `@path` が本文になるので署名は無い
  _assert deny '-f body=@ はファイル参照ではない' 'gh api repos/o/r/issues/1/comments -f body=@signed.md'

  # gh pr / gh issue
  _assert deny 'gh pr comment に署名なし'     'gh pr comment 1 --body-file unsigned.md'
  _assert pass 'gh pr comment に署名あり'     'gh pr comment 1 --body-file signed.md'
  _assert deny 'gh issue create に署名なし'   "gh issue create --title t --body 'x'"
  _assert pass '確認に回す形は素通し (ask は返さない)' 'gh pr ready 1'
  # 本文を読めない形は素通し (routine を止めない。対話セッションでは segment-allow.sh が差し戻す)
  _assert pass '区切りを含む形は素通し'        "cd /tmp && gh api repos/o/r/issues/1/comments -f body='hi'"

  if [ "$fail" = 0 ]; then
    printf '\nall tests passed.\n'
    return 0
  fi
  printf '\nsome tests failed.\n'
  return 1
}

if [ "${1:-}" = '--self-test' ]; then
  run_self_test
  exit $?
fi

main
