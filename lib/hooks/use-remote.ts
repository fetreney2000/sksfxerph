"use client";

import { useInfiniteQuery, useQuery } from "@tanstack/react-query";
import { handleExpiredSession } from "@/lib/client/auth-session";
import { schoolCode, supabaseConfigured, weekOfIso } from "@/lib/config";
import { QUEUE, type QueueItem, SCHOOL_STATS } from "@/lib/demo/review";
import { useCurrentWeek } from "@/lib/hooks/use-calendar";
import { useSession } from "@/lib/hooks/use-session";
import type { RphStatus } from "@/lib/types";

/**
 * Remote data hooks.
 *
 * Backend §6: admin screens read the school's data when Supabase is
 * configured, and fall back to the bundled local-mode dataset otherwise. The
 * components consume the same shape either way, so switching a deployment from
 * local to synced changes the data source, not the UI.
 *
 * These used to query PostgREST directly from the browser. With Supabase Auth
 * removed there is no user JWT to send, so every read now goes through a route
 * handler that authenticates the session cookie and scopes the query to that
 * user's school - the browser never touches the database.
 */

/** One point on the weekly trend. Every figure is counted, never modelled. */
export interface SchoolWeekPoint {
  week: number;
  /** Active guru_biasa that week. Historical membership is not recorded, so this is current headcount repeated. */
  teachers: number;
  /** RPH owed that week - teachers × the school's own `rph_per_week` (five for a Monday–Friday school). */
  expected: number;
  submitted: number;
  approved: number;
  returned: number;
  /** Null for a week whose denominator was zero - not zero, which would read as a collapse. */
  compliance: number | null;
  /** Submission → review decision. Null while the week still has undecided plans. */
  avgMinutes: number | null;
}

export interface SchoolStatsView {
  /** Active guru_biasa - the teaching headcount, not a tally of who has submitted. */
  activeTeachers: number;
  /** RPH the school owes across the window: teachers × the school's weekly rule × the weeks in view. */
  expected: number;
  submitted: number;
  approved: number;
  returned: number;
  /**
   * Approved against what the school owes, capped at 100.
   *
   * `null` is a real state, not zero: either the school has no denominator at
   * all (no active Guru Biasa) or these figures have not been measured -
   * still loading, or unreachable. A page that must show something shows "-".
   */
  compliancePct: number | null;
  avgMinutes: number | null;
  /** The same figure for the week before, so a trend is measured rather than asserted. */
  prevAvgMinutes: number | null;
  /** Six weeks ending now. */
  weeks: SchoolWeekPoint[];
  loading: boolean;
  error?: boolean;
}

interface WeekStatsRow {
  teachers: number;
  expected: number;
  submitted: number;
  approved: number;
  returned_t: number;
  drafts: number;
  compliance: number | null;
}

/**
 * Plans awaiting a grade for one reviewer's stage.
 *
 * Both GPK and Guru Besar decide `submitted` plans now, so the stage no longer
 * picks a rung; it stays in the query key because the server derives the role.
 * The server pages the queue and returns an exact `total`, so the badge and
 * the work list cannot pretend a truncated first page is the whole queue.
 */
