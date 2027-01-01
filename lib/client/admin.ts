import { handleExpiredSession } from "@/lib/client/auth-session";
import type { CalendarAnchor } from "@/lib/config";
import type { Curriculum, Jawatan, MemberRole } from "@/lib/types";

/**
 * Typed calls into `/api/admin/*` and the two reference-data endpoints.
 *
 * Kept in one place because every one of them does the same three things and
 * gets them wrong in the same way when they are inlined: it must send the
 * session cookie, it must turn a non-2xx into a *Malay* message a school
 * administrator can act on (the server already returns one - the job here is
 * not to swallow it), and it must send the user to /login when the cookie has
 * expired rather than rendering an empty table that looks like "no accounts".
 *
 * Every endpoint under `/api/admin` is gated twice - `requireAdministrator` in
 * the route, `has_role(..., 'pentadbir')` inside the function - so a failure
 * here is rarely authorization. It is almost always the message worth showing.
 */

/** Every route answers with `{ error }` on failure; this is that, or a fallback. */
async function request<T>(path: string, init?: RequestInit): Promise<T> {
  const res = await fetch(path, {
    credentials: "same-origin",
    ...init,
    headers: { "content-type": "application/json", ...init?.headers },
  });

  if (handleExpiredSession(res.status)) throw new Error("Sesi tamat");

  const body: unknown = await res.json().catch(() => null);
  if (!res.ok) {
    const message =
      body && typeof body === "object" && "error" in body
        ? String((body as { error: unknown }).error)
        : "";
    throw new Error(message || `Gagal (${res.status})`);
  }
  return body as T;
}

const json = (body: unknown): RequestInit => ({ method: "POST", body: JSON.stringify(body) });
const patch = (body: unknown): RequestInit => ({ method: "PATCH", body: JSON.stringify(body) });

/* ── Accounts ─────────────────────────────────────────────────────────────── */

export interface Member {
  user_id: string;
  username: string;
  full_name: string;
  email: string | null;
  role: MemberRole;
  /**
   * The office this person holds, printed on the cover sheet's JAWATAN row.
   *
   * `null` is a real state - "nobody has set this yet" - and the picker shows
   * it as "belum ditetapkan" rather than pretending a value exists.
   */
  jawatan: Jawatan | null;
  is_active: boolean;
  last_login_at: string | null;
  locked_until: string | null;
  failed_logins: number;
  password_changed_at: string | null;
  /**
   * Who supervises this member's plans, and their name for display.
   *
   * `null` is a real state, not "not loaded": a teacher with no supervisor is
   * visible only to a Guru Besar, and the accounts screen has to say so rather
   * than look like the field simply did not arrive.
   */
  supervisor_id: string | null;
  supervisor_name: string | null;
}

export interface NewAccount {
  username: string;
  fullName: string;
  role: MemberRole;
  /** May be `null`: the office can be set later from the accounts table. */
  jawatan: Jawatan | null;
  email: string | null;
  password: string;
}

export const listMembers = () => request<{ items: Member[] }>("/api/admin/accounts");

export const createAccount = (body: NewAccount) =>
  request<{ ok: boolean; userId: string }>("/api/admin/accounts", json(body));

/** Role + active flag together - `admin_set_member` writes both or neither. */
export const setMember = (userId: string, role: MemberRole, isActive: boolean) =>
  request<{ ok: boolean }>("/api/admin/accounts", patch({ userId, role, isActive }));

/**
 * The office printed under the signer's name on the cover sheet, or `null` to
 * clear it. Its own PATCH branch because it is not a permission change: SQL
 * accepts it only when it fits the account's role, and the refusal comes back
 * as the message shown in the toast.
 */
export const setJawatan = (userId: string, jawatan: Jawatan | null) =>
  request<{ ok: boolean }>("/api/admin/accounts", patch({ userId, jawatan }));

/**
 * The name printed on every RPH this person writes, and the address Google
 * sign-in links to on a first visit. Sent together - a name without the
 * address it corrects is half an edit, and the server refuses one without the
 * other for exactly that reason.
 */
export const setProfile = (userId: string, fullName: string, email: string | null) =>
  request<{ ok: boolean }>("/api/admin/accounts", patch({ userId, fullName, email }));

export const resetPassword = (userId: string, password: string) =>
  request<{ ok: boolean }>("/api/admin/accounts", patch({ userId, password }));

export const unlockMember = (userId: string) =>
  request<{ ok: boolean }>("/api/admin/accounts", patch({ userId, unlock: true }));

/**
 * Assign the GPK who supervises a teacher, or clear the assignment.
 *
 * This is the switch that decides which plans that GPK can see, so SQL has the
 * last word: a supervisor must be an active GPK or Guru Besar, and nobody
 * supervises themselves. Errors from those checks surface through the toast.
 */
export const setSupervisor = (userId: string, supervisorId: string | null) =>
  request<{ ok: boolean }>("/api/admin/accounts", patch({ userId, supervisorId }));

/* ── Classes ──────────────────────────────────────────────────────────────── */

export interface ClassRow {
  id: string;
  nama: string;
  tahun: number | null;
  tingkatan: number | null;
  is_active: boolean;
  doc_count: number;
}

export const listAdminClasses = () =>
  request<{ items: ClassRow[]; session: string }>("/api/admin/classes");

export const getClassCarry = () =>
  request<{ fromSession: string | null; count: number }>("/api/admin/classes/carry-forward");

export const carryClasses = (fromSession: string) =>
  request<{ ok: boolean; fromSession: string; copied: number; skipped: number }>(
    "/api/admin/classes/carry-forward",
    json({ fromSession }),
  );

