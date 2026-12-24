import { describe, expect, it } from "vitest";
import { stateCodeText, stateReasonText } from "../lib/stateReason";

// Issue 362. Except for `user_disconnect`, every sentence here is the one that
// `Grappa.Networks` writes in `connection_state_reason`.
const row = (reason: string | null, code?: string | null, detail?: string | null) => ({
  connection_state_reason: reason,
  connection_state_code: code,
  connection_state_detail: detail,
});

describe("stateCodeText", () => {
  it.each([
    ["static_mapping_no_source", null, "static-mapping: no known client source address"],
    ["static_mapping_no_prefix", null, "static-mapping: no static-mapping prefix configured"],
    ["static_mapping_disarmed", null, "static-mapping: source-alias platform not armed"],
    ["k_line", "You are banned", "k-line: You are banned"],
    ["sasl", "SASL authentication failed", "sasl: SASL authentication failed"],
    ["killed", "Killed (oper (bye))", "killed: Killed (oper (bye))"],
    ["disconnected_by_admin", null, "disconnected by admin"],
    ["user_disconnect", null, "disconnected by you"],
    ["link_refused", null, "connection refused"],
    ["link_timeout", null, "connect timeout"],
    ["link_host_unreachable", null, "host unreachable"],
    ["link_network_unreachable", null, "network unreachable"],
    ["link_reset", null, "connection reset by peer"],
    ["link_dns", null, "host not found (DNS)"],
    ["link_closed", null, "upstream closed the connection"],
  ])("words %s", (code, detail, text) => {
    expect(stateCodeText(code, detail)).toBe(text);
  });
});

describe("stateReasonText", () => {
  it("words the code, and not the English beside it", () => {
    expect(stateReasonText(row("user-disconnect", "user_disconnect", null))).toBe(
      "disconnected by you",
    );
  });

  it.each([
    ["no code: a person wrote it", row("back at nine", null, null)],
    ["a server that sends no code", { connection_state_reason: "back at nine" }],
    ["a code from a newer server", row("back at nine", "from_the_future", null)],
    ["a code that is a name of Object", row("back at nine", "constructor", null)],
    ["a code that needs a detail and has none", row("back at nine", "k_line", null)],
  ])("shows the English with %s", (_, input) => {
    expect(stateReasonText(input)).toBe("back at nine");
  });

  it("is null when there is no reason", () => {
    expect(stateReasonText(row(null, null, null))).toBeNull();
  });

  // A server rolled back below protocol 70 clears the reason and not the code.
  it("is null when only the code is left, on a network that is connected again", () => {
    expect(stateReasonText(row(null, "k_line", "You are banned"))).toBeNull();
  });
});
