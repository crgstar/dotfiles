#!/usr/bin/env bash
# PreCompact / PostToolUse / Stop hook:
# 圧縮の前に、作業中の Claude 本人に引き継ぎ書 (baton スキルと同じ形式) を書かせる。
#
#   PreCompact : 引き継ぎ書があれば退避して圧縮を通す。無ければ「止めた」印を置き、exit 2 で圧縮を止める
#   PostToolUse: 印があり引き継ぎ書がまだ無ければ、作業の区切りで書くよう 1 回だけ伝える
#   Stop       : 同じ条件で decision: block を返し、Claude を止めずに書かせる (書き忘れの歯止め)
#   SessionStart (compact): 圧縮の直後に、退避した引き継ぎ書を Read するよう指示する
#
# Why PreCompact だけで完結しないか:
#   PreCompact はシェルを動かすだけで、圧縮を止めたことは Claude に届かない
#   (stderr が表示されるのは手動 /compact のユーザだけ)。印を介して後続イベントで指示する。
# Why 通すときに引き継ぎ書を退避するか:
#   置いたままだと、次の圧縮が古い引き継ぎ書で素通りする。圧縮 1 回ごとに書き直させる。
# Why 圧縮の直後に引き継ぎ書を読ませるか:
#   圧縮の要約は別のリクエストが会話から書いたもので、直前のメッセージを見ずに書かれる。
#   圧縮される前の本人が書いた引き継ぎ書を、圧縮後の本人に読ませる。
# Why 作業の途中では 1 回だけ伝え、書くのは作業の区切りにするか:
#   作業を途中で切らず、Claude が作業の最後に自分から書くのが望ましいため。圧縮はターンの終わりに
#   mod (precompact-baton) が $.session.compact() で始める。代わりに、長いターンの途中で上限に
#   達しやすくなる (上限に達した後の圧縮は止めるとリクエストが失敗する)。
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

# 退避済みの引き継ぎ書のうち、いちばん新しいものを返す (無ければ空)。引数: 退避済みのパス
# why 名前の順で決まる: 退避先の末尾が YYYYmmdd-HHMMSS なので、辞書順が時刻順になる
latest_archived() {
  [ "$#" -gt 0 ] || return 0
  printf '%s\n' "$@" | sort | tail -n 1
}

# 1 つ前の引き継ぎ書へのリンクを 3 行目に差し込む。stdin: 引き継ぎ書  $1: 1 つ前の引き継ぎ書のパス
# why 3 行目: baton の型では 1 行目が要約、2 行目が read-baton への一文。2 行に満たなければ末尾に足す
with_prev_link() {
  awk -v l="前回の圧縮の前に書いた引き継ぎ書: $1" \
    'NR==2 { print; print l; done=1; next } { print } END { if (!done) print l }'
}

# 作業の途中で「区切りで書く」と伝えた印。伝えるのは止めた後に 1 回だけ。
notified_path_for() {
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  printf '%s/.precompact-notified-%s' "${BATON_DIR%/}" "$1"
}

# 圧縮の直後に読ませる引き継ぎ書のパスを書いておく印。
pointer_path_for() {
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  printf '%s/.precompact-archived-%s' "${BATON_DIR%/}" "$1"
}

# 何をするか決める。
# $1: hook_event_name (SessionStart は "SessionStart:<source>")  $2: 引き継ぎ書があるか (1/0)
# $3: 止めた印があるか (1/0)  $4: サブエージェントか (1/0)
# $5: Stop hook の block を受けて続行中か (stop_hook_active。1/0)  $6: 読ませる印があるか (1/0)
# $7: 作業の途中で伝えた印があるか (1/0)
# 出力: allow-compact / block-compact / remind / block-stop / reread / none
decide() {
  local event="$1" has_baton="$2" has_marker="$3" is_sub="$4" stop_active="${5:-0}" has_pointer="${6:-0}" notified="${7:-0}"
  case "$event" in
    SessionStart:compact)
      if [ "$is_sub" = 0 ] && [ "$has_pointer" = 1 ]; then echo reread; else echo none; fi ;;
    PreCompact)
      # why サブエージェントの圧縮は素通し: 止めても指示が届かず、通すと親の引き継ぎ書を退避してしまう
      if [ "$is_sub" = 1 ]; then echo none
      elif [ "$has_baton" = 1 ]; then echo allow-compact; else echo block-compact; fi ;;
    PostToolUse)
      if [ "$is_sub" = 0 ] && [ "$has_marker" = 1 ] && [ "$has_baton" = 0 ] && [ "$notified" = 0 ]; then echo remind; else echo none; fi ;;
    Stop)
      # why stop_hook_active なら止めない: 書けない状況 (Write が拒否される等) で block が連続し、上限に満ちたコンテキストを指示で埋めるため
      if [ "$stop_active" = 0 ] && [ "$has_marker" = 1 ] && [ "$has_baton" = 0 ]; then echo block-stop; else echo none; fi ;;
    *) echo none ;;
  esac
}

