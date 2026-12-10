// my-btop: cmux 同梱テンプレート btop-agents.js を改変した自作サイドバー。
//
// Copyright (c) 2024-present Manaflow, Inc.
// Modified by crgstar, 2026-11-26, 2026-12-10.
//
// This program is free software: you can redistribute it and/or modify it
// under the terms of the GNU General Public License as published by the Free
// Software Foundation, either version 3 of the License, or (at your option)
// any later version.
//
// This program is distributed in the hope that it will be useful, but WITHOUT
// ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
// more details. A copy of the license is in LICENSE-GPL-3.0.txt next to this
// file.
//
// 元: cmux 0.65.2 同梱の CustomSidebarTemplates/btop-agents.js
//     (https://github.com/manaflow-ai/cmux の Examples/CustomSidebars/btop-agents.js)
// 2026-11-26 の変更:
//   - 灰色の注記を濃くする (tertiary → primary の 75%)。点線の基準線と空のメーターも 1 段濃くする
//   - 選択していない行の色の線も、選択中と同じ濃さで描く
//   - 名前の右にコンテキスト使用率のドーナツを出す。値は進捗欄のうち label が "ctx" のもの
//     (Claude Code のステータスラインから cmux set-progress で送る)。進捗のメーターには出さない
//   - 右クリックで行の下に区切り線を引く / 消す。位置はワークスペースの説明欄に印を書いて残す
//   - グラフの横軸を 60m・30m・10m・2m・now の 4 区間に分け、各区間を同じ幅に描く (古い側ほど縮めて
//     直近 1 時間を収める)。1 列の時間は区間ごとに違うので、下の元の説明の
//     "over the last few minutes" と "One graph column is BUCKET seconds" は当てはまらない。
//     上部グラフの注記の行に目盛りの数字を出し、行の高さは変えない
//     ("busy workspaces, peak N" は入りきらないので "peak N" に縮める)
//   - PR 番号と未読数を折り返さない
// 2026-12-10 の変更:
//   - 行を下の棚 (settled) に避ける / 元の位置に戻す。操作は、ホバーで状態の文字の位置に出るボタンと右クリック。
//     印は区切り線と同じくワークスペースの説明欄に書き、cmux 側の並びは変えない。
//     棚はリストの下の折りたたみ式で、閉じていても選んでいる行だけは見せる。見出しに入力待ちと未読の数を出す
//

// 以下は元のテンプレートの説明:
//
// btop-agents: agent activity at a glance, btop style. Every workspace gets
// a braille sparkline of how busy its agents have been over the last few
// minutes, a state glyph, and a tiny progress meter; the header graphs how
// many workspaces are busy right now. Click a row to jump to the workspace,
// drag to reorder, click the ALL/BUSY chip to hide quiet workspaces.
//   cmux sidebar select my-btop          (or: cmux sidebar open my-btop)
//
// History lives in this sidebar, sampled once per clock tick, so graphs start
// when the sidebar loads. Sessions that are already working backfill from
// their start time. One graph column is BUCKET seconds.

// 横軸: 古い側ほど縮めて直近 1 時間を描く。区間の始まり (何秒前) を古い順に並べ、
// 最後の区間は now まで。どの区間も同じ列数に割るので、区間ごとに 1 列の時間が違う
const AXIS = [
  { from: 3600, label: "60m" },
  { from: 1800, label: "30m" },
  { from: 600, label: "10m" },
  { from: 120, label: "2m" },
];
// why 10 秒: 各区間を列数で割った時間がどれもこの整数倍になる長さ (15 秒だと 30m→10m の 1 列 200 秒が割り切れない)
const BUCKET = 10; // seconds per history bucket
const ROW_CELLS = 12; // per-workspace sparkline: 24 columns (two per braille cell)
const TOP_CELLS = 24; // header graph: 48 columns
const KEEP = AXIS[0].from / BUCKET; // buckets of history kept per workspace
const METER = 6; // progress meter cells
const MAX_ROWS = 40;

// Theme tokens only (system colors adapt to light and dark).
const STATE = {
  needs_input: { glyph: "◆", color: "orange", word: "input" },
  working: { glyph: "", color: "cyan", word: "run" },
  idle: { glyph: "●", color: "green", word: "idle" },
  ended: { glyph: "○", color: "tertiary", word: "done" },
  none: { glyph: "·", color: "quaternary", word: "" },
};
const RANK = { needs_input: 4, working: 3, idle: 2, ended: 1, none: 0 };
const SPINNER = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏";
// Graph gradient, bottom dot row to top (btop's cpu box, in system colors).
// No yellow: system yellow braille dots wash out on a light sidebar.
const ROW_HEAT = ["green", "green", "orange", "orange"];
const TOP_HEAT = ["teal", "teal", "green", "green", "green", "orange", "orange", "red"];
const FLOOR = "tertiary"; // the dotted baseline under an idle graph
const PR_COLOR = { open: "green", merged: "purple", closed: "red" };

