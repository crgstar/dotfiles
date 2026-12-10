// my-btop.js の判断部分のテスト。実行: node --test cmux/sidebars/my-btop.test.js
// cmux のランタイムが用意する関数は空の代用品に差し替えて読み込む (画面は組み立てない)
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const context = vm.createContext({
  signal: (initial) => {
    let value = initial;
    return [() => value, (next) => { value = next; }];
  },
  computed: (fn) => fn,
  sidebar: () => {},
  data: new Proxy({}, { get: () => () => undefined }),
});
vm.runInContext(fs.readFileSync(path.join(__dirname, "my-btop.js"), "utf8"), context);
const run = (expr) => vm.runInContext(expr, context);

const MARK = run("DIVIDER.mark");
const SETTLED = run("SETTLED.mark");
const MAX_ROWS = run("MAX_ROWS");
const { hasMark, withMark, withoutMark, toggledDescription, splitSettled, shelfCounts, shelfVisible, bandColors, colorGroups, orBraille, brailleLayers, cappedWorkspaces, ctxColor, ctxBaseColor, ctxTens, ctxFilled, rowModel, columnSpans, duty, backfill } = context;
// why 展開し直す: vm の中で作った配列は別 realm の Array なので、deepStrictEqual がプロトタイプ違いで落ちる
const arr = (a) => [...a];

test("横軸: 60m・30m・10m・2m・now の 4 区間を同じ列数ずつに割る", () => {
  assert.deepEqual(arr(run("AXIS.map((a) => a.label)")), ["60m", "30m", "10m", "2m"]);
  const bucket = run("BUCKET");
  // 各行 24 列: 1 列 5 分 / 3 分 20 秒 / 80 秒 / 20 秒
  assert.deepEqual(arr(columnSpans(24)).map((s) => s * bucket),
    [...Array(6).fill(300), ...Array(6).fill(200), ...Array(6).fill(80), ...Array(6).fill(20)]);
  // 上部 48 列: その半分
  assert.deepEqual(arr(columnSpans(48)).map((s) => s * bucket),
    [...Array(12).fill(150), ...Array(12).fill(100), ...Array(12).fill(40), ...Array(12).fill(10)]);
});

test("横軸: 各行・上部とも、どの列も履歴の区切り (バケット) の整数個で、合計がちょうど保持する履歴の長さ", () => {
  for (const spans of [run("ROW_SPANS"), run("TOP_SPANS")]) {
    for (const s of spans) assert.ok(Number.isInteger(s) && s > 0, `列の幅 ${s}`);
    assert.equal(spans.reduce((a, s) => a + s, 0), run("KEEP"));
  }
  assert.equal(run("KEEP * BUCKET"), 3600);
});

test("列ごとの割合: 列に入る区切りのサンプルをまとめて、作業していた割合を出す。新しい列が最後", () => {
  const h = new Map([
    [8, { n: 10, busy: 10 }],
    [9, { n: 10, busy: 0 }],
    [10, { n: 5, busy: 5 }],
  ]);
  // 列の幅 [2, 1] で現在の区切りが 10: 古い列 = 8〜9、新しい列 = 10
  assert.deepEqual(arr(duty(h, [2, 1], 10)), [0.5, 1]);
});

test("列ごとの割合: 区切りごとの割合を同じ重みで平均する (さかのぼって埋めた区切りはサンプル 1 件でも 10 秒分)", () => {
  const h = new Map([
    [9, { n: 1, busy: 1 }], // 読み込み前をさかのぼって埋めた区切り
    [10, { n: 10, busy: 0 }],
  ]);
  assert.deepEqual(arr(duty(h, [2], 10)), [0.5]);
});

test("列ごとの割合: サンプルの無い区切りは 0 として数える (BUSY 表示で隠れていた時間など)", () => {
  const h = new Map([[9, { n: 10, busy: 5 }]]);
  assert.deepEqual(arr(duty(h, [2, 1], 10)), [0.25, 0]);
  assert.deepEqual(arr(duty(undefined, [2, 1], 10)), [0, 0]);
});