# 引き継ぎ書の書き方。$1: 保存先
baton_steps_for() {
  cat <<EOF
1. Skill ツールで baton-writing スキルを呼び、その書き方に従って、この会話の引き継ぎ書を書く
2. Write ツールで $1 に保存する
EOF
}

# 作業の途中で 1 回だけ伝える文。$1: 保存先
remind_instruction_for() {
  cat <<EOF
コンテキストの圧縮を止めました。引き継ぎ書がまだ無いためです。今の作業は止めずに区切りまで進め、返答を終える前に次をしてください。

$(baton_steps_for "$1")
保存したターンが終わると、続けて圧縮が始まります。
EOF
}

# 返答を終えようとしたときに返す文。$1: 保存先
stop_instruction_for() {
  cat <<EOF
コンテキストの圧縮を止めています。引き継ぎ書がまだ無いためです。返答を終える前に、次をしてください。

$(baton_steps_for "$1")
保存したら返答を終えてください。ターンが終わると、続けて圧縮が始まります。
EOF
}

# 圧縮を止めたときにユーザへ出す文 (手動の /compact でだけ表示される)。
# $1: 引き継ぎ書のパス  $2: このセッションでいちばん新しい退避済みの引き継ぎ書 (無ければ空)
# why 直前の圧縮を書く: mod が自動で圧縮した直後に、気づかず /compact を打ち直すことがあるため
block_message_for() {
  if [ -n "$2" ]; then
    local t="${2%.md}" hms ymd
    hms="${t##*-}"; t="${t%-*}"; ymd="${t##*-}"
    printf '%s/%s %s:%s に圧縮が済んでいます。そのとき使った引き継ぎ書は %s です。\n' \
      "${ymd:4:2}" "${ymd:6:2}" "${hms:0:2}" "${hms:2:2}" "$2"
  fi
  printf '次の圧縮には新しい引き継ぎ書 %s が要るので、圧縮を止めました。Claude に何か送ると、Claude が書いて、そのターンの終わりに圧縮されます。\n' "$1"
}

reread_instruction_for() {
  cat <<EOF
直前の圧縮の要約は、別のリクエストが会話から書いたものです。圧縮される前のあなた自身が書いた引き継ぎ書があります。
作業を再開する前に、$1 を Read してください。
EOF
}

# --- 副作用 ---

# このセッションでいちばん新しい退避済みの引き継ぎ書 (無ければ空)。$1: 引き継ぎ書のパス
find_latest_archived() {
  local olds
  shopt -s nullglob
  olds=("${1%.md}"-*.md)
  shopt -u nullglob
  latest_archived ${olds[@]+"${olds[@]}"}
}

