#!/usr/bin/env bash
# dotfiles の作業ツリーを使い捨ての HOME で配線し、hook を Claude Code と同じ入力で呼ぶ検証ヘルパー。
# 使い方は ../SKILL.md。`--self-test` は判定関数だけを検査し、sandbox を作らない。
set -euo pipefail

SAFE_TARGETS="ghostty bin git shell claude-settings claude-md keybindings skills hooks statusline cmux-sidebars karabiner prefixes mcp"
# launchctl で本物の gui ドメインを操作する、または起動中の cmux に reload を送るターゲット
EXCLUDED_TARGETS="reflect cmux-config cmux-pill cc-voice-ptt"
# git 管理外だが setup.sh が読む入力
PRIVATE_INPUTS=".claude/settings.private.json .claude/hooks/git-write-allow.private.list"
# setup.sh が $HOME から読むだけの dotfiles 外のもの。リンクで渡す
LINKED_SEEDS="projects/claude-plugins projects/claude-plugins-private projects/claude-spinner-verbs-japanese projects/auq-web projects/repohue projects/fzf-tab .agents"
# setup.sh が git pull するもの。本物を pull させないよう clone で渡す
CLONED_SEEDS=".local/share/mattpocock-skills .local/share/tsuzuri"
MARKER=".verify-dotfiles-sandbox"
# このスキル自身。setup.sh は配らないので、作業ツリーとの比較から外す
SELF_DIR=".claude/skills/verify-dotfiles"

die() { printf 'verify-dotfiles: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
使い方: verify-dotfiles.sh <サブコマンド>
  launch [env]                       sandbox を作り setup.sh を走らせる (env 省略時は ~/.zshrc.local から)
  doctor                             sandbox を動かしてよい状態か確かめる (読むだけ)
  hook <Event> [subject] [json] [cwd]  登録済みの hook を Claude Code と同じ入力で呼ぶ
  cleanup                            sandbox を捨てる (証拠は残す)
  --self-test                        判定関数の検査
EOF
}

# ---- 判定 (副作用なし) ----

# stdin: `setup.sh --list` の出力。走らせてよいターゲットをカンマ区切りで返す。知らないターゲットがあれば失敗
select_targets() {
  local line name out="" unknown=""
  while IFS= read -r line; do
    case "$line" in "  "[a-z]*) ;; *) continue ;; esac
    name="${line#  }"; name="${name%% *}"
    case " $SAFE_TARGETS " in *" $name "*) out="${out:+$out,}$name"; continue ;; esac
    case " $EXCLUDED_TARGETS " in *" $name "*) continue ;; esac
    unknown="$unknown $name"
  done
  [ -z "$unknown" ] || { printf 'unknown targets:%s\n' "$unknown" >&2; return 1; }
  printf '%s\n' "$out"
}

# settings.json の hooks から、$event / $subject に一致する handler を登録順に返す。
# matcher の解釈は Claude Code の hooks 仕様 (空・"*" は全一致、英数と _ - 空白 , | だけなら完全一致の列挙、それ以外は正規表現)
HOOK_ENTRIES_JQ='
def matches($m; $s):
  if $m == null or $m == "" or $m == "*" then true
  elif ($m | test("^[A-Za-z0-9_ ,|-]+$")) then any($m | splits("[|,]") | gsub("^ +| +$"; ""); . == $s)
  else ($s | test($m)) end;
