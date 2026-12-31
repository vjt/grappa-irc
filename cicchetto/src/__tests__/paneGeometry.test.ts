import { afterEach, describe, expect, it } from "vitest";
import {
  fromTail,
  fromTop,
  hanging,
  hold,
  letIn,
  release,
  rewrite,
  toTail,
} from "../lib/paneGeometry";
import { type FakePane, fakePane } from "./helpers/fakePane";

// 20 rows of 20 px in a pane of 100: 300 px to scroll.
let pane: FakePane;
let list: HTMLDivElement;
const ROW = 20;

const mount = (webkit: boolean): void => {
  pane = fakePane({ height: 100, row: ROW, webkit });
  document.body.innerHTML = `<div class="scrollback"><div class="scrollback-rows"></div></div>`;
  list = document.querySelector(".scrollback") as HTMLDivElement;
  for (let id = 1; id <= 20; id++) add(id);
};
const add = (id: number): void => {
  const row = document.createElement("div");
  row.id = `r${id}`;
  list.firstElementChild?.append(row);
};

afterEach(() => {
  pane.restore();
  document.body.innerHTML = "";
});

describe("issue 2803 — the pane's two distances", () => {
  it("counts from the newest row and from the oldest", () => {
    mount(false);
    expect([fromTail(list), fromTop(list)]).toEqual([0, 300]);
    pane.scrollTo(-300);
    expect([fromTail(list), fromTop(list)]).toEqual([300, 0]);
  });

  it("counts the rows that hang as distance to the tail, not to the oldest row", () => {
    mount(false);
    pane.scrollTo(-100);
    add(21);
    hold(list, -ROW);
    expect(hanging(list)).toBe(ROW);
    expect([fromTail(list), fromTop(list)]).toEqual([120, 200]);
  });
});

describe.each([
  ["the hanging rows cannot be scrolled to", false],
  ["WebKit: the hanging rows can be scrolled to", true],
])("issue 2803 — the moves, %s", (_name, reaches) => {
  it("hold keeps the line when a row comes in below, and writes nothing", () => {
    mount(reaches);
    pane.scrollTo(-100);
    const before = pane.lineAt("#r12");
    pane.writes();
    add(21);
    expect(pane.lineAt("#r12")).toBe(before - ROW);
    hold(list, -ROW);
    expect(pane.lineAt("#r12")).toBe(before);
    expect(pane.writes()).toEqual([]);
  });

  it("hold keeps the line when rows go away below, as empty space", () => {
    mount(reaches);
    pane.scrollTo(-100);
    const before = pane.lineAt("#r12");
    list.querySelector("#r20")?.remove();
    hold(list, ROW);
    expect(pane.lineAt("#r12")).toBe(before);
    expect(hanging(list)).toBe(-ROW);
  });

  it("adds up what came in over several changes", () => {
    mount(reaches);
    pane.scrollTo(-100);
    add(21);
    hold(list, -ROW);
    add(22);
    hold(list, -ROW);
    expect(hanging(list)).toBe(2 * ROW);
    list.querySelector("#r22")?.remove();
    hold(list, ROW);
    list.querySelector("#r21")?.remove();
    hold(list, ROW);
    expect(hanging(list)).toBe(0);
  });

  it("letIn puts the hanging rows in the flow and leaves the line where it was", () => {
    mount(reaches);
    pane.scrollTo(-100);
    add(21);
    hold(list, -ROW);
    pane.scrollTo(0);
    const before = pane.lineAt("#r20");
    letIn(list);
    expect(hanging(list)).toBe(0);
    expect(pane.lineAt("#r20")).toBe(before);
    pane.scrollTo(0);
    expect(pane.inView("#r21")).toBe(true);
  });

  it("letIn takes the empty space away without a movement", () => {
    mount(reaches);
    pane.scrollTo(-100);
    list.querySelector("#r20")?.remove();
    hold(list, ROW);
    pane.scrollTo(-ROW);
    const before = pane.lineAt("#r19");
    letIn(list);
    expect(pane.lineAt("#r19")).toBe(before);
    expect(pane.position()).toBe(0);
  });

  // At rest every row joins as it comes, so a rounding lost at each write would
  // add up: 4 px in ten rows, measured in WebKit.
  it("letIn keeps the line through many rows with a fraction in their height", () => {
    mount(reaches);
    pane.rowHeight(".tall", 20.4);
    pane.scrollTo(-100);
    const before = pane.lineAt("#r12");
    for (let id = 21; id <= 40; id++) {
      add(id);
      list.querySelector(`#r${id}`)?.classList.add("tall");
      hold(list, -20.4);
      letIn(list);
      expect(hanging(list)).toBe(0);
    }
    expect(Math.abs(pane.lineAt("#r12") - before)).toBeLessThan(0.01);
  });

  it("letIn writes nothing when nothing hangs", () => {
    mount(reaches);
    pane.scrollTo(-100);
    pane.writes();
    letIn(list);
    expect(pane.writes()).toEqual([]);
  });

  it("toTail shows the newest row, hanging or not", () => {
    mount(reaches);
    pane.scrollTo(-100);
    add(21);
    hold(list, -ROW);
    toTail(list);
    expect(pane.inView("#r21")).toBe(true);
    expect([fromTail(list), hanging(list)]).toEqual([0, 0]);
    pane.writes();
    toTail(list);
    expect(pane.writes()).toEqual([]);
  });

  it("rewrite writes another position and then the same one", () => {
    mount(reaches);
    pane.scrollTo(-100);
    pane.writes();
    rewrite(list);
    expect(pane.writes()).toEqual([-99, -100]);
    expect(pane.position()).toBe(-100);
  });

  it("release forgets what hangs and writes nothing", () => {
    mount(reaches);
    pane.scrollTo(-100);
    add(21);
    hold(list, -ROW);
    pane.writes();
    release(list);
    expect(hanging(list)).toBe(0);
    expect(pane.writes()).toEqual([]);
  });
});

it("a rest smaller than a pixel is rounding, not a row that hangs", () => {
  mount(false);
  hold(list, -20.296875);
  hold(list, 20.2969);
  expect(hanging(list)).toBe(0);
});
