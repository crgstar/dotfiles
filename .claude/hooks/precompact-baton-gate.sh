#!/usr/bin/env bash
# PreCompact / PostToolUse / Stop hook:
# 圧縮の前に、作業中の Claude 本人に引き継ぎ書 (baton スキルと同じ形式) を書かせる。
#
#   PreCompact : 引き継ぎ書があれば退避して圧縮を通す。無ければ「止めた」印を置き、exit 2 で圧縮を止める
#   PostToolUse: 印があり引き継ぎ書がまだ無ければ、additionalContext で書くよう指示する
#   Stop       : 同じ条件で decision: block を返し、Claude を止めずに書かせる
#
# Why PreCompact だけで完結しないか:
#   PreCompact はシェルを動かすだけで、圧縮を止めたことは Claude に届かない
#   (stderr が表示されるのは手動 /compact のユーザだけ)。印を介して後続イベントで指示する。
# Why 通すときに引き継ぎ書を退避するか:
#   置いたままだと、次の圧縮が古い引き継ぎ書で素通りする。圧縮 1 回ごとに書き直させる。
# Why サブエージェントの PostToolUse では指示しない:
#   session_id は親と同じで、指示するとサブエージェントが親の引き継ぎ書を書いてしまう (agent_id があればサブエージェント)。
#
# 止めても救えない場面: API がコンテキスト上限のエラーを返した後の自動圧縮は、止めるとそのリクエストが失敗する。
#
# Usage:
#   1) フック本体: stdin に Claude Code が渡す JSON を受け取る
#   2) セルフテスト: `bash precompact-baton-gate.sh --self-test`

set -euo pipefail

BATON_DIR="${PRECOMPACT_BATON_DIR:-$HOME/.local/state/baton}"

# --- 純粋関数 ---

# session_id から引き継ぎ書のパスを作る。不正な session_id は弾く。
# why baton- で始める: read-baton スキルが baton-*.md を引き継ぎ書として扱う
baton_path_for() {
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  printf '%s/baton-precompact-%s.md' "${BATON_DIR%/}" "$1"
}

# 「圧縮を止めた」印のパス。
marker_path_for() {
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  printf '%s/.precompact-blocked-%s' "${BATON_DIR%/}" "$1"
}

# 退避先のパス。$1: 引き継ぎ書のパス  $2: 時刻 (YYYYmmdd-HHMMSS)
archived_path_for() {
  printf '%s-%s.md' "${1%.md}" "$2"
}

# 何をするか決める。
# $1: hook_event_name  $2: 引き継ぎ書があるか (1/0)  $3: 印があるか (1/0)  $4: サブエージェントか (1/0)
# $5: Stop hook の block を受けて続行中か (stop_hook_active。1/0)
# 出力: allow-compact / block-compact / remind / block-stop / none
decide() {
  local event="$1" has_baton="$2" has_marker="$3" is_sub="$4" stop_active="${5:-0}"
  case "$event" in
    PreCompact)
      # why サブエージェントの圧縮は素通し: 止めても指示が届かず、通すと親の引き継ぎ書を退避してしまう
      if [ "$is_sub" = 1 ]; then echo none
      elif [ "$has_baton" = 1 ]; then echo allow-compact; else echo block-compact; fi ;;
    PostToolUse)
      if [ "$is_sub" = 0 ] && [ "$has_marker" = 1 ] && [ "$has_baton" = 0 ]; then echo remind; else echo none; fi ;;
    Stop)
      # why stop_hook_active なら止めない: 書けない状況 (Write が拒否される等) で block が連続し、上限に満ちたコンテキストを指示で埋めるため
      if [ "$stop_active" = 0 ] && [ "$has_marker" = 1 ] && [ "$has_baton" = 0 ]; then echo block-stop; else echo none; fi ;;
    *) echo none ;;
  esac
}