[ .hooks[$event][]? | select(matches(.matcher; $subject)) | .hooks[]? | {command, if: (.if // null)} ]'

# hook 1 つの結果を判定語にする。引数: 終了コード stdout のファイル
classify() {
  local code="$1" out="$2"
  if [ "$code" = 2 ]; then echo block; return; fi
  if [ "$code" != 0 ]; then echo "error($code)"; return; fi
  if [ ! -s "$out" ]; then echo passthrough; return; fi
  jq -rs 'if length != 1 or (.[0] | type) != "object" then "text" else .[0] |
      if (.hookSpecificOutput.permissionDecision? // null) != null then .hookSpecificOutput.permissionDecision
      elif (.hookSpecificOutput.decision.behavior? // null) != null then .hookSpecificOutput.decision.behavior
      elif (.decision? // null) != null then .decision
      elif (.hookSpecificOutput.additionalContext? // null) != null then "context"
      elif . == {} then "passthrough"
      else "other" end end' "$out" 2>/dev/null || echo text
}

# PreToolUse の複数 hook の判定を合成する (最も制限の強いものが勝つ)。none は静的ルールに委ねる
combine_pre() {
  local d
  for d in "$@"; do case "$d" in block|deny) echo deny; return ;; esac; done
  for d in "$@"; do [ "$d" = ask ] && { echo ask; return; }; done
  for d in "$@"; do [ "$d" = allow ] && { echo allow; return; }; done
  echo none
}

# 引数: event subject json cwd session_id transcript_path
build_payload() {
  jq -n --arg e "$1" --arg s "$2" --argjson j "$3" --arg cwd "$4" --arg sid "$5" --arg tp "$6" '
    {session_id: $sid, transcript_path: $tp, cwd: $cwd, permission_mode: "default", hook_event_name: $e}
    + (if ($e | IN("PreToolUse", "PermissionRequest")) then {tool_name: $s, tool_input: $j, tool_use_id: ("toolu_verify_" + $sid)}
       elif $e == "PostToolUse" then {tool_name: $s, tool_use_id: ("toolu_verify_" + $sid)} + $j
       else $j end)'
}

# 引数: sandbox の HOME 本物のリポ 本物の HOME。本物の dotfiles・~/.claude・~/.config・~/Library を指すリンクを列挙する
escaping_links() {
  local link target
  find "$1" -type l -print0 | while IFS= read -r -d '' link; do
    target="$(readlink "$link")"
    case "$target" in
      "$2"|"$2"/*|"$3/.claude"|"$3/.claude"/*|"$3/.config"/*|"$3/Library"/*) printf '%s -> %s\n' "$link" "$target" ;;
    esac
  done
}

# ---- 状態と観測 ----

repo_root() {
  local here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  git -C "$here" rev-parse --show-toplevel 2>/dev/null || die "dotfiles の git 作業ツリーにあるこのスクリプトを実行してください"
}

load_state() {
  REPO="$(repo_root)"
  STATE="$REPO/.local/verify-dotfiles/current"
  [ -f "$STATE" ] || die "動いている sandbox がありません。launch から始めてください"
  SB="$(sed -n 's/^SB=//p' "$STATE")"
  RUN="$(sed -n 's/^RUN=//p' "$STATE")"
  [ -n "$SB" ] && [ -n "$RUN" ] || die "状態ファイルが壊れています: $STATE"
}

worktree_files() {
  local f
  git -C "$1" ls-files -co --exclude-standard -z
  for f in $PRIVATE_INPUTS; do printf '%s\0' "$f"; done
}

copy_tree() {
  local f
  worktree_files "$1" | while IFS= read -r -d '' f; do
    if [ -e "$1/$f" ] || [ -L "$1/$f" ]; then
      mkdir -p "$2/$(dirname "$f")"
      cp -Pp "$1/$f" "$2/$f"
    fi
  done
}

# 作業ツリーとコピーの食い違いを返す。空なら一致
drift() {
  local f
  worktree_files "$1" | while IFS= read -r -d '' f; do
    case "$f" in "$SELF_DIR"/*) continue ;; esac
    if [ ! -e "$1/$f" ] && [ ! -L "$1/$f" ]; then
      if [ -e "$2/$f" ]; then printf 'deleted: %s\n' "$f"; fi
    elif [ ! -e "$2/$f" ] && [ ! -L "$2/$f" ]; then
      printf 'new: %s\n' "$f"
    elif ! cmp -s "$1/$f" "$2/$f"; then
      printf 'changed: %s\n' "$f"
    fi
  done
}

hash_of() {
  if [ -e "$1" ]; then shasum -a 256 "$1" | cut -d' ' -f1; else echo absent; fi
}

# 本物の配線の指紋。launch 前と cleanup 時で一致すれば、検証が本物に触れていない
fingerprint() {
  local f
  printf 'link ~/.claude/settings.json -> %s\n' "$(readlink "$HOME/.claude/settings.json" 2>/dev/null || echo absent)"
  printf 'link ~/.claude/CLAUDE.md -> %s\n' "$(readlink "$HOME/.claude/CLAUDE.md" 2>/dev/null || echo absent)"
  for f in "$1/.claude/settings.merged.json" "$1/.claude/CLAUDE.merged.md" "$1/ghostty/config.merged" \
           "$HOME/.claude/hooks/segment-allow.prefixes"; do
    printf 'sha %s %s\n' "$(hash_of "$f")" "$f"
  done
  printf 'mcpServers %s\n' "$(jq -S -c '.mcpServers // {}' "$HOME/.claude.json" 2>/dev/null | shasum -a 256 | cut -d' ' -f1)"
  printf 'launchd %s\n' "$(launchctl list 2>/dev/null | awk '$3 ~ /^com\.crgstar\./ {print $3}' | sort | tr '\n' ' ')"
  printf 'git-status:\n'
  git --no-optional-locks -C "$1" status --porcelain -- . ":!$SELF_DIR"
}

seed_home() {
  local h="$1" s
  for s in $LINKED_SEEDS; do
    if [ -e "$HOME/$s" ]; then
      mkdir -p "$h/$(dirname "$s")"
      ln -s "$HOME/$s" "$h/$s"
    fi
  done
  for s in $CLONED_SEEDS; do
    if [ -d "$HOME/$s/.git" ]; then
      mkdir -p "$h/$(dirname "$s")"
      git clone -q "$HOME/$s" "$h/$s" 2>/dev/null
    fi
  done
  # dotfiles 管理外のサーバーと、dotfiles 管理下の github に古い項目 (headers) を残したものを置く
  printf '%s\n' '{"mcpServers":{"verify-unmanaged":{"type":"stdio","command":"true"},"github":{"type":"http","url":"https://stale.invalid/","headers":{"Authorization":"Bearer stale"}}}}' \
    > "$h/.claude.json"
  if [ -f "$HOME/.config/karabiner/karabiner.json" ]; then
    mkdir -p "$h/.config/karabiner"
    cp -p "$HOME/.config/karabiner/karabiner.json" "$h/.config/karabiner/karabiner.json"
  fi
}

snapshot() {
  local sb="$1" run="$2" f l
  ( cd "$sb/home" && find . -type l -print0 | sort -z | while IFS= read -r -d '' l; do
      printf '%s -> %s\n' "$l" "$(readlink "$l")"
    done ) | sed "s|$sb|<sandbox>|g" > "$run/links.txt"
  mkdir -p "$run/generated"
  for f in .claude/settings.merged.json .claude/CLAUDE.merged.md ghostty/config.merged; do
    if [ -e "$sb/dotfiles/$f" ]; then cp "$sb/dotfiles/$f" "$run/generated/"; fi
  done
  if [ -e "$sb/home/.claude/hooks/segment-allow.prefixes" ]; then
    cp "$sb/home/.claude/hooks/segment-allow.prefixes" "$run/generated/"
  fi
  cp "$sb/home/.claude.json" "$run/generated/claude.json"
}

slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9_-' '_' | cut -c1-40; }

# ---- サブコマンド ----

cmd_launch() {
  local env="${1:-}" run_id sb run targets code prefixes
  REPO="$(repo_root)"
  STATE="$REPO/.local/verify-dotfiles/current"
  [ ! -e "$STATE" ] || die "前回の sandbox が残っています。先に cleanup してください ($STATE)"
  if [ -z "$env" ]; then env="$(basename "$(readlink "$HOME/.zshrc.local" 2>/dev/null || true)" .zsh)"; fi
  [ -n "$env" ] && [ -f "$REPO/.claude/settings.local/$env.json" ] || die "env を決められません。引数で渡してください (例: launch home)"
  command -v jq >/dev/null || die "jq が要ります"

  run_id="$(date +%Y%m%d-%H%M%S)"
  run="$REPO/.local/verify-dotfiles/$run_id"
  sb="$(cd "$(mktemp -d "${TMPDIR:-/tmp/}verify-dotfiles-XXXXXX")" && pwd -P)"
  case "$sb/" in "$REPO"/*|"$HOME/.claude"/*) die "sandbox が本物の配下にできました: $sb" ;; esac
  mkdir -p "$run" "$sb/home" "$sb/tmp" "$sb/dotfiles"
  : > "$sb/$MARKER"
  printf 'SB=%s\nRUN=%s\nENV=%s\n' "$sb" "$run" "$env" > "$STATE"
  ln -sfn "$run_id" "$REPO/.local/verify-dotfiles/latest"

  fingerprint "$REPO" > "$run/real-before.txt"
  copy_tree "$REPO" "$sb/dotfiles"
  seed_home "$sb/home"
  targets="$(bash "$sb/dotfiles/setup.sh" --list | select_targets)" \
    || die "setup.sh に知らないターゲットがあります。このスクリプトの SAFE_TARGETS か EXCLUDED_TARGETS に振り分けてください"
  printf '%s\n' "$targets" > "$run/targets.txt"

  set +e
  (cd "$sb/dotfiles" && env HOME="$sb/home" TMPDIR="$sb/tmp/" bash ./setup.sh "$env" --only "$targets") \
    </dev/null >"$run/setup.log" 2>&1
  code=$?
  set -e
  echo "$code" > "$run/setup.exit"
  snapshot "$sb" "$run"
  if [ "$code" != 0 ]; then
    tail -20 "$run/setup.log" >&2
    die "setup.sh が exit $code で終わりました (全文: $run/setup.log)"
  fi

  [ "$(readlink "$sb/home/.claude/settings.json")" = "$sb/dotfiles/.claude/settings.merged.json" ] \
    || die "settings.json がコピーの merged を指していません (links: $run/links.txt)"
  prefixes="$(grep -cv '^#' "$sb/home/.claude/hooks/segment-allow.prefixes" 2>/dev/null || echo 0)"
  [ "$prefixes" -gt 0 ] || die "segment-allow.prefixes が空です"
  printf 'ready: env=%s targets=%s\nsandbox: %s\nevidence: %s\n' "$env" "$targets" "$sb" "$run"
}

cmd_doctor() {
  load_state
  local bad=0 esc d
  ok() { printf 'OK  %s\n' "$*"; }
  ng() { printf 'NG  %s\n' "$*"; bad=1; }
  if [ -e "$SB/$MARKER" ]; then ok "sandbox: $SB"; else ng "sandbox の印がありません: $SB"; fi
  if [ "$(cat "$RUN/setup.exit" 2>/dev/null)" = 0 ]; then ok "setup.sh は exit 0"; else ng "setup.sh が失敗しています: $RUN/setup.log"; fi
  if [ "$(readlink "$SB/home/.claude/settings.json" 2>/dev/null)" = "$SB/dotfiles/.claude/settings.merged.json" ]; then
    ok "~/.claude/settings.json はコピーの merged を指す"
  else
    ng "~/.claude/settings.json がコピーの merged を指していません"
  fi
  esc="$(escaping_links "$SB/home" "$REPO" "$HOME")"
  if [ -z "$esc" ]; then ok "本物の dotfiles・~/.claude を指すリンクはない"; else ng "本物を指すリンク:"$'\n'"$esc"; fi
  d="$(drift "$REPO" "$SB/dotfiles")"
  if [ -z "$d" ]; then ok "コピーは作業ツリーと一致"; else ng "コピーが作業ツリーより古い (cleanup して launch し直す):"$'\n'"$d"; fi
  if d="$(fingerprint "$REPO" | diff -u "$RUN/real-before.txt" -)"; then
    ok "本物の配線は launch 時から変わっていない"
  else
    ng "本物の配線か作業ツリーが launch 時と違う (- が launch 時、+ が今):"$'\n'"$d"
  fi
  return "$bad"
}

cmd_hook() {
  load_state
  local event="${1:?Event を渡してください}" subject="${2-}" json="${3:-}" cwd="${4:-}"
  local sid dir tp entries count i cmd ifc code dec reason n decisions=()
  case "$subject" in "{"*) die "2 つ目の引数はツール名などです。JSON は 3 つ目に渡してください (matcher の無い event は '' を挟む)" ;; esac
  [ -n "$json" ] || json='{}'
  [ -n "$cwd" ] || cwd="$SB/dotfiles"
  jq -e . >/dev/null 2>&1 <<<"$json" || die "3 つ目の引数が JSON ではありません: $json"
  [ -d "$cwd" ] || die "cwd がありません: $cwd"
  cwd="$(cd "$cwd" && pwd)"
  sid="${VERIFY_SESSION_ID:-verify-$(uuidgen | tr 'A-Z' 'a-z')}"
  mkdir -p "$RUN/hooks"
  n="$(find "$RUN/hooks" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
  dir="$RUN/hooks/$(printf '%03d' "$((n + 1))")-$event${subject:+-$(slug "$subject")}"
  mkdir -p "$dir"
  tp="$SB/home/.claude/projects/verify/$sid.jsonl"
  mkdir -p "$(dirname "$tp")"
  touch "$tp"
  build_payload "$event" "$subject" "$json" "$cwd" "$sid" "$tp" > "$dir/payload.json"
  entries="$(jq -c --arg event "$event" --arg subject "$subject" "$HOOK_ENTRIES_JQ" "$SB/home/.claude/settings.json")"
  count="$(jq length <<<"$entries")"
  if [ "$count" = 0 ]; then
    printf '登録された hook はありません: %s %s\n' "$event" "$subject" | tee "$dir/summary.txt"
  fi
  for ((i = 0; i < count; i++)); do
    cmd="$(jq -r ".[$i].command" <<<"$entries")"
    ifc="$(jq -r ".[$i].if // \"\"" <<<"$entries")"
    printf '%s\n' "$cmd" > "$dir/$i.command"
    set +e
    (cd "$cwd" && env HOME="$SB/home" TMPDIR="$SB/tmp/" CLAUDE_PROJECT_DIR="$cwd" bash -c "$cmd") \
      <"$dir/payload.json" >"$dir/$i.stdout" 2>"$dir/$i.stderr"
    code=$?
    set -e
    echo "$code" > "$dir/$i.exit"
    dec="$(classify "$code" "$dir/$i.stdout")"
    decisions+=("$dec")
    reason="$(jq -rs '.[0] | (.hookSpecificOutput.permissionDecisionReason // .hookSpecificOutput.decision.message
      // .reason // .hookSpecificOutput.additionalContext // empty) | tostring | gsub("\n"; " ") | .[0:160]' \
      "$dir/$i.stdout" 2>/dev/null || true)"
    printf '%-12s exit=%s  %s%s%s\n' "$dec" "$code" "$cmd" "${ifc:+  [if: $ifc]}" "${reason:+$'\n'             理由: $reason}" \
      | tee -a "$dir/summary.txt"
  done
  if [ "$event" = PreToolUse ]; then
    printf 'PreToolUse の合成判定: %s\n' "$(combine_pre ${decisions[@]+"${decisions[@]}"})" | tee -a "$dir/summary.txt"
  fi
  printf 'session_id: %s\nevidence: %s\n' "$sid" "$dir"
}

cmd_cleanup() {
  load_state
  if [ ! -e "$SB" ]; then
    trash "$STATE"
    printf 'sandbox はもうありません (%s)。状態ファイルだけ片付けました\nevidence: %s\n' "$SB" "$RUN"
    return
  fi
  [ -e "$SB/$MARKER" ] || die "印のないディレクトリは消しません: $SB"
  fingerprint "$REPO" > "$RUN/real-after.txt"
  if diff -u "$RUN/real-before.txt" "$RUN/real-after.txt" > "$RUN/isolation.diff"; then
    echo "isolation: 本物の配線は launch 前と同じ" | tee "$RUN/isolation.txt"
  else
    echo "isolation: 本物の配線か作業ツリーが launch 前と違う ($RUN/isolation.diff)" | tee "$RUN/isolation.txt"
  fi
  trash "$SB" "$STATE"
  [ -s "$RUN/real-before.txt" ] || die "証拠が消えています: $RUN"
  printf 'evidence: %s\n' "$RUN"
}

# ---- self-test ----

run_self_test() {
  local fail=0 got tmp settings
  t() {
    if [ "$2" != "$3" ]; then printf 'FAIL: %s\n  want: %s\n  got:  %s\n' "$1" "$3" "$2"; fail=1; fi
  }
  sel() {
    jq -r --arg event "$1" --arg subject "$2" "$HOOK_ENTRIES_JQ"' | map(.command) | join(",")' <<<"$settings"
  }

  got="$(printf 'ターゲット一覧 (実行順):\n  ghostty          a\n  reflect          b\n  hooks            c\n' | select_targets)"
  t '除外ターゲットを落とす' "$got" 'ghostty,hooks'
  if got="$(printf '  ghostty  a\n  brand-new  b\n' | select_targets 2>&1)"; then
    t '知らないターゲットで失敗する' "成功した: $got" '失敗する'
  else
    t '知らないターゲットを名指す' "$got" 'unknown targets: brand-new'
  fi

  settings='{"hooks":{"PreToolUse":[
    {"matcher":"Bash","hooks":[{"command":"a"}]},
    {"matcher":"Write|Edit","hooks":[{"command":"b"}]},
    {"matcher":"mcp__github__.*","hooks":[{"command":"c"}]},
    {"hooks":[{"command":"d","if":"Bash(rm *)"}]}],
    "Stop":[{"hooks":[{"command":"e"}]}]}}'
  t 'matcher 完全一致' "$(sel PreToolUse Bash)" 'a,d'
  t 'matcher は前方一致しない' "$(sel PreToolUse BashOutput)" 'd'
  t 'matcher の列挙' "$(sel PreToolUse Edit)" 'b,d'
  t 'matcher の正規表現' "$(sel PreToolUse mcp__github__get_me)" 'c,d'
  t 'matcher なしは全一致' "$(sel Stop '')" 'e'
  t '登録のない event' "$(sel SessionEnd other)" ''

  tmp="$(mktemp -d "${TMPDIR:-/tmp/}verify-dotfiles-test-XXXXXX")"
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"}}' > "$tmp/o"
  t 'PreToolUse の deny' "$(classify 0 "$tmp/o")" deny
  printf '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}' > "$tmp/o"
  t 'PermissionRequest の allow' "$(classify 0 "$tmp/o")" allow
  printf '{}' > "$tmp/o"
  t '{} は素通し' "$(classify 0 "$tmp/o")" passthrough
  : > "$tmp/o"
  t '出力なしは素通し' "$(classify 0 "$tmp/o")" passthrough
  printf 'plain text' > "$tmp/o"
  t 'JSON でない出力' "$(classify 0 "$tmp/o")" text
  t 'exit 2 は block' "$(classify 2 "$tmp/o")" block
  t 'exit 1 はエラー' "$(classify 1 "$tmp/o")" 'error(1)'

  t '合成: block は deny' "$(combine_pre allow ask block)" deny
  t '合成: ask が allow に勝つ' "$(combine_pre allow passthrough ask)" ask
  t '合成: allow' "$(combine_pre passthrough allow)" allow
  t '合成: 判定なし' "$(combine_pre passthrough text)" none
  t '合成: hook なし' "$(combine_pre)" none

  got="$(build_payload PreToolUse Bash '{"command":"ls"}' /w s1 /t | jq -c '{hook_event_name,tool_name,tool_input,cwd,session_id}')"
  t 'ツールの payload' "$got" '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"/w","session_id":"s1"}'
  got="$(build_payload SessionStart compact '{"source":"compact"}' /w s1 /t | jq -c '{hook_event_name,source,tool_name}')"
  t 'ツール以外の payload' "$got" '{"hook_event_name":"SessionStart","source":"compact","tool_name":null}'

  mkdir -p "$tmp/home/.claude" "$tmp/repo" "$tmp/real/.claude" "$tmp/copy"
  ln -s "$tmp/copy/x" "$tmp/home/.claude/ok"
  ln -s "$tmp/real/projects/y" "$tmp/home/seed"
  ln -s "$tmp/repo/x" "$tmp/home/.claude/bad1"
  ln -s "$tmp/real/.claude/x" "$tmp/home/bad2"
  got="$(escaping_links "$tmp/home" "$tmp/repo" "$tmp/real" | sed "s|$tmp||g" | sort | tr '\n' ' ')"
  t '本物を指すリンクだけ拾う' "$got" '/home/.claude/bad1 -> /repo/x /home/bad2 -> /real/.claude/x '
  trash "$tmp"

  if [ "$fail" = 0 ]; then echo "self-test: ok"; fi
  return "$fail"
}

case "${1:-}" in
  launch) shift; cmd_launch "$@" ;;
  doctor) cmd_doctor ;;
  hook) shift; cmd_hook "$@" ;;
  cleanup) cmd_cleanup ;;
  --self-test) run_self_test ;;
  -h|--help) usage ;;
  *) usage >&2; exit 1 ;;
esac