// 注記の文字 (状態・グラフの注記・選んでいないチップ)。tertiary では薄すぎるので primary を薄めて使う
const DIM = { color: "primary", opacity: 0.75 };

// コンテキスト使用率のドーナツ。色は Claude Code のダークテーマの値 (通常は blue、70% から warning、
// 90% から error)。境目は Claude Code 公式のステータスライン作例に合わせている
// why 棒を放射状に並べる: JS 版には円弧を描く .trim が無い
const CTX = {
  label: "ctx",
  size: 14,
  thick: 1.2,
  // 中の数字と同じ 10% 刻み。1 個の幅は円周 (約 44) の 10 分の 1 より少し広くして、隙間を見せない
  segments: 10,
  segmentWidth: 4.6,
  alpha: "99",
  track: "#7f7f7f2a",
  digitFont: 9,
  digitWeight: "light",
  color: "#82AADC",
  warnAt: 0.7,
  warnColor: "#FFC107",
  dangerAt: 0.9,
  dangerColor: "#FF6B80",
};

// 区切り線。位置はワークスペースの説明欄の 1 行として残す (cmux の保存データに入るので再起動後も残る)
const DIVIDER = { mark: "[my-btop:divider]", height: 2.5, color: "secondary" };

// cmux 側の並びは動かさない。動かすと、戻したときに元の位置へ入らない
const SETTLED = { mark: "[my-btop:settled]", dim: 0.55 };

// 棚の見出しの帯。左端は青みの灰で、右端で消える
// why 細い帯を並べる: 背景に指定できるのは 1 色だけで、グラデーションを指定する手段が無い
const BAND = { rgb: [81, 129, 178], alpha: 0.25, steps: 12, height: 20, radius: 6 };

const ROW_BAND = {
  selected: bandColors([127, 127, 127], 0.4, 0, BAND.steps),
  hover: bandColors([127, 127, 127], 0.5, 0, BAND.steps),
};

// ---------------------------------------------------------------------------
// 純粋関数 (my-btop.test.js でテストする)
// 中の数字はこの色をそのまま、輪はこれを薄めて使う
// why 丸めた百分率で比べる: 数字と輪は丸めた値で決まるので、69.5% が「7」なのに通常色、とずれないように
function ctxBaseColor(value) {
  const percent = ctxPercent(value);
  return percent >= CTX.dangerAt * 100 ? CTX.dangerColor
    : percent >= CTX.warnAt * 100 ? CTX.warnColor : CTX.color;
}

function ctxColor(value) {
  return ctxBaseColor(value) + CTX.alpha;
}

function ctxPercent(value) {
  return Math.min(100, Math.max(0, Math.round(value * 100)));
}

// ドーナツの中に出す数字。円が小さく 2 桁では読めないので、10 の位だけを出す
// (5% は "0"。100% は 1 桁に収まらないので "9" で止める)
function ctxTens(value) {
  return String(Math.floor(Math.min(99, ctxPercent(value)) / 10));
}

// 輪のうち塗る区切りの数。中の数字と同じ 10% 刻みにそろえる (47% なら 10 個中 4 個)
function ctxFilled(value) {
  return Math.floor((ctxPercent(value) * CTX.segments) / 100);
}

function hasMark(description, mark) {
  return typeof description === "string"
    && description.split("\n").some((line) => line.trim() === mark);
}

function withoutMark(description, mark) {
  return (typeof description === "string" ? description : "")
    .split("\n")
    .filter((line) => line.trim() !== mark)
    .join("\n")
    .replace(/\s+$/, "");
}

function withMark(description, mark) {
  const rest = withoutMark(description, mark);
  return rest ? rest + "\n" + mark : mark;
}

// 印を切り替えた後の説明欄。空文字は「説明を消す」
function toggledDescription(description, mark) {
  return hasMark(description, mark) ? withoutMark(description, mark) : withMark(description, mark);
}

function splitSettled(rows) {
  const main = [];
  const shelf = [];
  for (const r of rows) (r.settled ? shelf : main).push(r);
  return { main, shelf };
}

function shelfCounts(shelf) {
  let input = 0;
  let unread = 0;
  for (const r of shelf) {
    if (r.state === "needs_input") input += 1;
    unread += r.unread;
  }
  return { input, unread };
}

// 左から右へ並べる帯の色 (#RRGGBBAA)。不透明度を fromAlpha から toAlpha まで等分に変える
function bandColors(rgb, fromAlpha, toAlpha, steps) {
  const hex = (n) => Math.round(Math.min(255, Math.max(0, n))).toString(16).padStart(2, "0");
  const base = "#" + rgb.map(hex).join("");
  return Array.from({ length: steps }, (_, i) => {
    const t = steps === 1 ? 0 : i / (steps - 1);
    return base + hex((fromAlpha + (toAlpha - fromAlpha) * t) * 255);
  });
}

