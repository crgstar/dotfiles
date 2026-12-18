#!/usr/bin/env bash
# PreToolUse hook: gh pr / gh issue の書き込みと GitHub MCP の書き込みを、lib/gh-write-policy.sh で
# allow / ask / deny に振り分ける。gh api は segment-allow.sh の pretool_decision が同じライブラリで
# 判定するので、ここでは見ない。
#
# 登録は settings.local/common.json (対話セッション専用)。matcher は Bash と mcp__github__.*。
# base に置くと、クラウド routine の書き込みが確認待ちで止まる。署名の無い本文の deny だけは
# base の pr-comment-signature.sh が routine でも返す。
#
# 本文を hook が読めない形 (redirect) は、同じコマンドの 1 回目だけ deny で差し戻して
# --body-file で出し直させ、2 回目は ask にする。
#
# Usage:
#   1) フック本体: stdin に Claude Code が渡す JSON を受け取り、PreToolUse の決定を stdout に出す
#   2) セルフテスト: `bash gh-write-policy.sh --self-test` (ライブラリの判定もここで確かめる)

set -euo pipefail

# shellcheck source=lib/gh-write-policy.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/gh-write-policy.sh"

emit_decision() {
  jq -cn --arg d "$1" --arg r "$2" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r}}'
}

emit_pass() {
  printf '%s\n' '{}'
}

# 判定して GHP_DECISION / GHP_REASON を置く。$1: tool_name、$2: cwd、$3: command、$4: tool_input の JSON
decide() {
  local tool="$1" cwd="$2" cmd="$3" input="$4" bare
  GHP_DECISION=none; GHP_REASON=''
  case "$tool" in
    Bash)
      # 全 Bash 呼び出しで起動するので、pr / issue の語が無ければ解析しない。
      # クォートとバックスラッシュを消してから見る (bash は p"r" も pr として渡す)
      bare="$(printf '%s' "$cmd" | LC_ALL=C tr -d "\"'\\\\\`")"
      [[ "$bare" == *pr* || "$bare" == *issue* ]] || return 0
      ghp_cli_decide "$cmd" "$cwd"
      ;;
    mcp__github__*) ghp_mcp_decide "${tool#mcp__github__}" "$input" ;;
  esac
  return 0
}

main() {
  local input out tool cwd sid cmd tin
  input="$(cat)"
  # 不正な JSON では判定せず、静的ルールに任せる
  # 末尾の "." は番兵。$(...) が末尾の改行を削ると、cwd や session_id が空のとき行がずれて
  # 前の行の値 (tool_name など) が cwd・session_id に入るので、必ず最後の行が存在する形にする
  out="$(jq -r '(.tool_name // "" | tostring), (.cwd // "" | tostring | gsub("[\r\n]"; "")), (.session_id // "" | tostring | gsub("[\r\n]"; "")), "."' <<<"$input" 2>/dev/null)" \
    || { emit_pass; return 0; }
  tool="${out%%$'\n'*}"; out="${out#*$'\n'}"
  cwd="${out%%$'\n'*}"; out="${out#*$'\n'}"
  sid="${out%%$'\n'*}"
  cmd=''; tin='{}'
  if [ "$tool" = Bash ]; then
    cmd="$(jq -r '.tool_input.command // "" | tostring' <<<"$input" 2>/dev/null)" || { emit_pass; return 0; }
    [ -n "$cmd" ] || { emit_pass; return 0; }
  else
    tin="$(jq -c '.tool_input // {}' <<<"$input" 2>/dev/null)" || { emit_pass; return 0; }
  fi
  decide "$tool" "$cwd" "$cmd" "$tin"
  case "$GHP_DECISION" in
    allow|ask|deny) emit_decision "$GHP_DECISION" "$GHP_REASON" ;;
    redirect)
      if ghp_redirect_claim "$sid" "$cmd"; then
        emit_decision deny "$GHP_REASON"
      else
        emit_decision ask "${GHP_REASON} (同じコマンドの 2 回目なので、差し戻さずに確認に回しました)"
      fi
      ;;
    *) emit_pass ;;
  esac
}

