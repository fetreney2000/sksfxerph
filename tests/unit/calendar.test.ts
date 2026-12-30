import { describe, expect, it } from "vitest";
import { currentWeek, SESSION, weekDeadline, weekMondayIso, weekOfIso } from "@/lib/config";
import {
  deadlineLabel,
  formatMyt,
  greetingPart,
  longDate,
  longDateOf,
  mytFields,
  printedDayNumber,
  schoolDays,
  weekdayIndex,
  weekOptions,
  weekRangeLabel,
} from "@/lib/date";
import { ms } from "@/lib/i18n/ms";
import { setSession } from "@/lib/session";

const MYT = 8 * 3_600_000;
const DAY = 86_400_000;

/** Build an instant from a MYT calendar date + hour (no DST to worry about). */
const mytDate = (y: number, m: number, d: number, h = 12) =>
  new Date(Date.UTC(y, m - 1, d, h) - MYT);

describe("school calendar - one definition, used everywhere", () => {
  it("term 1 starts Monday 16 March 2026 → week 1", () => {
    expect(weekMondayIso(1)).toBe("2026-03-16");
    expect(currentWeek(mytDate(2026, 3, 16))).toBe(1);
  });

  it("a weekday maps to the week containing it (currentWeek ∘ inverse)", () => {
    // Any weekday: the Monday of currentWeek(d) must be on-or-before d,
    // and d must fall within the five school days.
    for (const [m, d] of [
      [3, 20],
      [5, 13],
      [7, 1],
      [9, 15],
      [10, 5],
    ] as [number, number][]) {
      const anchor = mytDate(2026, m, d);
      const w = currentWeek(anchor);
      const days = schoolDays(w);
      const iso = `${2026}-${String(m).padStart(2, "0")}-${String(d).padStart(2, "0")}`;
      expect(days, `week of 2026-${m}-${d}`).toContain(iso);
    }
  });

  it("weekend belongs to the week starting the following Monday", () => {
    // Sunday 4 Oct 2026 → planning the week of Mon 5 Oct.
    const sun = mytDate(2026, 10, 4, 20);
    const days = schoolDays(currentWeek(sun));
    expect(days[0]).toBe("2026-10-05");
    expect(days[4]).toBe("2026-10-09");

    // Saturday 3 Oct → same Monday.
    const sat = mytDate(2026, 10, 3, 9);
    expect(schoolDays(currentWeek(sat))[0]).toBe("2026-10-05");
  });

  it("schoolDays returns exactly Monday→Friday", () => {
    const days = schoolDays(30);
    expect(days).toHaveLength(5);
    expect(days.map(weekdayIndex)).toEqual([1, 2, 3, 4, 5]);
    // consecutive calendar days
    for (let i = 1; i < days.length; i++) {
      const prev = Date.parse(`${days[i - 1]}T12:00:00+08:00`);
      expect(Date.parse(`${days[i]}T12:00:00+08:00`)).toBe(prev + DAY);
    }
  });
});

describe("each school session restarts at week 1", () => {
  it("starts 2027/2028 on Monday 4 January 2027", () => {
    expect(weekMondayIso(1, [], "2027/2028")).toBe("2027-01-04");
    expect(currentWeek(mytDate(2027, 1, 4), [], "2027/2028")).toBe(1);
    expect(weekOfIso("2027-01-04", [], "2027/2028")).toBe(1);
  });

  it("keeps every week of the later session between 1 and 52", () => {
    for (let w = 1; w <= 52; w++) {
      const monday = weekMondayIso(w, [], "2027/2028");
      expect(weekOfIso(monday, [], "2027/2028"), `week ${w}`).toBe(w);
    }
    expect(weekOfIso("2027-10-18", [], "2027/2028")).toBeLessThanOrEqual(52);
    const deadline = weekDeadline(1, [], "2027/2028");
    expect(toIso(deadline)).toBe("2027-01-08");
  });

  it("follows the current session store when none is passed explicitly", () => {
    setSession("2027/2028");
    try {
      expect(weekMondayIso(1)).toBe("2027-01-04");
      expect(weekOfIso("2027-10-18")).toBe(currentWeek(mytDate(2027, 10, 18)));
      expect(currentWeek(mytDate(2027, 10, 18))).toBeLessThanOrEqual(52);
    } finally {
      setSession(SESSION);
    }
  });
});

describe("weekDeadline - Friday 16:00 MYT, inside the same school week", () => {
  it("falls on a Friday", () => {
    for (const w of [1, 10, 30, 40]) {
      expect(weekdayIndex(toIso(weekDeadline(w)))).toBe(5);
    }
  });

  it("is 16:00 in Asia/Kuala_Lumpur", () => {
    const d = weekDeadline(30);
    // 16:00 MYT = 08:00 UTC
    expect(d.getUTCHours()).toBe(8);
    expect(d.getUTCMinutes()).toBe(0);
    expect(deadlineLabel(d)).toContain("16:00");
  });

  it("is the Friday of that same week, not a month away", () => {
    // Regression: the old implementation added `4 * WEEK_MS` instead of
    // `4 * DAY_MS`, pushing every deadline ~4 weeks into the future (and the
    // broken currentWeek() pushed it back again → "27 September").
    const w = currentWeek(mytDate(2026, 10, 5, 9)); // Monday of the demo week
    const deadline = weekDeadline(w);
    const days = schoolDays(w);
    expect(toIso(deadline)).toBe(days[4]); // Friday of that week
    expect(toIso(deadline)).toBe("2026-10-09");
  });

  it("renders in Malay as a Friday deadline", () => {
    const w = currentWeek(mytDate(2026, 10, 5, 9));
    expect(deadlineLabel(weekDeadline(w))).toBe("Jumaat, 9 Oktober 2026 · 16:00");
  });
});