function shelfVisible(shelf, open) {
  return open ? shelf : shelf.filter((r) => r.selected);
}

// "agents" in the Calvin S figlet font.
const BANNER = [
  "┌─┐┌─┐┌─┐┌┐┌┌┬┐┌─┐",
  "├─┤│ ┬├┤ │││ │ └─┐",
  "┴ ┴└─┘└─┘┘└┘ ┴ └─┘",
];
const BANNER_COLORS = ["cyan", "teal", "green"];

// ---------------------------------------------------------------------------
// Braille graphs. A cell is 2 columns x 4 dot rows; bit for each dot row,
// bottom to top, in the left and right column.
const LEFT_DOTS = [0x40, 0x04, 0x02, 0x01];
const RIGHT_DOTS = [0x80, 0x20, 0x10, 0x08];
const BLANK = String.fromCharCode(0x2800);

// levels: one integer per column (0..lines*4). Returns lines top first; each
// line is 5 same-width layer strings: [floor, dot row 1 (bottom) .. dot row 4].
// Layers stack in a ZStack so every dot row gets its own gradient color.
function brailleLayers(levels, lines) {
  const out = [];
  for (let line = lines - 1; line >= 0; line -= 1) {
    const layers = ["", "", "", "", ""];
    for (let c = 0; c + 1 < levels.length; c += 2) {
      const l = Math.max(0, Math.min(4, levels[c] - line * 4));
      const r = Math.max(0, Math.min(4, levels[c + 1] - line * 4));
      let floor = 0;
      if (line === 0) {
        if (l === 0) floor |= LEFT_DOTS[0];
        if (r === 0) floor |= RIGHT_DOTS[0];
      }
      layers[0] += String.fromCharCode(0x2800 + floor);
      for (let k = 0; k < 4; k += 1) {
        const bits = (l > k ? LEFT_DOTS[k] : 0) | (r > k ? RIGHT_DOTS[k] : 0);
        layers[k + 1] += String.fromCharCode(0x2800 + bits);
      }
    }
    out.push(layers);
  }
  return out;
}

// 色ごとに層の番号をまとめる。[色, 色, ...] -> [{ color, indices }]
function colorGroups(colors) {
  const groups = [];
  colors.forEach((color, i) => {
    const group = groups.find((g) => g.color === color);
    if (group) group.indices.push(i);
    else groups.push({ color, indices: [i] });
  });
  return groups;
}

// 同じ長さの点字の文字列を、文字ごとに点の和で 1 本にする
function orBraille(strings) {
  return Array.from(strings[0], (_, c) =>
    String.fromCharCode(0x2800 | strings.reduce((bits, s) => bits | (s.charCodeAt(c) - 0x2800), 0))).join("");
}

// why 同じ色の層を 1 つの文字列にまとめる: 層どうしで点の位置が重ならないので見た目は変わらず、部品が減る
function graphLine(layers, heat) {
  return ZStack({ alignment: "leading" }, colorGroups([FLOOR, ...heat]).map((g) =>
    Text(() => orBraille(g.indices.map((k) => layers()[k]))).font(10).monospaced().color(g.color)))
    .fixedSize();
}

// ---------------------------------------------------------------------------
// History: wsId -> Map(bucket -> { n: samples, busy: samples with a working agent }).
const history = new Map();
let lastSampled = -1;

const list = (v) => (Array.isArray(v) ? v : []);
const num = (v) => (typeof v === "number" && Number.isFinite(v) ? v : null);

function backfill(h, agents, now) {
  const first = Math.floor(now / BUCKET) - KEEP + 1;
  for (const a of agents) {
    const since = num(a.sinceEpoch);
    if (a.status !== "working" || since === null || since >= now) continue;
    for (let b = Math.max(first, Math.floor(since / BUCKET)); b < Math.floor(now / BUCKET); b += 1) {
      h.set(b, { n: 1, busy: 1 });
    }
  }
}

function oldestEvictableHistory(protectedIds) {
  for (const id of history.keys()) if (!protectedIds.has(id)) return id;
  return null;
}

function sample(workspaces, now, liveIds = new Set(workspaces.map((w) => w.id))) {
  const bucket = Math.floor(now / BUCKET);
  const sampled = new Set(workspaces.map((w) => w.id));
  for (const id of Array.from(history.keys())) if (!liveIds.has(id)) history.delete(id);
  for (const w of workspaces) {
    const agents = list(w.agents);
    let h = history.get(w.id);
    if (!h) {
      if (history.size >= MAX_ROWS) {
        const evicted = oldestEvictableHistory(sampled);
        if (evicted !== null) history.delete(evicted);
      }
      h = new Map();
      backfill(h, agents, now);
    }
    const slot = h.get(bucket) ?? { n: 0, busy: 0 };
    slot.n += 1;
    if (agents.some((a) => a.status === "working")) slot.busy += 1;
    h.set(bucket, slot);
    // Wall-clock corrections can move `bucket` backward. Drop future buckets
    // too, otherwise every clock era leaves another KEEP entries behind.
    for (const b of h.keys()) if (b <= bucket - KEEP || b > bucket) h.delete(b);
    // Map insertion order is the eviction order. Sampling makes this entry
    // most-recently used without retaining more than MAX_ROWS histories.
    history.delete(w.id);
    history.set(w.id, h);
  }
}

