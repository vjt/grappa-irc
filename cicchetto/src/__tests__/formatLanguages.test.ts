import { describe, expect, it, vi } from "vitest";
import { hasAll } from "./helpers/translations";

// Issue 362 — sizes, durations and the words around them in the five languages,
// with the real `.po` files. The English shapes have their own tests, one file
// for each module; here is what a language changes: the words, their plural and
// the decimal separator. A language that has not all these texts is skipped.
const QUOTED = /^(duration|formatBytes|autoAwayLadder|muteSnooze)\.|^directory\.(\w+Ago|justNow)$/;

async function pageIn(language: string) {
  localStorage.setItem("cicchetto.language", language);
  vi.resetModules();
  const [duration, bytes, ladder, snooze] = [
    await import("../lib/duration"),
    await import("../lib/formatBytes"),
    await import("../lib/autoAwayLadder"),
    await import("../lib/muteSnooze"),
  ];
  expect(document.documentElement.lang).toBe(language);
  return { ...duration, ...bytes, ...ladder, ...snooze };
}

const ago = (seconds: number) => new Date(Date.now() - seconds * 1000).toISOString();

const LANGUAGES = {
  en: {
    durations: ["45s", "12m", "4h 12m", "1234d 3h"],
    ago: ["just now", "5m ago", "3h ago", "1234d ago"],
    sizes: ["0 bytes", "1 byte", "1023 bytes", "2.7 KB", "1023 KB", "5 MB", "3 GB", "2048 TB"],
    limits: ["1 minute", "60 minutes", "1 second", "90 seconds"],
    ladder: ["1 minute", "5 minutes", "10 minutes", "30 minutes", "1 hour"],
    siteDefault: ["use site default", "use site default (off)", "use site default (2 hours)"],
    snooze: ["for 1 hour", "for 8 hours", "until tomorrow", "until I unmute"],
  },
  it: {
    durations: ["45 s", "12 min", "4 h 12 min", "1234 g 3 h"],
    ago: ["adesso", "5 min fa", "3 h fa", "1234 g fa"],
    sizes: ["0 byte", "1 byte", "1023 byte", "2,7 KB", "1023 KB", "5 MB", "3 GB", "2048 TB"],
    limits: ["1 minuto", "60 minuti", "1 secondo", "90 secondi"],
    ladder: ["1 minuto", "5 minuti", "10 minuti", "30 minuti", "1 ora"],
    siteDefault: [
      "usa il valore del server",
      "usa il valore del server (spento)",
      "usa il valore del server (2 ore)",
    ],
    snooze: ["per 1 ora", "per 8 ore", "fino a domani", "finché non lo tolgo"],
  },
  fr: {
    durations: ["45 s", "12 min", "4 h 12 min", "1234 j 3 h"],
    ago: ["à l'instant", "il y a 5 min", "il y a 3 h", "il y a 1234 j"],
    // Zero is singular in French.
    sizes: ["0 octet", "1 octet", "1023 octets", "2,7 Ko", "1023 Ko", "5 Mo", "3 Go", "2048 To"],
    limits: ["1 minute", "60 minutes", "1 seconde", "90 secondes"],
    ladder: ["1 minute", "5 minutes", "10 minutes", "30 minutes", "1 heure"],
    siteDefault: [
      "valeur du serveur",
      "valeur du serveur (désactivé)",
      "valeur du serveur (2 heures)",
    ],
    snooze: ["pendant 1 heure", "pendant 8 heures", "jusqu'à demain", "jusqu'à nouvel ordre"],
  },
  es: {
    durations: ["45 s", "12 min", "4 h 12 min", "1234 d 3 h"],
    ago: ["ahora mismo", "hace 5 min", "hace 3 h", "hace 1234 d"],
    sizes: ["0 bytes", "1 byte", "1023 bytes", "2,7 KB", "1023 KB", "5 MB", "3 GB", "2048 TB"],
    limits: ["1 minuto", "60 minutos", "1 segundo", "90 segundos"],
    ladder: ["1 minuto", "5 minutos", "10 minutos", "30 minutos", "1 hora"],
    siteDefault: [
      "valor del servidor",
      "valor del servidor (nunca)",
      "valor del servidor (2 horas)",
    ],
    snooze: ["durante 1 hora", "durante 8 horas", "hasta mañana", "hasta que lo quite"],
  },
  de: {
    durations: ["45 s", "12 min", "4 h 12 min", "1234 Tg. 3 h"],
    ago: ["gerade eben", "vor 5 min", "vor 3 h", "vor 1234 Tg."],
    sizes: ["0 Bytes", "1 Byte", "1023 Bytes", "2,7 KB", "1023 KB", "5 MB", "3 GB", "2048 TB"],
    limits: ["1 Minute", "60 Minuten", "1 Sekunde", "90 Sekunden"],
    ladder: ["1 Minute", "5 Minuten", "10 Minuten", "30 Minuten", "1 Stunde"],
    siteDefault: [
      "Vorgabe des Servers",
      "Vorgabe des Servers (aus)",
      "Vorgabe des Servers (2 Stunden)",
    ],
    snooze: ["für 1 Stunde", "für 8 Stunden", "bis morgen", "bis ich es aufhebe"],
  },
};