test("列ごとの割合: 作業を始めた時刻をまたぐ列は、始めてからの分だけ伸びる (さかのぼって埋めた場合)", () => {
  const h = new Map();
  const bucket = run("BUCKET");
  // 現在の区切りが 100 で、40 秒前から作業中: 区切り 96〜99 が埋まる
  backfill(h, [{ status: "working", sinceEpoch: 100 * bucket - 40 }], 100 * bucket);
  // 区切り 91〜100 をまとめた列のうち、作業していたのは 4 つ
  assert.deepEqual(arr(duty(h, [10], 100)), [0.4]);
});

test("輪を塗る区切りの数: 中の数字と同じ 10% 刻み", () => {
  assert.equal(run("CTX.segments"), 10);
  assert.equal(ctxFilled(0), 0);
  assert.equal(ctxFilled(0.05), 0);
  assert.equal(ctxFilled(0.1), 1);
  assert.equal(ctxFilled(0.47), 4);
  assert.equal(ctxFilled(0.699), 7); // 四捨五入で 70% になる値は、数字 (7) とそろって 7 個
  assert.equal(ctxFilled(0.999), 10);
  assert.equal(ctxFilled(1), 10);
  for (const v of [0.05, 0.1, 0.47, 0.57, 0.699, 0.9]) assert.equal(String(ctxFilled(v)), ctxTens(v));
});

test("ドーナツの数字: 10 の位だけを出し、100% は 9 で止める", () => {
  assert.equal(ctxTens(0.42), "4");
  assert.equal(ctxTens(0.05), "0");
  assert.equal(ctxTens(0), "0");
  assert.equal(ctxTens(0.095), "1");
  assert.equal(ctxTens(0.999), "9");
  assert.equal(ctxTens(1), "9");
});

test("説明欄の印: どこかの行が印そのものなら有り", () => {
  assert.equal(hasMark(undefined, MARK), false);
  assert.equal(hasMark("", MARK), false);
  assert.equal(hasMark("メモ", MARK), false);
  assert.equal(hasMark("メモ " + MARK, MARK), false);
  assert.equal(hasMark(MARK, MARK), true);
  assert.equal(hasMark("メモ\n" + MARK, MARK), true);
  assert.equal(hasMark("  " + MARK + "  ", MARK), true);
  assert.equal(hasMark(MARK, SETTLED), false);
});

test("印を足す: 既存の説明を残して末尾の行に印を足し、二重には足さない", () => {
  assert.equal(withMark(undefined, MARK), MARK);
  assert.equal(withMark("", MARK), MARK);
  assert.equal(withMark("メモ", MARK), "メモ\n" + MARK);
  assert.equal(withMark("メモ\n\n", MARK), "メモ\n" + MARK);
  assert.equal(withMark("メモ\n" + MARK, MARK), "メモ\n" + MARK);
});

test("印を消す: その印の行だけを取り除き、ほかの説明は残す", () => {
  assert.equal(withoutMark(undefined, MARK), "");
  assert.equal(withoutMark(MARK, MARK), "");
  assert.equal(withoutMark("メモ\n" + MARK, MARK), "メモ");
  assert.equal(withoutMark("上\n" + MARK + "\n下", MARK), "上\n下");
  assert.equal(withoutMark(withMark("メモ", MARK), MARK), "メモ");
});

test("印の切り替え: 区切り線と棚の印は互いに消し合わない。最後の印を消すと空 (説明を消す)", () => {
  const both = toggledDescription("メモ\n" + MARK, SETTLED);
  assert.equal(both, "メモ\n" + MARK + "\n" + SETTLED);
  assert.equal(toggledDescription(both, MARK), "メモ\n" + SETTLED);
  assert.equal(toggledDescription(both, SETTLED), "メモ\n" + MARK);
  assert.equal(toggledDescription(SETTLED, SETTLED), "");
  assert.equal(toggledDescription(undefined, SETTLED), SETTLED);
});