describe("labels", () => {
  it("week range covers the school week", () => {
    expect(weekRangeLabel(30)).toBe("5–9 Okt 2026");
    expect(weekRangeLabel(1)).toBe("16–20 Mac 2026");
  });

  it("writes both months when the week crosses one", () => {
    // Week 38 is 30 November - 4 December 2026. Printing only the ending
    // month put "29–2 Nov" on the header of the statutory sheet: two numbers
    // and one month.
    expect(weekRangeLabel(38)).toBe("30 Nov–4 Dis 2026");
  });

  it("numbers the day as the school's form does - Ahad = 1", () => {
    // 12 Januari 2026 is a Monday, and the school's own form writes "2. Isnin"
    // against it. `weekdayIndex` counts from zero, so it is off by one here.
    expect(printedDayNumber("2026-01-12")).toBe(2);
    expect(printedDayNumber("2026-01-11")).toBe(1); // Ahad
    expect(printedDayNumber("2026-01-16")).toBe(6); // Sabtu
  });

  it("longDate names the weekday correctly in Malay", () => {
    expect(longDate("2026-10-07")).toBe("Rabu, 7 Oktober 2026");
    expect(longDate("2026-10-09")).toBe("Jumaat, 9 Oktober 2026");
  });

  it("session is the expected format", () => {
    expect(SESSION).toMatch(/^\d{4}\/\d{4}$/);
  });
});

/**
 * The week a plan files under.
 *
 * A week is a choice only while a plan is a draft, so the two halves of the
 * pairing have to agree exactly: the day a teacher picks and the week they
 * pick must be the same question, or a plan prints one date and files under
 * another.
 */
describe("the weeks a plan may be filed under", () => {
  it("maps a school day to the week that contains it", () => {
    for (const w of [1, 10, currentWeek()]) {
      expect(weekOfIso(weekMondayIso(w))).toBe(w);
      expect(weekOfIso(schoolDays(w)[0] ?? "")).toBe(w);
      expect(weekOfIso(schoolDays(w)[4] ?? "")).toBe(w);
    }
  });

  it("counts a Sunday the way currentWeek does - as the week ahead", () => {
    // A teacher planning on Sunday evening is planning the week starting the
    // next day, so the Sunday and that Monday are the same week. Whoever
    // picks the date and whoever stamps the week must not disagree.
    expect(weekOfIso("2026-10-18")).toBe(weekOfIso("2026-10-19"));
  });

  it("offers every week that has started, newest first, and none ahead", () => {
    const now = currentWeek();
    expect(weekOptions().map((o) => o.week)).toEqual(
      Array.from({ length: now }, (_, i) => now - i),
    );
  });

  it("gives each option the Monday and Friday the date is offered between", () => {
    for (const o of weekOptions()) {
      expect(o.monday).toBe(weekMondayIso(o.week));
      expect(o.friday).toBe(schoolDays(o.week)[4]);
      expect(o.label).toMatch(new RegExp(`^M${o.week} · `));
    }
  });
});

/**
 * The school's clock, not the machine's.
 *
 * Every instant in this app is rendered for a school in Kuala Lumpur. A laptop
 * set to another country must not change what its owner's own documents say -
 * and the greeting, which used to be the fixed string "Selamat pagi", is the
 * most visible place where it could.
 */
describe("Asia/Kuala_Lumpur, everywhere", () => {
  it("greets by the hour on the school's clock", () => {
    expect(greetingPart(mytDate(2026, 10, 12, 7).getTime())).toBe("pagi");
    expect(greetingPart(mytDate(2026, 10, 12, 13).getTime())).toBe("tengahHari");
    expect(greetingPart(mytDate(2026, 10, 12, 17).getTime())).toBe("petang");
    expect(greetingPart(mytDate(2026, 10, 12, 22).getTime())).toBe("malam");
    // Before the school day counts as night, not as a morning greeting.
    expect(greetingPart(mytDate(2026, 10, 13, 3).getTime())).toBe("malam");
  });

  it("has a greeting for every part of the day", () => {
    for (const part of ["pagi", "tengahHari", "petang", "malam"] as const) {
      expect(ms.dashboard.greeting[part]).toMatch(/^Selamat \S/);
    }
  });

  it("renders the school's hour, not the browser's", () => {
    // 16:20 UTC is 00:20 the next day in MYT - the date rolls over as well as
    // the hour, which is what a browser-local formatter gets wrong.
    const d = new Date("2026-10-12T16:20:00Z");
    expect(mytFields(d)).toMatchObject({ date: 13, hour: 0, minute: 20 });
    expect(formatMyt({ hour: "2-digit", minute: "2-digit", hour12: false }).format(d)).toBe(
      "00:20",
    );
  });

  it("refuses to render something that is not an instant", () => {
    expect(mytFields("khamis depan")).toBeNull();
  });

  it("names the school's calendar day of an instant, not the UTC one", () => {
    // 17:30 UTC on the 12th is half past one the *next* morning at the school,
    // and a record the school has to file must say so.
    expect(longDateOf("2026-10-12T17:30:00Z")).toBe("Selasa, 13 Oktober 2026");
    expect(longDateOf(Date.UTC(2026, 9, 12, 17, 30))).toBe("Selasa, 13 Oktober 2026");
    expect(longDateOf("bukan tarikh")).toBe("-");
  });
});

function toIso(d: Date): string {
  const t = new Date(d.getTime() + MYT);
  const m = String(t.getUTCMonth() + 1).padStart(2, "0");
  const day = String(t.getUTCDate()).padStart(2, "0");
  return `${t.getUTCFullYear()}-${m}-${day}`;
}
