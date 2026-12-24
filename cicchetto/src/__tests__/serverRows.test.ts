import { describe, expect, it } from "vitest";
import { serverRowText } from "../lib/serverRows";

// Issue 362. The English of the server stays on the wire: every sentence here is
// the one that `Grappa.Dcc.Report` and `Session.Server` write in the body.
const file = { nick: "bob", file: "a.zip" };
const failed = `bob's file "a.zip" did not arrive: `;
const declined = "DCC offer from bob declined: ";

describe("serverRowText", () => {
  it.each([
    [{ code: "dcc_expired", ...file }, `bob's offer of "a.zip" expired unanswered`],
    [
      { code: "dcc_connect_refused", ...file },
      `${failed}the offered address refused the connection`,
    ],
    [{ code: "dcc_connect_timeout", ...file }, `${failed}the offered address never answered`],
    [{ code: "dcc_idle_timeout", ...file }, `${failed}the sender stopped sending`],
    [
      { code: "dcc_short_transfer", ...file, received: 1000, declared: 99999 },
      `${failed}the sender closed after 1000 of the 99999 bytes it promised`,
    ],
    [
      { code: "dcc_too_slow", ...file, received: 12, declared: 1000, seconds: 6000 },
      `${failed}the sender was too slow: 12 of the 1000 bytes it promised arrived in 6000 seconds`,
    ],
    [
      { code: "dcc_tcp", ...file, reason: ":ehostunreach" },
      `${failed}the connection failed (:ehostunreach)`,
    ],
    [{ code: "dcc_fs", ...file, reason: ":enospc" }, `${failed}it could not be stored (:enospc)`],
    [
      { code: "dcc_passive", nick: "bob" },
      `${declined}passive (reverse) DCC asks this bouncer to listen, which it never does`,
    ],
    [{ code: "dcc_subcommand", nick: "bob", verb: "CHAT" }, `${declined}DCC CHAT is not supported`],
    [{ code: "dcc_malformed", nick: "bob" }, `${declined}the offer could not be understood`],
    [
      { code: "dcc_address", nick: "bob" },
      `${declined}the offered address is not one this bouncer will dial`,
    ],
    [
      { code: "dcc_too_large", nick: "bob", mb: 95.3 },
      `${declined}it is larger than the 95.3 MB limit for a DCC transfer`,
    ],
    [
      { code: "dcc_daily", nick: "bob", n: 20 },
      `${declined}you have already accepted 20 DCC transfers today`,
    ],
    [{ code: "dcc_spool", nick: "bob" }, `${declined}there is no room left in the DCC spool`],
    [
      { code: "dcc_too_many", nick: "bob" },
      `${declined}too many DCC offers are already waiting for an answer`,
    ],
  ])("writes the English of the server for $code", (event, text) => {
    expect(serverRowText({ event })).toBe(text);
  });

  it("says that a file has no name, without quotes", () => {
    expect(serverRowText({ event: { code: "dcc_expired", nick: "bob", file: null } })).toBe(
      "bob's offer of (unnamed) expired unanswered",
    );
  });

  it("writes the row of a nick that the server refused, and of a failed connection", () => {
    expect(serverRowText({ keep_nick: { outcome: "stopped", target: "vjt", numeric: 437 } })).toBe(
      "stopped trying to get nick vjt back: the server refused it (437)",
    );
    expect(serverRowText({ link_failure: { reason: "connection refused" } })).toBe(
      "upstream connect failed: connection refused",
    );
  });

  it("words the cause of a failed connection from its code", () => {
    const row = (code: string | null) => ({ link_failure: { reason: "as it came", code } });
    expect(serverRowText(row("link_dns"))).toBe("upstream connect failed: host not found (DNS)");
    expect(serverRowText(row("from_the_future"))).toBe("upstream connect failed: as it came");
    expect(serverRowText(row(null))).toBe("upstream connect failed: as it came");
  });

  it.each([
    ["no code at all", {}],
    ["an unknown code", { event: { code: "dcc_from_the_future", ...file } }],
    ["a code that is a name of Object", { event: { code: "constructor", ...file } }],
    ["a value that is missing", { event: { code: "dcc_short_transfer", ...file, received: 1 } }],
    ["a value of another type", { event: { code: "dcc_daily", nick: "bob", n: "20" } }],
    ["no nick", { event: { code: "dcc_spool" } }],
    ["an event that is no object", { event: "dcc_spool" }],
  ])("leaves the body alone: %s", (_, meta) => {
    expect(serverRowText(meta)).toBeNull();
  });
});