export function useReviewQueueData(stage: "submitted" | "forwarded" | null): {
  items: QueueItem[];
  /** Every matching plan, not just the loaded page. */
  total: number;
  loading: boolean;
  hasMore: boolean;
  loadingMore: boolean;
  loadMore: () => void;
} {
  const session = useSession();
  const remote = useInfiniteQuery<{ items: QueueItem[]; total: number }>({
    // The session is in the key so rolling the school year over refetches rather
    // than serving last year's cache - the server filters on it too.
    queryKey: ["review-queue", schoolCode, session, stage],
    queryFn: async ({ pageParam }) => {
      const res = await fetch(`/api/queue?offset=${Number(pageParam)}&limit=50`, {
        credentials: "same-origin",
      });
      // Expired session: leave rather than fall back to demo data - a reviewer
      // must never be shown fake plans as if they were the real queue.
      if (handleExpiredSession(res.status)) return { items: [], total: 0 };
      // Everything else - a Guru Biasa's 403, a 500, and a 503 from a proxy
      // or a deployment mid-restart - is an empty queue, not the demo one.
      // This query only ever runs in synced mode (`enabled` below), so a 503
      // here means the school's own service did not answer, which is exactly
      // when three colleagues' demo RPH would be the worst thing to show.
      if (!res.ok) return { items: [], total: 0 };
      const body = (await res.json()) as { items: QueueItem[]; total?: number };
      return { items: body.items, total: body.total ?? body.items.length };
    },
    initialPageParam: 0,
    getNextPageParam: (lastPage, pages) => {
      // An empty page means the server has nothing more, even if a stale
      // `total` says otherwise; returning the same offset would loop forever.
      if (lastPage.items.length === 0) return undefined;
      const loaded = pages.reduce((sum, page) => sum + page.items.length, 0);
      const total = lastPage.total ?? loaded;
      return loaded < total ? loaded : undefined;
    },
    // Local mode has no backend: don't issue a request we know returns 503,
    // it just logs a scary console error for something that is not a failure.
    // A Guru Biasa's sidebar passes stage = null and must not ask at all: the
    // 403 it rightly answers otherwise shows up as console noise on every page.
    enabled: supabaseConfigured && stage !== null,
    retry: false,
    staleTime: 30_000,
    // A reviewer who leaves Semakan open must still see new work arrive.
    refetchInterval: supabaseConfigured ? 60_000 : false,
  });

  // Bundled dataset, filtered to this reviewer's stage so the demo matches
  // what the server would have returned.
  if (!supabaseConfigured) {
    const items = stage ? QUEUE.filter((q) => q.status === stage) : [];
    return {
      items,
      total: items.length,
      loading: false,
      hasMore: false,
      loadingMore: false,
      loadMore: () => {},
    };
  }

  const pages = remote.data?.pages ?? [];
  const items = pages.flatMap((page) => page.items);
  return {
    items,
    total: pages[0]?.total ?? items.length,
    loading: remote.isLoading,
    hasMore: remote.hasNextPage,
    loadingMore: remote.isFetchingNextPage,
    loadMore: () => {
      if (remote.hasNextPage && !remote.isFetchingNextPage) void remote.fetchNextPage();
    },
  };
}

/**
 * Every plan of one school week, any status - the reviewer's week browser.
 *
 * The pending queue filters by status, so a backdated plan never showed up in
 * it: one the teacher never submitted (a draft), or one already decided, were
 * both invisible to the one person who may need to reach them. This hook asks
 * `/api/queue?week=N` instead, which the server answers with the whole week,
 * and the page decides what is actionable.
 *
 * Returns `refetch` because a decision changes the row's status in place -
 * approved, returned, or submitted-on-behalf - and the list should say so
 * without a manual reload.
 *
 * `week === null` (the current queue selected) never enables the query; the
 * caller uses `useReviewQueueData` for that view, and the demo fallback below
 * would otherwise leak the bundled dataset into a synced school's screen.
 */
export function useWeekPlans(week: number | null): {
  items: QueueItem[];
  loading: boolean;
  refetch: () => Promise<unknown>;
  /**
   * False when a GPK has no supervised teachers at all: the week is not empty,
   * there is simply nobody to review. Told apart from an empty week so the
   * page can say which it is.
   */
  assigned: boolean;
} {
  const session = useSession();
  const remote = useQuery<{ items: QueueItem[]; assigned?: boolean }>({
    queryKey: ["review-week", schoolCode, session, week],
    queryFn: async () => {
      const res = await fetch(`/api/queue?week=${week}`, { credentials: "same-origin" });
      // Same rules as the queue: an expired session leaves; every other
      // failure is an empty week, never the demo data.
      if (handleExpiredSession(res.status)) return { items: [] };
      if (!res.ok) return { items: [] };
      return (await res.json()) as { items: QueueItem[]; assigned?: boolean };
    },
    // Only a real week in synced mode asks the server. In local mode there is
    // no backend, so the bundled dataset is filtered by the week each plan
    // was written for — the same substitution every demo hook makes.
    enabled: supabaseConfigured && week !== null,
    retry: false,
    staleTime: 30_000,
  });

  if (!supabaseConfigured) {
    return {
      items: week === null ? [] : QUEUE.filter((q) => weekOfIso(q.planDate) === week),
      loading: false,
      refetch: async () => undefined,
      assigned: true,
    };
  }
  if (remote.isLoading)
    return { items: [], loading: true, refetch: remote.refetch, assigned: true };
  return {
    items: remote.data?.items ?? [],
    loading: false,
    refetch: () => remote.refetch(),
    assigned: remote.data?.assigned ?? true,
  };
}

