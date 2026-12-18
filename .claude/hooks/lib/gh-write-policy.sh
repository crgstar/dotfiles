# GitHub への書き込み (gh api / gh pr / gh issue / GitHub MCP) を allow / ask / deny に
# 振り分ける判定ライブラリ。source 専用 (直接実行しない)。self-test は ../gh-write-policy.sh。
#
# 方針:
#   - 本文を送る書き込みは、Claude Code の署名が無ければ deny
#   - 署名があれば基本 allow。ただしレビューは下書き (PENDING) だけ allow で、公開 (submit) と
#     下書きを経ないインラインコメント・返信は ask。Copilot のコメントへの返信だけは、下書きを経なくても allow
#   - 本文を送らない書き込みは、人に直接関係あるもの (人へのレビュー依頼・担当者・下書きの PR の
#     公開) だけ ask。下書きでない PR の作成も ask
#   - hook が何をする呼び出しか読み分けられない書き込みは ask
#
# 呼び出し側は判定関数を呼んでから、グローバルの GHP_DECISION と GHP_REASON を読む。GHP_DECISION の値:
#   allow / ask / deny   そのまま PreToolUse の決定にする
#   redirect             本文や形を hook が読めない。同じコマンドの 1 回目は deny で「ファイルで渡して
#                        出し直して」と差し戻し、2 回目は ask にする (ghp_redirect_claim)
#   none                 この判定の対象外 (呼び出し側の従来の判定に任せる)
#
# 確認なしにするのは、形を確実に読めるときだけ (ghp_shape_ok)。bash の構文を自前で読み違えると
# 書き込みが素通りする (rules/hook-permission.md の gh api の節)。読めない形は allow にしない。
# set -euo pipefail の hook から呼ばれるので、関数は失敗の終了コードを外へ漏らさない書き方にしている。

if ! declare -F tokenize_quoted >/dev/null 2>&1; then
  # shellcheck source=bash-safety.sh
  source "$(dirname "${BASH_SOURCE[0]}")/bash-safety.sh"
fi

GHP_SIGNATURE_TEXT='Generated with [Claude Code]'
# 署名と認めるのは、空行を除いた最後のこの行数の中にあるものだけ。本文の途中に署名の文字列を含む
# ファイル (セッションのログなど) が、署名付きの本文として確認なしで出ていかないようにする。
# 3 行あれば、PR 本文の署名「Generated with の行 + 空行 + Co-Authored-By の行」を写した返信も通る
GHP_SIG_TAIL=3
GHP_DECISION=''
GHP_REASON=''
GHP_SHIFTED=0
GHP_MAX_CHARS=4000
GHP_SIG_HINT="本文の末尾に空行と '🤖 Generated with [Claude Code](https://claude.com/claude-code)' を付けて出し直してください。"
GHP_REDIRECT_API='本文は -F body=@<ファイル> で、GraphQL のクエリは -F query=@<ファイル> で渡し、区切り・リダイレクト・変数展開・クォートしていない記号 ([ ] { } など)・クォート内の改行を含まない、単独の gh api コマンドで出し直してください。'
GHP_REDIRECT_CLI='本文は --body-file <ファイル> で渡し、区切り・リダイレクト・変数展開・クォートしていない記号・クォート内の改行を含まない、単独のコマンドで出し直してください。'

_ghp_set() { GHP_DECISION="$1"; GHP_REASON="$2"; }

# 語の集合 (空白区切り) に含まれるか
_ghp_in() { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }

# ---- 形の検査 ---------------------------------------------------------------

# 純粋判定: 区切り・リダイレクト・展開・glob・コメントを含まない 1 つの単純なコマンドなら 0。
# クォートの中の改行、ダブルクォートの中の $ ` \ !、空のクォート ('' "") も落とす
# (tokenize_quoted は改行入りのトークンを複数行に割り、空の引数を捨てるので、bash と読みがずれる)。
# クォート外で許す記号は英数字と _ . / : = @ , + % - と空白だけ。{owner} のような gh の
# プレースホルダは {英小文字} の形に限り、同じコマンドにクォート外のカンマがあれば落とす
# (bash のブレース展開は最初の } を跨いで閉じうる)。
ghp_shape_ok() {
  local s="$1" i=0 n="${#1}" ch q='' brace=0 comma=0
  [ "$n" -gt 0 ] && [ "$n" -le "$GHP_MAX_CHARS" ] || return 1
  while [ "$i" -lt "$n" ]; do
    ch="${s:$i:1}"
    if [ "$q" = "'" ]; then
      case "$ch" in
        "'") q='' ;;
        $'\n'|$'\r') return 1 ;;
      esac
    elif [ "$q" = '"' ]; then
      case "$ch" in
        '"') q='' ;;
        $'\n'|$'\r'|'$'|'`'|'\'|'!') return 1 ;;
      esac
    else
      case "$ch" in
        "'"|'"')
          if [ "${s:$((i+1)):1}" = "$ch" ]; then return 1; fi
          q="$ch"
          ;;
        [A-Za-z0-9_./:=@+%-]|' ') ;;
        ',') comma=1 ;;
        '{')
          [[ "${s:$i}" =~ ^\{[a-z_]+\} ]] || return 1
          brace=1
          ;;
        '}') ;;
        *) return 1 ;;
      esac
    fi
    i=$((i+1))
  done
  [ -z "$q" ] || return 1
  if [ "$brace" = 1 ] && [ "$comma" = 1 ]; then return 1; fi
  return 0
}

# トークンを GHP_TOKS に読む (tokenize_quoted の 1 行 1 トークン)
_ghp_tokenize() {
  local t
  GHP_TOKS=()
  while IFS= read -r t; do GHP_TOKS+=("$t"); done < <(tokenize_quoted "$1")
  return 0
}

# gh の前に付いた環境変数の代入・command / env などの前置き・パス付きの gh (/opt/homebrew/bin/gh) を
# GHP_TOKS から外し、GHP_SHIFTED=1 にする。外さないと gh として読めず、署名の無い本文が素通しになる。
# 前置きは行き先や認証を変えうる (GH_REPO / GH_HOST / GH_TOKEN) ので、外した形は allow にしない
# (呼び出し側が GHP_SHIFTED を見て ask に落とす)
_ghp_strip_prefix() {
  local inpre=0
  GHP_SHIFTED=0
  while [ "${#GHP_TOKS[@]}" -gt 1 ]; do
    case "${GHP_TOKS[0]}" in
      [A-Za-z_]*=*|command|env|exec|nohup|sudo|time) GHP_TOKS=("${GHP_TOKS[@]:1}"); GHP_SHIFTED=1; inpre=1 ;;
      # 前置きのオプション (env -u X / sudo -u me / time -p / command -p)。外さないと gh として読めず、
      # 署名の無い本文が素通しになる。値を取るものは次の語も外す。読み違えても GHP_SHIFTED=1 なので allow にはならない
      -u|-g|-C|-D|-h|-U|-r|-t|-T|-a|--chdir|--unset|--user|--group)
        [ "$inpre" = 1 ] || break
        GHP_TOKS=("${GHP_TOKS[@]:1}")
        if [ "${#GHP_TOKS[@]}" -gt 1 ]; then GHP_TOKS=("${GHP_TOKS[@]:1}"); fi
        ;;
      -*) [ "$inpre" = 1 ] || break; GHP_TOKS=("${GHP_TOKS[@]:1}") ;;
      */gh) GHP_TOKS[0]=gh; GHP_SHIFTED=1; break ;;
      *) break ;;
    esac
  done
  return 0
}

# ---- 本文 -------------------------------------------------------------------

