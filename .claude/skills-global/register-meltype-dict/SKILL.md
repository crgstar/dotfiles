---
name: register-meltype-dict
description: >-
  Mac の日本語入力 Meltype のユーザー辞書 (userdict.txt) に単語を登録するスキル。
  「Meltype に辞書登録して」「Meltype に単語を登録」「〇〇 を Meltype の辞書に入れて」
  「読み 単語 を辞書に書いて」等で使う。
  対象外: Meltype の更新・インストール (meltype-update の領分)、Windows 版、macOS 標準のユーザ辞書の編集。
argument-hint: "[読み] [単語]"
arguments: [yomi, word]
disable-model-invocation: true
---

# Meltype 辞書登録

仕様の正本は `yksr-melt/Meltype` の `docs/MACOS.md`「ユーザー辞書」節。

1. 読み `$yomi`・単語 `$word` が空や曖昧ならユーザに確かめる。読みはひらがなで書く。英字だけの読み (2 文字以上) も使え、ひらがなに直さず小文字にそろえる (文書には無いが、打った英字の全体と照合される)
2. 同じ読みが既にあれば止まり、上書きか追加かを確かめる (同じ読みが並ぶと順位が読めなくなるため)
3. Meltype を終了してから追記し、追記した行の先頭の数 (列数) が 2 か確かめる (2 以外は区切りがタブ 1 つになっていない)

```bash
F="$HOME/Library/Application Support/Meltype/userdict.txt"
[ -d "$(dirname "$F")" ] || { echo "Meltype 未インストール"; exit 1; }
grep -n "^$yomi	" "$F" 2>/dev/null && { echo "既存の読みあり"; exit 1; }
pkill -x Meltype
printf '%s\t%s\n' '$yomi' '$word' >> "$F"
tail -n 1 "$F" | awk -F'\t' '{printf "%d: ", NF; print} NF!=2{exit 1}'
```

手順 2 で上書きと決まったら、同じ読みの行を消してから追記する。追加と決まったら、上の grep の行を飛ばして追記する。

```bash
F="$HOME/Library/Application Support/Meltype/userdict.txt"
pkill -x Meltype
grep -v "^$yomi	" "$F" > "$F.tmp"; mv "$F.tmp" "$F"
printf '%s\t%s\n' '$yomi' '$word' >> "$F"
tail -n 1 "$F" | awk -F'\t' '{printf "%d: ", NF; print} NF!=2{exit 1}'
```

4. 反映は `swift ~/dotfiles/.claude/skills/meltype-update/scripts/input-sources.swift reselect` (ABC に切り替えてから Meltype に戻す) で選び直す。exit 0 以外なら、ユーザに入力ソースを選び直してもらう
