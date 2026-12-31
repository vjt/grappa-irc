// issue 2803 — a scrollback pane with a layout, for jsdom, which has none.
//
// The pane is `column-reverse` around one wrapper that holds the rows in normal
// order. So the tail is `scrollTop` 0 and everything above it is negative: the
// browser counts from the newest row. Each direct child of the wrapper is a row
// of a known height; every rect and `offsetTop` is worked out from those, from
// `scrollTop` and from the wrapper's bottom margin, the way the three engines
// were measured to do it. The assertions can then speak of a LINE and where it
// stands in the view, and no test has to know a scroll position.
//
// Installed on the prototypes, because the pane builds its rows anew at every
// change, and keyed on the pane's class, so nothing else in the page is touched.

const LIST = ".scrollback";
const ROWS = "scrollback-rows";

export type FakePane = {
  /** Height of the pane's box. */
  resize(px: number): void;
  /** Width of the pane's box. The heights that follow from it are `rowHeight`'s. */
  widen(px: number): void;
  /** Height of the rows `match` selects; the last call that matches wins. */
  rowHeight(match: string, px: number): void;
  /** The reader moves the pane to `scrollTop`; the browser clamps and says so. */
  scrollTo(px: number): void;
  /** Waits until the pane takes the movement for over: a quiet, then a frame. */
  rest(): Promise<void>;
  position(): number;
  /** Where the top of the row `match` selects stands, from the top of the view. */
  lineAt(match: string): number;
  /** Is the row wholly in view? */
  inView(match: string): boolean;
  /** Every value the page wrote to `scrollTop` since the last call. */
  writes(): number[];
  restore(): void;
};

export type FakePaneOptions = {
  height: number;
  /** Height of a row, read off the row as it is now if it is a function. */
  row: number | ((row: Element) => number);
  /** WebKit alone: rows that hang under the end can be scrolled to, and a
   *  position that is written loses its fraction. */
  webkit: boolean;
};