test("使用率の色: 70% から黄、90% から赤", () => {
  const { color, warnColor, dangerColor, alpha } = run("CTX");
  assert.equal(ctxColor(0), color + alpha);
  assert.equal(ctxColor(0.69), color + alpha);
  assert.equal(ctxColor(0.7), warnColor + alpha);
  assert.equal(ctxColor(0.89), warnColor + alpha);
  assert.equal(ctxColor(0.9), dangerColor + alpha);
  assert.equal(ctxColor(1), dangerColor + alpha);
});

test("中の数字の色: 輪と同じ色を、薄めずに使う", () => {
  const { color, warnColor, dangerColor } = run("CTX");
  assert.equal(ctxBaseColor(0.42), color);
  assert.equal(ctxBaseColor(0.7), warnColor);
  assert.equal(ctxBaseColor(0.9), dangerColor);
});

test("色の境目: 数字と同じく丸めた値で決める", () => {
  const { warnColor, dangerColor } = run("CTX");
  assert.equal(ctxTens(0.699), "7");
  assert.equal(ctxBaseColor(0.699), warnColor);
  assert.equal(ctxBaseColor(0.899), dangerColor);
});

const base = { id: "w1", title: "t", agents: [{ status: "working", sinceEpoch: 900 }] };

test("進捗欄の label が ctx なら使用率として扱い、メーターには出さない", () => {
  const m = rowModel({ ...base, progress: { value: 0.42, label: "ctx" } }, 1000);
  assert.equal(m.ctx, 0.42);
  assert.equal(m.meterText, "");
  assert.notEqual(m.status, "");
});

test("label が ctx 以外の進捗は、元の btop と同じくメーターに出す", () => {
  const m = rowModel({ ...base, progress: { value: 0.5, label: "Building..." } }, 1000);
  assert.equal(m.ctx, null);
  assert.equal(m.meterText, "50%");
});

test("エージェントが居ない・終わった行では、残った使用率を出さない", () => {
  const p = { progress: { value: 0.42, label: "ctx" } };
  assert.equal(rowModel({ ...base, ...p, agents: [] }, 1000).ctx, null);
  assert.equal(rowModel({ ...base, ...p, agents: [{ status: "ended" }] }, 1000).ctx, null);
});

test("説明欄の印から区切り線の有無を決める", () => {
  assert.equal(rowModel({ ...base, description: "メモ\n" + MARK }, 1000).divider, true);
  assert.equal(rowModel({ ...base, description: "メモ" }, 1000).divider, false);
  assert.equal(rowModel(base, 1000).description, "");
});

test("棚の印のある行は settled。区切り線は棚の中では描かない", () => {
  const both = { ...base, description: MARK + "\n" + SETTLED };
  const m = rowModel(both, 1000);
  assert.equal(m.settled, true);
  assert.equal(m.divider, true);
  assert.equal(m.lineBelow, false);
  const plain = rowModel({ ...base, description: MARK }, 1000);
  assert.equal(plain.settled, false);
  assert.equal(plain.lineBelow, true);
});

const r = (id, o = {}) => ({ id, settled: false, selected: false, state: "idle", unread: 0, ...o });

test("上のリストと棚に分ける: どちらも元の並びのまま", () => {
  const { main, shelf } = splitSettled([r("a"), r("b", { settled: true }), r("c"), r("d", { settled: true })]);
  assert.deepEqual(arr(main).map((x) => x.id), ["a", "c"]);
  assert.deepEqual(arr(shelf).map((x) => x.id), ["b", "d"]);
});