// 各列が何個のバケットをまとめるか (古い順)。AXIS の区間を同じ列数ずつに割る
function columnSpans(columns) {
  const per = columns / AXIS.length;
  return AXIS.flatMap((seg, i) => {
    const to = i + 1 < AXIS.length ? AXIS[i + 1].from : 0;
    return new Array(per).fill((seg.from - to) / per / BUCKET);
  });
}
const ROW_SPANS = columnSpans(ROW_CELLS * 2);
const TOP_SPANS = columnSpans(TOP_CELLS * 2);

// 列ごとの、エージェントが作業していた割合 (新しい列が最後)。列に入るバケットごとの割合を
// 平均する。サンプルの無いバケットは 0 として数える。
// why サンプル数で合算しない: backfill で埋めたバケットはサンプル 1 件、毎秒取るバケットは約 10 件。
//      合算すると、さかのぼって埋めた時間の重みが 1/10 になる
// why 無いバケットを 0 にする: 無いのは、作業を始める前 (backfill は始めた時刻から埋める) や、
//      BUSY 表示で隠れていた間 (隠れるのは作業していないワークスペース)。平均から除くと、
//      列の一部しか作業していなくても満杯に描く
function duty(h, spans, bucket) {
  const out = [];
  let b = bucket - spans.reduce((sum, s) => sum + s, 0) + 1;
  for (const span of spans) {
    let total = 0;
    for (const end = b + span; b < end; b += 1) {
      const s = h && h.get(b);
      if (s && s.n) total += s.busy / s.n;
    }
    out.push(total / span);
  }
  return out;
}

// ---------------------------------------------------------------------------
// Row model.
function fmtAge(secs) {
  const s = Math.max(0, Math.floor(secs));
  if (s < 60) return s + "s";
  const m = Math.floor(s / 60);
  if (m < 60) return m + "m";
  const h = Math.floor(m / 60);
  return h < 48 ? h + "h" : Math.floor(h / 24) + "d";
}

function lead(agents) {
  let best = null;
  for (const a of agents) {
    if (!best || (RANK[a.status] ?? 0) > (RANK[best.status] ?? 0)) best = a;
  }
  return best;
}

function rowModel(w, now) {
  const agents = list(w.agents);
  const top = lead(agents);
  const state = top && STATE[top.status] ? top.status : "none";
  const bucket = Math.floor(now / BUCKET);
  const levels = duty(history.get(w.id), ROW_SPANS, bucket)
    .map((d) => (d > 0 ? Math.max(1, Math.round(d * 4)) : 0));
  const reported = w.progress && num(w.progress.value) !== null
    ? Math.max(0, Math.min(1, w.progress.value)) : null;
  const isCtx = reported !== null && w.progress.label === CTX.label;
  // why エージェントが居るときだけ出す: Claude が終わっても進捗欄には最後の値が残る
  const ctx = isCtx && agents.some((a) => a.status !== "ended") ? reported : null;
  const progress = isCtx ? null : reported;
  const since = top ? num(top.sinceEpoch) ?? num(top.lastActivityAt) : null;
  const age = since !== null && now > 0 ? fmtAge(now - since) : "";
  const pr = w.pr && num(w.pr.number) !== null ? w.pr : null;
  const running = agents.filter((a) => a.status === "working").length;
  const settled = hasMark(w.description, SETTLED.mark);
  return {
    id: w.id,
    title: w.title || "untitled",
    selected: !!w.selected,
    tint: w.color || null,
    state,
    glyph: state === "working" ? SPINNER[now % SPINNER.length] : STATE[state].glyph,
    count: running > 1 ? "×" + running : "",
    unread: num(w.unread) || 0,
    prLabel: pr ? "#" + pr.number : "",
    prColor: pr ? PR_COLOR[pr.status] ?? "secondary" : "secondary",
    prURL: pr ? pr.url || "" : "",
    layers: brailleLayers(levels, 1)[0],
    meterOn: progress === null ? "" : "■".repeat(Math.round(progress * METER)),
    meterOff: progress === null ? "" : "■".repeat(METER - Math.round(progress * METER)),
    meterText: progress === null ? "" : Math.round(progress * 100) + "%",
    status: progress === null && state !== "none" ? STATE[state].word + " " + age : "",
    ctx,
    description: typeof w.description === "string" ? w.description : "",
    divider: hasMark(w.description, DIVIDER.mark),
    settled,
    // 棚の中では区切り線を描かない (印は残すので、戻すと線も戻る)
    lineBelow: hasMark(w.description, DIVIDER.mark) && !settled,
    busy: state === "working" || state === "needs_input" || (num(w.unread) || 0) > 0,
  };
}

