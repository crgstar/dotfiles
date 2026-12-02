#!/usr/bin/env bash
# 同名のスキルが ~/.claude/skills/ とリポの .claude/skills/ の両方にあるとき、
# リポ側が読み込まれていないことと、リポ側の SKILL.md も読んで規約を優先する運用を Claude に伝える。
#
# Why: Claude Code は同名のスキルが ~/.claude/skills/ とリポにあると ~/.claude/skills/ を優先し、
#   リポ側を読まない (code.claude.com/docs/en/skills)。リポ側はチームの規約なので、
#   読まれないまま進むと規約が抜ける。
# Why 2 つのイベントで登録するか: Claude が Skill ツールで起動すると PostToolUse が、
#   ユーザが /<名前> と打つと UserPromptExpansion が発火する。後者では Skill ツール呼び出しが起きない。
#
# Usage:
#   1) フック本体: stdin に Claude Code が渡す JSON を受け取る
#   2) セルフテスト: `bash shadowed-skill-notice.sh --self-test`

set -uo pipefail

passthrough() { printf '{}\n'; }

# .git は worktree ではファイルなので -d でなく -e で見る。
repo_top() {
  local d="$1"
  while :; do
    if [ -e "$d/.git" ]; then printf '%s\n' "$d"; return; fi
    if [ "$d" = / ]; then break; fi
    d="$(dirname "$d")"
  done
  printf '%s\n' "$1"
}

# 隠れているリポ側の SKILL.md のパスを 1 行ずつ出す。
# $1: スキル名  $2: ユーザのスキルのディレクトリ (通常 ~/.claude/skills)  残り: 探索の起点
# why 起点からリポのルートまで上る: Claude Code は起動ディレクトリからリポのルートまでの各親の .claude/skills/ を読むので、同じ範囲を探す
shadowed_paths() {
  local name="$1" user_skill="$2/$1/SKILL.md" start d top cand
  shift 2
  case "$name" in ''|.*|*[!A-Za-z0-9_.-]*) return 0 ;; esac
  [ -f "$user_skill" ] || return 0
  for start in "$@"; do
    # why 絶対パスに限る: 相対パスは dirname を繰り返すと . で止まり / に着かないため、repo_top と下の while が終わらない
    case "$start" in /*) ;; *) continue ;; esac
    [ -d "$start" ] || continue
    top="$(repo_top "$start")"
    d="$start"
    while :; do
      cand="$d/.claude/skills/$name/SKILL.md"
      # why -ef: リポ側が ~/.claude/skills/ 側への symlink なら同じものなので知らせない
      if [ -f "$cand" ] && ! [ "$cand" -ef "$user_skill" ]; then printf '%s\n' "$cand"; fi
      if [ "$d" = "$top" ] || [ "$d" = / ]; then break; fi
      d="$(dirname "$d")"
    done
  done | awk '!seen[$0]++'
}

# $1: スキル名  $2: shadowed_paths の出力
format_notice() {
  local paths
  paths="$(printf '%s\n' "$2" | sed 's/.*/`&`/' | paste -sd ' ' -)"
  printf '%s' "リポの ${paths} は、同じ名前の \`~/.claude/skills/$1\` に隠れて読み込まれていない。リポ側も読んでその規約を優先し、リポ側に無いことは \`~/.claude/skills/\` 側で補う。ユーザの確認を待つ手順は、リポ側に無くても省かない。"
}