/** School compliance; falls back to the bundled demo figures in local mode. */
/**
 * School compliance for the current week, plus the six-week trend behind it.
 *
 * Local mode has no backend, so the bundled demo figures stand in - and that
 * is what local mode is. What must not happen is synced mode leaving some of
 * them standing, which is the bug this replaced: byPanel, weeks and
 * avgMinutes survived every refresh and were then read as the school's own.
 */
/**
 * School figures for a week window, plus the weeks behind them.
 *
 * Every card is derived from the *same* rows the chart draws. That is the
 * point: with the filter widening the window, a total computed from one
 * source beside a chart drawn from another is a total that can disagree with
 * the evidence next to it.
 *
 * Local mode has no backend, so the bundled demo figures stand in - and that
 * is what local mode is. What must not happen is synced mode leaving some of
 * them standing, which is the bug this replaced: byPanel, weeks and
 * avgMinutes survived every refresh and were then read as the school's own.
 */
/**
 * The school's figures - for a role that may have them.
 *
 * `enabled` is the caller's *permission*, not a loading flag. Whole-school
 * figures are a supervisor's question: a Guru Biasa's dashboard is about their
 * own week, and it says nothing about anyone else's. Passing `false` fetches
 * nothing at all - least of all the bundled demo figures, which describe a
 * different school and would be shown as this one's.
 */
/**
 * Every in-scope plan of the session, without bodies - the review tree.
 *
 * One fetch for Tahun → Guru → Minggu → Senarai, so expanding a node never
 * waits on the network. The payload stays behind: opening a plan fetches
 * that single row in full through `GET /api/rph/[id]`, which reviewers may
 * now read. Local mode maps the bundled queue the same way the week browser
 * does, with the session stamped on and the week derived from the taught date.
 */
export interface ReviewPlanLight {
  id: string;
  version: number;
  teacherId: string;
  teacherName: string;
  className: string;
  subjectName: string;
  planDate: string;
  slotTime: string | null;
  weekNo: number;
  session: string;
  status: RphStatus;
  submittedAt: string | null;
}

export function useReviewPlans(): {
  items: ReviewPlanLight[];
  loading: boolean;
  assigned: boolean;
  error: boolean;
  refetch: () => Promise<unknown>;
} {
  const session = useSession();
  const remote = useQuery<{ items: ReviewPlanLight[]; assigned?: boolean }>({
    queryKey: ["review-plans", schoolCode, session],
    queryFn: async () => {
      const res = await fetch("/api/review/plans", { credentials: "same-origin" });
      if (handleExpiredSession(res.status)) return { items: [] };
      if (!res.ok) throw new Error("Gagal memuatkan RPH");
      return (await res.json()) as { items: ReviewPlanLight[]; assigned?: boolean };
    },
    enabled: supabaseConfigured,
    retry: false,
    staleTime: 30_000,
  });

  if (!supabaseConfigured) {
    return {
      items: QUEUE.map((q) => ({
        id: q.id,
        version: q.version,
        teacherId: q.teacherName,
        teacherName: q.teacherName,
        className: q.className,
        subjectName: q.subjectName,
        planDate: q.planDate,
        slotTime: q.slotTime,
        weekNo: weekOfIso(q.planDate),
        session,
        status: q.status,
        submittedAt: null,
      })),
      loading: false,
      assigned: true,
      error: false,
      refetch: async () => undefined,
    };
  }
  if (remote.isLoading) {
    return { items: [], loading: true, assigned: true, error: false, refetch: remote.refetch };
  }
  return {
    items: remote.data?.items ?? [],
    loading: false,
    assigned: remote.data?.assigned ?? true,
    error: remote.isError,
    refetch: () => remote.refetch(),
  };
}