function workspaceIsBusy(w) {
  return (num(w.unread) || 0) > 0
    || list(w.agents).some((a) => a.status === "working" || a.status === "needs_input");
}

// why 棚の行を後回しにして上限を数える: 棚の行が先に上限を使うと、上のリストに出るはずの行が消える
function cappedWorkspaces(workspaces, onlyBusy) {
  const admitted = workspaces.filter((w) => !onlyBusy || workspaceIsBusy(w) || w.selected);
  const kept = [
    ...admitted.filter((w) => !hasMark(w.description, SETTLED.mark)),
    ...admitted.filter((w) => hasMark(w.description, SETTLED.mark)),
  ].slice(0, MAX_ROWS);
  const selected = workspaces.find((w) => w.selected);
  if (selected && !kept.includes(selected)) {
    if (kept.length === MAX_ROWS) kept[MAX_ROWS - 1] = selected;
    else kept.push(selected);
  }
  const ids = new Set(kept.map((w) => w.id));
  return workspaces.filter((w) => ids.has(w.id));
}

const [busyOnly, setBusyOnly] = signal(false);

// Workspace selection changes only when workspace data or the ALL/BUSY mode
// changes. Keep the one-second clock out of this full-list pass; the clocked
// snapshot below should touch only the admitted rows and bounded history.
const workspaceSelection = computed(() => {
  const allWorkspaces = list(data.workspaces());
  return {
    workspaces: cappedWorkspaces(allWorkspaces, busyOnly()),
    liveIds: new Set(allWorkspaces.map((w) => w.id)),
  };
});

const snapshot = computed(() => {
  const now = Math.floor(num(data.clock()?.epoch) ?? 0);
  const selection = workspaceSelection();
  const workspaces = selection.workspaces;
  if (now > 0 && now !== lastSampled) {
    sample(workspaces, now, selection.liveIds);
    lastSampled = now;
  }
  const { main, shelf } = splitSettled(workspaces.map((w) => rowModel(w, now)));

  // Header graph: how many workspaces were busy, per column.
  const bucket = Math.floor(now / BUCKET);
  const sums = new Array(TOP_SPANS.length).fill(0);
  for (const h of history.values()) {
    duty(h, TOP_SPANS, bucket).forEach((d, i) => { sums[i] += d; });
  }
  const peak = Math.max(...sums);
  const scale = Math.max(4, Math.ceil(peak));
  const levels = sums.map((s) => (s > 0 ? Math.max(1, Math.round((s / scale) * 8)) : 0));

  let working = 0, waiting = 0;
  for (const w of workspaces) {
    for (const a of list(w.agents)) {
      if (a.status === "working") working += 1;
      if (a.status === "needs_input") waiting += 1;
    }
  }
  // 上部のグラフと run / input は棚の行も数える。ALL/BUSY の横の数は上のリストだけ
  return {
    now,
    main,
    shelf,
    top: brailleLayers(levels, 2),
    peak: Math.round(peak * 10) / 10,
    working,
    waiting,
    busyCount: main.filter((r) => r.busy).length,
  };
});

const shown = computed(() => {
  return snapshot().main;
});

const [shelfOpen, setShelfOpen] = signal(false);
const shelfShown = computed(() => shelfVisible(snapshot().shelf, shelfOpen()));
const shelfInfo = computed(() => shelfCounts(snapshot().shelf));

// A drop index counts visible rows; map it onto the full workspace order.
function move(id, index) {
  const all = list(data.workspaces()).map((w) => w.id).filter((x) => x !== id);
  const visible = shown().map((r) => r.id).filter((x) => x !== id);
  let target = index;
  if (visible.length < all.length) {
    target = index < visible.length
      ? all.indexOf(visible[index])
      : all.indexOf(visible[visible.length - 1]) + 1;
  }
  cmux("workspace.reorder", { workspace_id: id, index: Math.max(0, target) });
}