main() {
  local input event name cwd paths
  input="$(cat)"
  event="$(jq -r '.hook_event_name // empty' <<<"$input" 2>/dev/null)" || event=''
  case "$event" in
    PostToolUse)
      name="$(jq -r 'if .tool_name == "Skill" then .tool_input.skill // empty else empty end' <<<"$input" 2>/dev/null)" || name=''
      name="${name#/}" ;;
    UserPromptExpansion)
      name="$(jq -r 'if .expansion_type == "slash_command" then .command_name // empty else empty end' <<<"$input" 2>/dev/null)" || name=''
      name="${name#/}" ;;
    *) name='' ;;
  esac
  if [ -z "$name" ]; then passthrough; return; fi

  cwd="$(jq -r '.cwd // empty' <<<"$input" 2>/dev/null)" || cwd=''
  # why プロジェクトの外の cwd は探さない: 外のリポの .claude/skills/ は読み込まれず、--add-dir 先のスキルは `<prefix>:<名前>` の別名で読み込まれる。
  #   どちらも ~/.claude/skills/ に隠れていないので、「隠れている」と知らせると誤りになる
  if [ -n "${CLAUDE_PROJECT_DIR:-}" ]; then
    case "$cwd/" in "${CLAUDE_PROJECT_DIR%/}/"*) ;; *) cwd='' ;; esac
  fi
  paths="$(shadowed_paths "$name" "$HOME/.claude/skills" ${CLAUDE_PROJECT_DIR:+"$CLAUDE_PROJECT_DIR"} ${cwd:+"$cwd"})"
  if [ -z "$paths" ]; then passthrough; return; fi

  jq -cn --arg e "$event" --arg m "$(format_notice "$name" "$paths")" \
    '{hookSpecificOutput: {hookEventName: $e, additionalContext: $m}}'
}