const quoted = Object.entries(LANGUAGES).filter(([language]) => hasAll(language, QUOTED));

describe.each(quoted)("a page in %s", (language, texts) => {
  it("writes how long and how long ago", async () => {
    const { formatDuration, timeAgo, minutesOrSeconds } = await pageIn(language);
    const spans = [45, 12 * 60, 4 * 3600 + 12 * 60, 1234 * 86_400 + 3 * 3600];
    expect(spans.map(formatDuration)).toEqual(texts.durations);
    expect([0, 5 * 60, 3 * 3600, 1234 * 86_400].map((s) => timeAgo(ago(s)))).toEqual(texts.ago);
    expect([60, 3600, 1, 90].map(minutesOrSeconds)).toEqual(texts.limits);
  });

  it("writes sizes", async () => {
    const { formatBytes, formatKilobytes } = await pageIn(language);
    const [KB, MB, GB, TB] = [1024, 1024 ** 2, 1024 ** 3, 1024 ** 4];
    expect([0, 1, 1023, 2816, MB - 1, 5 * MB, 3 * GB, 2048 * TB].map(formatBytes)).toEqual(
      texts.sizes,
    );
    expect(formatKilobytes(5000.4 * KB)).toBe(`5000 ${texts.sizes[4]?.split(" ")[1]}`);
  });

  it("writes the offers of the menus, which are constants", async () => {
    const { AUTO_AWAY_PRESETS, MUTE_SNOOZE_OPTIONS, siteDefaultLabel } = await pageIn(language);
    expect(AUTO_AWAY_PRESETS.map(({ label }) => label)).toEqual(texts.ladder);
    expect([null, 0, 7200].map(siteDefaultLabel)).toEqual(texts.siteDefault);
    expect(MUTE_SNOOZE_OPTIONS.map(({ label }) => label)).toEqual(texts.snooze);
  });
});

it("the spans of the admin pages in English: tight, exact, one unit", async () => {
  const { formatAge, formatDurationExact, formatDurationTight } = await pageIn("en");
  expect([59, 3599, 3600, 90_000].map(formatDurationTight)).toEqual(["59s", "59m", "1h0m", "1d1h"]);
  expect([59, 3599, 86_399, 90_000].map(formatAge)).toEqual(["59s", "59m", "23h", "1d"]);
  expect(
    [999, 1499, 59_600, 65_000, 3_605_000, 3_660_000, 90_000_000].map(formatDurationExact),
  ).toEqual(["999ms", "1s", "1m", "1m 5s", "1h", "1h 1m", "25h"]);
});

it.each([
  ["it", "1g1h", "1 g", "1 min 5 s", "999 ms"],
  ["fr", "1j1h", "1 j", "1 min 5 s", "999 ms"],
  ["es", "1d1h", "1 d", "1 min 5 s", "999 ms"],
  ["de", "1T1h", "1 Tg.", "1 min 5 s", "999 ms"],
])("the spans of the admin pages in %s", async (language, tight, age, exact, ms) => {
  if (!hasAll(language, QUOTED)) return;
  const { formatAge, formatDurationExact, formatDurationTight } = await pageIn(language);
  expect([
    formatDurationTight(90_000),
    formatAge(90_000),
    formatDurationExact(65_000),
    formatDurationExact(999),
  ]).toEqual([tight, age, exact, ms]);
});