export function fakePane(options: FakePaneOptions): FakePane {
  let height = options.height;
  let width = 300;
  let raw = 0;
  let written: number[] = [];
  const heights: { match: string; px: number }[] = [];

  const list = (): HTMLElement => {
    const el = document.querySelector<HTMLElement>(LIST);
    if (el === null) throw new Error("no pane on the page");
    return el;
  };
  const wrapper = (): HTMLElement | null => list().querySelector<HTMLElement>(`.${ROWS}`);
  const rows = (): HTMLElement[] => [...(wrapper()?.children ?? [])] as HTMLElement[];
  const heightOf = (row: Element): number =>
    heights.findLast(({ match }) => row.matches(match))?.px ??
    (typeof options.row === "number" ? options.row : options.row(row));
  // Where each row starts, from the top of the wrapper: read again only after the
  // rows changed, which `takeRecords` says in the same task.
  let laidOut: { of: HTMLElement | null; tops: Map<Element, number>; total: number } | null = null;
  const changes = new MutationObserver(() => {
    laidOut = null;
  });
  const layout = (): { tops: Map<Element, number>; total: number } => {
    const of = wrapper();
    if (changes.takeRecords().length > 0 || laidOut?.of !== of) laidOut = null;
    if (laidOut !== null) return laidOut;
    changes.disconnect();
    if (of !== null) changes.observe(of, { childList: true, characterData: true, subtree: true });
    const tops = new Map<Element, number>();
    let total = 0;
    for (const row of rows()) {
      tops.set(row, total);
      total += heightOf(row);
    }
    laidOut = { of, tops, total };
    return laidOut;
  };
  const content = (): number => layout().total;
  const margin = (): number => Number.parseFloat(wrapper()?.style.marginBottom ?? "") || 0;
  const reach = (): number => (options.webkit ? Math.max(0, -margin()) : 0);
  const clamp = (px: number): number => {
    const max = reach();
    const min = Math.min(0, height - content() - margin());
    return Math.max(min, Math.min(max, px));
  };
  const top = (): number => {
    raw = clamp(raw);
    return raw;
  };
  // Screen y with the pane's box at 0.
  const wrapperTop = (): number => height - top() - margin() - content();
  const rowTop = (row: Element): number => {
    const y = layout().tops.get(row);
    if (y === undefined) throw new Error("the row is not in the pane");
    return wrapperTop() + y;
  };
  // A pane that is off the page has no layout, as in a browser.
  const isList = (el: Element): boolean => el.isConnected && el.matches(LIST);
  const isRow = (el: Element): boolean =>
    el.isConnected &&
    el.parentElement?.classList.contains(ROWS) === true &&
    el.closest(LIST) !== null;
  const find = (match: string): HTMLElement => {
    const row = rows().find((one) => one.matches(match));
    if (row === undefined) throw new Error(`no row matches ${match}`);
    return row;
  };
  const move = (px: number): boolean => {
    const next = clamp(px);
    if (next === top()) return false;
    raw = next;
    return true;
  };
  const say = (el: Element): void => {
    el.dispatchEvent(new Event("scroll"));
  };
  // The page's own write is heard at the next frame, once for all of a frame:
  // what the page does right after the write runs before its event.
  let pending: number | null = null;
  const moveByPage = (el: Element, px: number): void => {
    if (!move(px) || pending !== null) return;
    pending = requestAnimationFrame(() => {
      pending = null;
      say(el);
    });
  };

  const undo: (() => void)[] = [];
  // Replaces one property of a prototype for the elements `mine` says are ours.
  const patch = (proto: object, name: string, make: (old: () => unknown) => PropertyDescriptor) => {
    const own = Object.getOwnPropertyDescriptor(proto, name);
    let holder: object | null = proto;
    let found = own;
    while (found === undefined && holder !== null) {
      holder = Object.getPrototypeOf(holder);
      found = holder === null ? undefined : Object.getOwnPropertyDescriptor(holder, name);
    }
    const old = found;
    Object.defineProperty(proto, name, {
      configurable: true,
      ...make(() => old),
    });
    undo.push(() => {
      if (own === undefined) Reflect.deleteProperty(proto, name);
      else Object.defineProperty(proto, name, own);
    });
  };
  const getter = (name: string, value: (el: HTMLElement) => number | undefined): void =>
    patch(HTMLElement.prototype, name, (old) => ({
      get(this: HTMLElement) {
        return value(this) ?? (old() as PropertyDescriptor | undefined)?.get?.call(this) ?? 0;
      },
    }));

  getter("clientHeight", (el) => (isList(el) ? height : undefined));
  getter("clientWidth", (el) => (isList(el) ? width : undefined));
  getter("scrollHeight", (el) =>
    isList(el) ? Math.max(height, content() + margin() + reach()) : undefined,
  );
  getter("offsetHeight", (el) => (isRow(el) ? heightOf(el) : undefined));
  getter("offsetTop", (el) => (isRow(el) ? rowTop(el) + top() : undefined));
  patch(HTMLElement.prototype, "scrollTop", (old) => ({
    get(this: HTMLElement) {
      if (isList(this)) return top();
      return (old() as PropertyDescriptor | undefined)?.get?.call(this) ?? 0;
    },
    set(this: HTMLElement, px: number) {
      if (!isList(this)) {
        (old() as PropertyDescriptor | undefined)?.set?.call(this, px);
        return;
      }
      written.push(px);
      moveByPage(this, options.webkit ? Math.trunc(px) : px);
    },
  }));
  patch(HTMLElement.prototype, "getBoundingClientRect", (old) => ({
    writable: true,
    value(this: HTMLElement) {
      if (isList(this)) return new DOMRect(0, 0, width, height);
      if (this === wrapperOf(this)) return new DOMRect(0, wrapperTop(), width, content());
      if (isRow(this)) return new DOMRect(0, rowTop(this), width, heightOf(this));
      return ((old() as PropertyDescriptor).value as () => DOMRect).call(this);
    },
  }));
  patch(HTMLElement.prototype, "scrollIntoView", () => ({
    writable: true,
    value(this: HTMLElement, arg: ScrollIntoViewOptions) {
      if (!isRow(this)) return;
      const slack = height - heightOf(this);
      const wanted = arg.block === "end" ? slack : arg.block === "center" ? slack / 2 : 0;
      moveByPage(list(), top() + rowTop(this) - wanted);
    },
  }));

  return {
    resize: (px) => {
      height = px;
    },
    widen: (px) => {
      width = px;
    },
    rowHeight: (match, px) => {
      heights.push({ match, px });
      laidOut = null;
    },
    scrollTo: (px) => {
      if (move(px)) say(list());
    },
    rest: async () => {
      await new Promise((r) => setTimeout(r, 520));
      for (let i = 0; i < 2; i++) await new Promise((r) => requestAnimationFrame(r));
    },
    position: top,
    lineAt: (match) => rowTop(find(match)),
    inView: (match) => {
      const row = find(match);
      const y = rowTop(row);
      return y >= 0 && y + heightOf(row) <= height;
    },
    writes: () => {
      const out = written;
      written = [];
      return out;
    },
    restore: () => {
      changes.disconnect();
      if (pending !== null) cancelAnimationFrame(pending);
      for (const one of undo.reverse()) one();
    },
  };
}

const wrapperOf = (el: HTMLElement): HTMLElement | null =>
  el.isConnected && el.classList.contains(ROWS) && el.parentElement?.matches(LIST) ? el : null;