# ファイルを読む: パスを cwd で解決して、読める通常ファイルなら標準出力に出す。無ければ 1
_ghp_resolve() {
  local p="$1" c="$2"
  [ -n "$p" ] && [ "$p" != '-' ] || return 1
  case "$p" in
    /*) ;;
    *) [ -n "$c" ] || return 1; p="$c/$p" ;;
  esac
  [ -f "$p" ] && [ -r "$p" ] || return 1
  printf '%s' "$p"
}

# 純粋判定: 標準入力の本文の、空行を除いた最後の GHP_SIG_TAIL 行に署名があれば signed、無ければ unsigned を出す。
# 署名の文字列は固定文字列として探す (awk の -v は \[ をエスケープとして読み、正規表現が変わるため)
_ghp_tail_signature() {
  LC_ALL=C awk -v n="$GHP_SIG_TAIL" -v sig="$GHP_SIGNATURE_TEXT" '
    /[^[:space:]]/ { k++; buf[k % n] = $0 }
    END {
      for (i = 0; i < n && i < k; i++) if (index(buf[(k - i) % n], sig)) { print "signed"; exit }
      print "unsigned"
    }'
}

# 本文の状態を signed / unsigned / unreadable で出す。
# $1: file (中身をファイルから読む) / text (値そのもの)、$2: パスか値、$3: cwd
_ghp_body_status() {
  local kind="$1" v="$2" c="$3" f
  if [ "$kind" = file ]; then
    f="$(_ghp_resolve "$v" "$c")" || { echo unreadable; return 0; }
    _ghp_tail_signature < "$f" || echo unsigned
    return 0
  fi
  printf '%s\n' "$v" | _ghp_tail_signature || echo unsigned
}

# 判定の集計。_ghp_acc_* で積み、_ghp_acc_finish で決める。
# 優先順: 署名なし (deny) > ask の理由 > 本文を読めない (redirect) > allow。
# 署名なしを ask より先にするのは、ask にすると署名の無い本文がダイアログの承認で出ていくため。
# 読めないものより ask を先にするのは、もともと ask の書き込みは渡し方に関係なく ask と決めたため。
_ghp_acc_reset() { GHP_ACC_UNSIGNED=''; GHP_ACC_ASK=''; GHP_ACC_UNREADABLE=''; }
_ghp_acc_ask() { [ -n "$GHP_ACC_ASK" ] || GHP_ACC_ASK="$1"; }
# $1: 状態 (signed / unsigned / unreadable)、$2: どの本文か (理由文に出す)
_ghp_acc_body() {
  case "$1" in
    unsigned) [ -n "$GHP_ACC_UNSIGNED" ] || GHP_ACC_UNSIGNED="$2" ;;
    unreadable) [ -n "$GHP_ACC_UNREADABLE" ] || GHP_ACC_UNREADABLE="$2" ;;
  esac
  return 0
}
_ghp_acc_clean() { [ -z "$GHP_ACC_UNSIGNED$GHP_ACC_ASK$GHP_ACC_UNREADABLE" ]; }
# $1: allow のときの理由文、$2: 本文を読めないときの案内
_ghp_acc_finish() {
  if [ -n "$GHP_ACC_UNSIGNED" ]; then
    _ghp_set deny "${GHP_ACC_UNSIGNED} の末尾 (空行を除いた最後の ${GHP_SIG_TAIL} 行) に Claude Code の署名が見当たりません。${GHP_SIG_HINT}"
  elif [ -n "$GHP_ACC_ASK" ]; then
    _ghp_set ask "$GHP_ACC_ASK"
  elif [ -n "$GHP_ACC_UNREADABLE" ]; then
    _ghp_set redirect "${GHP_ACC_UNREADABLE} を hook が読めず、署名を確かめられません。$2"
  else
    _ghp_set allow "$1"
  fi
}

# 同じコマンドの 1 回目なら 0 (deny で差し戻す)、2 回目以降なら 1 (ask にする)。
# 印は split gate と同じ部品 (lib/bash-safety.sh) で、別のファイルに置く。
# 印を置けないときは 1 (差し戻しを繰り返さないよう ask に倒す)。
ghp_redirect_claim() {
  local sid="$1" cmd="$2" tmp="${TMPDIR:-/tmp}"
  case "$sid" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  split_gate_claim "${tmp%/}/claude-gh-write-redirect/$sid" "$(split_gate_fingerprint "$cmd")"
}

# ---- gh api -----------------------------------------------------------------

# gh api の引数を読む。GHP_EP (エンドポイント)、GHP_METHOD、フィールド (GHP_FK / GHP_FV / GHP_FT。
# FT は F (型付き・@ でファイル参照) か f (文字列のまま))。読めない引数があれば GHP_ARG_BAD に理由。
_ghp_parse_api_args() {
  local i=2 n="${#GHP_TOKS[@]}" a v kind methods=0
  GHP_EP=''; GHP_METHOD=''; GHP_FK=(); GHP_FV=(); GHP_FT=(); GHP_ARG_BAD=''
  while [ "$i" -lt "$n" ]; do
    a="${GHP_TOKS[$i]}"; v=''; kind=''
    case "$a" in
      -X|--method) i=$((i+1)); GHP_METHOD="${GHP_TOKS[$i]:-}"; methods=$((methods+1)) ;;
      --method=*) GHP_METHOD="${a#--method=}"; methods=$((methods+1)) ;;
      -X*) GHP_METHOD="${a#-X}"; methods=$((methods+1)) ;;
      -f|--raw-field) kind=f; i=$((i+1)); v="${GHP_TOKS[$i]:-}" ;;
      -F|--field) kind=F; i=$((i+1)); v="${GHP_TOKS[$i]:-}" ;;
      --raw-field=*) kind=f; v="${a#--raw-field=}" ;;
      --field=*) kind=F; v="${a#--field=}" ;;
      -f*) kind=f; v="${a#-f}"; v="${v#=}" ;;
      -F*) kind=F; v="${a#-F}"; v="${v#=}" ;;
      -H|--header)
        i=$((i+1))
        [[ "${GHP_TOKS[$i]:-}" =~ ^[Aa]ccept: ]] || GHP_ARG_BAD='Accept 以外のヘッダを付けている'
        ;;
      -q|--jq|-t|--template|--cache) i=$((i+1)) ;;
      --jq=*|--template=*|--cache=*|--silent|-i|--include|--verbose) ;;
      -*) GHP_ARG_BAD="読めないオプション ${a} がある" ;;
      *)
        if [ -n "$GHP_EP" ]; then GHP_ARG_BAD='エンドポイントが 2 つ以上ある'; else GHP_EP="$a"; fi
        ;;
    esac
    if [ -n "$kind" ]; then
      if [[ "$v" != *=* ]]; then
        GHP_ARG_BAD="フィールド ${v} に = が無い"
      else
        GHP_FK+=("${v%%=*}"); GHP_FV+=("${v#*=}"); GHP_FT+=("$kind")
      fi
    fi
    i=$((i+1))
  done
  [ "$methods" -le 1 ] || GHP_ARG_BAD='メソッドの指定が 2 つ以上ある'
  # pflag は -X=POST を -XPOST と同じに読み、gh は小文字の post も POST として送る (読み取りの -X get で実測)。
  # 揃えないと書き込みとして読めず、署名なしの本文が deny にならない。表記が揃っていない形は allow にしない
  GHP_METHOD_ODD=0
  if [ "${GHP_METHOD:0:1}" = '=' ]; then GHP_METHOD="${GHP_METHOD#=}"; GHP_METHOD_ODD=1; fi
  v="$(printf '%s' "$GHP_METHOD" | LC_ALL=C tr '[:lower:]' '[:upper:]')"
  if [ "$v" != "$GHP_METHOD" ]; then GHP_METHOD="$v"; GHP_METHOD_ODD=1; fi
  if [ "$methods" -ge 1 ] && [ -z "$GHP_METHOD" ]; then GHP_ARG_BAD='メソッドの値が空'; fi
  if [ -z "$GHP_METHOD" ]; then
    if [ "${#GHP_FK[@]}" -gt 0 ]; then GHP_METHOD=POST; else GHP_METHOD=GET; fi
  fi
  [ -n "$GHP_EP" ] || GHP_ARG_BAD="${GHP_ARG_BAD:-エンドポイントが無い}"
  return 0
}

# i 番目のフィールドがファイル参照 (-F key=@path) なら 0
_ghp_field_is_file() { [ "${GHP_FT[$1]}" = F ] && [ "${GHP_FV[$1]:0:1}" = '@' ]; }

# i 番目のフィールドを本文として状態を積む。$2: 理由文に出す名前、$3: cwd
_ghp_field_body() {
  local idx="$1" what="$2" c="$3" v="${GHP_FV[$1]}"
  if _ghp_field_is_file "$idx"; then
    _ghp_acc_body "$(_ghp_body_status file "${v#@}" "$c")" "$what (${v#@})"
  else
    _ghp_acc_body "$(_ghp_body_status text "$v" "$c")" "$what"
  fi
}

# REST のフィールドを白名簿で検査する。
# $1: 許すキー、$2: 本文のキー、$3: 必須の本文のキー (無ければ deny)、$4: 人に関係するキー (ask)、$5: cwd
# [] を含むキー (配列) は重複を許す。本文以外のキーで @ (ファイル参照) を使うものは ask。
_ghp_api_fields() {
  local allowed="$1" bodies="$2" required="$3" people="$4" c="$5" i k seen=' '
  for ((i=0; i<${#GHP_FK[@]}; i++)); do
    k="${GHP_FK[$i]}"
    if [ "$k" = event ]; then
      _ghp_acc_ask 'event を付けたレビューの作成は、作ると同時に公開するので確認します'
    elif _ghp_in "${k%%\[*}" "$people"; then
      _ghp_acc_ask "人に直接関係する書き込み (${k}) なので確認します"
    elif ! _ghp_in "$k" "$allowed"; then
      _ghp_acc_ask "確認なしで通すと決めていないフィールド ${k} があります"
    elif [[ "$k" != *'[]'* && "$seen" == *" $k "* ]]; then
      _ghp_acc_ask "フィールド ${k} が 2 回指定されています"
      # 後ろのものが送られるので、重複した本文も署名を見る (ask で済ませると署名なしが deny にならない)
      if _ghp_in "$k" "$bodies"; then _ghp_field_body "$i" "本文 ($k)" "$c"; fi
    elif _ghp_in "$k" "$bodies"; then
      _ghp_field_body "$i" "本文 ($k)" "$c"
    elif _ghp_field_is_file "$i"; then
      _ghp_acc_ask "本文以外のフィールド ${k} をファイルから読んでいます"
    fi
    seen+="$k "
  done
  for k in $required; do
    [[ "$seen" == *" $k "* ]] || _ghp_acc_body unsigned "本文 ($k が無い)"
  done
  return 0
}

# フィールドの値 (最初の 1 つ) を出す。無ければ 1
_ghp_field_value() {
  local i
  for ((i=0; i<${#GHP_FK[@]}; i++)); do
    if [ "${GHP_FK[$i]}" = "$1" ]; then printf '%s' "${GHP_FV[$i]}"; return 0; fi
  done
  return 1
}

# 白名簿に無いエンドポイントでも、コメントを書く呼び出し (パスに comments / replies を含む。コミットや
# team discussion へのコメントなど) なら本文のフィールド (body / xxx[body]) の署名は見る。
# リリースノートなど、コメント以外の本文は方針の対象外なので見ない。
# 見る本文のフィールドがあれば 0 (署名なしなら deny、そうでなければ $2 の理由で ask を決められる)。無ければ 1
# $1: cwd、$2: ask の理由、$3: エンドポイントのパス
_ghp_api_unlisted_body() {
  local c="$1" reason="$2" i k found=1
  # パーセントエンコード (comm%65nts) は GitHub が戻しうるので、コメントの呼び出しとして扱う
  [[ "/$3/" =~ /(comments|replies)/ || "$3" == *%* ]] || return 1
  _ghp_acc_reset
  _ghp_acc_ask "$reason"
  for ((i=0; i<${#GHP_FK[@]}; i++)); do
    k="${GHP_FK[$i]}"
    if [ "$k" = body ] || [[ "$k" == *'[body]' ]]; then
      _ghp_field_body "$i" "本文 ($k)" "$c"
      found=0
    fi
  done
  return "$found"
}

# 本文に署名を求めるエンドポイントなら 0: リポの issues / pulls の下 (PR・issue・そのコメントとレビュー)、
# パスに comments / replies かパーセントエンコードを含むもの、GraphQL。先頭の / とクエリ文字列は外して見る。
# リリースなど、それ以外の本文は方針の対象外なので 1
_ghp_api_sig_path() {
  local p="${1#/}"
  p="${p%%\?*}"
  [[ "$p" != *=* ]] || return 1
  [ "$p" != graphql ] || return 0
  [[ "$p" =~ (^|/)repos/[^/]+/[^/]+/(issues|pulls)(/|$) || "/$p/" =~ /(comments|replies)/ || "$p" == *%* ]]
}

# 白名簿の判定に進めない gh api の書き込み (読めない引数・クエリ文字列) でも、本文に署名を求めるエンドポイントで
# 本文のフィールド (body / xxx[body]) に署名が無ければ deny にする。ask にすると署名の無い本文がダイアログの
# 承認で出ていき、base の pr-comment-signature.sh (deny しか返さない) では素通しになるため。
# 読めない引数があると GHP_EP がずれうるので、オプションでない語をすべてエンドポイントの候補として見る。
# 返すのは deny か、何も決めない (GHP_DECISION を変えない) かだけなので、通す側には動かない
_ghp_api_deny_unsigned_body() {
  local c="$1" i k t hit=1
  case "$GHP_METHOD" in POST|PATCH|PUT|DELETE) ;; *) return 0 ;; esac
  for ((i=2; i<${#GHP_TOKS[@]}; i++)); do
    t="${GHP_TOKS[$i]}"
    case "$t" in -*) continue ;; esac
    if _ghp_api_sig_path "$t"; then hit=0; break; fi
  done
  [ "$hit" = 0 ] || return 0
  _ghp_acc_reset
  for ((i=0; i<${#GHP_FK[@]}; i++)); do
    k="${GHP_FK[$i]}"
    if [ "$k" = body ] || [[ "$k" == *'[body]' ]]; then _ghp_field_body "$i" "本文 ($k)" "$c"; fi
  done
  if [ -n "$GHP_ACC_UNSIGNED" ]; then _ghp_acc_finish '' "$GHP_REDIRECT_API"; fi
  return 0
}

# GET などの書き込みでないメソッドは none
# (書き込みとして分類する対象ではない。呼び出し側の読み取りの判定と、その理由文に任せる)。
# リポの下でないエンドポイント (user/... や URL) は、本文を送るときだけ署名を見る
_ghp_api_rest() {
  local c="$1" m="$GHP_METHOD" p r mr allow_msg owner repo cid
  case "$m" in
    POST|PATCH|PUT|DELETE) ;;
    *) return 0 ;;
  esac
  p="${GHP_EP#/}"
  if [[ "$p" == *'?'* ]]; then
    _ghp_api_deny_unsigned_body "$c"
    [ "$GHP_DECISION" = deny ] || _ghp_set ask 'エンドポイントにクエリ文字列があります'
    return 0
  fi
  if [[ "$p" =~ ^repos/([A-Za-z0-9_.-]+|\{owner\})/([A-Za-z0-9_.-]+|\{repo\})/(.+)$ ]]; then
    owner="${BASH_REMATCH[1]}"; repo="${BASH_REMATCH[2]}"; r="${BASH_REMATCH[3]}"
  else
    if _ghp_api_unlisted_body "$c" "リポの下でないエンドポイントへの書き込みです: $m $p" "$p"; then
      _ghp_acc_finish '' "$GHP_REDIRECT_API"
    else
      # URL で書いたリポのエンドポイント (https://api.github.com/repos/o/r/issues) でも、PR・issue の本文の署名は見る
      _ghp_api_deny_unsigned_body "$c"
    fi
    return 0
  fi
  mr="$m $r"
  allow_msg="署名付きの書き込みと判定: $mr"
  _ghp_acc_reset
  if [[ "$mr" =~ ^POST\ issues/[0-9]+/comments$ ]] \
     || [[ "$mr" =~ ^PATCH\ (issues|pulls)/comments/[0-9]+$ ]] \
     || [[ "$mr" =~ ^PUT\ pulls/[0-9]+/reviews/[0-9]+$ ]]; then
    _ghp_api_fields 'body' 'body' 'body' '' "$c"
  elif [[ "$mr" =~ ^DELETE\ (issues|pulls)/comments/[0-9]+$ ]] \
       || [[ "$mr" =~ ^DELETE\ pulls/[0-9]+/reviews/[0-9]+$ ]] \
       || [[ "$mr" =~ ^DELETE\ issues/[0-9]+/labels(/[^/]+)?$ ]]; then
    _ghp_api_fields '' '' '' '' "$c"; allow_msg="本文の無い削除と判定: $mr"
  elif [[ "$mr" =~ ^POST\ pulls/[0-9]+/comments/([0-9]+)/replies$ ]]; then
    cid="${BASH_REMATCH[1]}"
    _ghp_api_fields 'body' 'body' 'body' '' "$c"
    _ghp_acc_reply_target rest "$cid" "$owner" "$repo" "$c"
    allow_msg="Copilot のコメントへの署名付きの返信と判定: $mr"
  elif [[ "$mr" =~ ^POST\ pulls/[0-9]+/comments$ ]]; then
    # 公開する前に確認する書き込みでも、署名の無い本文は deny (_ghp_acc_finish は署名なしを ask より先に見る)
    _ghp_acc_ask '下書きのレビューを経ずにインラインコメントを公開する書き込みなので確認します (確認なしで出すなら、下書きのレビューに入れてください)'
    _ghp_api_fields 'body' 'body' 'body' '' "$c"
  elif [[ "$mr" =~ ^POST\ pulls/[0-9]+/reviews$ ]]; then
    _ghp_api_fields 'body commit_id comments[][path] comments[][body] comments[][line] comments[][side] comments[][start_line] comments[][start_side] comments[][position]' \
      'body comments[][body]' '' '' "$c"
    allow_msg="下書きのレビューの作成と判定: $mr"
  elif [[ "$mr" =~ ^POST\ pulls/[0-9]+/reviews/[0-9]+/events$ ]]; then
    _ghp_acc_ask 'レビューの公開 (submit) なので確認します'
    _ghp_api_fields 'body event' 'body' '' '' "$c"
  elif [[ "$mr" =~ ^POST\ issues$ ]]; then
    _ghp_api_fields 'title body labels[] milestone type' 'body' 'body' 'assignees assignee' "$c"
  elif [[ "$mr" =~ ^PATCH\ issues/[0-9]+$ ]]; then
    _ghp_api_fields 'title body state state_reason labels[] milestone type' 'body' '' 'assignees assignee' "$c"
  elif [[ "$mr" =~ ^PATCH\ pulls/[0-9]+$ ]]; then
    _ghp_api_fields 'title body state base maintainer_can_modify' 'body' '' '' "$c"
  elif [[ "$mr" =~ ^POST\ pulls$ ]]; then
    _ghp_api_fields 'title head base body draft maintainer_can_modify head_repo' 'body' 'body' '' "$c"
    [ "$(_ghp_field_value draft || true)" = true ] || _ghp_acc_ask '下書きでない PR の作成なので確認します (-F draft=true が無い)'
    allow_msg="下書きの PR の作成と判定: $mr"
  elif [[ "$mr" =~ ^(POST|PUT)\ issues/[0-9]+/labels$ ]]; then
    _ghp_api_fields 'labels[]' '' '' '' "$c"; allow_msg="ラベルの変更と判定: $mr"
  elif [[ "$mr" =~ ^POST\ pulls/[0-9]+/copilot-code-review$ ]]; then
    _ghp_api_fields 'review_effort' '' '' '' "$c"; allow_msg="Copilot へのレビュー依頼と判定: $mr"
  elif [[ "$mr" =~ ^(POST|DELETE)\ (issues/[0-9]+/assignees|pulls/[0-9]+/requested_reviewers)$ ]]; then
    _ghp_set ask '人に直接関係する書き込み (担当者・レビュー依頼) なので確認します'; return 0
  else
    allow_msg="確認なしで通すと決めていない書き込みです: $mr"
    if _ghp_api_unlisted_body "$c" "$allow_msg" "$r"; then
      _ghp_acc_finish '' "$GHP_REDIRECT_API"
    else
      _ghp_api_deny_unsigned_body "$c"
      [ "$GHP_DECISION" = deny ] || _ghp_set ask "$allow_msg"
    fi
    return 0
  fi
  _ghp_acc_finish "$allow_msg" "$GHP_REDIRECT_API"
}

# ---- GraphQL ----------------------------------------------------------------

# GraphQL の文書を読む。成功すると GHP_GQL_OP (mutation の名前。参照クエリなら空) と、
# 引数の中のキーと値 (GHP_GQL_K / GHP_GQL_V。値は最初のトークン) を置く。ID の文字列リテラルは
# GHP_GQL_LIT に入れ、値には lit:<番号> と書く。読めない形なら GHP_GQL_ERR に理由を置く。
# 本文の文字列リテラルは受け付けない (本文は変数で渡す)。文字列の中を読み違えると、中に書いた
# 字句をキーと誤読するため、受け付けるリテラルを ID の文字だけに絞って字句の解析を単純にしている。
_ghp_gql_parse() {
  local doc="$1" t i n depth found=0
  local -a toks=()
  GHP_GQL_OP=''; GHP_GQL_K=(); GHP_GQL_V=(); GHP_GQL_LIT=(); GHP_GQL_ERR=''
  doc="$(printf '%s\n' "$doc" | sed -E 's/#.*$//')"
  while IFS= read -r t; do
    case "$t" in
      '"""'*) GHP_GQL_ERR='ブロック文字列がある'; return 0 ;;
      '"'*)
        if [[ "$t" =~ ^\"[A-Za-z0-9_=-]*\"$ ]]; then
          GHP_GQL_LIT+=("${t:1:${#t}-2}"); toks+=("lit:$(( ${#GHP_GQL_LIT[@]} - 1 ))")
        else
          GHP_GQL_ERR='本文などの文字列リテラルがある (本文は変数で渡す)'; return 0
        fi
        ;;
      *) toks+=("$t") ;;
    esac
  done < <(printf '%s' "$doc" | grep -oE '"""|"[^"\\]*"|\$?[_A-Za-z][_A-Za-z0-9]*|-?[0-9]+(\.[0-9]+)?|\.\.\.|[][{}():,!=@]|[^[:space:]]' || true)
  n="${#toks[@]}"
  if [ "$n" = 0 ]; then GHP_GQL_ERR='文書が空'; return 0; fi
  for ((i=0; i<n; i++)); do
    t="${toks[$i]}"
    case "$t" in
      '$'?*|lit:*|[_A-Za-z]*|-[0-9]*|[0-9]*|'...'|'{'|'}'|'('|')'|'['|']'|':'|','|'!'|'='|'@') ;;
      *) GHP_GQL_ERR="読めない字句 ${t} がある"; return 0 ;;
    esac
    if [ "$t" = mutation ]; then found=1; fi
  done
  # mutation の語が無ければ参照 (GraphQL の書き込みは mutation の操作に限られる)
  [ "$found" = 1 ] || return 0
  if [ "${toks[0]}" != mutation ]; then GHP_GQL_ERR='mutation が文書の先頭にない'; return 0; fi
  i=1
  if [[ "${toks[$i]:-}" =~ ^[_A-Za-z] ]]; then i=$((i+1)); fi
  if [ "${toks[$i]:-}" = '(' ]; then
    depth=0
    while [ "$i" -lt "$n" ]; do
      case "${toks[$i]}" in '(') depth=$((depth+1)) ;; ')') depth=$((depth-1)) ;; esac
      i=$((i+1))
      [ "$depth" != 0 ] || break
    done
  fi
  if [ "${toks[$i]:-}" != '{' ]; then GHP_GQL_ERR='mutation の本体が読めない'; return 0; fi
  i=$((i+1))
  if [ "${toks[$((i+1))]:-}" = ':' ]; then i=$((i+2)); fi
  if ! [[ "${toks[$i]:-}" =~ ^[_A-Za-z][_A-Za-z0-9]*$ ]]; then GHP_GQL_ERR='mutation の名前が読めない'; return 0; fi
  GHP_GQL_OP="${toks[$i]}"; i=$((i+1))
  if [ "${toks[$i]:-}" = '(' ]; then
    depth=0
    while [ "$i" -lt "$n" ]; do
      t="${toks[$i]}"
      case "$t" in
        '('|'{'|'[') depth=$((depth+1)) ;;
        ')'|'}'|']') depth=$((depth-1)) ;;
        '@'|'...') GHP_GQL_ERR='引数にディレクティブ・展開がある'; return 0 ;;
        *)
          if [ "${toks[$((i+1))]:-}" = ':' ] && [[ "$t" =~ ^[_A-Za-z][_A-Za-z0-9]*$ ]]; then
            GHP_GQL_K+=("$t"); GHP_GQL_V+=("${toks[$((i+2))]:-}")
            i=$((i+1))
          fi
          ;;
      esac
      i=$((i+1))
      [ "$depth" != 0 ] || break
    done
  fi
  if [ "${toks[$i]:-}" = '{' ]; then
    depth=0
    while [ "$i" -lt "$n" ]; do
      case "${toks[$i]}" in '{') depth=$((depth+1)) ;; '}') depth=$((depth-1)) ;; esac
      i=$((i+1))
      [ "$depth" != 0 ] || break
    done
  fi
  if [ "${toks[$i]:-}" != '}' ]; then GHP_GQL_ERR='mutation の後ろに読めない字句がある'; return 0; fi
  [ $((i+1)) -eq "$n" ] || GHP_GQL_ERR='操作が 2 つ以上ある'
  return 0
}

# GraphQL の値トークンから実際の値を GHP_GQL_VAL に置き、種別 (file / text) を GHP_GQL_VAL_KIND に、
# 変数ならその名前を GHP_GQL_VAL_VAR に置く。$var はフィールドから、lit:<番号> は文書から取る。
# 変数が渡されていない・変数でもリテラルでもなければ 1
_ghp_gql_value() {
  local tok="$1" i
  GHP_GQL_VAL_KIND=text; GHP_GQL_VAL=''; GHP_GQL_VAL_VAR=''
  case "$tok" in
    lit:*) GHP_GQL_VAL="${GHP_GQL_LIT[${tok#lit:}]}"; return 0 ;;
    '$'?*)
      GHP_GQL_VAL_VAR="${tok#\$}"
      for ((i=0; i<${#GHP_FK[@]}; i++)); do
        if [ "${GHP_FK[$i]}" = "$GHP_GQL_VAL_VAR" ]; then
          GHP_GQL_VAL="${GHP_FV[$i]}"
          if _ghp_field_is_file "$i"; then GHP_GQL_VAL_KIND=file; GHP_GQL_VAL="${GHP_GQL_VAL#@}"; fi
          return 0
        fi
      done
      ;;
  esac
  return 1
}

# 宛先のレビューが下書き (自分が書いた PENDING) かを GitHub に問い合わせる。
# 0: 下書き、1: 下書きでない、2: 問い合わせに失敗。
# self-test は GHP_REVIEW_STATE_STUB で差し替える。GHP_NO_REMOTE=1 なら問い合わせずに 2 を返す
_ghp_review_pending() {
  local id="$1" out
  [[ "$id" =~ ^[A-Za-z0-9_=-]+$ ]] || return 2
  if [ -n "${GHP_REVIEW_STATE_STUB+x}" ]; then
    out="$GHP_REVIEW_STATE_STUB"
  elif [ "${GHP_NO_REMOTE:-0}" = 1 ]; then
    return 2
  else
    out="$(perl -e 'alarm shift; exec @ARGV' 10 gh api graphql \
      -f query='query($id:ID!){node(id:$id){... on PullRequestReview{state viewerDidAuthor}}}' \
      -f id="$id" --jq '"\(.data.node.state) \(.data.node.viewerDidAuthor)"' 2>/dev/null)" || return 2
  fi
  [ "$out" != 'PENDING true' ] || return 0
  case "$out" in
    'PENDING '*|'COMMENTED '*|'APPROVED '*|'CHANGES_REQUESTED '*|'DISMISSED '*) return 1 ;;
  esac
  return 2
}

# Copilot のコードレビューのコメントの書き手を「型 ID」で書いたもの。ログイン名は REST が Copilot、
# GraphQL が copilot-pull-request-reviewer と API で違うが、REST の user.id と GraphQL の Bot の databaseId は同じ値になる
GHP_COPILOT_REVIEWER='Bot 175728472'

# 純粋判定: 返信先の問い合わせの結果から、0: Copilot、1: Copilot でない、2: 読めない。
# 結果は「型 ID」(Bot 175728472 / User 1)。REST で宛先が先頭のコメントでなければ reply
_ghp_reply_author_kind() {
  case "$1" in
    "$GHP_COPILOT_REVIEWER") return 0 ;;
    reply|[A-Z]*' '*) return 1 ;;
  esac
  return 2
}

# 返信先が Copilot のコメントかを GitHub に問い合わせる (10 秒で打ち切り)。0: Copilot、1: Copilot でない、2: 問い合わせに失敗。
# $1: rest (REST のコメント ID。先頭のコメントであることも確かめる) か thread (GraphQL のスレッドの node ID。先頭のコメントの書き手を見る)
# $2: ID、$3 / $4: owner / repo (rest だけ)、$5: cwd ($3 / $4 が {owner} / {repo} なら、gh がそこの git リモートから埋める)
# self-test は GHP_REPLY_AUTHOR_STUB で問い合わせの結果を差し替える。GHP_NO_REMOTE=1 なら問い合わせずに 2 を返す
_ghp_reply_to_copilot() {
  local kind="$1" id="$2" owner="${3:-}" repo="${4:-}" c="${5:-}" dir=. out
  case "$kind" in
    rest)
      [[ "$id" =~ ^[0-9]+$ ]] || return 2
      [[ "$owner" =~ ^([A-Za-z0-9_.-]+|\{owner\})$ && "$repo" =~ ^([A-Za-z0-9_.-]+|\{repo\})$ ]] || return 2
      if [[ "$owner$repo" == *'{'* ]]; then dir="$c"; fi
      [ -n "$dir" ] && [ -d "$dir" ] || return 2
      ;;
    thread) [[ "$id" =~ ^[A-Za-z0-9_=-]+$ ]] || return 2 ;;
    *) return 2 ;;
  esac
  if [ -n "${GHP_REPLY_AUTHOR_STUB+x}" ]; then
    out="$GHP_REPLY_AUTHOR_STUB"
  elif [ "${GHP_NO_REMOTE:-0}" = 1 ]; then
    return 2
  elif [ "$kind" = rest ]; then
    out="$(cd "$dir" && perl -e 'alarm shift; exec @ARGV' 10 gh api "repos/$owner/$repo/pulls/comments/$id" \
      --jq 'if .in_reply_to_id == null then "\(.user.type) \(.user.id)" else "reply" end' 2>/dev/null)" || return 2
  else
    out="$(perl -e 'alarm shift; exec @ARGV' 10 gh api graphql \
      -f query='query($id:ID!){node(id:$id){... on PullRequestReviewThread{comments(first:1){nodes{author{__typename ... on Bot{databaseId}}}}}}}' \
      -f id="$id" --jq '.data.node.comments.nodes[0].author | "\(.__typename) \(.databaseId)"' 2>/dev/null)" || return 2
  fi
  _ghp_reply_author_kind "$out"
}

# 下書きを経ずに公開する返信の宛先を確かめ、Copilot のコメントへの返信でなければ ask を積む。
# 署名なし・ask・読めない本文が既に積まれていれば、どのみち allow にならないので問い合わせない。
# 引数は _ghp_reply_to_copilot と同じ
_ghp_acc_reply_target() {
  local rc=0
  _ghp_acc_clean || return 0
  _ghp_reply_to_copilot "$@" || rc=$?
  case "$rc" in
    0) ;;
    1) _ghp_acc_ask '返信先が Copilot のコメントではなく、下書きのレビューを経ずに返信を公開する書き込みなので確認します (確認なしで出すなら、下書きのレビューに入れてください)' ;;
    *) _ghp_acc_ask '返信先が Copilot のコメントかどうかを GitHub に問い合わせられなかったので確認します' ;;
  esac
  return 0
}

# mutation ごとの白名簿。GHP_R_ALLOWED (許すキー) / GHP_R_REQ_BODY (本文が必須) / GHP_R_PEOPLE
# (人に関係するキー) / GHP_R_KIND (pending: 下書きの宛先を確かめる、create_pr: draft を見る) を置く。
# 知らない名前なら 1
_ghp_gql_rule() {
  local pos='path line side startLine startSide subjectType position'
  GHP_R_ALLOWED=''; GHP_R_REQ_BODY=0; GHP_R_PEOPLE=''; GHP_R_KIND=''
  case "$1" in
    addPullRequestReview) GHP_R_ALLOWED="pullRequestId commitOID body threads comments $pos" ;;
    addPullRequestReviewThread) GHP_R_ALLOWED="pullRequestReviewId pullRequestId body $pos"; GHP_R_REQ_BODY=1; GHP_R_KIND=pending ;;
    addPullRequestReviewThreadReply) GHP_R_ALLOWED='pullRequestReviewId pullRequestReviewThreadId body'; GHP_R_REQ_BODY=1; GHP_R_KIND=pending ;;
    updatePullRequestReviewComment) GHP_R_ALLOWED='pullRequestReviewCommentId body'; GHP_R_REQ_BODY=1 ;;
    updateIssueComment) GHP_R_ALLOWED='id body'; GHP_R_REQ_BODY=1 ;;
    addComment) GHP_R_ALLOWED='subjectId body'; GHP_R_REQ_BODY=1 ;;
    updatePullRequestReview) GHP_R_ALLOWED='pullRequestReviewId body'; GHP_R_REQ_BODY=1 ;;
    deletePullRequestReviewComment|deleteIssueComment) GHP_R_ALLOWED='id' ;;
    deletePullRequestReview) GHP_R_ALLOWED='pullRequestReviewId' ;;
    addCloseIssueReferences|removeCloseIssueReferences) GHP_R_ALLOWED='pullRequestId issueIds issueId closingIssueReferenceIds' ;;
    resolveReviewThread|unresolveReviewThread) GHP_R_ALLOWED='threadId' ;;
    convertPullRequestToDraft|closePullRequest|reopenPullRequest) GHP_R_ALLOWED='pullRequestId' ;;
    closeIssue) GHP_R_ALLOWED='issueId stateReason duplicateIssueId' ;;
    reopenIssue) GHP_R_ALLOWED='issueId' ;;
    addLabelsToLabelable|removeLabelsFromLabelable) GHP_R_ALLOWED='labelableId labelIds' ;;
    addSubIssue) GHP_R_ALLOWED='issueId subIssueId subIssueUrl replaceParent' ;;
    removeSubIssue) GHP_R_ALLOWED='issueId subIssueId' ;;
    reprioritizeSubIssue) GHP_R_ALLOWED='issueId subIssueId afterId beforeId' ;;
    updatePullRequest) GHP_R_ALLOWED='pullRequestId body title baseRefName state maintainerCanModify labelIds milestoneId projectIds'; GHP_R_PEOPLE='assigneeIds' ;;
    updateIssue) GHP_R_ALLOWED='id body title state labelIds milestoneId projectIds issueTypeId'; GHP_R_PEOPLE='assigneeIds' ;;
    createIssue) GHP_R_ALLOWED='repositoryId title body labelIds milestoneId projectIds issueTypeId parentIssueId'; GHP_R_REQ_BODY=1; GHP_R_PEOPLE='assigneeIds' ;;
    createPullRequest) GHP_R_ALLOWED='repositoryId baseRefName headRefName headRepositoryId title body draft maintainerCanModify'; GHP_R_REQ_BODY=1; GHP_R_KIND=create_pr ;;
    *) return 1 ;;
  esac
  return 0
}

# 本文に使っていない変数をファイルから読んでいたら ask (ローカルのファイルの中身が GitHub へ出るため)
# $1: 本文に使った変数名 (空白区切り)
_ghp_gql_file_vars_check() {
  local i
  for ((i=0; i<${#GHP_FK[@]}; i++)); do
    [ "${GHP_FK[$i]}" != query ] || continue
    if _ghp_field_is_file "$i" && ! _ghp_in "${GHP_FK[$i]}" "$1"; then
      _ghp_acc_ask "本文以外の変数 ${GHP_FK[$i]} をファイルから読んでいます"
    fi
  done
  return 0
}

_ghp_api_graphql() {
  local c="$1" i j k v qv='' qkind=text f doc has_body=0 input_var=0 rid='' has_rid=0 tid='' draft='' qcount=0 seen=' ' body_vars=' ' dups=' '
  # フィールドは query と変数だけ。変数は素の名前に限る (gh の key[]=v / key[sub]=v で作る配列・
  # オブジェクトの変数は、中に本文を入れられても hook が読まないため)
  for ((i=0; i<${#GHP_FK[@]}; i++)); do
    k="${GHP_FK[$i]}"
    case "$k" in
      query)
        qcount=$((qcount+1)); qv="${GHP_FV[$i]}"; qkind=text
        if _ghp_field_is_file "$i"; then qkind=file; qv="${qv#@}"; fi
        continue
        ;;
      operationName) _ghp_set ask 'operationName を付けた GraphQL は確認します'; return 0 ;;
    esac
    if ! [[ "$k" =~ ^[_A-Za-z][_A-Za-z0-9]*$ ]]; then
      _ghp_set ask "GraphQL の変数 ${k} が配列・オブジェクトの形で、中身を読めません"; return 0
    fi
    # 重複した変数は、本文に使われていれば全部の署名を見る (後で ask にする)
    if [[ "$seen" == *" $k "* ]]; then dups+="$k "; fi
    seen+="$k "
  done
  if [ "$qcount" != 1 ]; then _ghp_set ask 'GraphQL のクエリが無いか、2 つ以上あります'; return 0; fi
  if [ "$qkind" = file ]; then
    if ! f="$(_ghp_resolve "$qv" "$c")"; then
      _ghp_set redirect "GraphQL のクエリのファイル ${qv} を hook が読めません。${GHP_REDIRECT_API}"; return 0
    fi
    doc="$(cat "$f")"
  else
    doc="$qv"
  fi
  _ghp_gql_parse "$doc"
  if [ -n "$GHP_GQL_ERR" ]; then
    if [[ "$doc" == *mutation* && "$doc" == *body* && "$doc" != *event* ]]; then
      _ghp_set redirect "GraphQL の文書を hook が読めません (${GHP_GQL_ERR})。本文は文書に書かず変数 (\$body など) にして、${GHP_REDIRECT_API}"
    else
      _ghp_set ask "GraphQL の文書を hook が読み切れません (${GHP_GQL_ERR})"
    fi
    return 0
  fi
  _ghp_acc_reset
  [ "$dups" = ' ' ] || _ghp_acc_ask "変数が 2 回指定されています:${dups}"
  if [ -z "$GHP_GQL_OP" ]; then
    _ghp_gql_file_vars_check "$body_vars"
    _ghp_acc_finish 'GraphQL の参照クエリ (mutation なし) と判定' "$GHP_REDIRECT_API"
    return 0
  fi
  # 白名簿に無い mutation も ask にする前に本文の署名は見る (公開する前に確認する書き込みでも、署名なしは deny)
  if ! _ghp_gql_rule "$GHP_GQL_OP"; then
    _ghp_acc_ask "確認なしで通すと決めていない GraphQL の mutation です: ${GHP_GQL_OP}"
    GHP_R_ALLOWED=body
  fi
  for ((i=0; i<${#GHP_GQL_K[@]}; i++)); do
    k="${GHP_GQL_K[$i]}"; v="${GHP_GQL_V[$i]}"
    case "$k" in
      input)
        if [ "$v" != '{' ]; then
          input_var=1
          _ghp_acc_ask 'input を変数で渡しているので中身を読めません'
        fi
        continue
        ;;
      clientMutationId) continue ;;
      event) _ghp_acc_ask 'event を付けたレビューは、作ると同時に公開するので確認します'; continue ;;
    esac
    if _ghp_in "$k" "$GHP_R_PEOPLE"; then
      _ghp_acc_ask "人に直接関係する書き込み (${k}) なので確認します"; continue
    fi
    if ! _ghp_in "$k" "$GHP_R_ALLOWED"; then
      _ghp_acc_ask "確認なしで通すと決めていないキー ${k} があります"; continue
    fi
    case "$k" in
      body)
        has_body=1
        if _ghp_gql_value "$v"; then
          [ -z "$GHP_GQL_VAL_VAR" ] || body_vars+="$GHP_GQL_VAL_VAR "
          if [ "$GHP_GQL_VAL_KIND" = file ]; then
            _ghp_acc_body "$(_ghp_body_status file "$GHP_GQL_VAL" "$c")" "本文 (${GHP_GQL_VAL})"
          else
            _ghp_acc_body "$(_ghp_body_status text "$GHP_GQL_VAL" "$c")" '本文'
          fi
          if [ -n "$GHP_GQL_VAL_VAR" ] && [[ "$dups" == *" $GHP_GQL_VAL_VAR "* ]]; then
            for ((j=0; j<${#GHP_FK[@]}; j++)); do
              [ "${GHP_FK[$j]}" = "$GHP_GQL_VAL_VAR" ] || continue
              if _ghp_field_is_file "$j"; then
                _ghp_acc_body "$(_ghp_body_status file "${GHP_FV[$j]#@}" "$c")" "本文 (${GHP_FV[$j]#@})"
              else
                _ghp_acc_body "$(_ghp_body_status text "${GHP_FV[$j]}" "$c")" '本文'
              fi
            done
          fi
        else
          _ghp_acc_ask '本文の値を読めません (変数が渡されていないか、変数でもリテラルでもない)'
        fi
        ;;
      pullRequestReviewId)
        has_rid=1
        if _ghp_gql_value "$v" && [ "$GHP_GQL_VAL_KIND" = text ]; then rid="$GHP_GQL_VAL"; fi
        ;;
      pullRequestReviewThreadId)
        if _ghp_gql_value "$v" && [ "$GHP_GQL_VAL_KIND" = text ]; then tid="$GHP_GQL_VAL"; fi
        ;;
      draft) draft="$v" ;;
    esac
  done
  _ghp_gql_file_vars_check "$body_vars"
  if [ "$GHP_R_REQ_BODY" = 1 ] && [ "$has_body" = 0 ] && [ "$input_var" = 0 ]; then
    _ghp_acc_body unsigned '本文 (body が無い)'
  fi
  if [ "$GHP_R_KIND" = create_pr ] && [ "$draft" != true ]; then
    _ghp_acc_ask '下書きでない PR の作成なので確認します (draft: true が無い)'
  fi
  if [ "$GHP_R_KIND" = pending ] && _ghp_acc_clean; then
    if [ "$GHP_GQL_OP" = addPullRequestReviewThreadReply ] && [ "$has_rid" = 0 ]; then
      # 下書きを経ずに公開する返信。スレッドの先頭が Copilot のコメントなら確認なしで通す
      if [ -n "$tid" ]; then
        _ghp_acc_reply_target thread "$tid"
      else
        _ghp_acc_ask 'スレッド (pullRequestReviewThreadId) を読めないので、返信先が Copilot のコメントか確かめられません'
      fi
    elif [ -z "$rid" ]; then
      _ghp_acc_ask '宛先のレビュー (pullRequestReviewId) が無いので、下書きに入るか確かめられません'
    else
      local rc=0
      _ghp_review_pending "$rid" || rc=$?
      case "$rc" in
        0) ;;
        1) _ghp_acc_ask '宛先のレビューが下書き (自分の PENDING) ではないので確認します' ;;
        *) _ghp_acc_ask '宛先のレビューが下書きかどうかを GitHub に問い合わせられませんでした' ;;
      esac
    fi
  fi
  _ghp_acc_finish "署名付きの書き込みと判定: GraphQL ${GHP_GQL_OP}" "$GHP_REDIRECT_API"
}

# gh api の書き込みを判定する。$1: コマンド全体、$2: cwd
# 引数を読み切れない形 (知らないオプション・--input・--hostname・Accept 以外のヘッダ・メソッドの重複) と、
# GraphQL に POST 以外のメソッドを指定した形は none にする。呼び出し側が自分の理由文で ask にする。
# ただし引数を読み切れない書き込みでも、本文に署名を求めるエンドポイントで署名が無ければ deny (_ghp_api_deny_unsigned_body)
ghp_api_decide() {
  local cmd="$1" c="$2"
  GHP_DECISION=none; GHP_REASON=''
  if ! ghp_shape_ok "$cmd"; then
    _ghp_api_unreadable "$cmd"; return 0
  fi
  _ghp_tokenize "$cmd"
  _ghp_strip_prefix
  [ "${GHP_TOKS[0]:-}" = gh ] && [ "${GHP_TOKS[1]:-}" = api ] || return 0
  _ghp_parse_api_args
  if [ -n "$GHP_ARG_BAD" ]; then
    _ghp_api_deny_unsigned_body "$c"; return 0
  fi
  if [ "$GHP_EP" = graphql ]; then
    [ "$GHP_METHOD" = POST ] || return 0
    _ghp_api_graphql "$c"
  else
    _ghp_api_rest "$c"
  fi
  if [ "$GHP_SHIFTED" = 1 ] && [ "$GHP_DECISION" = allow ]; then
    _ghp_set ask 'gh の前に環境変数・前置き・パスが付いているので確認します (行き先や認証が変わりうる)'
  fi
  if [ "$GHP_METHOD_ODD" = 1 ] && [ "$GHP_DECISION" = allow ]; then
    _ghp_set ask 'メソッドの書き方 (小文字・-X=) が揃っていないので確認します'
  fi
  return 0
}

# 形が読めない gh api のコマンド: 本文を送っていそうで、もともと ask の書き込みにも見えなければ
# redirect (ファイルで渡して出し直させる)。それ以外は none (呼び出し側の従来の ask)。
# GraphQL の本文 (body:) は mutation があるときだけ見る (読み取りの --jq '{body: .body}' を差し戻さないため)
# クォート・バックスラッシュを消し、gh の大小文字を問わずに見る (_ghp_cli_unreadable と同じ。bash は "gh" や GH も gh として実行する)
_ghp_api_unreadable() {
  local s
  s="$(printf '%s' "$1" | LC_ALL=C tr -d "\"'\\\\\`")"
  [[ "$s" =~ [Gg][Hh][[:space:]]+api ]] || return 0
  if [[ "$s" =~ body[^[:space:]]*= ]]; then
    :
  elif [[ "$s" =~ mutation ]] && [[ "$s" =~ body[[:space:]]*: ]]; then
    :
  else
    return 0
  fi
  # event はフィールド (event=)・GraphQL の引数 (event:)・パス (/events) の形だけを見る。
  # 語として見ると、本文の prevent や event handler でもともと ask の書き込みと読み、差し戻さなくなる
  if [[ "$s" =~ (event[[:space:]]*[=:]|/events|submitPullRequestReview|requestReviews|requested_reviewers|assignee|markPullRequestReadyForReview|--input|--hostname) ]]; then
    return 0
  fi
  _ghp_set redirect "本文を渡す gh api の書き込みが、hook が読める形になっていません。${GHP_REDIRECT_API}"
}

# ---- gh pr / gh issue ---------------------------------------------------------

# 値の並び (カンマ区切り) がすべて @copilot なら 0
_ghp_only_copilot() {
  local IFS=, x rc=0 had_noglob=0
  [ -n "$1" ] || return 1
  # クォートの中の * ? [ を、hook のカレントディレクトリのファイル名に展開しない
  case $- in *f*) had_noglob=1 ;; esac
  set -f
  for x in $1; do [ "$x" = '@copilot' ] || { rc=1; break; }; done
  [ "$had_noglob" = 1 ] || set +f
  return "$rc"
}

# フラグの種類を「種類:v (値を取る) / b (取らない)」で出す。知らないフラグなら何も出さない
#   ok: 確認なしで通す、body / bodyfile / comment: 本文、people: 人 (@copilot だけなら通す)、
#   ask: 確認する、fill: hook が読めない本文で埋める、draft / undo / dellast: 個別に見る
_ghp_cli_flag() {
  local gs="$1" f="$2"
  case "$f" in -R|--repo) echo ok:v; return 0 ;; esac
  case "$gs" in
    'pr create'|'pr new')
      case "$f" in
        -t|--title|-B|--base|-H|--head|-l|--label|-m|--milestone|-p|--project) echo ok:v ;;
        --dry-run|--no-maintainer-edit) echo ok:b ;;
        -b|--body) echo body:v ;;
        -F|--body-file) echo bodyfile:v ;;
        -a|--assignee|-r|--reviewer) echo people:v ;;
        -d|--draft) echo draft:b ;;
        -T|--template) echo fill:v ;;
        -f|--fill|--fill-first|--fill-verbose) echo fill:b ;;
        --attach|--recover) echo ask:v ;;
        -e|--editor|-w|--web) echo ask:b ;;
      esac
      ;;
    'issue create'|'issue new')
      case "$f" in
        -t|--title|-l|--label|-m|--milestone|-p|--project|--type|--parent|--blocked-by|--blocking) echo ok:v ;;
        -b|--body) echo body:v ;;
        -F|--body-file) echo bodyfile:v ;;
        -a|--assignee) echo people:v ;;
        -T|--template) echo fill:v ;;
        --attach|--recover) echo ask:v ;;
        -e|--editor|-w|--web) echo ask:b ;;
      esac
      ;;
    'pr edit'|'issue edit')
      case "$f" in
        -t|--title|-B|--base|-m|--milestone|--add-label|--remove-label|--add-project|--remove-project|\
        --type|--parent|--add-blocked-by|--add-blocking|--remove-blocked-by|--remove-blocking|\
        --add-sub-issue|--remove-sub-issue) echo ok:v ;;
        --remove-milestone|--remove-parent|--remove-type) echo ok:b ;;
        -b|--body) echo body:v ;;
        -F|--body-file) echo bodyfile:v ;;
        --add-assignee|--remove-assignee|--add-reviewer|--remove-reviewer) echo people:v ;;
        --attach) echo ask:v ;;
      esac
      ;;
    'pr comment'|'issue comment')
      case "$f" in
        --edit-last|--create-if-none|--yes) echo ok:b ;;
        --delete-last) echo dellast:b ;;
        -b|--body) echo body:v ;;
        -F|--body-file) echo bodyfile:v ;;
        --attach) echo ask:v ;;
        -e|--editor|-w|--web) echo ask:b ;;
      esac
      ;;
    'pr review')
      case "$f" in
        -b|--body) echo body:v ;;
        -F|--body-file) echo bodyfile:v ;;
        -a|--approve|-c|--comment|-r|--request-changes) echo ok:b ;;
      esac
      ;;
    'pr ready') case "$f" in --undo) echo undo:b ;; esac ;;
    'pr close')
      case "$f" in
        -c|--comment) echo comment:v ;;
        -d|--delete-branch) echo ask:b ;;
      esac
      ;;
    'issue close')
      case "$f" in
        -c|--comment) echo comment:v ;;
        -r|--reason|--duplicate-of) echo ok:v ;;
      esac
      ;;
    'pr reopen'|'issue reopen') case "$f" in -c|--comment) echo comment:v ;; esac ;;
  esac
  return 0
}

# gh pr / gh issue の書き込みを判定する。$1: コマンド全体、$2: cwd
ghp_cli_decide() {
  local cmd="$1" c="$2"
  GHP_DECISION=none; GHP_REASON=''
  if ! ghp_shape_ok "$cmd"; then
    _ghp_cli_unreadable "$cmd"; return 0
  fi
  _ghp_tokenize "$cmd"
  _ghp_strip_prefix
  if [ "${GHP_TOKS[0]:-}" != gh ]; then
    # 大小文字だけ違う GH も gh として起動する (macOS の既定の APFS は大小文字を区別しない)
    if [[ "${GHP_TOKS[0]:-}" =~ ^[Gg][Hh]$ ]]; then _ghp_cli_unreadable "$cmd"; fi
    return 0
  fi
  # gh pr / gh issue の -R / --repo は親のコマンドのフラグなので、サブコマンドより前にも置ける
  # (gh pr -R o/r comment 1 ...。読み取りの gh pr -R o/r view で実測)。後ろへ回してから読む
  # 読み方を変えた形なので allow にはしない (下の GHP_REORDERED)
  local rflag=() rv
  GHP_REORDERED=0
  while [ "${#GHP_TOKS[@]}" -gt 3 ]; do
    case "${GHP_TOKS[2]}" in
      -R|--repo) rv="${GHP_TOKS[3]}"; GHP_TOKS=("${GHP_TOKS[@]:0:2}" "${GHP_TOKS[@]:4}"); rflag+=(-R "$rv") ;;
      --repo=*|-R?*) rflag+=("${GHP_TOKS[2]}"); GHP_TOKS=("${GHP_TOKS[@]:0:2}" "${GHP_TOKS[@]:3}") ;;
      *) break ;;
    esac
  done
  if [ "${#rflag[@]}" -gt 0 ]; then GHP_TOKS+=("${rflag[@]}"); GHP_REORDERED=1; fi
  local gs="${GHP_TOKS[1]:-} ${GHP_TOKS[2]:-}"
  case "$gs" in
    'pr create'|'pr new'|'pr edit'|'pr comment'|'pr ready'|'pr close'|'pr reopen'|'pr review'|\
    'issue create'|'issue new'|'issue edit'|'issue comment'|'issue close'|'issue reopen') ;;
    *) return 0 ;;
  esac
  local i=3 n="${#GHP_TOKS[@]}" a name val has_val spec kind pos=0
  local body_kind='' body_val='' draft=0 dellast=0 undo=0 interactive=0
  _ghp_acc_reset
  # gh pr review は ask。ただし本文の署名は見る (_ghp_acc_finish は署名なしを ask より先に見る)
  if [ "$gs" = 'pr review' ]; then
    _ghp_acc_ask 'gh pr review は下書きを作れず、作ると同時にレビューを公開するので確認します'
  fi
  while [ "$i" -lt "$n" ]; do
    a="${GHP_TOKS[$i]}"; i=$((i+1))
    case "$a" in -*) ;; *) pos=$((pos+1)); continue ;; esac
    name="$a"; val=''; has_val=0
    if [[ "$a" == --*=* ]]; then
      name="${a%%=*}"; val="${a#*=}"; has_val=1
    elif [[ "$a" =~ ^-[A-Za-z].+ ]]; then
      # 値を取る短いフラグに値を連結した形 (-bx / -b=x)。pflag は同じ読み方をする
      spec="$(_ghp_cli_flag "$gs" "${a:0:2}")"
      if [ "${spec#*:}" = v ]; then name="${a:0:2}"; val="${a:2}"; val="${val#=}"; has_val=1; fi
    fi
    spec="$(_ghp_cli_flag "$gs" "$name")"
    if [ -z "$spec" ]; then
      _ghp_acc_ask "確認なしで通すと決めていないオプション ${a} があります"; continue
    fi
    kind="${spec%%:*}"
    if [ "${spec#*:}" = v ]; then
      if [ "$has_val" = 0 ]; then val="${GHP_TOKS[$i]:-}"; i=$((i+1)); fi
    elif [ "$has_val" = 1 ] && [ "$val" != true ]; then
      # 値の付いた真偽のフラグ (--draft=false など)。pflag は後勝ちなので、--draft の後ろに --draft=false が
      # あると下書きでなくなる。付けなかったものとして読み流さず、位置に関係なく確認に回す
      if [ "$kind" = draft ]; then
        _ghp_acc_ask "true 以外の値を付けた ${a} があるので、下書きでない PR の作成として確認します"
      else
        _ghp_acc_ask "値の付いたフラグ ${a} があります"
      fi
      continue
    fi
    case "$kind" in
      ok) ;;
      body) body_kind=text; body_val="$val" ;;
      bodyfile) body_kind=file; body_val="$val" ;;
      comment) _ghp_acc_body "$(_ghp_body_status text "$val" "$c")" 'コメント (-c)' ;;
      people)
        _ghp_only_copilot "$val" || _ghp_acc_ask "人に直接関係する書き込み (${name} ${val}) なので確認します"
        ;;
      ask)
        _ghp_acc_ask "${name} を使う形 (アップロード・ブラウザ・エディタ・ブランチの削除など) なので確認します"
        # ブラウザで人が本文を書く形 (--web) は、本文の無いことを署名なしとして deny しない。
        # --editor は Bash ツール (TTY なし) からは人が書き終えられないので、従来どおり本文なしの deny
        case "$name" in -w|--web) interactive=1 ;; esac
        ;;
      fill) _ghp_acc_body unreadable "本文 (${name} で埋める本文)" ;;
      draft) draft=1 ;;
      undo) undo=1 ;;
      dellast) dellast=1 ;;
    esac
  done
  if [ -n "$body_kind" ]; then
    if [ "$body_kind" = file ] && [ "$body_val" = - ]; then
      _ghp_acc_body unreadable '本文 (標準入力)'
    else
      if [ "$body_kind" = file ]; then
        _ghp_acc_body "$(_ghp_body_status file "$body_val" "$c")" "本文 (${body_val})"
      else
        _ghp_acc_body "$(_ghp_body_status text "$body_val" "$c")" '本文 (--body)'
      fi
    fi
  fi
  case "$gs" in
    'pr create'|'pr new'|'issue create'|'issue new')
      [ "$pos" = 0 ] || _ghp_acc_ask "位置引数のある gh ${gs} は確認します"
      if [ -z "$body_kind" ] && [ -z "$GHP_ACC_UNREADABLE" ] && [ "$interactive" = 0 ]; then _ghp_acc_body unsigned '本文 (--body-file が無い)'; fi
      ;;
    'pr comment'|'issue comment')
      if [ "$dellast" = 0 ] && [ -z "$body_kind" ] && [ "$interactive" = 0 ]; then _ghp_acc_body unsigned '本文 (--body-file が無い)'; fi
      [ "$pos" -le 1 ] || _ghp_acc_ask '位置引数が 2 つ以上あります'
      ;;
    *) [ "$pos" -le 1 ] || _ghp_acc_ask '位置引数が 2 つ以上あります' ;;
  esac
  case "$gs" in
    'pr create'|'pr new')
      [ "$draft" = 1 ] || _ghp_acc_ask '下書きでない PR の作成なので確認します (--draft が無い)'
      _ghp_acc_finish '下書きの PR の作成と判定 (署名あり)' "$GHP_REDIRECT_CLI"
      ;;
    'pr ready')
      [ "$undo" = 1 ] || _ghp_acc_ask '下書きの PR を公開する (CODEOWNERS などにレビュー依頼が飛ぶ) ので確認します'
      _ghp_acc_finish 'PR を下書きに戻す操作と判定' "$GHP_REDIRECT_CLI"
      ;;
    *) _ghp_acc_finish "gh ${gs} を確認なしで通せる形と判定" "$GHP_REDIRECT_CLI" ;;
  esac
  if [ "$GHP_SHIFTED" = 1 ] && [ "$GHP_DECISION" = allow ]; then
    _ghp_set ask 'gh の前に環境変数・前置き・パスが付いているので確認します (行き先や認証が変わりうる)'
  fi
  if [ "$GHP_REORDERED" = 1 ] && [ "$GHP_DECISION" = allow ]; then
    _ghp_set ask "-R / --repo がサブコマンドより前にあるので確認します (サブコマンドの後ろに置けば判定します)"
  fi
  return 0
}

# 形が読めない gh pr / gh issue のコマンド: 書き込みのサブコマンドが語として現れれば、
# もともと ask のもの (gh pr review / --undo なしの gh pr ready) は ask、それ以外は redirect。
# クォート・バックスラッシュを消し、gh の大小文字を問わずに見る (bash は "gh" や G\H も gh として実行する)
_ghp_cli_unreadable() {
  # サブコマンドの前の -R / --repo (親のコマンドのフラグ) も読み飛ばす
  local s sub re='(^|[^A-Za-z0-9_-])[Gg][Hh][[:space:]]+(pr|issue)[[:space:]]+((-R|--repo)([[:space:]]+|=)?[^[:space:]]+[[:space:]]+)*(create|new|edit|comment|review|ready|close|reopen)([^A-Za-z0-9_-]|$)'
  s="$(printf '%s' "$1" | LC_ALL=C tr -d "\"'\\\\\`")"
  [[ "$s" =~ $re ]] || return 0
  sub="${BASH_REMATCH[6]}"
  case "${BASH_REMATCH[2]} ${sub}" in
    'pr review') _ghp_set ask 'gh pr review は作ると同時にレビューを公開するので確認します'; return 0 ;;
    'pr ready')
      if [[ "$s" != *--undo* ]]; then _ghp_set ask '下書きの PR を公開する操作なので確認します'; return 0; fi
      ;;
  esac
  _ghp_set redirect "gh ${BASH_REMATCH[2]} ${sub} が、hook が読める形になっていません。${GHP_REDIRECT_CLI}"
}

# ---- GitHub MCP -------------------------------------------------------------

# 本文の引数 (body) を積む。$1 が required なら、無いときは署名なしとして扱う
_ghp_mcp_body() {
  if [ "$GHP_MCP_HAS_BODY" = 1 ]; then
    _ghp_acc_body "$(_ghp_body_status text "$GHP_MCP_BODY" '')" '本文 (body)'
  elif [ "${1:-}" = required ]; then
    _ghp_acc_body unsigned '本文 (body が無い)'
  fi
  return 0
}

# GitHub MCP のツール呼び出しを判定する。$1: ツール名 (mcp__github__ を除いた部分)、$2: tool_input の JSON
ghp_mcp_decide() {
  local tool="$1" in="$2" out method event draft reviewers assignees owner repo cid us=$'\x1f'
  GHP_DECISION=none; GHP_REASON=''
  case "$tool" in
    add_issue_comment|update_issue_comment|add_comment_to_pending_review|add_reply_to_pull_request_comment|\
    pull_request_review_write|create_pull_request|update_pull_request|issue_write|request_copilot_review|sub_issue_write) ;;
    *) return 0 ;;
  esac
  # 区切りは US (0x1f)。タブは read が連続を 1 つに潰し、空の値で列がずれる
  if ! out="$(jq -r '
      [ (.method // "" | tostring),
        (if (has("body") and .body != null) then "1" else "0" end),
        (.event // "" | tostring),
        (if has("draft") then (.draft | tostring) else "" end),
        ((.reviewers // []) | map(tostring) | join(",")),
        ((.assignees // []) | map(tostring) | join(","))
      ] | join("\u001f")' <<<"$in" 2>/dev/null)"; then
    _ghp_set ask 'ツールの引数を読めません'; return 0
  fi
  IFS="$us" read -r method GHP_MCP_HAS_BODY event draft reviewers assignees <<<"$out" || true
  GHP_MCP_BODY="$(jq -r '.body // "" | tostring' <<<"$in" 2>/dev/null || true)"
  _ghp_acc_reset
  case "$tool" in
    add_issue_comment)
      if [ "$GHP_MCP_HAS_BODY" = 0 ]; then _ghp_set allow 'リアクションだけと判定'; return 0; fi
      _ghp_mcp_body
      _ghp_acc_finish 'コメントの投稿と判定 (署名あり)' ''
      ;;
    add_reply_to_pull_request_comment)
      if [ "$GHP_MCP_HAS_BODY" = 0 ]; then _ghp_set allow 'リアクションだけと判定'; return 0; fi
      _ghp_mcp_body
      if ! out="$(jq -r '[(.owner // "" | tostring), (.repo // "" | tostring), (.commentId // "" | tostring)] | join("\u001f")' <<<"$in" 2>/dev/null)"; then
        out=''
      fi
      IFS="$us" read -r owner repo cid <<<"$out" || true
      # MCP の owner / repo は gh のプレースホルダとして埋めないので、cwd は渡さない ({owner} なら問い合わせに失敗する)
      _ghp_acc_reply_target rest "$cid" "$owner" "$repo" ''
      _ghp_acc_finish 'Copilot のコメントへの返信と判定 (署名あり)' ''
      ;;
    update_issue_comment)
      _ghp_mcp_body required
      _ghp_acc_finish 'コメントの編集と判定 (署名あり)' ''
      ;;
    add_comment_to_pending_review)
      _ghp_mcp_body required
      _ghp_acc_finish '下書きのレビューへのコメントと判定 (署名あり)' ''
      ;;
    pull_request_review_write)
      case "$method" in
        create)
          _ghp_mcp_body
          [ -z "$event" ] || _ghp_acc_ask 'event を付けたレビューは作ると同時に公開するので確認します'
          _ghp_acc_finish '下書きのレビューの作成と判定' ''
          ;;
        submit_pending)
          _ghp_mcp_body
          _ghp_acc_ask 'レビューの公開 (submit) なので確認します'
          _ghp_acc_finish '' ''
          ;;
        delete_pending) _ghp_set allow '下書きのレビューの破棄と判定' ;;
        resolve_thread|unresolve_thread) _ghp_set allow 'スレッドの resolve / unresolve と判定' ;;
        *) _ghp_set ask "確認なしで通すと決めていない method (${method}) です" ;;
      esac
      ;;
    create_pull_request)
      _ghp_mcp_body required
      [ -z "$reviewers" ] || _ghp_acc_ask "レビュー依頼 (${reviewers}) を含むので確認します"
      [ "$draft" = true ] || _ghp_acc_ask '下書きでない PR の作成なので確認します (draft: true が無い)'
      _ghp_acc_finish '下書きの PR の作成と判定 (署名あり)' ''
      ;;
    update_pull_request)
      _ghp_mcp_body
      [ -z "$reviewers" ] || _ghp_acc_ask "レビュー依頼 (${reviewers}) を含むので確認します"
      [ "$draft" != false ] || _ghp_acc_ask '下書きの PR を公開する (CODEOWNERS などにレビュー依頼が飛ぶ) ので確認します'
      _ghp_acc_finish 'PR の書き換えと判定' ''
      ;;
    issue_write)
      case "$method" in
        create) _ghp_mcp_body required ;;
        update) _ghp_mcp_body ;;
        *) _ghp_acc_ask "確認なしで通すと決めていない method (${method}) です" ;;
      esac
      [ -z "$assignees" ] || _ghp_acc_ask "担当者 (${assignees}) を変えるので確認します"
      _ghp_acc_finish 'issue の作成・書き換えと判定' ''
      ;;
    request_copilot_review) _ghp_set allow 'Copilot へのレビュー依頼と判定' ;;
    sub_issue_write) _ghp_set allow 'sub-issue の付け外しと判定' ;;
  esac
  return 0
}