export const createClass = (body: { nama: string; tahun: number | null; session: string }) =>
  request<{ ok: boolean; id: string }>("/api/classes", json(body));

export const setClass = (body: {
  id: string;
  nama: string;
  tahun: number | null;
  session: string;
  isActive: boolean;
}) => request<{ ok: boolean }>("/api/classes", patch(body));

/* ── Subjects ─────────────────────────────────────────────────────────────── */

export interface SubjectRow {
  code: string;
  nama: string;
  curriculum: Curriculum;
  is_active: boolean;
  doc_count: number;
}

export const listAdminSubjects = () => request<{ items: SubjectRow[] }>("/api/admin/subjects");

export const createSubject = (body: { code: string; nama: string; curriculum: Curriculum }) =>
  request<{ ok: boolean }>("/api/admin/subjects", json(body));

export const setSubject = (code: string, isActive: boolean) =>
  request<{ ok: boolean }>("/api/admin/subjects", patch({ code, isActive }));

/**
 * What a subject is called and which syllabus it belongs to. The code is not
 * part of it: every plan written against the subject points at that, so it is
 * shown read-only in the dialog rather than offered as a field.
 */
export const editSubject = (body: { code: string; nama: string; curriculum: Curriculum }) =>
  request<{ ok: boolean }>("/api/admin/subjects", patch(body));

/* ── Settings ─────────────────────────────────────────────────────────────── */

/**
 * The school's identity - what `/pentadbiran` edits and what the login screen,
 * sidebar, breadcrumb and printed RPH then show everywhere.
 *
 * `PATCH` takes a `FormData`, not JSON, because the crest rides along as a file.
 * Setting `content-type` here would clobber the multipart boundary the browser
 * generates, so this one bypasses `request()` rather than reusing it.
 */
export const getSchool = () => request<{ school: SchoolIdentity | null }>("/api/admin/school");

export async function setSchool(form: FormData): Promise<{ school: SchoolIdentity | null }> {
  const res = await fetch("/api/admin/school", {
    method: "PATCH",
    credentials: "same-origin",
    body: form,
  });
  if (handleExpiredSession(res.status)) throw new Error("Sesi tamat");
  const body: unknown = await res.json().catch(() => null);
  if (!res.ok) {
    const message =
      body && typeof body === "object" && "error" in body
        ? String((body as { error: unknown }).error)
        : "";
    throw new Error(message || `Gagal (${res.status})`);
  }
  return body as { school: SchoolIdentity | null };
}

export interface SchoolIdentity {
  id: string;
  kod_sekolah: string;
  nama: string;
  level: string;
  ppd: string | null;
  jpn: string | null;
  motto: string | null;
  logo_url: string | null;
}

export interface SchoolSetting {
  current_session: string;
  submit_weekday: number;
  submit_time: string;
  require_complete: boolean;
  /**
   * How many RPH one teacher owes in a week - five for a school that runs
   * Monday to Friday. This is what "pematuhan sekolah" divides by, so it is
   * the school's rule rather than a constant in the code.
   */
  rph_per_week: number;
}

export interface SchoolInfo {
  id: string;
  kod_sekolah: string;
  nama: string;
  level: string;
  ppd: string | null;
  jpn: string | null;
}

export const getSettings = () =>
  request<{ setting: SchoolSetting | null; school: SchoolInfo | null }>("/api/admin/settings");
export const setSettings = (body: {
  submitWeekday: number;
  submitTime: string;
  requireComplete: boolean;
  currentSession?: string;
  rphPerWeek: number;
}) => request<{ ok: boolean }>("/api/admin/settings", patch(body));

/* ── Calendar ─────────────────────────────────────────────────────────────── */

/** One `academic_calendar` row - a week number, the Monday it belongs to. */
export interface CalendarRow {
  session: string;
  week_no: number;
  start_date: string;
  end_date: string;
  label: string | null;
}

/**
 * `CalendarRow`s as the calendar store wants them.
 *
 * The row is the table's shape and the anchor is `lib/config`'s, and the
 * difference matters in exactly three places - the boot fetch, this tab's own
 * refresh, and the cascade preview. Doing it in one place means no caller can
 * forget which field is called what.
 */
export const toAnchors = (rows: readonly CalendarRow[]): CalendarAnchor[] =>
  rows.map((row) => ({
    weekNo: row.week_no,
    startDate: row.start_date,
    label: row.label,
  }));

/**
 * The declared weeks, for whoever is signed in.
 *
 * Every screen needs these once a calendar override exists, so this is the one
 * calendar call that is not under `/api/admin` - the tab that *edits* them
 * uses `getAdminCalendar` below.
 */
export const getCalendar = async (): Promise<CalendarAnchor[]> => {
  const body = await request<{ anchors: CalendarRow[] }>("/api/calendar");
  return toAnchors(body.anchors);
};

/** What the tab renders: the rows, and the session they were written for. */
export const getAdminCalendar = () =>
  request<{ anchors: CalendarRow[]; session: string | null }>("/api/admin/calendar");

/**
 * Declare (or redeclare) the week a Monday belongs to.
 *
 * `fromWeekNo` is what makes it an edit rather than an addition: the server
 * passes it to the RPC, which removes that row in the same transaction so two
 * anchors cannot end up claiming one date.
 */
export const setCalendarWeek = (body: {
  weekNo: number;
  startDate: string;
  endDate: string;
  label?: string | null;
  fromWeekNo?: number | null;
}) => request<{ ok: boolean }>("/api/admin/calendar", patch(body));

/** Hand a week back to the automatic assignment. */
export const clearCalendarWeek = (weekNo: number) =>
  request<{ ok: boolean }>(`/api/admin/calendar?weekNo=${weekNo}`, { method: "DELETE" });
