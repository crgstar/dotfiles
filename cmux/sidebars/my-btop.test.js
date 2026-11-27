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
const { hasDividerMark, withDividerMark, withoutDividerMark, ctxColor, ctxBaseColor, ctxTens, ctxFilled, rowModel, columnSpans, duty, backfill } = context;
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

test("区切り線の印: 説明欄のどこかの行が印そのものなら有り", () => {
  assert.equal(hasDividerMark(undefined), false);
  assert.equal(hasDividerMark(""), false);
  assert.equal(hasDividerMark("メモ"), false);
  assert.equal(hasDividerMark("メモ " + MARK), false);
  assert.equal(hasDividerMark(MARK), true);
  assert.equal(hasDividerMark("メモ\n" + MARK), true);
  assert.equal(hasDividerMark("  " + MARK + "  "), true);
});

test("区切り線を引く: 既存の説明を残して末尾の行に印を足し、二重には足さない", () => {
  assert.equal(withDividerMark(undefined), MARK);
  assert.equal(withDividerMark(""), MARK);
  assert.equal(withDividerMark("メモ"), "メモ\n" + MARK);
  assert.equal(withDividerMark("メモ\n\n"), "メモ\n" + MARK);
  assert.equal(withDividerMark("メモ\n" + MARK), "メモ\n" + MARK);
});

test("区切り線を消す: 印の行だけを取り除き、ほかの説明は残す", () => {
  assert.equal(withoutDividerMark(undefined), "");
  assert.equal(withoutDividerMark(MARK), "");
  assert.equal(withoutDividerMark("メモ\n" + MARK), "メモ");
  assert.equal(withoutDividerMark("上\n" + MARK + "\n下"), "上\n下");
  assert.equal(withoutDividerMark(withDividerMark("メモ")), "メモ");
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