test("棚の見出しの数: 入力待ちの行の数と、未読の合計", () => {
  const c = shelfCounts([
    r("a", { state: "needs_input", unread: 1 }),
    r("b", { state: "needs_input" }),
    r("c", { unread: 2 }),
    r("d", { state: "working" }),
  ]);
  assert.equal(c.input, 2);
  assert.equal(c.unread, 3);
  assert.deepEqual({ ...shelfCounts([]) }, { input: 0, unread: 0 });
});

test("棚の中で見せる行: 開いていれば全部、閉じていれば選んでいる行だけ", () => {
  const shelf = [r("a"), r("b", { selected: true }), r("c")];
  assert.deepEqual(arr(shelfVisible(shelf, true)).map((x) => x.id), ["a", "b", "c"]);
  assert.deepEqual(arr(shelfVisible(shelf, false)).map((x) => x.id), ["b"]);
  assert.deepEqual(arr(shelfVisible([r("a")], false)), []);
});

test("行数の上限: 棚の行は後回しにして数え、上のリストの行を押し出さない。並びは元のまま", () => {
  const ws = Array.from({ length: MAX_ROWS + 2 }, (_, i) => ({
    id: "w" + i,
    description: i < 3 ? SETTLED : "",
  }));
  const ids = arr(cappedWorkspaces(ws, false)).map((w) => w.id);
  assert.equal(ids.length, MAX_ROWS);
  assert.deepEqual(ids.slice(0, 1), ["w0"]);
  assert.ok(ids.includes("w" + (MAX_ROWS + 1)));
  assert.ok(!ids.includes("w2"));
});

test("行数の上限: 上限の外にある選択中の行は、最後に数えた行と入れ替えて残す", () => {
  const ws = Array.from({ length: MAX_ROWS + 1 }, (_, i) => ({ id: "w" + i, selected: i === MAX_ROWS }));
  const ids = arr(cappedWorkspaces(ws, false)).map((w) => w.id);
  assert.equal(ids.length, MAX_ROWS);
  assert.ok(ids.includes("w" + MAX_ROWS));
  assert.ok(!ids.includes("w" + (MAX_ROWS - 1)));
});

test("帯の色: 左端の不透明度から右端の不透明度まで等分に変える", () => {
  const c = arr(bandColors([81, 129, 178], 0.125, 0, 24));
  assert.equal(c.length, 24);
  assert.equal(c[0], "#5181b220");
  assert.equal(c[23], "#5181b200");
  const alphas = c.map((x) => parseInt(x.slice(7), 16));
  for (let i = 1; i < alphas.length; i += 1) assert.ok(alphas[i] <= alphas[i - 1]);
  assert.deepEqual(arr(bandColors([0, 0, 0], 0.5, 0, 1)), ["#00000080"]);
});

test("グラフの層: 同じ色の層の番号を、最初に出た順で 1 組にまとめる", () => {
  const groups = arr(colorGroups(["tertiary", "green", "green", "orange", "orange"]));
  assert.deepEqual(groups.map((g) => ({ color: g.color, indices: arr(g.indices) })), [
    { color: "tertiary", indices: [0] },
    { color: "green", indices: [1, 2] },
    { color: "orange", indices: [3, 4] },
  ]);
});

test("グラフの層: まとめた文字列は、各層の点をすべて含む", () => {
  const layers = arr(brailleLayers([0, 1, 2, 3, 4, 4], 1)[0]);
  const merged = orBraille(layers);
  assert.equal(merged.length, layers[0].length);
  for (let c = 0; c < merged.length; c += 1) {
    const bits = merged.charCodeAt(c) - 0x2800;
    const expected = layers.reduce((b, s) => b | (s.charCodeAt(c) - 0x2800), 0);
    assert.equal(bits, expected);
  }
  // 層どうしで点が重ならない (重なると、色の違う点が 1 色で描かれる)
  for (let c = 0; c < merged.length; c += 1) {
    const sum = layers.reduce((n, s) => n + (s.charCodeAt(c) - 0x2800), 0);
    assert.equal(sum, merged.charCodeAt(c) - 0x2800);
  }
});
