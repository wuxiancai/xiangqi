import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';

const swift = await readFile(new URL('../macos/JJBridge/Sources/JJBridgeCore/JJMouseInput.swift', import.meta.url), 'utf8');
const source = swift.match(/private static let script = #"""([\s\S]*?)"""#/)[1];
function harness({ moveWindow = false, focusReads = [] } = {}) {
  let checks = 0;
  const events = [];
  const waits = [];
  const window = {position: () => (moveWindow && checks > 1 ? [110, 200] : [100, 200]), size: () => [500, 800]};
  const process = {name: () => 'WeChat', windows: {whose: () => () => [window]}};
  Object.defineProperty(process, 'frontmost', {get: () => () => focusReads.length ? focusReads.shift() : true, set: () => {}});
  const dollar = Object.assign(() => null, {
    NSThread: {sleepForTimeInterval: x => waits.push(x)},
    CGPointMake: (x, y) => [x, y],
    CGEventCreateMouseEvent: (_, type, point) => ({type, point}),
    CGEventPost: (_, event) => events.push(event),
    kCGHIDEventTap: 0, kCGEventMouseMoved: 5, kCGEventLeftMouseDown: 1, kCGEventLeftMouseUp: 2,
  });
  const context = vm.createContext({
    ObjC: {import() {}}, $: dollar,
    Application: () => ({processes: {whose: () => () => {checks++; return [process];}}}),
  });
  vm.runInContext(source, context);
  return {run: args => JSON.parse(context.run(args.map(String))), events, waits, get checks() {return checks;}};
}
const base = [123, 200, 300, 100, 200, 500, 800];
test('batched JXA preserves two validated clicks and previously verified settling delays', () => {
  const h = harness();
  const r = h.run([...base, 300, 400, 0.3]);
  assert.equal(h.checks, 2);
  assert.deepEqual(JSON.parse(JSON.stringify(h.events)), [
    {type:5,point:[200,300]},{type:1,point:[200,300]},{type:2,point:[200,300]},
    {type:5,point:[300,400]},{type:1,point:[300,400]},{type:2,point:[300,400]},
  ]);
  assert.deepEqual(h.waits, [0.2,0.03,0.05,0.05,0.3,0.2,0.03,0.05,0.05]);
  assert.equal(r.result, 'clicked');
  assert.ok(r.destinationAtMs >= r.sourceAtMs);
});
test('batched JXA revalidates the window before destination and does not replay the source', () => {
  const h = harness({moveWindow:true});
  assert.throws(() => h.run([...base, 300,400,0.3]), /坐标已变化/);
  assert.equal(h.events.length,3);
  assert.equal(h.checks,2);
});
test('single click remains supported for existing rematch control', () => {
  const h = harness();
  assert.equal(h.run(base).result,'clicked');
  assert.equal(h.events.length,3);
  assert.equal(h.checks,1);
});

test('single rematch input explicitly reports foreground deferral before posting any event', () => {
  const h = harness({focusReads: [false]});
  assert.equal(h.run(base).result, 'foreground_unavailable_before_click');
  assert.deepEqual(h.events, []);
});
test('losing foreground after a mouse event is not classified as a safe retry', () => {
  const h = harness({focusReads: [true, false]});
  assert.throws(() => h.run(base), /lost foreground during the mouse event/);
  assert.equal(h.events.length, 3);
});
test('a batched move losing foreground at its second point cannot be treated as unposted', () => {
  const h = harness({focusReads: [true, true, false]});
  assert.throws(() => h.run([...base, 300,400,0.3]), /did not become frontmost/);
  assert.equal(h.events.length, 3);
});
