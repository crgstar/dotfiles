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
const { hasDividerMark, withDividerMark, withoutDividerMark, ctxColor, ctxBaseColor, ctxTens, ctxFilled, rowModel } = context;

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