run_hook() {
  local input event sid baton marker pointer notified_mark is_sub stop_active has_baton=0 has_marker=0 has_pointer=0 notified=0 action
  input="$(cat)"
  event="$(jq -r 'if .hook_event_name == "SessionStart" then "SessionStart:" + (.source // "") else (.hook_event_name // empty) end' <<<"$input" 2>/dev/null || true)"
  sid="$(jq -r '.session_id // empty' <<<"$input" 2>/dev/null || true)"
  is_sub="$(jq -r 'if (.agent_id // "") != "" then 1 else 0 end' <<<"$input" 2>/dev/null || echo 0)"
  stop_active="$(jq -r 'if .stop_hook_active == true then 1 else 0 end' <<<"$input" 2>/dev/null || echo 0)"
  # why session_id が取れないときは何もしない: 圧縮を恒久的に止めるより安全側
  baton="$(baton_path_for "$sid" 2>/dev/null)" || exit 0
  marker="$(marker_path_for "$sid")"
  pointer="$(pointer_path_for "$sid")"
  notified_mark="$(notified_path_for "$sid")"
  [ -e "$baton" ] && has_baton=1
  [ -e "$marker" ] && has_marker=1
  [ -e "$pointer" ] && has_pointer=1
  [ -e "$notified_mark" ] && notified=1

  action="$(decide "$event" "$has_baton" "$has_marker" "$is_sub" "$stop_active" "$has_pointer" "$notified")"
  case "$action" in
    allow-compact)
      local archived prev
      prev="$(find_latest_archived "$baton")"
      archived="$(archived_path_for "$baton" "${PRECOMPACT_NOW:-$(date +%Y%m%d-%H%M%S)}")"
      if [ -n "$prev" ]; then
        with_prev_link "$prev" < "$baton" > "$archived"
        rm -f "$baton"
      else
        mv "$baton" "$archived"
      fi
      rm -f "$marker" "$notified_mark"
      printf '%s\n' "$archived" > "$pointer"
      # stdout は圧縮の要約への指示になる
      printf '要約には、圧縮直前に書いた引き継ぎ書のパス %s を必ず含めること。\n' "$archived"
      exit 0 ;;
    block-compact)
      mkdir -p "$BATON_DIR"
      : > "$marker"
      block_message_for "$baton" "$(find_latest_archived "$baton")" >&2
      exit 2 ;;
    remind)
      : > "$notified_mark"
      jq -n --arg c "$(remind_instruction_for "$baton")" \
        '{hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext:$c}}'
      exit 0 ;;
    block-stop)
      jq -n --arg r "$(stop_instruction_for "$baton")" '{decision:"block",reason:$r}'
      exit 0 ;;
    reread)
      local archived
      archived="$(head -n 1 "$pointer")"
      rm -f "$pointer"
      # 退避した引き継ぎ書が消えていれば、読めない指示は出さない
      [ -e "$archived" ] || exit 0
      jq -n --arg c "$(reread_instruction_for "$archived")" \
        '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$c}}'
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
  assert_eq '作業の途中で伝えるのは 1 回だけ' "$(decide PostToolUse 0 1 0 0 0 1)" none
  assert_eq '止めた後、返答を終えようとしたら止める' "$(decide Stop 0 1 0)" block-stop
  assert_eq '書き終えたら返答を終えてよい' "$(decide Stop 1 1 0)" none
  assert_eq '止めていなければ返答を終えてよい' "$(decide Stop 0 0 0)" none
  assert_eq 'Stop hook の block を受けて続行中なら返答を終えてよい' "$(decide Stop 0 1 0 1)" none
  assert_eq 'サブエージェントの圧縮は止めない' "$(decide PreCompact 0 0 1)" none
  assert_eq 'サブエージェントの圧縮で親の引き継ぎ書を退避しない' "$(decide PreCompact 1 1 1)" none
  assert_eq '圧縮の直後、読ませる印があれば読ませる' "$(decide SessionStart:compact 0 0 0 0 1)" reread
  assert_eq '圧縮の直後でも読ませる印が無ければ何もしない' "$(decide SessionStart:compact 0 0 0 0 0)" none
  assert_eq '圧縮以外の起動では読ませない' "$(decide SessionStart:startup 0 0 0 0 1)" none
  assert_eq 'サブエージェントには読ませない' "$(decide SessionStart:compact 0 0 1 0 1)" none
  assert_eq '他のイベントでは何もしない' "$(decide UserPromptSubmit 0 1 0)" none

  # パス
  if baton_path_for 'a b' >/dev/null 2>&1; then printf 'FAIL: 不正な session_id を受理した\n'; fail=1
  else printf 'ok  : 不正な session_id を弾く\n'; fi
  assert_eq '引き継ぎ書は baton- で始まる' "$(BATON_DIR=/d baton_path_for abc-123)" /d/baton-precompact-abc-123.md
  assert_eq '退避先に時刻を付ける' "$(archived_path_for /d/baton-precompact-s.md 20261209-120000)" /d/baton-precompact-s-20261209-120000.md

  # 1 つ前の引き継ぎ書
  assert_eq 'いちばん新しい退避済みを選ぶ' "$(latest_archived /d/b-s-20261209-120000.md /d/b-s-20261210-090000.md /d/b-s-20261209-235959.md)" /d/b-s-20261210-090000.md
  assert_eq '退避済みが無ければ空' "$(latest_archived)" ''
  assert_eq 'リンクは 3 行目に入る' "$(printf 'a\nb\nc\n' | with_prev_link /p.md)" "$(printf 'a\nb\n前回の圧縮の前に書いた引き継ぎ書: /p.md\nc')"
  assert_eq '2 行に満たなければ末尾に足す' "$(printf 'a\n' | with_prev_link /p.md)" "$(printf 'a\n前回の圧縮の前に書いた引き継ぎ書: /p.md')"

  # 止めたときの文
  assert_eq '直前の圧縮が無ければ、圧縮済みとは書かない' "$(block_message_for /d/b.md '' | grep -c '圧縮が済んでいます' || true)" 0
  assert_eq '何か送れば Claude が書くことを伝える' "$(block_message_for /d/b.md '' | grep -c 'Claude に何か送ると' || true)" 1
  assert_eq '直前の圧縮の日時と、そのとき使った引き継ぎ書を書く' \
    "$(block_message_for /d/b.md /d/baton-precompact-0f1e2d3c-4b5a-4968-8776-a5b4c3d2e1f0-20261210-233659.md | head -n 1)" \
    '12/10 23:36 に圧縮が済んでいます。そのとき使った引き継ぎ書は /d/baton-precompact-0f1e2d3c-4b5a-4968-8776-a5b4c3d2e1f0-20261210-233659.md です。'

  # hook 本体を通した流れ
  local self="${BASH_SOURCE[0]}" tmp out code
  tmp="$(mktemp -d "${TMPDIR:-/tmp/}precompact-baton-test-XXXXXX")" || { printf 'FAIL: mktemp\n'; return 1; }
  local now=20261209-120000
  hook() { set +e; out="$(printf '%s' "$1" | PRECOMPACT_BATON_DIR="$tmp" PRECOMPACT_NOW="$now" bash "$self" 2>"$tmp/.stderr")"; code=$?; set -e; }
  ev() { jq -cn --arg e "$1" --arg a "${2:-}" '{hook_event_name:$e, session_id:"s1"} + (if $a != "" then {agent_id:$a} else {} end)'; }

  hook "$(ev PostToolUse)"; assert_eq '止める前のツール使用は何も出さない' "$code:$out" '0:'
  hook "$(ev PreCompact)"; assert_eq '引き継ぎ書が無いと exit 2' "$code" 2
  assert_eq '初めて止めたときは、圧縮済みとは書かない' "$(grep -c '圧縮が済んでいます' "$tmp/.stderr" || true)" 0
  hook "$(ev PostToolUse a1)"; assert_eq 'サブエージェントのツール使用では何も出さない' "$out" ''
  hook "$(ev PostToolUse)"; assert_eq '止めた後のツール使用で、区切りで書くよう伝える' "$(jq -r '.hookSpecificOutput.additionalContext | contains("区切りまで進め")' <<<"$out")" true
  hook "$(ev PostToolUse)"; assert_eq '2 回目のツール使用では伝えない' "$out" ''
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
  assert_eq '通した後は、伝えた印も消す' "$([ -e "$tmp/.precompact-notified-s1" ] && echo yes || echo no)" no
  local archived
  archived="$(ls "$tmp"/baton-precompact-s1-*.md)"
  start() { jq -cn --arg s "$1" '{hook_event_name:"SessionStart", session_id:"s1", source:$s}'; }
  hook "$(start startup)"; assert_eq '圧縮以外の起動では何も出さない' "$out" ''
  hook "$(start compact)"
  assert_eq '圧縮の直後に退避した引き継ぎ書を読ませる' "$(jq -r '.hookSpecificOutput.additionalContext | contains($p)' --arg p "$archived" <<<"$out")" true
  hook "$(start compact)"; assert_eq '読ませるのは 1 回だけ' "$out" ''
  assert_eq '最初の引き継ぎ書には前回へのリンクを足さない' "$(grep -c '前回の圧縮の前に書いた' "$archived" || true)" 0
  hook "$(ev PreCompact)"; assert_eq '退避後の次の圧縮は再び止める' "$code" 2
  assert_eq '退避後に止めたときは、直前に使った引き継ぎ書を示す' "$(grep -cF "$archived" "$tmp/.stderr" || true)" 1
  hook "$(ev PostToolUse)"; assert_eq '次の回の止めた後には、また 1 回伝える' "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$out")" PostToolUse
  printf '1 行目\n2 行目\n本文\n' > "$tmp/baton-precompact-s1.md"
  now=20261209-130000
  hook "$(ev PreCompact)"; assert_eq '2 回目の圧縮も書き終えれば通す' "$code" 0
  assert_eq '2 回目の引き継ぎ書の 3 行目に 1 回目へのリンクが入る' "$(sed -n 3p "$tmp/baton-precompact-s1-20261209-130000.md")" "前回の圧縮の前に書いた引き継ぎ書: $archived"
  assert_eq '1 回目の引き継ぎ書は残る' "$([ -e "$archived" ] && echo yes || echo no)" yes
  rm -rf "$tmp"

  if [ "$fail" = 0 ]; then printf '\nall tests passed.\n'; return 0
  else printf '\nsome tests failed.\n'; return 1; fi
}

if [ "${1:-}" = '--self-test' ]; then
  run_self_test
  exit $?
fi

run_hook
