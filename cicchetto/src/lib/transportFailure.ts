import { t } from "./i18n";

// issue 2738 — the transport half of a request: how long it waits for the
// server, and what it ends with when the SERVER never said yes or no.
//
// The server-answered members are `ApiError` (REST) and `ChannelPushError`
// (WS push), both in `api.ts`. These live apart from them on purpose: they
// are produced by the transport, not decoded from a server envelope, and 64
// test files mock `lib/api` with a factory — a class defined there would need
// a hand-copied stub in every mock that reaches an `instanceof`, a second
// definition free to drift from this one.

// How long a client→server request waits for its answer, from the moment it is
// SENT (a WS push buffered through an outage waits for the link first; see
// `pushWithReply`).
//
// ONE deadline for both doors (vjt's D1 on issue 2738), placed ABOVE the Repo
// caller deadline in `config/runtime.exs` (the `timeout:` rung of the
// contention ladder), which a DB-writing channel verb such as `watchlist` can
// spend in full before it replies. That rung bounds ONE Repo call, and the
// claim is per call, not a total: a verb making two calls in sequence can
// spend two rungs. `watchlist` add/del did, reading the list outside its write
// transaction, until issue 2755 moved the read inside it. The number is not
// restated here: when that rung moves, this one has to stay above it. A client
// deadline below the server's is a lie — it declares "no answer" for a request
// the server is about to answer, or has already committed. phoenix's own
// default (10 s) sat below it.
export const REPLY_DEADLINE_MS = 20_000;

// The request was sent and got NO answer within `deadlineMs` of the send. The
// outcome is UNKNOWN, never "failed": it may be lost on the way, executed with
// the reply lost, or answered after the deadline (phoenix unbinds the reply
// listener at the timeout, so a late reply is dropped). Copy has to say so;
// see `friendlyError`.
export class NoReply extends Error {
  readonly deadlineMs: number;

  constructor(deadlineMs: number) {
    super(t("transportFailure.noReplyWithin", { ms: `${deadlineMs}` }));
    this.name = "NoReply";
    this.deadlineMs = deadlineMs;
  }
}

// The request is KNOWN not sent. Either there is no user channel to push on
// (before the first `joinUser`, or after a logout), or the link stayed down for
// the whole deadline: phoenix buffered the push, dropped it at the timeout and
// will not send it later.
export class NotConnected extends Error {
  constructor() {
    super(t("transportFailure.notConnected"));
    this.name = "NotConnected";
  }
}