instruction_for() {
  cat <<EOF
コンテキストの圧縮を止めました。引き継ぎ書がまだ無いためです。他の作業より先に、次をしてください。

1. $HOME/.claude/skills/baton/SKILL.md を Read し、「引き継ぎ書の冒頭」「本文」の節に従って、この会話の引き継ぎ書を書く
2. Write ツールで $1 に保存する

新しいセッションは立てず、SendMessage でも送りません。保存したら元の作業に戻ってください。次の圧縮はそのまま通ります。
EOF
}

# --- 副作用 ---

run_hook() {
  local input event sid baton marker is_sub stop_active has_baton=0 has_marker=0 action
  input="$(cat)"
  event="$(jq -r '.hook_event_name // empty' <<<"$input" 2>/dev/null || true)"
  sid="$(jq -r '.session_id // empty' <<<"$input" 2>/dev/null || true)"
  is_sub="$(jq -r 'if (.agent_id // "") != "" then 1 else 0 end' <<<"$input" 2>/dev/null || echo 0)"
  stop_active="$(jq -r 'if .stop_hook_active == true then 1 else 0 end' <<<"$input" 2>/dev/null || echo 0)"
  # why session_id が取れないときは何もしない: 圧縮を恒久的に止めるより安全側
  baton="$(baton_path_for "$sid" 2>/dev/null)" || exit 0
  marker="$(marker_path_for "$sid")"
  [ -e "$baton" ] && has_baton=1
  [ -e "$marker" ] && has_marker=1

  action="$(decide "$event" "$has_baton" "$has_marker" "$is_sub" "$stop_active")"
  case "$action" in
    allow-compact)
      local archived
      archived="$(archived_path_for "$baton" "$(date +%Y%m%d-%H%M%S)")"
      mv "$baton" "$archived"
      rm -f "$marker"
      # stdout は圧縮の要約への指示になる
      printf '要約には、圧縮直前に書いた引き継ぎ書のパス %s を必ず含めること。\n' "$archived"
      exit 0 ;;
    block-compact)
      mkdir -p "$BATON_DIR"
      : > "$marker"
      printf '引き継ぎ書 %s が無いので圧縮を止めました。Claude が書き終えると次の圧縮が通ります。\n' "$baton" >&2
      exit 2 ;;
    remind)
      jq -n --arg c "$(instruction_for "$baton")" \
        '{hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext:$c}}'
      exit 0 ;;
    block-stop)
      jq -n --arg r "$(instruction_for "$baton")" '{decision:"block",reason:$r}'
      exit 0 ;;
    *) exit 0 ;;
  esac
}

# --- セルフテスト ---