# ---- self test --------------------------------------------------------------
# ライブラリの判定関数 (純粋。本文ファイルの読み取りだけ伴う) と、hook の入口 (main) を確かめる。
run_self_test() {
  local fail=0 tmp signed unsigned q_reply q_bad q_read
  tmp="$(mktemp -d "${TMPDIR:-/tmp/}gh-write-policy-XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  signed="$tmp/signed.md"; unsigned="$tmp/unsigned.md"
  printf 'ok\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)\n' > "$signed"
  printf 'ok\n' > "$unsigned"
  # 署名の位置: 途中にあるだけ (ログなど) / 後ろに Co-Authored-By と空行が続く
  printf 'a\n🤖 Generated with [Claude Code](https://claude.com/claude-code)\nb\nc\nd\n' > "$tmp/sig-middle.md"
  printf 'ok\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)\n\nCo-Authored-By: Claude <noreply@anthropic.com>\n\n\n' > "$tmp/sig-coauthor.md"
  q_reply="$tmp/reply.graphql"; q_bad="$tmp/bad.graphql"; q_read="$tmp/read.graphql"
  printf '%s\n' 'mutation($rid: ID!, $tid: ID!, $body: String!) {' \
    '  addPullRequestReviewThreadReply(input: {pullRequestReviewId: $rid, pullRequestReviewThreadId: $tid, body: $body}) {' \
    '    comment { id }' '  }' '}' > "$q_reply"
  printf '%s\n' 'mutation { addComment(input: {subjectId: "I_1", body: "書いた本文"}) { clientMutationId } }' > "$q_bad"
  printf '%s\n' 'query { viewer { login } }' > "$q_read"
  # 返信先の問い合わせは、既定で人のコメントと答える (self-test から GitHub に問い合わせない)
  GHP_REPLY_AUTHOR_STUB='User 1'
  # review-comment スキルの例と同じ形
  printf '%s\n' 'mutation($reviewId: ID!, $body: String!, $path: String!, $line: Int!, $prId: ID!) {' \
    '  addPullRequestReviewThread(input: {' \
    '    pullRequestId: $prId, pullRequestReviewId: $reviewId,' \
    '    body: $body, path: $path, line: $line, side: RIGHT' \
    '  }) { thread { comments(first: 1) { nodes { databaseId } } } }' '}' > "$tmp/thread.graphql"

  _chk() {
    local want="$1" name="$2"
    if [ "$GHP_DECISION" = "$want" ]; then
      printf 'ok  : %s\n' "$name"
    else
      printf 'FAIL: %s (want %s, got %s: %s)\n' "$name" "$want" "$GHP_DECISION" "$GHP_REASON"
      fail=1
    fi
  }
  _api() { ghp_api_decide "$3" "$tmp"; _chk "$1" "api: $2"; }
  _cli() { ghp_cli_decide "$3" "$tmp"; _chk "$1" "cli: $2"; }
  _mcp() { ghp_mcp_decide "$3" "$4"; _chk "$1" "mcp: $2 ($3)"; }
  # 署名の位置の判定 (純粋関数)。$2 は printf %b で読む (S は署名の行に置き換える)
  _sig() {
    local got body="${3//S/🤖 Generated with [Claude Code](https://claude.com/claude-code)}"
    got="$(printf '%b' "$body" | _ghp_tail_signature)"
    if [ "$got" = "$1" ]; then printf 'ok  : sig: %s\n' "$2"; else printf 'FAIL: sig: %s (want %s, got %s)\n' "$2" "$1" "$got"; fail=1; fi
  }

  # --- 署名の位置 (空行を除いた最後の GHP_SIG_TAIL 行)
  _sig signed   '最後の行'                         'ok\n\nS\n'
  _sig signed   '空行を除いて後ろから 3 行目'      'a\nS\nb\n\nc\n\n'
  _sig unsigned '空行を除いて後ろから 4 行目'      'a\nS\nb\nc\nd\n'
  _sig signed   '末尾に改行が無い'                 'ok\n\nS'
  _sig signed   'CRLF (\r だけの行は空行)'         'a\r\nS\r\n\r\nb\r\n\r\nc\r\n'
  _sig unsigned 'CRLF で後ろから 4 行目'           'S\r\na\r\nb\r\nc\r\n'
  _sig unsigned '空の本文'                         ''
  _sig unsigned '空行だけの本文'                   '\n\n  \n'

  # --- 形の検査
  _api none   '区切りを含み、本文の無い形は従来の判定に任せる'  'gh api repos/o/r/pulls/1 -X PATCH -f title=x && echo ok'
  _api redirect '区切りを含み、本文を渡す形は差し戻す'         "gh api repos/o/r/issues/1/comments -F body=@signed.md && echo ok"
  _api redirect 'クォート内の改行で本文を渡す形は差し戻す'     $'gh api repos/o/r/issues/1/comments -f body=\'a\n\nGenerated with [Claude Code](x)\''
  _api redirect '$(...) で本文を渡す形は差し戻す'              'gh api repos/o/r/issues/1/comments -f body="$(cat signed.md)"'
  _api none   'event 付きは読めない形でも従来の ask'           $'gh api repos/o/r/pulls/1/reviews -f event=COMMENT -f body=\'a\nb\''
  _api redirect '空のクォートは読めない形 (tokenize がずれる)'    "gh api repos/o/r/issues/1/comments -F body=@signed.md -f title=''"
  _api redirect 'クォートしていない [ ] は glob なので読めない'   'gh api repos/o/r/pulls/1/reviews -F comments[][body]=@signed.md'
  _api none   'gh api でないコマンド'                          'echo gh api'

  # --- REST: 会話のコメント
  _api allow  'issue コメント (署名ありファイル)'      'gh api repos/o/r/issues/1/comments -F body=@signed.md'
  _api allow  '絶対パスのファイル'                     "gh api repos/o/r/issues/1/comments -F body=@${signed}"
  _api allow  '{owner}/{repo} のプレースホルダ'        'gh api repos/{owner}/{repo}/issues/1/comments -F body=@signed.md'
  _api deny   'issue コメント (署名なしファイル)'      'gh api repos/o/r/issues/1/comments -F body=@unsigned.md'
  _api deny   '署名が本文の途中にあるだけ'             'gh api repos/o/r/issues/1/comments -F body=@sig-middle.md'
  _api allow  '署名の後ろに Co-Authored-By と空行'     'gh api repos/o/r/issues/1/comments -F body=@sig-coauthor.md'
  _api deny   'issue コメント (1 行の本文は署名なし)'  "gh api repos/o/r/issues/1/comments -f body='hi'"
  _api deny   '-f body=@ はファイル参照ではない'       'gh api repos/o/r/issues/1/comments -f body=@signed.md'
  _api redirect '読めないファイル'                     'gh api repos/o/r/issues/1/comments -F body=@nope.md'
  _api redirect '標準入力'                             'gh api repos/o/r/issues/1/comments -F body=@-'
  _api deny   '本文が無い'                             'gh api repos/o/r/issues/1/comments -X POST'
  _api ask    '本文が 2 回'                            'gh api repos/o/r/issues/1/comments -F body=@signed.md -F body=@signed.md'
  _api ask    '知らないフィールド'                     'gh api repos/o/r/issues/1/comments -F body=@signed.md -f x=1'
  _api deny   '本文が 2 回 (後ろが署名なし)'           'gh api repos/o/r/issues/1/comments -F body=@signed.md -F body=@unsigned.md'
  _api deny   '本文が 2 回 (前が署名なし)'             'gh api repos/o/r/issues/1/comments -F body=@unsigned.md -F body=@signed.md'
  _api allow  '公開済みコメントの編集 (署名あり)'      'gh api repos/o/r/issues/comments/9 -X PATCH -F body=@signed.md'
  _api allow  'インラインコメントの編集 (署名あり)'    'gh api repos/o/r/pulls/comments/9 -X PATCH -F body=@signed.md'
  _api deny   '公開済みコメントの編集 (署名なし)'      'gh api repos/o/r/issues/comments/9 -X PATCH -F body=@unsigned.md'
  _api allow  'コメントの削除'                         'gh api repos/o/r/issues/comments/9 -X DELETE'
  _api allow  '連結形の -XDELETE'                      'gh api -XDELETE repos/o/r/pulls/comments/9'
  _api none   'メソッドが 2 つ (呼び出し側の ask)'                        'gh api repos/o/r/issues/comments/9 -X DELETE -X PATCH'
  _api ask    '下書きを経ないインラインコメント'       'gh api repos/o/r/pulls/1/comments -F body=@signed.md'
  _api ask    '下書きを経ない返信'                     'gh api repos/o/r/pulls/1/comments/9/replies -F body=@signed.md'
  _api deny   '下書きを経ない返信でも署名なしは deny'  'gh api repos/o/r/pulls/1/comments/9/replies -F body=@unsigned.md'

  # --- REST: Copilot のコメントへの返信
  GHP_REPLY_AUTHOR_STUB='Bot 175728472'
  _api allow  'Copilot への返信'                       'gh api repos/o/r/pulls/1/comments/9/replies -F body=@signed.md'
  _api allow  'Copilot への返信 (respond-to-pr-review の形)'  'gh api repos/{owner}/{repo}/pulls/1/comments/9/replies -F body=@signed.md --jq .id'
  _api deny   'Copilot への返信でも署名なしは deny'    'gh api repos/o/r/pulls/1/comments/9/replies -F body=@unsigned.md'
  _api ask    'Copilot への返信でも知らないフィールド'  'gh api repos/o/r/pulls/1/comments/9/replies -F body=@signed.md -f x=1'
  _api ask    'Copilot への返信でも前置き付き'         'GH_REPO=a/b gh api repos/o/r/pulls/1/comments/9/replies -F body=@signed.md'
  _api ask    'Copilot への返信でもメソッドの表記揺れ'  'gh api -X post repos/o/r/pulls/1/comments/9/replies -F body=@signed.md'
  _api redirect 'Copilot への返信で本文を読めない'      'gh api repos/o/r/pulls/1/comments/9/replies -F body=@nope.md'
  _api ask    '返信でないインラインコメントは Copilot でも ask'  'gh api repos/o/r/pulls/1/comments -F body=@signed.md'
  GHP_REPLY_AUTHOR_STUB='User 175728472'
  _api ask    'ID だけ Copilot と同じ人'               'gh api repos/o/r/pulls/1/comments/9/replies -F body=@signed.md'
  GHP_REPLY_AUTHOR_STUB='reply'
  _api ask    '宛先が先頭のコメントでない'             'gh api repos/o/r/pulls/1/comments/9/replies -F body=@signed.md'
  GHP_REPLY_AUTHOR_STUB='error'
  _api ask    '返信先を問い合わせられない'             'gh api repos/o/r/pulls/1/comments/9/replies -F body=@signed.md'
  unset GHP_REPLY_AUTHOR_STUB
  GHP_NO_REMOTE=1
  _api ask    '問い合わせない設定 (GHP_NO_REMOTE) では通さない'  'gh api repos/o/r/pulls/1/comments/9/replies -F body=@signed.md'
  unset GHP_NO_REMOTE
  GHP_REPLY_AUTHOR_STUB='User 1'
  _api deny   'ask のフィールドがあっても署名なしは deny'  'gh api repos/o/r/issues/1/comments -F body=@unsigned.md -f event=COMMENT'

  # --- REST: レビュー
  _api allow  '下書きのレビュー (comments[][body])'     "gh api repos/o/r/pulls/1/reviews -f commit_id=abc -F 'comments[][path]=a.go' -F 'comments[][line]=3' -F 'comments[][body]=@signed.md'"
  _api allow  '本文の無い下書きのレビュー'              'gh api repos/o/r/pulls/1/reviews -X POST -f commit_id=abc'
  _api allow  '空の下書きのレビュー (respond-to-pr-review の形)'  "gh api repos/o/r/pulls/1/reviews -X POST --jq '{node_id, id}'"
  _api deny   '下書きのレビューの指摘に署名なし'        "gh api repos/o/r/pulls/1/reviews -F 'comments[][body]=@signed.md' -F 'comments[][body]=@unsigned.md'"
  _api ask    'event 付きのレビューは公開'              'gh api repos/o/r/pulls/1/reviews -F body=@signed.md -f event=COMMENT'
  _api ask    'レビューの submit'                       'gh api repos/o/r/pulls/1/reviews/5/events -f event=COMMENT'
  _api deny   'レビューの submit でも署名なしは deny'   'gh api repos/o/r/pulls/1/reviews/5/events -f event=COMMENT -F body=@unsigned.md'
  _api allow  'レビュー本文の更新 (署名あり)'           'gh api repos/o/r/pulls/1/reviews/5 -X PUT -F body=@signed.md'
  _api allow  '下書きのレビューの破棄'                  'gh api repos/o/r/pulls/1/reviews/5 -X DELETE'

  # --- REST: PR・issue の本体と本文を送らない書き込み
  _api allow  '下書きの PR の作成'                      'gh api repos/o/r/pulls -f title=t -f head=h -f base=main -F draft=true -F body=@signed.md'
  _api ask    '下書きでない PR の作成'                  'gh api repos/o/r/pulls -f title=t -f head=h -f base=main -F body=@signed.md'
  _api deny   'PR の作成に署名なし'                     'gh api repos/o/r/pulls -f title=t -f head=h -f base=main -F draft=true -F body=@unsigned.md'
  _api allow  'PR の本文の書き換え (署名あり)'          'gh api repos/o/r/pulls/1 -X PATCH -F body=@signed.md -f title=t'
  _api allow  'PR のタイトルだけ'                       'gh api repos/o/r/pulls/1 -X PATCH -f title=t'
  _api allow  'issue の作成 (署名あり)'                 "gh api repos/o/r/issues -f title=t -F body=@signed.md -f 'labels[]=bug'"
  _api deny   'issue の作成に本文なし'                  'gh api repos/o/r/issues -f title=t'
  _api ask    'issue の作成で担当者'                    "gh api repos/o/r/issues -f title=t -F body=@signed.md -f 'assignees[]=me'"
  _api allow  'issue を閉じる'                          'gh api repos/o/r/issues/1 -X PATCH -f state=closed -f state_reason=completed'
  _api allow  'ラベルの追加'                            "gh api repos/o/r/issues/1/labels -f 'labels[]=bug'"
  _api allow  'ラベルの削除'                            'gh api repos/o/r/issues/1/labels/bug -X DELETE'
  _api allow  'Copilot へのレビュー依頼 (effort 付き)'  'gh api repos/o/r/pulls/1/copilot-code-review -f review_effort=max'
  _api ask    '人へのレビュー依頼'                      "gh api repos/o/r/pulls/1/requested_reviewers -f 'reviewers[]=alice'"
  _api ask    '担当者の追加'                            "gh api repos/o/r/issues/1/assignees -f 'assignees[]=alice'"
  _api ask    'マージは対象外の書き込み'                'gh api repos/o/r/pulls/1/merge -X PUT'
  _api none   'リポ外の API (呼び出し側の ask)'                            'gh api user/repos -f name=x'
  _api deny   '白名簿に無いリポ配下の API でも本文の署名なしは deny'   'gh api repos/o/r/commits/abc/comments -f body=x'
  _api ask    '白名簿に無いリポ配下の API (署名あり)'               'gh api repos/o/r/commits/abc/comments -F body=@signed.md'
  _api deny   'リポの下でない API でも本文の署名なしは deny'          'gh api orgs/o/teams/t/discussions/1/comments -f body=x'
  _api ask    'コメント以外の本文 (リリースノート) は署名を見ない'    'gh api repos/o/r/releases -f tag_name=v1 -f body=x'
  _api deny   'パーセントエンコードしたパスでも本文の署名を見る'      'gh api repos/o/r/commits/abc/comm%65nts -f body=x'
  _api none   '読めない形の読み取りで --jq に body: があっても差し戻さない'  "gh api repos/o/r/issues/1/comments --jq '{body: .body}' | head"
  _api redirect '読めない形の mutation の body: は差し戻す'  $'gh api graphql -f query=\'mutation{addComment(input:{subjectId:"I_1",body:"x"}){clientMutationId}}\' | head'
  _api none   'リポの下でないコメント以外の本文は判定しない'          'gh api user/repos -f name=x -f body=x'
  _api ask    '環境変数付きは allow にしない'                         'GH_REPO=o/r gh api repos/o/r/issues/1/comments -F body=@signed.md'
  _api deny   '環境変数付きでも署名なしは deny'                       'GH_REPO=o/r gh api repos/o/r/issues/1/comments -f body=x'
  _api redirect 'クエリ文字列 (? は glob)'                            'gh api repos/o/r/issues/1/comments?x=1 -F body=@signed.md'
  _api ask    '本文以外をファイルから読む'              'gh api repos/o/r/pulls/1 -X PATCH -F title=@signed.md'
  _api none   '--input (呼び出し側の ask)'                                 'gh api repos/o/r/issues/1/comments --input signed.md'
  _api none   '--hostname (呼び出し側の ask)'                              'gh api --hostname evil.example repos/o/r/issues/1/comments -F body=@signed.md'
  _api none   'Accept 以外のヘッダ (呼び出し側の ask)'                     "gh api -H 'X-HTTP-Method-Override: DELETE' repos/o/r/issues/1/comments -F body=@signed.md"
  _api allow  'Accept ヘッダと --jq'                    "gh api -H 'Accept: application/vnd.github+json' repos/o/r/issues/1/comments -F body=@signed.md --jq .id"
  # メソッドの表記揺れ (小文字・-X=) も書き込みとして読む。揃っていない形は allow にしない
  _api deny   '小文字の -X post でも署名なしは deny'    'gh api -X post repos/o/r/issues/1/comments -f body=x'
  _api deny   '--method=Post でも署名なしは deny'       'gh api --method=Post repos/o/r/issues/1/comments -f body=x'
  _api deny   '-X=POST でも署名なしは deny'             'gh api -X=POST repos/o/r/issues/1/comments -f body=x'
  _api deny   '小文字の post の GraphQL でも署名なしは deny'  "gh api -X post graphql -f query='mutation(\$b:String!){addComment(input:{subjectId:\"I_1\",body:\$b}){clientMutationId}}' -f b=x"
  _api ask    '小文字の post (署名あり) は allow にしない'    'gh api -X post repos/o/r/issues/1/comments -F body=@signed.md'
  _api none   '小文字の get は読み取り'                 'gh api -X get repos/o/r/issues/1/comments -f per_page=1'
  # 読めないオプションがあっても、本文のフィールドの署名は見る (deny か none だけ)
  _api deny   '知らないオプション + 署名なしの本文'     'gh api repos/o/r/issues/1/comments -f body=x --paginate'
  _api deny   '-iX 連結 + 署名なしの本文'               'gh api -iX POST repos/o/r/issues/1/comments -f body=x'
  _api none   '知らないオプション + 署名ありの本文 (呼び出し側の ask)'  'gh api repos/o/r/issues/1/comments -F body=@signed.md --paginate'
  _api deny   '値を取る知らないオプション + 署名なしの本文'  'gh api -p v1 repos/o/r/issues/1/comments -f body=x'
  _api none   '知らないヘッダ + リリースノート (コメント以外の本文は署名を見ない)'  "gh api -H 'X-GitHub-Api-Version: 2022-11-28' repos/o/r/releases -f tag_name=v1 -f body=x"
  _api none   '知らないオプション + リリースノート'      'gh api --paginate repos/o/r/releases/1 -X PATCH -f body=x'
  _api deny   '知らないオプション + GraphQL の本文の変数'  "gh api graphql --paginate -f query='mutation(\$body:String!){addComment(input:{subjectId:\"I_1\",body:\$body}){clientMutationId}}' -f body=x"
  # クオートしたクエリ文字列 (読める形) でも、本文の署名は見る
  _api deny   'クエリ文字列 + 署名なしの本文'            "gh api 'repos/o/r/issues/1/comments?x=1' -f body=x"
  _api ask    'クエリ文字列 + 署名ありの本文'            "gh api 'repos/o/r/issues/1/comments?x=1' -F body=@signed.md"
  _api ask    'クエリ文字列 + リリースノート'            "gh api 'repos/o/r/releases?x=1' -f tag_name=v1 -f body=x"
  # URL で書いたエンドポイントでも、PR・issue の本文の署名は見る
  _api deny   'URL の issue の作成 + 署名なしの本文'     'gh api https://api.github.com/repos/o/r/issues -f title=t -f body=x'
  _api deny   'URL の PR の更新 + 署名なしの本文'        'gh api https://api.github.com/repos/o/r/pulls/1 -X PATCH -f body=x'
  _api none   'URL の issue の作成 + 署名ありの本文 (呼び出し側の ask)'  'gh api https://api.github.com/repos/o/r/issues -f title=t -F body=@signed.md'
  _api none   'URL のリリースノート'                     'gh api https://api.github.com/repos/o/r/releases -f tag_name=v1 -f body=x'
  # 読めない形: 本文の語 (prevent・event handler) を event 付きの書き込みと読まない
  _api redirect '読めない形で本文に prevent'              "cat x >/dev/null; gh api repos/o/r/issues/1/comments -f body='this will prevent it'"
  _api redirect '読めない形で本文ファイル名に event'      'gh api repos/o/r/issues/1/comments -f body="$(cat event-notes.md)"'
  _api none   '読めない形の連結した -fevent= は従来の ask'  "cat x >/dev/null; gh api repos/o/r/pulls/1/reviews -fevent=APPROVE -f body=x"
  _api none   '読めない形の GraphQL の event: は従来の ask'  $'gh api graphql -f query=\'mutation{addPullRequestReview(input:{pullRequestId:"P",event: APPROVE,body:"x"}){clientMutationId}}\' | head'
  _api redirect '読めない形のクォートした "gh" api'        "cat x >/dev/null; \"gh\" api repos/o/r/issues/1/comments -f body=x"
  _api redirect '読めない形の大文字の GH api'             'cat x >/dev/null; GH api repos/o/r/issues/1/comments -f body=x'
  # 前置きのオプション
  _api deny   'env -u の後ろの gh でも署名なしは deny'  'env -u X gh api repos/o/r/issues/1/comments -f body=x'

  # --- GraphQL
  GHP_REVIEW_STATE_STUB='PENDING true'
  _api allow  '下書きのレビューへの返信 (クエリと本文がファイル)' "gh api graphql -F query=@reply.graphql -f rid=PRR_1 -f tid=PRRT_1 -F body=@signed.md"
  _api deny   '下書きのレビューへの返信に署名なし'                "gh api graphql -F query=@reply.graphql -f rid=PRR_1 -f tid=PRRT_1 -F body=@unsigned.md"
  _api allow  '下書きのレビューへの指摘 (review-comment の形)'  "gh api graphql -F query=@thread.graphql -f prId=PR_1 -f reviewId=PRR_1 -F body=@signed.md -f path=path/to/file.go -F line=123"
  _api allow  'スレッドの一覧 (respond-to-pr-review の形)'  "gh api graphql -f query='query{repository(owner:\"o\",name:\"r\"){pullRequest(number:1){reviewThreads(first:100){nodes{id comments(first:1){nodes{databaseId}}}}}}}'"
  _api allow  '1 行のクエリ'  "gh api graphql -f query='mutation(\$b:String!){addComment(input:{subjectId:\"I_kw1\",body:\$b}){clientMutationId}}' -F b=@signed.md"
  GHP_REVIEW_STATE_STUB='COMMENTED true'
  _api ask    '宛先のレビューが公開済み'      "gh api graphql -F query=@reply.graphql -f rid=PRR_1 -f tid=PRRT_1 -F body=@signed.md"
  GHP_REVIEW_STATE_STUB='error'
  _api ask    '宛先を問い合わせられない'      "gh api graphql -F query=@reply.graphql -f rid=PRR_1 -f tid=PRRT_1 -F body=@signed.md"
  GHP_REPLY_AUTHOR_STUB='Bot 175728472'
  _api ask    '宛先のレビューが公開済みなら Copilot のスレッドでも ask'  "gh api graphql -F query=@reply.graphql -f rid=PRR_1 -f tid=PRRT_1 -F body=@signed.md"
  unset GHP_REVIEW_STATE_STUB
  _api allow  'pullRequestReviewId が無い Copilot のスレッドへの返信'  "gh api graphql -f query='mutation(\$b:String!){addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:\"PRRT_1\",body:\$b}){comment{id}}}' -F b=@signed.md"
  _api deny   'Copilot のスレッドへの返信でも署名なしは deny'          "gh api graphql -f query='mutation(\$b:String!){addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:\"PRRT_1\",body:\$b}){comment{id}}}' -F b=@unsigned.md"
  _api ask    'スレッドをファイルから読む返信'                         "gh api graphql -f query='mutation(\$t:ID!,\$b:String!){addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:\$t,body:\$b}){comment{id}}}' -F t=@tid.txt -F b=@signed.md"
  GHP_REPLY_AUTHOR_STUB='User 1'
  _api ask    'pullRequestReviewId が無い返信'  "gh api graphql -f query='mutation(\$b:String!){addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:\"PRRT_1\",body:\$b}){comment{id}}}' -F b=@signed.md"
  _api redirect '本文を文書に書いた mutation'    'gh api graphql -F query=@bad.graphql'
  _api allow  '参照クエリ'                       'gh api graphql -F query=@read.graphql'
  _api ask    'submit は ask'  "gh api graphql -f query='mutation{submitPullRequestReview(input:{pullRequestReviewId:\"PRR_1\",event:COMMENT}){clientMutationId}}'"
  _api deny   '白名簿に無い mutation でも署名なしは deny'  "gh api graphql -f query='mutation(\$b:String!){submitPullRequestReview(input:{pullRequestReviewId:\"PRR_1\",event:COMMENT,body:\$b}){clientMutationId}}' -F b=@unsigned.md"
  _api ask    'event 付きの addPullRequestReview'  "gh api graphql -f query='mutation(\$b:String!){addPullRequestReview(input:{pullRequestId:\"PR_1\",event:COMMENT,body:\$b}){clientMutationId}}' -F b=@signed.md"
  _api allow  'event なしの addPullRequestReview'  "gh api graphql -f query='mutation(\$b:String!){addPullRequestReview(input:{pullRequestId:\"PR_1\",body:\$b}){clientMutationId}}' -F b=@signed.md"
  _api ask    'input を変数で渡す'  "gh api graphql -f query='mutation(\$i:AddCommentInput!){addComment(input:\$i){clientMutationId}}' -f i=x"
  _api ask    '配列の変数は中身を読めない'  "gh api graphql -f query='mutation(\$t:[DraftPullRequestReviewThread]){addPullRequestReview(input:{pullRequestId:\"PR_1\",threads:\$t}){clientMutationId}}' -F 't[][body]=x'"
  _api deny   '変数が 2 回 (後ろが署名なし)'  "gh api graphql -f query='mutation(\$b:String!){addComment(input:{subjectId:\"I_1\",body:\$b}){clientMutationId}}' -F b=@signed.md -F b=@unsigned.md"
  _api deny   '変数が 2 回 (前が署名なし)'  "gh api graphql -f query='mutation(\$b:String!){addComment(input:{subjectId:\"I_1\",body:\$b}){clientMutationId}}' -F b=@unsigned.md -F b=@signed.md"
  _api ask    '変数が 2 回 (両方署名あり)'  "gh api graphql -f query='mutation(\$b:String!){addComment(input:{subjectId:\"I_1\",body:\$b}){clientMutationId}}' -F b=@signed.md -F b=@signed.md"
  _api ask    'mutation が 2 つ'  "gh api graphql -f query='mutation{resolveReviewThread(input:{threadId:\"T_1\"}){clientMutationId} requestReviews(input:{pullRequestId:\"PR_1\"}){clientMutationId}}'"
  _api allow  'スレッドの resolve'  "gh api graphql -f query='mutation{resolveReviewThread(input:{threadId:\"T_1\"}){thread{id}}}'"
  _api ask    '人へのレビュー依頼'  "gh api graphql -f query='mutation{requestReviews(input:{pullRequestId:\"PR_1\",userIds:[\"U_1\"]}){clientMutationId}}'"
  _api ask    '担当者を含む updateIssue'  "gh api graphql -f query='mutation{updateIssue(input:{id:\"I_1\",assigneeIds:[\"U_1\"]}){clientMutationId}}'"
  _api ask    '下書きでない createPullRequest'  "gh api graphql -f query='mutation(\$b:String!){createPullRequest(input:{repositoryId:\"R_1\",baseRefName:\"main\",headRefName:\"h\",title:\"t\",body:\$b}){clientMutationId}}' -F b=@signed.md"
  _api allow  '下書きの createPullRequest'  "gh api graphql -f query='mutation(\$b:String!){createPullRequest(input:{repositoryId:\"R_1\",baseRefName:\"main\",headRefName:\"h\",title:\"t\",draft:true,body:\$b}){clientMutationId}}' -F b=@signed.md"
  _api ask    '本文以外の変数をファイルから読む'  "gh api graphql -F query=@read.graphql -F x=@signed.md"
  _api ask    'operationName'  'gh api graphql -F query=@read.graphql -f operationName=x'

  # --- gh pr / gh issue
  _cli allow  '下書きの PR の作成'            'gh pr create --draft --title t --body-file signed.md'
  _cli allow  'gh pr new も同じ'              'gh pr new -d -t t -F signed.md --base main'
  _cli ask    '下書きでない PR の作成'        'gh pr create --title t --body-file signed.md'
  _cli allow  'create-pr の形 (日本語のタイトル)'  "gh pr create --draft --title 'gh: 本文の渡し方を直す' --body-file signed.md"
  _cli deny   'create-pr の形で署名なし'      "gh pr create --draft --title 'gh: 本文の渡し方を直す' --body-file unsigned.md"
  _cli redirect 'タイトルのダブルクォート内のバッククォートは読めない'  'gh pr create --draft --title "fix: `x` を直す" --body-file signed.md'
  _cli ask    '--draft=false は下書きでない'  'gh pr create --draft=false --title t --body-file signed.md'
  _cli deny   'PR の作成に署名なし'           'gh pr create --draft --title t --body-file unsigned.md'
  _cli deny   'PR の作成に本文なし'           'gh pr create --draft --title t'
  _cli ask    '人へのレビュー依頼つき'        'gh pr create --draft --title t --body-file signed.md --reviewer alice'
  _cli redirect '--fill の本文は読めない'     'gh pr create --draft --fill'
  _cli redirect 'ヒアドキュメントの本文'      $'gh pr create --draft --title t --body "$(cat <<\'EOF\'\nx\nEOF\n)"'
  _cli redirect '標準入力の本文'              'gh pr create --draft --title t --body-file -'
  _cli ask    '知らないオプション'            'gh pr create --draft --title t --body-file signed.md --foo'
  _cli deny   '-b の連結形 (署名なし)'        'gh pr comment 1 -bx'
  _cli allow  '-b の連結形 (署名あり)'        "gh pr comment 1 -b'ok Generated with [Claude Code](u)'"
  _cli deny   '環境変数付きでも署名なしは deny'   'GH_REPO=o/r gh pr comment 1 --body-file unsigned.md'
  _cli ask    '環境変数付きは allow にしない'     'GH_REPO=o/r gh pr comment 1 --body-file signed.md'
  _cli deny   'パス付きの gh でも署名なしは deny'  '/opt/homebrew/bin/gh pr comment 1 --body-file unsigned.md'
  _cli deny   'command gh でも署名なしは deny'    'command gh pr comment 1 --body-file unsigned.md'
  _cli allow  'コメント (署名あり)'           'gh pr comment 1 --body-file signed.md'
  _cli deny   'コメント (署名なし)'           'gh issue comment 1 --body-file unsigned.md'
  _cli allow  '最後のコメントの編集'          'gh pr comment 1 --edit-last --body-file signed.md'
  _cli allow  '最後のコメントの削除'          'gh pr comment 1 --delete-last --yes'
  _cli ask    '--attach'                      'gh pr comment 1 --body-file signed.md --attach a.png'
  _cli allow  'PR の本文の書き換え'           'gh pr edit 1 --body-file signed.md --title t'
  _cli allow  'Copilot へのレビュー依頼'      'gh pr edit 1 --add-reviewer @copilot'
  _cli ask    '人へのレビュー依頼'            'gh pr edit 1 --add-reviewer alice'
  _cli ask    '人と Copilot をまとめて依頼'   'gh pr edit 1 --add-reviewer @copilot,alice'
  _cli ask    '@me を担当者に'                'gh issue edit 1 --add-assignee @me'
  _cli allow  'Copilot を担当者に'            'gh issue edit 1 --add-assignee @copilot'
  _cli ask    'タイトルと人の混在'            'gh pr edit 1 --title t --add-reviewer alice'
  _cli allow  'ラベルとマイルストーン'        'gh issue edit 1 --add-label bug --milestone v1'
  _cli ask    'gh pr ready'                   'gh pr ready 1'
  _cli allow  'gh pr ready --undo'            'gh pr ready 1 --undo'
  _cli ask    'gh pr review'                  'gh pr review 1 --comment --body-file signed.md'
  _cli ask    'gh pr review (本文なしの承認)' 'gh pr review 1 --approve'
  _cli deny   'gh pr review でも署名なしは deny' 'gh pr review 1 --comment --body-file unsigned.md'
  _cli allow  'PR を閉じる'                   'gh pr close 1'
  _cli ask    'ブランチも消して閉じる'        'gh pr close 1 -d'
  _cli deny   '閉じるコメントに署名なし'      "gh issue close 1 -c 'done'"
  _cli allow  'issue を理由付きで閉じる'      "gh issue close 1 -r 'not planned'"
  _cli allow  'issue の作成'                  'gh issue create --title t --body-file signed.md --label bug'
  _cli ask    'issue の作成で担当者'          'gh issue create --title t --body-file signed.md --assignee @me'
  _cli redirect 'テンプレートの本文'          'gh issue create --title t --template bug'
  _cli none   '読み取り'                      'gh pr view 1'
  _cli none   'マージは対象外'                'gh pr merge 1 --squash'
  _cli redirect '区切りの後ろの gh pr create' 'cd /tmp && gh pr create --draft --title t --body-file signed.md'
  _cli ask    '区切りの後ろの gh pr review'   'cd /tmp && gh pr review 1 --approve'
  _cli redirect 'クォートで分けた gh'          'echo x; "gh" pr comment 1 --body-file signed.md'
  _cli redirect '大文字の GH'                  'GH pr comment 1 --body-file signed.md'
  # pflag は後勝ち: --draft の後ろの --draft=false で下書きでなくなる
  _cli ask    '--draft の後ろに --draft=false'  'gh pr create --draft --draft=false --title t --body-file signed.md'
  # -R / --repo はサブコマンドの前にも置ける
  _cli deny   'サブコマンドの前の -R でも署名なしは deny'      'gh pr -R o/r comment 1 --body x'
  _cli deny   'サブコマンドの前の --repo= でも署名なしは deny'  'gh issue --repo=o/r create --title t --body x'
  _cli ask    'サブコマンドの前の -R (署名あり) は allow にしない'  'gh pr -R o/r comment 1 --body-file signed.md'
  _cli redirect '読めない形でサブコマンドの前に -R'           'cd /tmp && gh pr -R o/r comment 1 --body-file signed.md'
  # 前置きのオプション
  _cli deny   'sudo -u の後ろの gh でも署名なしは deny'  'sudo -u me gh pr comment 1 --body x'
  _cli deny   'time -p の後ろの gh でも署名なしは deny'  'time -p gh pr comment 1 --body x'
  # ブラウザで人が本文を書く形は、本文が無くても署名なしの deny にしない (--editor は TTY が無く書き終えられない)
  _cli ask    '--web の PR の作成'            'gh pr create --draft --web'
  _cli deny   '--editor は本文なしの deny のまま'  'gh issue create --editor'
  _cli ask    '--web のコメント'              'gh pr comment 1 --web'
  _cli deny   '--recover は本文なしの deny のまま'  'gh pr create --draft --title t --recover x.json'

  # --- MCP
  _mcp allow  'コメント (署名あり)'  add_issue_comment '{"owner":"o","repo":"r","issue_number":1,"body":"x\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)"}'
  _mcp deny   'コメント (署名なし)'  add_issue_comment '{"owner":"o","repo":"r","issue_number":1,"body":"x"}'
  _mcp deny   'コメント (署名が途中にあるだけ)'  add_issue_comment '{"owner":"o","repo":"r","issue_number":1,"body":"Generated with [Claude Code](u)\na\nb\nc"}'
  _mcp allow  'リアクションだけ'     add_issue_comment '{"owner":"o","repo":"r","issue_number":1,"reaction":"+1"}'
  _mcp deny   '編集 (署名なし)'      update_issue_comment '{"owner":"o","repo":"r","comment_id":1,"body":"x"}'
  _mcp allow  '下書きのレビュー'     pull_request_review_write '{"method":"create","owner":"o","repo":"r","pullNumber":1}'
  _mcp ask    'event 付きのレビュー' pull_request_review_write '{"method":"create","owner":"o","repo":"r","pullNumber":1,"event":"APPROVE"}'
  _mcp ask    'submit'               pull_request_review_write '{"method":"submit_pending","owner":"o","repo":"r","pullNumber":1,"event":"COMMENT"}'
  _mcp allow  '下書きの破棄'         pull_request_review_write '{"method":"delete_pending","owner":"o","repo":"r","pullNumber":1}'
  _mcp allow  'resolve'              pull_request_review_write '{"method":"resolve_thread","owner":"o","repo":"r","pullNumber":1,"threadId":"T"}'
  _mcp allow  '下書きへの指摘 (署名あり)' add_comment_to_pending_review '{"owner":"o","repo":"r","pullNumber":1,"path":"a","subjectType":"LINE","body":"x Generated with [Claude Code](u)"}'
  _mcp deny   '下書きへの指摘 (署名なし)' add_comment_to_pending_review '{"owner":"o","repo":"r","pullNumber":1,"path":"a","subjectType":"LINE","body":"x"}'
  _mcp ask    '下書きを経ない返信'   add_reply_to_pull_request_comment '{"owner":"o","repo":"r","commentId":1,"pullNumber":1,"body":"x Generated with [Claude Code](u)"}'
  _mcp allow  '返信のリアクションだけ'  add_reply_to_pull_request_comment '{"owner":"o","repo":"r","commentId":1,"reaction":"+1"}'
  GHP_REPLY_AUTHOR_STUB='Bot 175728472'
  _mcp allow  'Copilot への返信'     add_reply_to_pull_request_comment '{"owner":"o","repo":"r","commentId":1,"pullNumber":1,"body":"x Generated with [Claude Code](u)"}'
  _mcp deny   'Copilot への返信 (署名なし)'  add_reply_to_pull_request_comment '{"owner":"o","repo":"r","commentId":1,"pullNumber":1,"body":"x"}'
  _mcp ask    'Copilot への返信でも owner が読めない'  add_reply_to_pull_request_comment '{"owner":"o/x","repo":"r","commentId":1,"pullNumber":1,"body":"x Generated with [Claude Code](u)"}'
  _mcp ask    'Copilot への返信でも commentId が数でない'  add_reply_to_pull_request_comment '{"owner":"o","repo":"r","commentId":"1 2","pullNumber":1,"body":"x Generated with [Claude Code](u)"}'
  _mcp ask    'MCP の {owner} は埋めない'  add_reply_to_pull_request_comment '{"owner":"{owner}","repo":"{repo}","commentId":1,"pullNumber":1,"body":"x Generated with [Claude Code](u)"}'
  GHP_REPLY_AUTHOR_STUB='User 1'
  _mcp allow  '下書きの PR の作成'   create_pull_request '{"owner":"o","repo":"r","title":"t","head":"h","base":"b","draft":true,"body":"Generated with [Claude Code](u)"}'
  _mcp ask    '下書きでない PR'      create_pull_request '{"owner":"o","repo":"r","title":"t","head":"h","base":"b","body":"Generated with [Claude Code](u)"}'
  _mcp ask    'レビュー依頼つき'     create_pull_request '{"owner":"o","repo":"r","title":"t","head":"h","base":"b","draft":true,"reviewers":["a"],"body":"Generated with [Claude Code](u)"}'
  _mcp ask    '下書きの PR の公開'   update_pull_request '{"owner":"o","repo":"r","pullNumber":1,"draft":false}'
  _mcp allow  'PR を閉じる'          update_pull_request '{"owner":"o","repo":"r","pullNumber":1,"state":"closed"}'
  _mcp ask    'issue の担当者'       issue_write '{"method":"update","owner":"o","repo":"r","issue_number":1,"assignees":["a"]}'
  _mcp deny   'issue の作成 (本文なし)' issue_write '{"method":"create","owner":"o","repo":"r","title":"t"}'
  _mcp allow  'issue のラベル'       issue_write '{"method":"update","owner":"o","repo":"r","issue_number":1,"labels":["bug"]}'
  _mcp allow  'Copilot へのレビュー依頼' request_copilot_review '{"owner":"o","repo":"r","pullNumber":1}'
  _mcp none   'マージは対象外'       merge_pull_request '{"owner":"o","repo":"r","pullNumber":1}'

  # --- hook の入口: 差し戻しは同じコマンドの 1 回目だけ
  local sid="selftest-$$" res1 res2 env
  _hook() {
    jq -cn --arg t "$1" --arg c "$2" --arg s "$sid" --arg d "$tmp" --argjson i "${3:-null}" \
      '{hook_event_name:"PreToolUse",tool_name:$t,cwd:$d,session_id:$s,tool_input:(if $i == null then {command:$c} else $i end)}' \
      | TMPDIR="$tmp" main | jq -r '.hookSpecificOutput.permissionDecision // "pass"'
  }
  res1="$(_hook Bash 'gh pr comment 1 --body-file -')"
  res2="$(_hook Bash 'gh pr comment 1 --body-file -')"
  if [ "$res1/$res2" = deny/ask ]; then printf 'ok  : hook: 差し戻しは 1 回目だけ\n'; else printf 'FAIL: hook: 差し戻し (%s/%s)\n' "$res1" "$res2"; fail=1; fi
  # 差し戻しの案内どおりに出し直した形が、この hook に止められないこと
  res1="$(_hook Bash 'gh pr comment 1 --body-file signed.md')"
  if [ "$res1" = allow ]; then printf 'ok  : hook: 案内先の --body-file は通る\n'; else printf 'FAIL: hook: 案内先 (%s)\n' "$res1"; fail=1; fi
  res1="$(_hook Bash 'gh api repos/o/r/issues/1/comments -F body=@unsigned.md')"
  if [ "$res1" = pass ]; then printf 'ok  : hook: gh api は見ない\n'; else printf 'FAIL: hook: gh api (%s)\n' "$res1"; fail=1; fi
  # cwd と session_id が無い入力で、tool_name の値が session_id にずれて差し戻しの印に使われないこと
  res1="$(jq -cn '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:"gh pr comment 1 --body-file -"}}' \
    | TMPDIR="$tmp" main | jq -r '.hookSpecificOutput.permissionDecision // "pass"')"
  if [ "$res1" = ask ]; then printf 'ok  : hook: session_id が無ければ差し戻さない\n'; else printf 'FAIL: hook: session_id なし (%s)\n' "$res1"; fail=1; fi
  res1="$(_hook Bash 'ls -la')"
  if [ "$res1" = pass ]; then printf 'ok  : hook: 無関係なコマンドは素通し\n'; else printf 'FAIL: hook: 無関係 (%s)\n' "$res1"; fail=1; fi
  env='{"owner":"o","repo":"r","issue_number":1,"body":"x"}'
  res1="$(_hook mcp__github__add_issue_comment '' "$env")"
  if [ "$res1" = deny ]; then printf 'ok  : hook: MCP の署名なしは deny\n'; else printf 'FAIL: hook: MCP (%s)\n' "$res1"; fail=1; fi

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