// ---------------------------------------------------------------------------
// Views.
function header() {
  const spin = () => SPINNER[snapshot().now % SPINNER.length];
  return VStack({ spacing: 6 }, [
    HStack({ spacing: 8, alignment: "top" }, [
      VStack({ spacing: 0 }, BANNER.map((line, i) =>
        Text(line).font(10).monospaced().color(BANNER_COLORS[i]))),
      Spacer({ minLength: 0 }),
      VStack({ spacing: 1, alignment: "trailing" }, [
        Text(() => data.clock()?.time ?? "").font(10).monospaced().color("secondary"),
        HStack({ spacing: 3 }, [
          Text(() => (snapshot().working ? spin() : "·")).font(10).monospaced()
            .color(() => (snapshot().working ? STATE.working.color : "tertiary")),
          Text(() => snapshot().working + " run").font(10).monospaced().color("secondary"),
        ]),
        HStack({ spacing: 3 }, [
          Text("◆").font(10).monospaced()
            .color(() => (snapshot().waiting ? STATE.needs_input.color : "tertiary")),
          Text(() => snapshot().waiting + " input").font(10).monospaced()
            .color(() => (snapshot().waiting ? STATE.needs_input.color : "secondary")),
        ]),
      ]).fixedSize(),
    ]),
    VStack({ spacing: 0 }, [0, 1].map((line) =>
      graphLine(() => snapshot().top[line], line === 0 ? TOP_HEAT.slice(4) : TOP_HEAT.slice(0, 4)))),
    HStack({ spacing: 0 }, [
      axisLabels(),
      Spacer({ minLength: 4 }),
      Text(() => "peak " + snapshot().peak).font(9).monospaced()
        .color(DIM.color).opacity(DIM.opacity)
        .lineLimit(1),
    ]),
  ])
    .frame({ maxWidth: "infinity" });
}

// 上部グラフの目盛り。グラフと同じ文字数の見えない点字を下敷きにして、5 つの数字を同じ幅の枠に入れ、
// 下敷きの幅に等間隔で並べる (両端の数字はグラフの両端にそろう)。
// why 数字を区切りの位置に寄せない: 目は数字の中心を目盛りの位置として読む。区間の左端にそろえると、
//      短い「2m」と右端の「now」の間だけが詰まり、区間の幅が等しく見えない。等間隔に並べると、
//      真ん中の「10m」は区切りにちょうど重なり、「30m」と「2m」は区切りから少しずれる
// why 点字で幅を取る: 点字は数字と別のフォントで描かれ 1 文字の幅が違うので、数値で幅を合わせるとずれる
// why 下敷きの高さを 0 に: 下敷きは 10pt、数字は 9pt。下敷きの行の高さが効くと、注記の行が高くなる
function axisLabels() {
  const label = (text) => Text(text).font(9).monospaced().color(DIM.color).opacity(DIM.opacity);
  const names = [...AXIS.map((seg) => seg.label), "now"];
  const slotWidth = Math.max(...names.map((name) => name.length));
  const slot = (name) => ZStack({}, [label(" ".repeat(slotWidth)).opacity(0), label(name)]);
  const ruler = Text(BLANK.repeat(TOP_CELLS)).font(10).monospaced().opacity(0).frame({ height: 0 });
  const row = HStack({ spacing: 0 }, names.flatMap((name, i) =>
    (i ? [Spacer({ minLength: 0 }), slot(name)] : [slot(name)])));
  return ZStack({ alignment: "leading" }, [ruler, row]).fixedSize();
}

function chip(label, active, onTap) {
  return Text(label).font(9).monospaced().weight("semibold")
    .color(DIM.color)
    .opacity(() => (active() ? 1 : DIM.opacity))
    .paddingHorizontal(5).paddingVertical(1)
    .cornerRadius(4)
    .background(() => (active() ? "#7f7f7f33" : "clear"))
    .hoverBackground("#7f7f7f26")
    .onTap(onTap);
}

// 名前の右に出すコンテキスト使用率
function ctxDonut(r) {
  const n = CTX.segments;
  const value = () => r().ctx ?? 0;
  const segment = (i) => Rectangle({ width: CTX.segmentWidth, height: CTX.thick })
    .fill(() => (i < ctxFilled(value()) ? ctxColor(value()) : CTX.track));
  // why 向かい合う 2 本を 1 組 (VStack の上端と下端) にして回す。1 本ずつ回すと部品が倍になり、マウスを乗せたときの再描画が増える
  const layers = [];
  for (let i = 0; i < n / 2; i += 1) {
    layers.push(
      VStack({ spacing: CTX.size - 2 * CTX.thick }, [segment(i), segment(i + n / 2)])
        .frame({ width: CTX.size, height: CTX.size }).rotation((i * 360) / n)
    );
  }
  layers.push(
    // why 名前と違う色にする: 白だとワークスペース名の続きに見える
    Text(() => (r().ctx === null ? "" : ctxTens(value())))
      .font(CTX.digitFont).monospaced().weight(CTX.digitWeight).color(() => ctxBaseColor(value()))
  );
  // why 値が無い行でも部品を作り、幅 0・透明で隠す。ForEach などで値があるときだけ作ると、行が消えても cmux がその部品を片付けず残る (cmux 0.65.2 の SidebarRuntime.js)
  return ZStack({}, layers)
    .frame(() => ({ width: r().ctx === null ? 0 : CTX.size, height: CTX.size }))
    .opacity(() => (r().ctx === null ? 0 : 1))
    .layoutPriority(2);
}