run_self_test() {
  local fail=0
  assert_eq() {
    if [ "$2" = "$3" ]; then printf 'ok  : %s\n' "$1"
    else printf 'FAIL: %s  -- expected %s, got %s\n' "$1" "$3" "$2"; fail=1; fi
  }

  # decide
  assert_eq '引き継ぎ書があれば圧縮を通す' "$(decide PreCompact 1 0 0)" allow-compact
  assert_eq '引き継ぎ書が無ければ圧縮を止める' "$(decide PreCompact 0 0 0)" block-compact
  assert_eq '止めた後も引き継ぎ書が無ければ止める' "$(decide PreCompact 0 1 0)" block-compact
  assert_eq '止めた後、ツールを使ったら指示する' "$(decide PostToolUse 0 1 0)" remind
  assert_eq '止めていなければ指示しない' "$(decide PostToolUse 0 0 0)" none
  assert_eq '書き終えたら指示しない' "$(decide PostToolUse 1 1 0)" none
  assert_eq 'サブエージェントには指示しない' "$(decide PostToolUse 0 1 1)" none
  assert_eq '止めた後、返答を終えようとしたら止める' "$(decide Stop 0 1 0)" block-stop
  assert_eq '書き終えたら返答を終えてよい' "$(decide Stop 1 1 0)" none
  assert_eq '止めていなければ返答を終えてよい' "$(decide Stop 0 0 0)" none
  assert_eq 'Stop hook の block を受けて続行中なら返答を終えてよい' "$(decide Stop 0 1 0 1)" none
  assert_eq 'サブエージェントの圧縮は止めない' "$(decide PreCompact 0 0 1)" none
  assert_eq 'サブエージェントの圧縮で親の引き継ぎ書を退避しない' "$(decide PreCompact 1 1 1)" none
  assert_eq '他のイベントでは何もしない' "$(decide SessionStart 0 1 0)" none

  # パス
  if baton_path_for 'a b' >/dev/null 2>&1; then printf 'FAIL: 不正な session_id を受理した\n'; fail=1
  else printf 'ok  : 不正な session_id を弾く\n'; fi
  assert_eq '引き継ぎ書は baton- で始まる' "$(BATON_DIR=/d baton_path_for abc-123)" /d/baton-precompact-abc-123.md
  assert_eq '退避先に時刻を付ける' "$(archived_path_for /d/baton-precompact-s.md 20261209-120000)" /d/baton-precompact-s-20261209-120000.md

  # hook 本体を通した流れ
  local self="${BASH_SOURCE[0]}" tmp out code
  tmp="$(mktemp -d "${TMPDIR:-/tmp/}precompact-baton-test-XXXXXX")" || { printf 'FAIL: mktemp\n'; return 1; }
  hook() { set +e; out="$(printf '%s' "$1" | PRECOMPACT_BATON_DIR="$tmp" bash "$self" 2>/dev/null)"; code=$?; set -e; }
  ev() { jq -cn --arg e "$1" --arg a "${2:-}" '{hook_event_name:$e, session_id:"s1"} + (if $a != "" then {agent_id:$a} else {} end)'; }

  hook "$(ev PostToolUse)"; assert_eq '止める前のツール使用は何も出さない' "$code:$out" '0:'
  hook "$(ev PreCompact)"; assert_eq '引き継ぎ書が無いと exit 2' "$code" 2
  hook "$(ev PostToolUse)"; assert_eq '止めた後のツール使用で指示する' "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$out")" PostToolUse
  hook "$(ev PostToolUse a1)"; assert_eq 'サブエージェントのツール使用では何も出さない' "$out" ''
  hook "$(ev Stop)"; assert_eq '止めた後の Stop は block' "$(jq -r '.decision' <<<"$out")" block
  hook "$(jq -cn '{hook_event_name:"Stop", session_id:"s1", stop_hook_active:true}')"
  assert_eq 'block を受けて続行中の Stop は何も出さない' "$out" ''
  hook "$(ev PreCompact a1)"; assert_eq 'サブエージェントの圧縮は exit 0' "$code" 0
  printf 'x' > "$tmp/baton-precompact-s1.md"
  hook "$(ev PreCompact a1)"
  assert_eq 'サブエージェントの圧縮は親の引き継ぎ書を残す' "$([ -e "$tmp/baton-precompact-s1.md" ] && echo yes || echo no)" yes
  hook "$(ev Stop)"; assert_eq '書き終えた後の Stop は何も出さない' "$out" ''
  hook "$(ev PreCompact)"; assert_eq '書き終えた後の圧縮は exit 0' "$code" 0
  assert_eq '通した後は引き継ぎ書を退避する' "$(ls "$tmp" | grep -c '^baton-precompact-s1-')" 1
  assert_eq '通した後は印を消す' "$([ -e "$tmp/.precompact-blocked-s1" ] && echo yes || echo no)" no
  hook "$(ev PreCompact)"; assert_eq '退避後の次の圧縮は再び止める' "$code" 2
  rm -rf "$tmp"

  if [ "$fail" = 0 ]; then printf '\nall tests passed.\n'; return 0
  else printf '\nsome tests failed.\n'; return 1; fi
}

if [ "${1:-}" = '--self-test' ]; then
  run_self_test
  exit $?
fi

run_hook