export function useSchoolStats(
  range?: { first: number; last: number },
  enabled = true,
): SchoolStatsView {
  const session = useSession();
  // Inside the hook, and subscribed. This used to be a module constant
  // evaluated when the bundle loaded - which is before the school's declared
  // weeks have been fetched - so a caller asking for "the current week" got the
  // term-start grid's answer while the dashboard beside it labelled the
  // declared one. `/minggu` and `/semakan` both call this with no range, so
  // their window defaults to whatever the week actually is now.
  const current = useCurrentWeek();
  const first = range?.first ?? current;
  const last = range?.last ?? current;

  const remote = useQuery<{ stats: WeekStatsRow | null; history: SchoolWeekPoint[] }>({
    queryKey: ["school-stats", schoolCode, session, first, last],
    queryFn: async () => {
      // One week *before* the range is fetched and then dropped, so a
      // single-week view still has something to state a change against.
      // Without it, "Minggu 5" could never say whether it beat week 4 -
      // week 4 was never asked for.
      const res = await fetch(`/api/stats?first=${first - 1}&last=${last}`, {
        credentials: "same-origin",
      });
      const empty = { stats: null, history: [] as SchoolWeekPoint[] };
      if (handleExpiredSession(res.status)) return empty;
      if (!res.ok) throw new Error("Gagal memuatkan statistik sekolah");
      return (await res.json()) as { stats: WeekStatsRow | null; history: SchoolWeekPoint[] };
    },
    // Not asked for at all when the role may not see it - a request that can
    // only answer 403 is a request that should never have been made.
    enabled: supabaseConfigured && enabled,
    retry: false,
    staleTime: 60_000,
  });

  /** The "nothing measured" answer: zeroes, and a rate nobody computed. */
  const empty: SchoolStatsView = {
    activeTeachers: 0,
    expected: 0,
    submitted: 0,
    approved: 0,
    returned: 0,
    compliancePct: null,
    avgMinutes: null,
    prevAvgMinutes: null,
    weeks: [],
    loading: enabled && remote.isLoading,
    error: enabled && remote.isError,
  };

  if (!enabled) return empty;

  const base: SchoolStatsView = {
    activeTeachers: SCHOOL_STATS.activeTeachers,
    expected: SCHOOL_STATS.weeks[0]?.expected ?? 0,
    submitted: SCHOOL_STATS.submitted,
    approved: SCHOOL_STATS.approved,
    returned: SCHOOL_STATS.returned,
    compliancePct: SCHOOL_STATS.compliancePct,
    avgMinutes: SCHOOL_STATS.avgMinutes,
    prevAvgMinutes: null,
    weeks: SCHOOL_STATS.weeks,
    loading: remote.isLoading,
  };

  // Local mode has no backend, so the bundled figures *are* the data - and
  // local mode is a demo by construction.
  if (!supabaseConfigured) return base;

  // Synced mode with nothing to answer: still loading, an expired session, or
  // a failed request. The bundled figures describe a different school and must
  // not be shown as this one's, which is the leak this hook's own docblock
  // promises cannot happen. Zeroes and a null rate read as "nothing measured
  // yet"; 42 teachers at 88.6% read as a term that already went well.
  if (!remote.data?.stats) return empty;

  const all = remote.data.history;
  const weeks = all.filter((w) => w.week >= first && w.week <= last);
  const before = all.find((w) => w.week === first - 1);

  const sum = (pick: (w: SchoolWeekPoint) => number) =>
    weeks.reduce((total, w) => total + pick(w), 0);

  // Mean of the *weekly* averages, not of the plans: the RPC returns a
  // per-week figure and nothing to weight it by. Averaging averages is a
  // legitimate statistic and is what the card's sub-label says it is, but it
  // is not "the average plan", so it is not presented as one.
  const timed = weeks.filter((w) => w.avgMinutes !== null);
  const mean =
    timed.length === 0
      ? null
      : timed.reduce((total, w) => total + (w.avgMinutes ?? 0), 0) / timed.length;

  // The headcount for the roster, and what the school actually owes - they
  // stopped being the same number when the denominator was fixed. The
  // teaching headcount, not a tally of who has submitted.
  const teachers = weeks[0]?.teachers ?? 0;
  const required = sum((w) => w.expected);

  return {
    activeTeachers: teachers,
    expected: required,
    submitted: sum((w) => w.submitted),
    approved: sum((w) => w.approved),
    returned: sum((w) => w.returned),
    // Approved plans against the RPH the school owes across this window: the
    // school's own weekly rule × the teachers × the weeks in view. Dividing by
    // the headcount alone is what made a finished week read as 500%, and a
    // school with two teachers and six approved plans between them as 300%.
    // Capped at 100 for the same reason the SQL caps it - handing in more than
    // the week requires has met the requirement, not exceeded it - and the
    // counts on the same card still say exactly how many were approved.
    // Null rather than zero when there is no denominator: a school with no
    // active Guru Biasa has not scored 0%, it has not been scored.
    compliancePct:
      required === 0 || weeks.length === 0
        ? null
        : Math.min(100, Math.round((sum((w) => w.approved) / required) * 1000) / 10),
    // Null, not zero: a window with no decided plan has not stopped its
    // clock, and "0 minit" would read as a school that decided instantly.
    avgMinutes: mean,
    prevAvgMinutes: before?.avgMinutes ?? null,
    weeks,
    loading: remote.isLoading,
  };
}