// why lineBelow が偽の行でも部品を作り、高さ 0・透明で隠す。lineBelow が真のときだけ作ると、行が消えても cmux が部品を片付けず残る (ctxDonut と同じ理由)
// why 余白を図形ではなく包む VStack に付ける: 図形に padding を付けると描かれなくなる (cmux 0.65.2 で確認)
function dividerLine(r) {
  return VStack({ spacing: 0 }, [
    RoundedRectangle({ height: DIVIDER.height, cornerRadius: DIVIDER.height / 2 })
      .fill(DIVIDER.color)
      .frame({ maxWidth: "infinity" }),
  ])
    .frame(() => ({ maxWidth: "infinity", height: r().lineBelow ? DIVIDER.height : 0 }))
    .opacity(() => (r().lineBelow ? 1 : 0))
    .paddingVertical(() => (r().lineBelow ? 5 : 0))
    .paddingHorizontal(6);
}

function toggleMark(model, mark) {
  const next = toggledDescription(model.description, mark);
  if (next) cmux("workspace.action", { workspace_id: model.id, action: "set_description", description: next });
  else cmux("workspace.action", { workspace_id: model.id, action: "clear_description" });
}

function row(r) {
  return VStack({ spacing: 0 }, [rowBody(r), dividerLine(r)]).frame({ maxWidth: "infinity" });
}

// 文字 (hideOnHover) とボタン (showOnHover) は、自身ではなく行へのホバーで入れ替わる。行は、hoverBackground を持つ最寄りの祖先
function settleButton(r) {
  return Text(() => (r().settled ? "↶ back" : "✓ settle")).font(9).monospaced()
    .color(DIM.color)
    .paddingHorizontal(3).cornerRadius(3).hoverBackground("#7f7f7f4a")
    .help(() => (r().settled ? "元の位置に戻す" : "下の棚に避ける"))
    .showOnHover()
    .onTap(() => toggleMark(r(), SETTLED.mark));
}

// frame は帯全体ではなく、並べた Rectangle 1 本ずつに掛かる
function fadeBand(fill, frame) {
  return HStack({ spacing: 0 }, Array.from({ length: BAND.steps }, (_, i) =>
    Rectangle().fill(fill(i)).frame({ maxWidth: "infinity", ...frame })))
    .cornerRadius(BAND.radius);
}

function shelfHeader() {
  // 見出しには DIM.opacity を掛けない。閉じた棚はこの 1 行しか見えないので、注記と同じ薄さだと見落とす
  const label = (text) => Text(text).font(9).monospaced().weight("semibold").color(DIM.color);
  const colors = bandColors(BAND.rgb, BAND.alpha, 0, BAND.steps);
  const band = fadeBand((i) => colors[i], { height: BAND.height });
  const content = HStack({ spacing: 5 }, [
    label(() => (shelfOpen() ? "▾" : "▸")),
    label("settled"),
    label(() => String(snapshot().shelf.length)),
    Spacer({ minLength: 0 }),
    Text(() => (shelfInfo().input ? STATE.needs_input.glyph + shelfInfo().input : ""))
      .font(9).monospaced().color(STATE.needs_input.color).fixedSize(),
    Text(() => (shelfInfo().unread ? "●" + shelfInfo().unread : ""))
      .font(9).monospaced().color("blue").fixedSize(),
  ])
    .paddingHorizontal(8)
    .frame({ maxWidth: "infinity", height: BAND.height });
  return ZStack({ alignment: "leading" }, [band, content])
    .cornerRadius(BAND.radius)
    .hoverBackground("#7f7f7f26")
    // 透明でも必要: 無いとマウスの出入りで見出しの部品が作り直される (理由は rowBody の .background と同じ)
    .background("clear")
    .frame({ maxWidth: "infinity" })
    .onTap(() => setShelfOpen(!shelfOpen()));
}

