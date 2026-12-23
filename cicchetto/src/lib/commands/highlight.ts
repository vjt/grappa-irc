import { addHighlight, delHighlight } from "../highlightList";
import { t } from "../i18n";
import type { CommandHandler } from "./context";

/** `/hilight` + `/dehilight` — the keyword watchlist, add and remove. */
export const watchlistCommand: CommandHandler<"watchlist"> = async (cmd) => {
  const patterns =
    cmd.action === "add" ? await addHighlight(cmd.pattern) : await delHighlight(cmd.pattern);
  return {
    ok: t("cmdHighlight.highlight", {
      n: `${patterns.length}`,
      words: patterns.join(", ") || t("cmdHighlight.empty"),
    }),
  };
};
