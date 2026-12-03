#!/usr/bin/env bash
# PreToolUse hook:
# メモリ (memory/ 配下の *.md と MEMORY.md 索引) への書き込みを、セッション内で
# 最初の 1 回だけ deny し、memory-guide スキルの起動をモデルに促す。
#
# Why deny (ask ではなく):
#   deny の理由文だけが「ユーザではなくモデル」に渡る (PreToolUse decision control)。
#   ask は人間の手を止めるが、deny ならダイアログ無しでモデルに差し戻せる。
#   prefer-jq-over-python.sh と同じ型。
#
# Why 起動を会話ログではなく hook のイベントで知るか:
#   transcript_path の会話ログは非同期に書かれ、現在ターンの直近メッセージを含まない
#   ことがある (公式明記) ので、grep で探すと誤 deny → 再起動 → また誤 deny のループになる。
#   Skill ツールで起動したときは PostToolUse (tool_name: Skill)、ユーザが `/memory-guide` と
#   打ったときは UserPromptExpansion (expansion_type: slash_command) がその場で発火するので、
#   どちらかで印を置けば、起動済みのセッションでは最初の書き込みも差し戻さない
#   (shadowed-skill-notice.sh と同じ 2 イベント)。
#   どちらも発火しない経路で読んだ場合に備え、印が無ければ 1 回だけ deny する形は残す。
#
# Why Bash も対象にするか:
#   auto mode ではファイル編集を Bash (heredoc / sed) で行うよう指示されるため、
#   Write / Edit だけを見張ると素通りする。Bash 側の判定は緩くてよい —
#   差し戻しはセッション 1 回きりなので、誤検知の代償が 1 往復で頭打ちになる。
#
# Usage:
#   1) フック本体: stdin に Claude Code が渡す JSON を受け取る。PreToolUse なら decision を出し、
#      PostToolUse / UserPromptExpansion なら memory-guide の起動を見て印を置く
#   2) セルフテスト: `bash memory-guide-gate.sh --self-test`

set -euo pipefail

DENY_REASON='メモリ (memory/ 配下の *.md と MEMORY.md 索引) を書く前に、memory-guide スキルを起動してください。

  Skill ツールで skill: "memory-guide" を呼ぶ

書く / 残す / 消すの判定基準・置き先の決め方・書式の正本はスキル側にあります。起動して基準を
確認したうえで、同じ書き込みをやり直してください。この差し戻しはセッションにつき 1 回だけで、
2 回目以降は素通しします。'

emit_deny() {
  jq -n --arg r "$DENY_REASON" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
}

# 判定せず静的ルールに委ねる
passthrough() { printf '{}\n'; }