function rowBody(r) {
  const color = () => STATE[r().state].color;
  // 棚の行は 2 行目と色の線だけを薄くする。名前と右端の印まで薄くすると読めない
  const shelved = () => (r().settled && !r().selected ? SETTLED.dim : 1);
  const content = HStack({ spacing: 6 }, [
    RoundedRectangle({ width: 3, height: 26, cornerRadius: 1.5 })
      .fill(() => r().tint ?? (r().selected ? "accent" : "clear"))
      .opacity(shelved),
    VStack({ spacing: 2 }, [
      HStack({ spacing: 5 }, [
        Text(() => r().glyph).font(11).monospaced().color(color)
          .frame({ width: 10, alignment: "center" }),
        Text(() => r().title).font(12)
          .weight(() => (r().selected ? "semibold" : "regular"))
          .color(() => (r().state === "none" && !r().selected ? "secondary" : "primary"))
          .lineLimit(1).truncation("tail"),
        ctxDonut(r),
        Text(() => r().count).font(9).monospaced().color(color),
        Spacer({ minLength: 0 }),
        Text(() => (r().unread ? "●" + r().unread : "")).font(9).monospaced().color("blue").fixedSize(),
        Text(() => r().prLabel).font(9).monospaced().color(() => r().prColor).fixedSize()
          .paddingHorizontal(2).cornerRadius(3).hoverBackground("#7f7f7f33")
          .onTap(() => { if (r().prURL) openURL(r().prURL); }),
      ]),
      HStack({ spacing: 6 }, [
        graphLine(() => r().layers, ROW_HEAT).opacity(shelved),
        Spacer({ minLength: 0 }),
        // why 進捗が無い行でも作る: 空の文字でも 2 行目の高さに効き、外すと行が 1 画素ほど縮む
        HStack({ spacing: 0 }, [
          Text(() => r().meterOn).font(8).monospaced().color("accent"),
          Text(() => r().meterOff).font(8).monospaced().color("tertiary"),
        ]).opacity(shelved),
        ZStack({ alignment: "trailing" }, [
          Text(() => r().meterText || r().status).font(9).monospaced()
            .color(() => (r().meterText ? "secondary" : r().state === "needs_input" ? color() : DIM.color))
            .opacity(() => (r().meterText || r().state === "needs_input" ? 1 : DIM.opacity) * shelved())
            .lineLimit(1)
            .hideOnHover(),
          settleButton(r),
        ]),
      ]).paddingLeading(15),
    ]).frame({ maxWidth: "infinity" }),
  ]).paddingHorizontal(6).paddingVertical(4);
  // 選んでいる行は showOnHover を無効にして常に見せ、ほかの行はマウスを乗せている間だけ見せる
  // why 帯は選択用とホバー用に分けず 1 本にする: 部品が増えるほど、マウスを乗せたときの処理が増える
  const band = fadeBand((i) => () => (r().selected ? ROW_BAND.selected[i] : ROW_BAND.hover[i]), { maxHeight: "infinity" })
    .showOnHover(() => !r().selected);
  return ZStack({ alignment: "leading" }, [band, content])
    .cornerRadius(6)
    // hoverBackground を持つ部品が、子孫の showOnHover (帯・settle ボタン) が見る祖先になる。ほかの行も "clear" を渡して外さない。
    // 灰を敷くのは選んでいる行だけ。ほかの行に敷くと帯の右側 (透明に近い側) まで灰で埋まり、グラデーションに見えなくなる
    .hoverBackground(() => (r().selected ? "#7f7f7f1a" : "clear"))
    // why 透明でも背景を付ける: hoverBackground の色はマウスが乗っている間だけ背景になる。.background が無いと出入りで背景の有無が変わり、cmux が行の部品をすべて作り直す (動きが重くなる)
    .background("clear")
    .frame({ maxWidth: "infinity" })
    .onTap(() => cmux("workspace.select", { workspace_id: r().id }))
    .contextMenu([
      Button(() => (r().prLabel ? "Open PR " + r().prLabel : "No PR"), () => {
        if (r().prURL) openURL(r().prURL);
      }),
      Button("Mark Read", () => cmux("workspace.action", { workspace_id: r().id, action: "mark_read" })),
      Divider(),
      Button(() => (r().divider ? "区切り線を消す" : "この下に区切り線を引く"), () => toggleMark(r(), DIVIDER.mark)),
      Divider(),
      Button(() => (r().settled ? "元の位置に戻す (unsettle)" : "下の棚に避ける (settle)"), () => toggleMark(r(), SETTLED.mark)),
    ]);
}

sidebar(() =>
  VStack({ spacing: 6 }, [
    header().paddingHorizontal(8).paddingTop(6),
    HStack({ spacing: 4 }, [
      chip("ALL", () => !busyOnly(), () => setBusyOnly(false)),
      chip("BUSY", busyOnly, () => setBusyOnly(true)),
      Spacer({ minLength: 0 }),
      Text(() => snapshot().busyCount + "/" + snapshot().main.length + " busy")
        .font(9).monospaced().color(DIM.color).opacity(DIM.opacity),
    ]).paddingHorizontal(8),
    Divider(),
    // why 間隔 0 の入れ子にする: 外側の間隔 6 だと、空のときの文言の行を挟んで棚の見出しがリストから離れる
    VStack({ spacing: 0 }, [
      Reorderable({ items: shown, key: (r) => r.id, onMove: move, spacing: 1 }, row),
      Text(() => (shown().length ? ""
        : busyOnly() ? "all quiet" : snapshot().shelf.length ? "all settled" : "no workspaces"))
        .font(10).monospaced().color(DIM.color).opacity(DIM.opacity).paddingHorizontal(8),
      shelfHeader(),
      VStack({ spacing: 1 }, [ForEach({ items: shelfShown, key: (r) => r.id }, row)]),
    ]),
    Spacer(),
  ]).paddingHorizontal(4),
  { surface: "glass" }
)