run_self_test() {
  local fail=0 self="${BASH_SOURCE[0]}" tmp out
  ok() { printf 'ok  : %s\n' "$1"; }
  ng() { printf 'FAIL: %s  -- %s\n' "$1" "$2"; fail=1; }
  assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else ng "$1" "expected [$3], got [$2]"; fi; }
  assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) ng "$1" "[$3] not in [$2]" ;; esac; }

  tmp="${TMPDIR:-/tmp}"
  tmp="$(mktemp -d "${tmp%/}/shadowed-skill-notice-test-XXXXXX")" || { ng 'mktemp' '一時ディレクトリを作れない'; return 1; }
  tmp="$(cd "$tmp" && pwd -P)"
  local u="$tmp/home/.claude/skills"
  skill() { mkdir -p "$1/$2" && printf -- '---\nname: %s\n---\n' "$2" > "$1/$2/SKILL.md"; }
  skill "$u" create-pr
  skill "$u" user-only
  mkdir -p "$tmp/repo/.git" "$tmp/repo/sub/deep" "$tmp/linked/.git" "$tmp/nogit/sub"
  skill "$tmp/repo/.claude/skills" create-pr
  skill "$tmp/repo/.claude/skills" repo-only
  skill "$tmp/.claude/skills" user-only
  mkdir -p "$tmp/linked/.claude/skills/create-pr"
  ln -s "$u/create-pr/SKILL.md" "$tmp/linked/.claude/skills/create-pr/SKILL.md"
  skill "$tmp/nogit/.claude/skills" create-pr

  local hit="$tmp/repo/.claude/skills/create-pr/SKILL.md"
  assert_eq 'リポのルートにある同名スキルを出す' "$(shadowed_paths create-pr "$u" "$tmp/repo")" "$hit"
  assert_eq '起点がサブディレクトリでもルートまで上って出す' "$(shadowed_paths create-pr "$u" "$tmp/repo/sub/deep")" "$hit"
  assert_eq '起点が重なっても 1 回だけ出す' "$(shadowed_paths create-pr "$u" "$tmp/repo" "$tmp/repo/sub")" "$hit"
  assert_eq 'リポのルートより上は見ない' "$(shadowed_paths user-only "$u" "$tmp/repo")" ''
  assert_eq '~/.claude/skills/ に無ければ出さない' "$(shadowed_paths repo-only "$u" "$tmp/repo")" ''
  assert_eq 'リポに無ければ出さない' "$(shadowed_paths user-only "$u" "$tmp/linked")" ''
  assert_eq '~/.claude/skills/ 側への symlink は出さない' "$(shadowed_paths create-pr "$u" "$tmp/linked")" ''
  assert_eq 'git でなければ起点だけを見る (起点に無い)' "$(shadowed_paths create-pr "$u" "$tmp/nogit/sub")" ''
  assert_eq 'git でなければ起点だけを見る (起点にある)' "$(shadowed_paths create-pr "$u" "$tmp/nogit")" "$tmp/nogit/.claude/skills/create-pr/SKILL.md"
  assert_eq 'プラグインのスキル名は見ない' "$(shadowed_paths 'plug:create-pr' "$u" "$tmp/repo")" ''
  assert_eq 'パスを含む名前は見ない' "$(shadowed_paths '../create-pr' "$u" "$tmp/repo")" ''
  assert_eq '相対パスの起点は飛ばす' "$(shadowed_paths create-pr "$u" repo "$tmp/repo")" "$hit"
  assert_eq '存在しない起点は飛ばす' "$(shadowed_paths create-pr "$u" "$tmp/none" "$tmp/repo")" "$hit"

  run_hook() { out="$(printf '%s' "$1" | env HOME="$tmp/home" CLAUDE_PROJECT_DIR="${2:-}" bash "$self" 2>/dev/null)"; }
  ctx() { jq -r '.hookSpecificOutput.additionalContext // empty' <<<"$out"; }
  evt() { jq -r '.hookSpecificOutput.hookEventName // empty' <<<"$out"; }

  run_hook "$(jq -cn --arg c "$tmp/repo" '{hook_event_name:"PostToolUse", tool_name:"Skill", tool_input:{skill:"create-pr"}, cwd:$c}')"
  assert_contains 'Skill ツールで呼ばれたら知らせる' "$(ctx)" "$hit"
  assert_eq 'PostToolUse として返す' "$(evt)" PostToolUse
  run_hook "$(jq -cn --arg c "$tmp/repo" '{hook_event_name:"UserPromptExpansion", expansion_type:"slash_command", command_name:"create-pr", cwd:$c}')"
  assert_contains '/<名前> で呼ばれたら知らせる' "$(ctx)" '~/.claude/skills/create-pr'
  assert_eq 'UserPromptExpansion として返す' "$(evt)" UserPromptExpansion
  run_hook "$(jq -cn --arg c "$tmp/repo" '{hook_event_name:"UserPromptExpansion", expansion_type:"slash_command", command_name:"/create-pr", cwd:$c}')"
  assert_contains '先頭の / は外して見る' "$(ctx)" "$hit"
  run_hook "$(jq -cn '{hook_event_name:"PostToolUse", tool_name:"Skill", tool_input:{skill:"create-pr"}, cwd:"/"}')" "$tmp/repo/sub"
  assert_contains 'CLAUDE_PROJECT_DIR からも探す' "$(ctx)" "$hit"
  run_hook "$(jq -cn --arg c "$tmp/repo" '{hook_event_name:"PostToolUse", tool_name:"Skill", tool_input:{skill:"create-pr"}, cwd:$c}')" "$tmp/nogit/sub"
  assert_eq 'プロジェクトの外の cwd は見ない' "$out" '{}'
  run_hook "$(jq -cn --arg c "$tmp/repo/sub" '{hook_event_name:"PostToolUse", tool_name:"Skill", tool_input:{skill:"/create-pr"}, cwd:$c}')" "$tmp/repo/sub"
  assert_contains 'Skill ツールの名前の先頭の / も外して見る' "$(ctx)" "$hit"
  run_hook "$(jq -cn --arg c "$tmp/repo" '{hook_event_name:"UserPromptExpansion", expansion_type:"mcp_prompt", command_name:"create-pr", cwd:$c}')"
  assert_eq 'MCP のプロンプトは見ない' "$out" '{}'
  run_hook "$(jq -cn --arg c "$tmp/repo" '{hook_event_name:"PostToolUse", tool_name:"Read", tool_input:{skill:"create-pr"}, cwd:$c}')"
  assert_eq 'Skill 以外のツールは見ない' "$out" '{}'
  run_hook "$(jq -cn --arg c "$tmp/repo" '{hook_event_name:"PostToolUse", tool_name:"Skill", tool_input:{skill:"repo-only"}, cwd:$c}')"
  assert_eq '隠れていなければ黙る' "$out" '{}'
  run_hook ''; assert_eq '空の stdin' "$out" '{}'
  run_hook 'not json'; assert_eq 'JSON でない stdin' "$out" '{}'

  rm -rf "$tmp"

  if [ "$fail" = 0 ]; then printf '\nall tests passed.\n'; return 0
  else printf '\nsome tests failed.\n'; return 1; fi
}

if [ "${1:-}" = '--self-test' ]; then
  run_self_test
  exit $?
fi

main
exit 0