# ファイルパスがメモリ領域か(純粋関数)。
# why `.claude/projects/` まで要求する: 作業リポの src/memory/ 等を巻き込まないため。
is_memory_path() {
  case "$1" in
    */.claude/projects/*/memory/*) return 0 ;;
    *) return 1 ;;
  esac
}

# Bash コマンドがメモリ領域を書き換えていそうか(純粋関数)。
# why ホワイトリストでなく粗い痕跡判定: 任意のシェルコマンドの書き込み先は
# 静的には決まらない。ここでの誤検知は「1 回余計に差し戻す」だけで済むので、
# 取りこぼしを減らす側に倒す。
bash_writes_memory() {
  local cmd="$1"
  case "$cmd" in *'.claude/projects/'*) ;; *) return 1 ;; esac
  case "$cmd" in *'/memory/'*|*'MEMORY.md'*) ;; *) return 1 ;; esac
  case "$cmd" in
    *'>'*|*'tee '*|*'cp '*|*'mv '*|*'rm '*|*'sed -i'*) return 0 ;;
  esac
  return 1
}

# ツール呼び出しがゲート対象か(純粋関数)。payload は Write/Edit ならファイルパス、
# Bash ならコマンド文字列。
should_gate() {
  local tool="$1" payload="$2"
  [ -n "$payload" ] || return 1
  case "$tool" in
    Write|Edit|MultiEdit|NotebookEdit) is_memory_path "$payload" ;;
    Bash) bash_writes_memory "$payload" ;;
    *) return 1 ;;
  esac
}

# セッション印のパスを組み立てる(純粋関数)。
# why session_id を検証する: そのままパスに埋めるため。想定外の形なら空を返し、
# 呼び出し側が素通しに倒す (追跡できない以上、恒久 deny より素通しが安全)。
marker_path_for() {
  local sid="$1" tmp="${TMPDIR:-/tmp}"
  case "$sid" in
    ''|*[!A-Za-z0-9_-]*) return 1 ;;
  esac
  printf '%s/claude-memory-guide-gate/%s' "${tmp%/}" "$sid"
}

# hook 入力が memory-guide の起動を表すか(純粋関数)。
# $1: hook_event_name  $2: PostToolUse ならスキル名 (tool_input.skill)、
# UserPromptExpansion ならコマンド名 (command_name)。呼び出し側が Skill / slash_command 以外を空にして渡す。
# why 先頭の `/` を剥がす: 名前に `/` を付けて渡ってくることがある (shadowed-skill-notice.sh と同じ扱い)
loads_memory_guide() {
  case "$1" in PostToolUse|UserPromptExpansion) ;; *) return 1 ;; esac
  [ "${2#/}" = 'memory-guide' ]
}

run_self_test() {
  local fail=0
  assert_gate() {
    if should_gate "$2" "$3"; then printf 'ok  : %s\n' "$1"
    else printf 'FAIL: %s  -- expected gate, got passthrough\n' "$1"; fail=1; fi
  }
  assert_pass() {
    if should_gate "$2" "$3"; then printf 'FAIL: %s  -- expected passthrough, got gate\n' "$1"; fail=1
    else printf 'ok  : %s\n' "$1"; fi
  }

  local mem='/Users/u/.claude/projects/-Users-u-repo/memory'

  # 拾う
  assert_gate 'Write でメモリ本体' Write "$mem/feedback_x.md"
  assert_gate 'Write で索引' Write "$mem/MEMORY.md"
  assert_gate 'Edit でメモリ本体' Edit "$mem/user_y.md"
  assert_gate 'Bash heredoc' Bash "cat > $mem/feedback_x.md <<'EOF'"
  assert_gate 'Bash 追記' Bash "printf '%s' x >> $mem/MEMORY.md"
  assert_gate 'Bash 削除' Bash "rm $mem/stale.md"
  assert_gate 'Bash sed -i' Bash "sed -i '' 's/a/b/' $mem/MEMORY.md"
  assert_gate 'Bash mv (リネーム)' Bash "mv $mem/old.md $mem/new.md"

  # 拾わない
  assert_pass 'Read は対象外' Read "$mem/feedback_x.md"
  assert_pass 'メモリ外の Write' Write '/Users/u/repo/src/memory/index.ts'
  assert_pass 'projects 配下でないメモリ名' Write '/Users/u/repo/memory/note.md'
  assert_pass 'Bash でメモリを読むだけ' Bash "cat $mem/MEMORY.md"
  assert_pass 'Bash で grep するだけ' Bash "grep -n hook $mem/MEMORY.md"
  assert_pass 'メモリに触れない Bash' Bash 'git status --short'
  assert_pass '空の payload' Write ''

  # marker_path_for
  if marker_path_for 'a b' >/dev/null 2>&1; then
    printf 'FAIL: 不正な session_id  -- expected rejection\n'; fail=1
  else printf 'ok  : 不正な session_id を弾く\n'; fi
  if [ -n "$(marker_path_for 'abc123-def456-7890' 2>/dev/null)" ]; then
    printf 'ok  : 正常な session_id を受理\n'
  else printf 'FAIL: 正常な session_id  -- expected path\n'; fail=1; fi

  # loads_memory_guide
  assert_loads() {
    if loads_memory_guide "$2" "$3"; then printf 'ok  : %s\n' "$1"
    else printf 'FAIL: %s  -- expected load, got none\n' "$1"; fail=1; fi
  }
  assert_not_loads() {
    if loads_memory_guide "$2" "$3"; then printf 'FAIL: %s  -- expected none, got load\n' "$1"; fail=1
    else printf 'ok  : %s\n' "$1"; fi
  }
  assert_loads 'Skill ツールで起動' PostToolUse memory-guide
  assert_loads '/memory-guide と打った' UserPromptExpansion /memory-guide
  assert_not_loads '別のスキル' PostToolUse tidy-memory
  assert_not_loads '前方一致では拾わない' PostToolUse memory-guide-x
  assert_not_loads 'PreToolUse では印を置かない' PreToolUse memory-guide
  assert_not_loads '名前が空' PostToolUse ''

  # hook 本体: 起動のイベントで印が置かれ、その後の書き込みを差し戻さないか
  local self="${BASH_SOURCE[0]}" tmp out
  tmp="$(mktemp -d "${TMPDIR:-/tmp/}memory-guide-gate-test-XXXXXX")" || { printf 'FAIL: mktemp\n'; return 1; }
  run_hook() { out="$(printf '%s' "$1" | env TMPDIR="$tmp/" bash "$self" 2>/dev/null)"; }
  write_mem() { jq -cn --arg s "$1" --arg p "$mem/x.md" '{hook_event_name:"PreToolUse", session_id:$s, tool_name:"Write", tool_input:{file_path:$p}}'; }
  decision() { jq -r '.hookSpecificOutput.permissionDecision // "pass"' <<<"$out"; }
  assert_decision() {
    if [ "$(decision)" = "$2" ]; then printf 'ok  : %s\n' "$1"
    else printf 'FAIL: %s  -- expected %s, got %s\n' "$1" "$2" "$(decision)"; fail=1; fi
  }

  run_hook "$(write_mem s1)"; assert_decision '起動前の最初の書き込みは差し戻す' deny
  run_hook "$(write_mem s1)"; assert_decision '2 回目は素通し' pass
  run_hook '{"hook_event_name":"PostToolUse","session_id":"s2","tool_name":"Skill","tool_input":{"skill":"memory-guide"}}'
  run_hook "$(write_mem s2)"; assert_decision 'Skill ツールで起動した後は差し戻さない' pass
  run_hook '{"hook_event_name":"UserPromptExpansion","session_id":"s3","expansion_type":"slash_command","command_name":"memory-guide"}'
  run_hook "$(write_mem s3)"; assert_decision '/memory-guide と打った後は差し戻さない' pass
  run_hook '{"hook_event_name":"PostToolUse","session_id":"s4","agent_id":"a1","tool_name":"Skill","tool_input":{"skill":"memory-guide"}}'
  run_hook "$(write_mem s4)"; assert_decision 'サブエージェントの起動では親の書き込みを素通しにしない' deny
  run_hook '{"hook_event_name":"PostToolUse","session_id":"s5","tool_name":"Skill","tool_input":{"skill":"tidy-memory"}}'
  run_hook "$(write_mem s5)"; assert_decision '別のスキルの起動では印を置かない' deny
  rm -rf "$tmp"

  if [ "$fail" = 0 ]; then printf '\nall tests passed.\n'; return 0
  else printf '\nsome tests failed.\n'; return 1; fi
}

if [ "${1:-}" = '--self-test' ]; then
  run_self_test
  exit $?
fi

input="$(cat)"
event="$(printf '%s' "$input" | jq -r '.hook_event_name // empty' 2>/dev/null || true)"
case "$event" in
  PostToolUse|UserPromptExpansion)
    # why サブエージェントの中の起動では印を置かない: hook 入力の session_id は親と同じで、
    # 印を置くと memory-guide を読んでいない親の書き込みまで素通しになる (agent_id があればサブエージェント)
    loaded="$(printf '%s' "$input" | jq -r '
      if (.agent_id // "") != "" then empty
      elif .tool_name == "Skill" then .tool_input.skill // empty
      elif .expansion_type == "slash_command" then .command_name // empty
      else empty end' 2>/dev/null || true)"
    if loads_memory_guide "$event" "$loaded"; then
      session_id="$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null || true)"
      marker="$(marker_path_for "$session_id" 2>/dev/null || true)"
      # 印を置けなくても何も返さない。PreToolUse 側が 1 回 deny するだけで済む
      [ -n "$marker" ] && mkdir -p "$(dirname "$marker")" 2>/dev/null && : > "$marker" 2>/dev/null || true
    fi
    passthrough; exit 0 ;;
esac

tool_name="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null || true)"
# why Bash とファイル編集で参照先が違う: 前者は command、後者は file_path
payload="$(printf '%s' "$input" | jq -r '.tool_input.command // .tool_input.file_path // .tool_input.notebook_path // empty' 2>/dev/null || true)"

should_gate "$tool_name" "$payload" || { passthrough; exit 0; }

session_id="$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null || true)"
marker="$(marker_path_for "$session_id" 2>/dev/null || true)"
# 印を置けない (session_id 不明) なら素通し。恒久 deny になるより安全側。
[ -n "$marker" ] || { passthrough; exit 0; }

[ -e "$marker" ] && { passthrough; exit 0; }

# why 印を置けてから deny する: 置けないまま deny すると次回も印が無く、同じ
# 差し戻しをセッション中ずっと繰り返す (「2 回目以降は素通し」という理由文が嘘になり、
# メモリ書き込みの手段が塞がる)。書けない側の原因 (TMPDIR が消えた・別ユーザ所有・
# 容量不足) は hook からは直せないので、追跡できないときは素通しに倒す。
mkdir -p "$(dirname "$marker")" 2>/dev/null && : > "$marker" 2>/dev/null || { passthrough; exit 0; }
emit_deny
