"use client";

import { useQuery, useQueryClient } from "@tanstack/react-query";
import { ArrowLeft, Check, ChevronDown, Copy, Download, FileDown, Save } from "lucide-react";
import Link from "next/link";
import { useParams, useRouter } from "next/navigation";
import * as React from "react";
import { toast } from "sonner";
import type { SignaturePayload } from "@/app/api/rph/[id]/signature/route";
import type { DocumentRow } from "@/app/api/rph/route";
import { FeedbackNotes } from "@/components/rph/feedback-notes";
import { ReviewHistory } from "@/components/rph/review-history";
import { RphPaper } from "@/components/rph/rph-paper";
import { StatusBadge } from "@/components/rph/status-badge";
import { useUser } from "@/components/shell/user-context";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { FieldError, Input, Label, Select, Textarea } from "@/components/ui/field";
import { HelpHint } from "@/components/ui/help-hint";
import { Progress } from "@/components/ui/progress";
import { handleExpiredSession } from "@/lib/client/auth-session";
import { cn } from "@/lib/cn";
import {
  currentWeek,
  mytIso,
  schoolCode,
  supabaseConfigured,
  weekExists,
  weekMondayIso,
  weekOfIso,
} from "@/lib/config";
import { longDate, schoolDays, weekOptions } from "@/lib/date";
import { db, findByNaturalKey } from "@/lib/db";
import { useCalendarReady } from "@/lib/hooks/use-calendar";
import { useSchool } from "@/lib/hooks/use-school";
import { useSchoolClasses, useSchoolSubjects } from "@/lib/hooks/use-school-data";
import { useSession } from "@/lib/hooks/use-session";
import { useSignature } from "@/lib/hooks/use-signature";
import { ms } from "@/lib/i18n/ms";
import { takeImport } from "@/lib/import/pending";
import { ownerId } from "@/lib/owner";
import { toLocalPlan } from "@/lib/rph-doc";
import {
  aktivitiFromText,
  aktivitiToText,
  completeness,
  emptyPayload,
  isDskpExemptSubject,
  normalisePayload,
  type RphPayload,
  stepStatus,
} from "@/lib/schemas/rph";
import { currentSession } from "@/lib/session";
import { payloadHash, verifySignature } from "@/lib/signature";
import type { RphDocument } from "@/lib/types";

/**
 * Download the plan as a KPM-formatted DOCX from /api/export.
 *
 * The route is pure JS (`docx`) so it works in local mode too - no Supabase
 * involved. An approved plan is never exported without a verified seal: a
 * fallback print would produce the same unsealed paper with no warning.
 */
/**
 * The seal for an exported plan, or null.
 *
 * Verified here rather than passed through. The exported file is the artefact
 * most likely to reach someone who cannot ask the app about it, so the printed
 * signature has to be one this process actually checked - and an unverifiable
 * one is dropped rather than rendered, since a seal that cannot be confirmed
 * must not appear to confirm anything.
 */
async function loadSeal(documentId: string, payload: unknown) {
  try {
    const res = await fetch(`/api/rph/${documentId}/signature`, {
      credentials: "same-origin",
    });
    if (!res.ok) return null;
    const { signature } = (await res.json()) as { signature: SignaturePayload | null };
    if (!signature) return null;

    const envelope = signature.envelope as { hash?: unknown };
    const matches = envelope.hash === (await payloadHash(payload));
    const verified = await verifySignature(
      signature.publicKey,
      signature.envelope,
      signature.signature,
    );
    return matches && verified ? signature : null;
  } catch {
    // No seal is better than a failed export: the document is still correct,
    // it simply prints the blank reviewer line.
    return null;
  }
}

async function exportDocx(doc: RphDocument): Promise<void> {
  try {
    const seal = await loadSeal(doc.id, doc.payload);
    if (doc.status === "approved" && !seal) {
      toast.error(
        "RPH ini telah disahkan tetapi tandatangannya tidak dapat disemak. Eksport dibatalkan.",
      );
      return;
    }
    const res = await fetch("/api/export", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        document_id: doc.id,
        payload: doc.payload,
        session: doc.session,
        planDate: doc.planDate,
        className: doc.classNames.join(", "),
        subjectName: doc.subjectName,
        signerName: seal?.signerName ?? undefined,
        signerTitle: seal?.signerTitle ?? undefined,
        signedAt: seal?.signedAt ?? undefined,
        signatureAlg: seal?.alg ?? undefined,
        signatureKey: seal?.publicKey ?? undefined,
      }),
      signal: AbortSignal.timeout(20_000),
    });
    if (!res.ok) throw new Error(`export failed: ${res.status}`);

    const blob = await res.blob();
    const url = URL.createObjectURL(blob);
    const a = document.createElement("a");
    a.href = url;
    // The joined class label names the file; slashes in it would eat the name.
    a.download = `RPH-${doc.classNames.join(", ").replace(/[\\/:*?"<>|\s]+/g, "-")}-${doc.subjectName.replace(/[\\/:*?"<>|\s]+/g, "-")}-${doc.planDate}.docx`;
    document.body.appendChild(a);
    a.click();
    a.remove();
    URL.revokeObjectURL(url);
    toast.success("RPH dimuat turun sebagai DOCX");
  } catch (error) {
    // Printing here would be the same unsealed document with no warning, so a
    // failed export is reported rather than quietly routed through print.
    toast.error(`Eksport gagal: ${error instanceof Error ? error.message : "ralat rangkaian"}`);
  }
}

const STEPS = [
  { key: "profil", title: ms.editor.step1, sub: ms.editor.step1sub },
  { key: "dskp", title: ms.editor.step2, sub: ms.editor.step2sub },
  { key: "pdpc", title: ms.editor.step3, sub: ms.editor.step3sub },
  { key: "refleksi", title: ms.editor.step4, sub: ms.editor.step4sub },
] as const;

/** One fixable gap, phrased as a sentence and tied to the section that holds it. */
interface Note {
  section: number;
  field?: string;
  text: string;
  /**
   * `blocking` notes mirror the four 25-point checks in `completeness()` -
   * there is no open blocking note exactly when the score is 100, so the
   * badge, the meter and this list can never contradict each other.
   *
   * Non-blocking notes come from `stepStatus()`, which is deliberately
   * stricter (the stepper and the reviewer checklist also want the activity's
   * *murid* column filled) but is not part of the submit gate. They are shown
   * muted so a green "Sedia dihantar" can coexist with a useful nudge.
   */
  blocking: boolean;
}

function notes(payload: RphPayload, dskpExempt = false): Note[] {
  const has = (s?: string) => !!s?.trim();
  const out: Note[] = [];
  const add = (n: Note) => {
    out.push(n);
  };

  if (!dskpExempt) {
    if (!has(payload.standard_kandungan))
      add({ section: 1, field: "f-188949", text: ms.editor.missing.sk, blocking: true });
    if (!has(payload.standard_pembelajaran))
      add({ section: 1, field: "f-907255", text: ms.editor.missing.sp, blocking: true });
    if (!has(payload.objektif))
      add({ section: 1, field: "f-675227", text: ms.editor.missing.objektif, blocking: true });
    // Bahagian 2 with objektif, matching the printed form - not bahagian 3.
    if (!has(payload.kriteria_kejayaan))
      add({
        section: 1,
        field: "f-kriteria",
        text: ms.editor.missing.kriteria,
        blocking: true,
      });
  }
  // An activity list whose first entry is a blank separator is not an empty
  // list - asking for "at least one" is not the same as asking for "the first".
  if (!payload.aktiviti.some((a) => has(a.nama)))
    add({ section: 2, text: ms.editor.missing.noAktiviti, blocking: true });
  if (!has(payload.refleksi))
    add({ section: 3, field: "f-270580", text: ms.editor.missing.refleksi, blocking: true });

  return out;
}

/** What `?copy=` and `?reuse=` preload into the plan that does not exist yet. */
interface SeedSource {
  payload: RphPayload;
  subjectCode?: string;
  subjectName?: string;
  /** The classes the copied plan covered - they belong to the same school. */
  classIds?: string[];
  /** The slot the lesson was written for, when the source is a filed plan. */
  slotTime?: string;
  slotTimeEnd?: string;
}

/**
 * Load the source for an unsaved plan, or `null` for a plain blank one.
 *
 * Every failure path returns `null` rather than throwing: a plan someone
 * else has since removed, or a week with nothing in it, should open an empty
 * editor - not an error page for a convenience feature.
 */
async function loadSeed(copyId?: string, reuse?: boolean): Promise<SeedSource | null> {
  // `?copy=` is the most specific thing a URL can name - one exact plan the
  // teacher picked from their archive a moment ago - so it wins over
  // last week's best plan if a hand-typed URL ever carries both.
  if (copyId) {
    try {
      // The server only ever returns the caller's own rows, so a hand-edited
      // URL naming a colleague's plan 404s rather than leaking it.
      const doc = supabaseConfigured
        ? await fetchOwnPlan(copyId)
        : await db.documents.get(copyId);
      // The harness still checks ownership client-side: its store is shared
      // by every account on the browser, unlike the server's scoped read.
      if (!doc || (!supabaseConfigured && doc.ownerId !== ownerId())) return null;
      return {
        payload: normalisePayload(doc.payload),
        subjectCode: doc.subjectCode,
        subjectName: doc.subjectName,
        classIds: doc.classIds,
        slotTime: doc.slotTime,
        slotTimeEnd: doc.slotTimeEnd,
      };
    } catch {
      return null;
    }
  }

  if (reuse) {
    try {
      const docs = supabaseConfigured
        ? (await fetchOwnPlans()).filter((d) => d.session === currentSession())
        : await db.documents
            .where("[ownerId+session]")
            .equals([ownerId(), currentSession()])
            .toArray();
      // The newest *written* plan from last week - an untouched blank from a
      // previous "RPH baharu" would seed this one with nothing at all.
      const source = docs
        .filter(
          (d) =>
            d.weekNo === currentWeek() - 1 &&
            completeness(d.payload, d.subjectCode, d.subjectName) > 0,
        )
        .sort((a, b) => (a.planDate < b.planDate ? 1 : -1))[0];
      if (!source) return null;
      return {
        payload: source.payload,
        subjectCode: source.subjectCode,
        subjectName: source.subjectName,
      };
    } catch {
      return null;
    }
  }

  return null;
}

/** One own plan by id, or `null` when it is not ours to copy. */
async function fetchOwnPlan(id: string): Promise<RphDocument | null> {
  const res = await fetch(`/api/rph/${encodeURIComponent(id)}`, { credentials: "same-origin" });
  if (!res.ok) return null;
  const body = (await res.json()) as { item?: DocumentRow };
  return body.item ? toLocalPlan(body.item) : null;
}

/** All of the caller's own plans, newest first. */
async function fetchOwnPlans(): Promise<RphDocument[]> {
  const res = await fetch("/api/rph", { credentials: "same-origin" });
  if (!res.ok) return [];
  const body = (await res.json()) as { items?: DocumentRow[] };
  return (body.items ?? []).map(toLocalPlan);
}

export function RphEditor({ docId }: { docId?: string }) {
  const router = useRouter();
  const params = useParams();
  const id = docId ?? (typeof params.id === "string" ? params.id : undefined);

  /**
   * The stored plan, if this URL names one.
   *
   * The server is the only copy: in a synced deployment the row comes from
   * `/api/rph/[id]`; in the offline dev harness it comes from IndexedDB, where
   * the demo seed lives. Either way nothing is written until the teacher
   * presses Simpan - opening the penyunting must never leave a document
   * behind that nobody chose to write.
   *
   * The discriminated return matters: `undefined` alone can't tell "still
   * loading" apart from "document doesn't exist", and showing a teacher a
   * bogus "not found" while the store is warming up is a real bug.
   */
  const queryClient = useQueryClient();
  const stored = useQuery({
    // The session is not part of this key: the row carries its own session
    // and the server scopes to the caller, so a year rollover cannot serve
    // last year's plan for this id - ids are unique.
    queryKey: ["rph-plan", id ?? "new"],
    queryFn: async (): Promise<{ state: "ok"; doc: RphDocument } | { state: "missing" }> => {
      // The id is always set here (`enabled` below); this is the type
      // checker's way of knowing it, not a runtime branch.
      const docId = id as string;
      if (!supabaseConfigured) {
        // Development harness only: the demo seed lives in IndexedDB and
        // there is no server to ask.
        const doc = await db.documents.get(docId);
        // Normalised on read. Dexie holds whatever was saved, and a plan
        // written before the template reshape carries no `kriteria_kejayaan`
        // - which is how opening an existing RPH from the archive crashed the
        // editor on the first field that assumed it existed.
        return doc
          ? { state: "ok" as const, doc: { ...doc, payload: normalisePayload(doc.payload) } }
          : { state: "missing" as const };
      }
      const res = await fetch(`/api/rph/${encodeURIComponent(docId)}`, {
        credentials: "same-origin",
      });
      if (handleExpiredSession(res.status)) {
        window.location.assign("/login");
        return { state: "missing" as const };
      }
      if (res.status === 404) return { state: "missing" as const };
      if (!res.ok) throw new Error(`Gagal membuka RPH (${res.status})`);
      const body = (await res.json()) as { item: DocumentRow };
      return { state: "ok" as const, doc: toLocalPlan(body.item) };
    },
    enabled: !!id,
    retry: 1,
    staleTime: 30_000,
  });

  /** No id is "not saved yet", not "nothing here" - and needs no request. */
  const found:
    | { state: "unsaved" }
    | { state: "ok"; doc: RphDocument }
    | { state: "missing" }
    | undefined = !id
    ? ({ state: "unsaved" } as const)
    : stored.isLoading
      ? undefined
      : (stored.data ?? { state: "missing" as const });

  const persisted = found !== undefined && found.state === "ok" ? found.doc : undefined;
  /**
   * A plan the teacher no longer owns the text of.
   *
   * `submitted` belongs to the reviewer until they return it, and `approved`
   * is a sealed record. Neither may be edited here; the inputs are disabled and
   * the write callbacks refuse even if something dispatches a change anyway.
   */
  const locked = persisted?.status === "submitted" || persisted?.status === "approved";

  const { items: classes, loading: classesLoading } = useSchoolClasses();
  const { items: subjects, loading: subjectsLoading } = useSchoolSubjects();

  /**
   * A document that exists only in React state - no id in the URL, no row in
   * the database. Nothing is written until the teacher presses Simpan.
   *
   * It becomes real when the teacher presses Simpan, and not before. Seeded
   * once the class list has arrived, because every class in `class_ids` must be
   * one the server checks against the caller's school and session: inventing a
   * placeholder would produce a plan that looks saved and is rejected on
   * submit.
   */
  const [pending, setPending] = React.useState<RphDocument | null>(null);
  const [seeded, setSeeded] = React.useState(false);
  /**
   * A slot clash, kept on screen instead of navigating away.
   *
   * The teacher's text lives only in this component until a save lands; pushing
   * them into the existing plan threw it away. The banner offers that plan as a
   * choice, not as a surprise.
   */
  const [conflict, setConflict] = React.useState<{ id: string; message: string } | null>(null);
  /**
   * Whether the calendar has been answered for.
   *
   * It does two jobs, and both need the same subscription. `weekOptions()`
   * below is built from the store, so a declaration landing after mount has to
   * re-render this component to reach the picker. And the seeding effect waits
   * for it, because that effect *chooses* the week a new plan files under
   * rather than merely displaying it - stamping one before the school's
   * declarations arrived would file it on the term-start grid whatever the
   * school had said, and nothing later corrects that.
   */
  const calendarReady = useCalendarReady();

  React.useEffect(() => {
    const cls = classes[0];
    const subject = subjects[0];
    // Both lists, not only the class. A plan stamped with a subject code the
    // school does not have is refused on every save, so waiting for the list
    // is the difference between a saved plan and one that queues forever with
    // a bundled "MAT" under its name. Local mode has both from its fixtures;
    // synced mode re-runs this when they arrive.
    //
    // And the calendar: seeding *decides* which week this plan files under, so
    // it waits for the school's answer rather than guessing at the term-start
    // grid and stamping a number nothing can later correct. The wait is a
    // skipped pass, not a spinner - nothing renders from `pending` yet.
    if (id || seeded || !subject || !cls || !calendarReady) return;

    let cancelled = false;
    void (async () => {
      const params = new URLSearchParams(window.location.search);
      // An imported .docx wins over last week's plan: the teacher chose that
      // file moments ago, which is more specific than anything else that
      // could be offered here.
      const imported = takeImport();
      // `loadSeed` is skipped entirely when an import is present, so the two
      // never both contribute a field and leave the teacher wondering which
      // one a value came from.
      const loaded =
        imported != null
          ? null
          : await loadSeed(params.get("copy") ?? undefined, params.get("reuse") === "1");
      if (cancelled) return;

      // Which week this plan files under. `/arkib` links here with `?week=`
      // so a missed week can be filled in; anything else - absent, nonsense,
      // or a week the school has not reached - lands on the week at hand.
      // The date follows the week, so the two can never disagree: this week
      // opens on today, an earlier one on its Monday.
      const asked = Number(params.get("week"));
      const thisWeek = currentWeek();
      // `weekExists` as well as `<= thisWeek`: a week number the school has
      // renumbered away has no dates of its own, and stamping it anyway would
      // give this plan a `week_no` its own `plan_date` disagrees with - the
      // archive offers only weeks that exist, and a hand-typed URL should not
      // be able to undo that.
      const week =
        Number.isInteger(asked) && asked >= 1 && asked <= thisWeek && weekExists(asked)
          ? asked
          : thisWeek;

      const now = Date.now();
      // A copied plan brings its own classes; they are kept only while every
      // one still belongs to this school's list - a class deleted since the
      // source was written would leave the plan stamped with an id the server
      // refuses on every flush. A blank plan starts with none ticked: the
      // teacher chooses in step 1, and a save with none is refused.
      const classIds = (loaded?.classIds ?? []).filter((cid) =>
        classes.some((c) => c.id === cid),
      );
      const classNames = classIds.map((cid) => classes.find((c) => c.id === cid)?.nama ?? "");
      setPending({
        id:
          typeof crypto !== "undefined" && "randomUUID" in crypto
            ? crypto.randomUUID()
            : `local-${now}`,
        schoolCode,
        ownerId: ownerId(),
        // Step 1 ticks classes - none is the default, and the teacher ticks
        // what this plan covers. One plan, one review, one sheet - however
        // many classes it covers.
        classIds,
        classNames,
        subjectCode: loaded?.subjectCode ?? subject.code,
        subjectName: loaded?.subjectName ?? subject.nama,
        session: currentSession(),
        weekNo: week,
        planDate:
          week === currentWeek() ? mytIso() : (schoolDays(week)[0] ?? weekMondayIso(week)),
        slotTime: imported?.slotTime ?? loaded?.slotTime ?? "07:30",
        slotTimeEnd: imported?.slotTimeEnd ?? loaded?.slotTimeEnd ?? "12:40",
        status: "draft",
        // A copied plan or last week's plan arrives *here*, not in
        // the database - readable, editable and discardable before anything
        // exists.
        payload: imported?.payload ?? loaded?.payload ?? emptyPayload(),
        version: 1,
        clientUpdatedAt: now,
        createdAt: now,
      });
      setSeeded(true);
    })();

    return () => {
      cancelled = true;
    };
  }, [id, seeded, classes, subjects, calendarReady]);

  /** What is on screen: unsaved edits, a stored plan, or a blank slate. */
  const [overlay, setOverlay] = React.useState<RphDocument | null>(null);
  const live = overlay ?? persisted ?? pending;
  /** Unsaved changes to a stored plan exist - Simpan is the only writer. */
  const dirty = overlay !== null;

  // The school year the preview prints - server-resolved, so the paper shows
  // the same year the plan will be filed under.
  const session = useSession();
  const school = useSchool();

  const [saving, setSaving] = React.useState(false);

  // ── Tier B: the gated wizard became four collapsible sections ────────────
  /** Which tab owns the narrow layout; ignored at `xl` where both columns dock. */
  const [tab, setTab] = React.useState<"form" | "preview">("form");
  /** Docked preview visibility on wide screens (persisted). */
  const [dockOpen, setDockOpen] = React.useState(true);
  /** Which section the nav marks as current. */
  const [active, setActive] = React.useState(0);
  /** `null` = no choice yet, so we open the first section that still needs work. */
  const [openSet, setOpenSet] = React.useState<ReadonlySet<number> | null>(null);
  /** Height of the app topbar - content-driven, so it cannot be a magic number. */
  const [topInset, setTopInset] = React.useState(64);
  /** Phone-width: only one section open at a time (measured after mount). */
  const [narrow, setNarrow] = React.useState(false);
  /** Stored-section preference consumed exactly once per document. */
  const [resumed, setResumed] = React.useState(false);
  /** Stable across every write to this row - safe as an effect dependency. */
  const liveId = live?.id;

  /**
   * What the teacher has typed, held *synchronously*.
   *
   * `live` only changes when React state does, so a render landing between
   * two fast keystrokes would otherwise restore the older stored value - and
   * React resets a controlled input to its prop, which discards the characters
   * typed since. Tracing this showed `SLOW typing: ok / FAST typing: lost`.
   * The draft makes the keystroke the source of truth; the store is what it
   * lands in only once Simpan is pressed.
   */
  const [draft, setDraft] = React.useState<RphPayload | null>(null);
  const payload = draft ?? live?.payload ?? emptyPayload();
  /** The newest payload, readable from callbacks without a stale closure. */
  const payloadRef = React.useRef(payload);
  payloadRef.current = payload;

  /**
   * The seal, if this plan has one.
   *
   * Keyed on the *persisted* id: an unsaved plan cannot have been sealed by
   * anyone, so asking would be a request for a document that does not exist.
   * `payload` rather than `deferredPayload` so the verification compares
   * against what is actually on screen, not what React has caught up to.
   */
  const signature = useSignature(persisted?.id, payload);
  // The plan being edited is always the signed-in teacher's own, so the
  // printed NAMA comes from the session rather than from a stored owner id -
  // and never from a default, which is how the preview ended up naming every
  // teacher "Nurul Aisyah binti Rahim".
  const me = useUser();

  /**
   * The A4 preview is a couple of hundred nodes; deferring it lets React paint
   * the field you are typing in first and catch the document up a beat later.
   * A hook, so it lives with the others - before the loading guards.
   */
  const deferredPayload = React.useDeferredValue(payload);

  // A different document is a different draft. The effect only re-runs when
  // the id changes, so this can never clobber something being typed.
  React.useEffect(() => {
    if (liveId) {
      setDraft(null);
      setOverlay(null);
      setConflict(null);
    }
  }, [liveId]);

  const update = React.useCallback(
    (patch: Partial<RphDocument>) => {
      if (!live || locked) return;

      const next: RphDocument = {
        ...live,
        ...patch,
        payload: payloadRef.current,
        clientUpdatedAt: Date.now(),
      };

      // An unsaved plan is edited in memory only: nothing is written anywhere
      // until the teacher presses Simpan - opening the penyunting must never
      // leave a document behind that nobody chose to write.
      if (!persisted) {
        setPending(next);
        return;
      }

      // A stored plan is edited in memory too, until Simpan perubahan is
      // pressed. Writing through on every keystroke would turn typing into
      // network requests; the overlay keeps keystrokes instant and the save
      // a single explicit write.
      setOverlay(next);
    },
    // `persisted` (not `live`) decides the branch: an overlay must not send
    // the next keystroke down the unsaved path.
    [live, persisted, locked],
  );

  /**
   * The one action that turns a blank slate into a document.
   *
   * Everything above deliberately does not do this - which is the whole point
   * of the change. A teacher who opens the penyunting, changes their mind and
   * navigates away must leave nothing behind: no empty draft in the dashboard,
   * no orphan row for a reviewer. Pressing Simpan is what says "this is a plan".
   */
  const [creating, setCreating] = React.useState(false);
  const savePlan = React.useCallback(async () => {
    if (!pending || persisted || creating) return;
    setCreating(true);
    try {
      const draft = { ...pending, payload: payloadRef.current };

      if (!supabaseConfigured) {
        // Development harness: Dexie *is* the database. Same overlap rule as
        // the server enforces below, so the demo behaves like the deployment.
        const clash = await findByNaturalKey(
          draft.ownerId,
          draft.classIds,
          draft.subjectCode,
          draft.session,
          draft.weekNo,
          draft.planDate,
        );
        if (clash && clash.id !== draft.id) {
          const message = `Anda sudah mempunyai RPH untuk ${
            clash.classNames[clash.classIds.findIndex((c) => draft.classIds.includes(c))] ?? ""
          } · ${draft.subjectName} pada ${draft.planDate}.`;
          setConflict({ id: clash.id, message });
          toast.error(
            `${message} Kandungan anda masih di sini - pilih RPH sedia ada atau tukar slot.`,
          );
          return;
        }
        await db.documents.put(draft);
        router.replace(`/editor/${draft.id}`);
        return;
      }

      const res = await fetch("/api/rph", {
        method: "POST",
        credentials: "same-origin",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          classIds: draft.classIds,
          subjectCode: draft.subjectCode,
          weekNo: draft.weekNo,
          planDate: draft.planDate,
          slotTime: draft.slotTime,
          slotTimeEnd: draft.slotTimeEnd,
          payload: draft.payload,
        }),
      });
      const body = (await res.json().catch(() => null)) as {
        error?: string;
        clashId?: string;
        id?: string;
        version?: number;
      } | null;
      if (res.status === 409 && body?.clashId) {
        // The slot is already filed - possibly by this same press, retried
        // after a dropped response. Keep the draft on screen; the teacher
        // chooses whether to open the existing row or change the slot.
        const message = body.error ?? "Anda sudah mempunyai RPH untuk slot ini.";
        setConflict({ id: body.clashId, message });
        toast.error(`${message} Kandungan anda masih di sini.`);
        return;
      }
      if (!res.ok || !body?.id) {
        throw new Error(body?.error ?? "Gagal menyimpan rancangan");
      }
      const created: RphDocument = {
        ...draft,
        id: body.id,
        version: body.version ?? 1,
      };
      // Seed the cache before navigating, so the plan opens instantly on the
      // row that now exists rather than flashing the loader - a refresh, a
      // bookmark or a share lands on the same row.
      queryClient.setQueryData(["rph-plan", body.id], {
        state: "ok" as const,
        doc: created,
      });
      setPending(null);
      setOverlay(null);
      setConflict(null);
      await queryClient.invalidateQueries({ queryKey: ["own-plans"] });
      router.replace(`/editor/${body.id}`);
    } catch (err) {
      toast.error(err instanceof Error ? err.message : "Gagal menyimpan rancangan");
    } finally {
      setCreating(false);
    }
  }, [pending, persisted, creating, router, queryClient]);

  /**
   * Write unsaved edits on a stored plan.
   *
   * Typing only ever touches React state; this is the single write. The row
   * carries its new version back, and the cache is updated in place so the
   * screen never flashes the old row it just replaced.
   */
  const saveChanges = React.useCallback(async (): Promise<boolean> => {
    if (!overlay || !persisted || saving) return false;
    setSaving(true);
    try {
      const next: RphDocument = {
        ...overlay,
        payload: payloadRef.current,
        clientUpdatedAt: Date.now(),
      };

      if (!supabaseConfigured) {
        // Development harness: Dexie *is* the database. The same overlap
        // check `savePlan` and the server apply - an edit that moves this
        // draft onto another plan's slot must not create a duplicate.
        const clash = await findByNaturalKey(
          next.ownerId,
          next.classIds,
          next.subjectCode,
          next.session,
          next.weekNo,
          next.planDate,
        );
        if (clash && clash.id !== next.id) {
          const message = `Slot ini sudah diisi oleh RPH lain (${clash.subjectName} · ${clash.planDate}).`;
          setConflict({ id: clash.id, message });
          toast.error(`${message} Kandungan anda masih di sini.`);
          return false;
        }
        await db.documents.put(next);
        setOverlay(null);
        setConflict(null);
        queryClient.invalidateQueries({ queryKey: ["rph-plan", persisted.id] });
        toast.success("Disimpan");
        return true;
      }

      const res = await fetch(`/api/rph/${encodeURIComponent(persisted.id)}`, {
        method: "PATCH",
        credentials: "same-origin",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          classIds: next.classIds,
          subjectCode: next.subjectCode,
          weekNo: next.weekNo,
          planDate: next.planDate,
          slotTime: next.slotTime,
          slotTimeEnd: next.slotTimeEnd,
          payload: next.payload,
          expectedVersion: persisted.version,
        }),
      });
      const body = (await res.json().catch(() => null)) as {
        error?: string;
        clashId?: string;
        version?: number;
      } | null;
      if (res.status === 409 && body?.clashId) {
        const message = body.error ?? "Slot ini sudah diisi oleh RPH lain.";
        setConflict({ id: body.clashId, message });
        toast.error(`${message} Kandungan anda masih di sini.`);
        return false;
      }
      if (!res.ok) {
        // A sealed or submitted plan changed under the teacher's hands
        // elsewhere: the server wins and the local edits cannot land. A
        // version conflict is different - the overlay is kept so nothing is
        // thrown away while the teacher reloads.
        if (res.status === 409) {
          const message = body?.error ?? "RPH ini tidak boleh diubah.";
          toast.error(message);
          const closed = /tidak boleh diubah/i.test(message);
          if (closed) {
            setOverlay(null);
            await queryClient.invalidateQueries({ queryKey: ["rph-plan", persisted.id] });
          }
          return false;
        }
        throw new Error(body?.error ?? "Gagal menyimpan perubahan");
      }
      const saved: RphDocument = { ...next, version: body?.version ?? next.version + 1 };
      queryClient.setQueryData(["rph-plan", persisted.id], {
        state: "ok" as const,
        doc: saved,
      });
      setOverlay(null);
      setConflict(null);
      await queryClient.invalidateQueries({ queryKey: ["own-plans"] });
      toast.success("Disimpan");
      return true;
    } catch (err) {
      toast.error(err instanceof Error ? err.message : "Gagal menyimpan perubahan");
      return false;
    } finally {
      setSaving(false);
    }
  }, [overlay, persisted, saving, queryClient]);

  /**
   * Ctrl/Cmd+S.
   *
   * The keystroke everyone expects in a document editor, and the only one
   * here whose meaning differs by state. An unsaved plan has to be *created*,
   * which is what `savePlan` does; unsaved edits on a stored plan are what
   * `saveChanges` writes, and a clean plan needs nothing.
   *
   * Shift is left alone so Ctrl+Shift+S still reaches the browser's own
   * Save-Page-As - swallowing a keystroke a user may legitimately want is
   * how a shortcut becomes a trap.
   */
  React.useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (!(e.metaKey || e.ctrlKey) || e.shiftKey) return;
      if (e.key.toLowerCase() !== "s") return;
      e.preventDefault();
      if (dirty && persisted) {
        void saveChanges();
        return;
      }
      if (persisted) {
        toast.success("Sudah disimpan");
        return;
      }
      void savePlan();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [persisted, dirty, savePlan, saveChanges]);

  const updatePayload = React.useCallback(
    (patch: Partial<RphPayload>) => {
      if (locked) return;
      const next = { ...payloadRef.current, ...patch };
      // Update the ref *before* anything can render - `update()` reads it to
      // build the commit - then let React render from the same value.
      payloadRef.current = next;
      setDraft(next);
      void update({ payload: next });
    },
    [update, locked],
  );

  // Park the section nav flush under the topbar. Measured rather than assumed:
  // the breadcrumb makes the topbar much taller on a phone.
  React.useEffect(() => {
    const bar = document.querySelector<HTMLElement>("header.sticky");
    if (!bar) return;
    const apply = () => setTopInset(Math.ceil(bar.getBoundingClientRect().height));
    apply();
    const ro = new ResizeObserver(apply);
    ro.observe(bar);
    window.addEventListener("resize", apply);
    return () => {
      ro.disconnect();
      window.removeEventListener("resize", apply);
    };
  }, []);

  // Phone width: a second open section is just more scrolling, so the
  // accordion becomes exclusive below md. Measured after mount - using it for
  // the first paint would cause a hydration mismatch for no benefit.
  React.useEffect(() => {
    const mql = window.matchMedia("(max-width: 767px)");
    const apply = () => setNarrow(mql.matches);
    apply();
    mql.addEventListener("change", apply);
    return () => mql.removeEventListener("change", apply);
  }, []);

  // Scroll-spy: the nav highlights whichever section is actually in view, so
  // it answers "where am I" without the teacher having to look up. Re-keyed on
  // the id rather than the row, or it would re-observe on every keystroke.
  React.useEffect(() => {
    // No document yet - there is nothing to observe.
    if (!liveId) return;
    const els = STEPS.map((_, i) => document.getElementById(`bahagian-${i}`)).filter(
      (el): el is HTMLElement => el !== null,
    );
    if (els.length === 0) return;
    const io = new IntersectionObserver(
      () => {
        // Recompute over every section, not just the ones that changed in
        // this batch: otherwise a section that merely nudged into the band can
        // win over the one actually sitting at the top of it.
        const bandTop = topInset + 56;
        const bandBottom = window.innerHeight * 0.55;
        let best: HTMLElement | null = null;
        let bestTop = Number.POSITIVE_INFINITY;
        for (const el of els) {
          const r = el.getBoundingClientRect();
          if (r.bottom > bandTop && r.top < bandBottom && r.top < bestTop) {
            best = el;
            bestTop = r.top;
          }
        }
        if (best) setActive(Number(best.id.split("-")[1]));
      },
      // Fires when any section crosses an edge of that same band.
      { rootMargin: `-${topInset + 56}px 0px -45% 0px` },
    );
    els.forEach((el) => {
      io.observe(el);
    });
    return () => io.disconnect();
  }, [liveId, topInset]);

  // Restore the docked-preview preference. Written only from the toggle so
  // mount-time effects cannot clobber it before they read it.
  React.useEffect(() => {
    if (window.localStorage.getItem("erph-preview") === "0") setDockOpen(false);
  }, []);

  const toggleDock = React.useCallback(() => {
    setDockOpen((wasOpen) => {
      const next = !wasOpen;
      window.localStorage.setItem("erph-preview", next ? "1" : "0");
      return next;
    });
  }, []);

  // Resume: on a tool opened every week, the section the teacher left open is
  // a better bet than re-deriving "first incomplete". The guess only runs when
  // nothing is stored for this document (or storage is unavailable).
  React.useEffect(() => {
    if (!live || resumed) return;
    setResumed(true);
    try {
      const raw = window.localStorage.getItem(`erph-rph-sesi:${live.id}`);
      if (raw) {
        const saved = JSON.parse(raw) as { active?: number; open?: number[] };
        if (Array.isArray(saved.open)) {
          setActive(Number.isInteger(saved.active) ? (saved.active as number) : 0);
          setOpenSet(new Set(saved.open));
          return;
        }
      }
    } catch {
      // corrupt or unavailable storage - fall through to the default
    }
    const f = stepStatus(live.payload ?? emptyPayload(), live.subjectCode, live.subjectName);
    const flags = [f.profil, f.dskp, f.pdpc, f.refleksi];
    const i = flags.findIndex((done) => !done);
    const start = i === -1 ? 0 : i;
    setActive(start);
    setOpenSet(new Set([start]));
  }, [live, resumed]);

  // Persist that choice. Keyed on the *id*, not the row, so a keystroke's
  // Dexie emit cannot turn this into a synchronous storage write per character.
  React.useEffect(() => {
    if (!liveId || openSet === null) return;
    try {
      window.localStorage.setItem(
        `erph-rph-sesi:${liveId}`,
        JSON.stringify({ active, open: [...openSet] }),
      );
    } catch {
      // private mode or quota - losing a preference is not worth an error
    }
  }, [liveId, active, openSet]);

  const toggleSection = React.useCallback(
    (i: number) => {
      setActive(i);
      setOpenSet((prev) => {
        const open = prev ?? new Set<number>();
        // Phone width: a second open section is just more scrolling, so the
        // accordion goes exclusive - tapping the only open one still closes it.
        if (narrow) {
          const soleOpen = open.size === 1 && open.has(i);
          return new Set(soleOpen ? [] : [i]);
        }
        const next = new Set(open);
        if (next.has(i)) next.delete(i);
        else next.add(i);
        return next;
      });
    },
    [narrow],
  );

  /**
   * Reveal a section (and optionally focus one field in it), then scroll to it.
   *
   * The target only exists once React has committed the reveal, so the scroll
   * runs a frame later. Reduced-motion users get an instant jump.
   */
  const goTo = React.useCallback(
    (section: number, field?: string) => {
      setActive(section);
      setOpenSet((prev) => {
        if (narrow) return new Set([section]);
        const next = new Set(prev ?? []);
        next.add(section);
        return next;
      });
      const smooth = !window.matchMedia("(prefers-reduced-motion: reduce)").matches;
      window.requestAnimationFrame(() => {
        const target =
          (field ? document.getElementById(field) : null) ??
          document.getElementById(`bahagian-${section}`);
        if (!target) return;
        target.scrollIntoView({
          behavior: smooth ? "smooth" : "auto",
          block: field ? "center" : "start",
        });
        if (field) target.focus({ preventScroll: true });
      });
    },
    [narrow],
  );

  // A stored plan: still loading, or gone.
  if (id && found === undefined) {
    return (
      <Card>
        <CardContent className="py-12 text-center text-ink-4">Memuatkan…</CardContent>
      </Card>
    );
  }

  if (id && found?.state !== "ok") {
    return (
      <Card>
        <CardContent className="py-12 text-center">
          <p className="mb-4 text-ink-3">RPH tidak dijumpai.</p>
          <Button onClick={() => router.push("/minggu")}>Kembali ke Minggu Ini</Button>
        </CardContent>
      </Card>
    );
  }

  // An unsaved plan cannot be built until the class list has arrived: the
  // document carries real ids in `class_ids`, and a placeholder would produce
  // something that looks saved and is rejected on submit. An empty list for the
  // running session is not "still loading" - it is a setup gap the person needs
  // to be told about rather than left staring at "Menyiapkan penyunting."
  if (!live) {
    if (!classesLoading && classes.length === 0) {
      return (
        <Card>
          <CardContent className="py-12 text-center">
            <p className="text-[13px] font-semibold text-ink-2">
              Tiada kelas untuk sesi {session} lagi.
            </p>
            <p className="mx-auto mt-1.5 max-w-[420px] text-[12.5px] leading-[1.6] text-ink-4">
              Minta pentadbir menambah kelas untuk sesi ini dalam Urus eRPH → Kelas. Penyunting
              perlu sekurang-kurangnya satu kelas aktif sebelum RPH baharu boleh ditulis.
            </p>
          </CardContent>
        </Card>
      );
    }
    if (!subjectsLoading && subjects.length === 0) {
      return (
        <Card>
          <CardContent className="py-12 text-center">
            <p className="text-[13px] font-semibold text-ink-2">
              Tiada mata pelajaran aktif lagi.
            </p>
            <p className="mx-auto mt-1.5 max-w-[420px] text-[12.5px] leading-[1.6] text-ink-4">
              Minta pentadbir menambah atau mengaktifkan mata pelajaran dalam Urus eRPH → Mata
              pelajaran.
            </p>
          </CardContent>
        </Card>
      );
    }
    return (
      <Card>
        <CardContent className="py-12 text-center text-ink-4">
          Menyiapkan penyunting…
        </CardContent>
      </Card>
    );
  }

  const dskpExempt = isDskpExemptSubject(live.subjectCode, live.subjectName);
  const score = completeness(payload, live.subjectCode, live.subjectName);
  const flags = stepStatus(payload, live.subjectCode, live.subjectName);
  const stepDone = [flags.profil, flags.dskp, flags.pdpc, flags.refleksi];
  const doneCount = stepDone.filter(Boolean).length;

  const allNotes = notes(payload, dskpExempt);
  const ready = allNotes.every((n) => !n.blocking);

  /**
   * A plan the reviewer already holds or has sealed.
   *
   * Submission happens in Arkib now, so the editor's only remaining action for
   * these is to start the next plan from the sealed content.
   */
  const outOfTeacherHands = live.status === "submitted" || live.status === "approved";

  const open = openSet ?? new Set<number>();
  // One boolean drives both layouts: below xl it is the active tab, at xl it
  // is the docked column. Resolved with class precedence rather than a
  // media-query hook, so the first paint is already correct on both.
  const previewCls = !dockOpen
    ? tab === "preview"
      ? "block"
      : "hidden"
    : tab === "form"
      ? "hidden xl:block"
      : "block";

  /**
   * The printed form's contents, as one object.
   *
   * There are two instances of the sheet: the one on screen in the dock (or
   * behind the phone's preview tab), and the one that actually goes on paper.
   * Sharing the props is what stops them disagreeing - the preview the teacher
   * approved and the page the printer takes have to be the same document.
   */
  const sheetProps: React.ComponentProps<typeof RphPaper> = {
    payload: deferredPayload,
    session,
    schoolName: school.name,
    teacherName: me.fullName,
    // Every field the printed form has. These were missing, so the sheet -
    // and therefore the PDF, which is a browser print of this tree - showed a
    // dash for Subjek, Nama Kelas, Hari and Tarikh on every plan.
    planClassName: live.classNames.join(", "),
    subjectName: live.subjectName,
    planDate: live.planDate,
    slotTime: live.slotTime,
    slotTimeEnd: live.slotTimeEnd,
    weekNo: live.weekNo,
    signature: signature.signature,
    signatureState: signature.state,
  };

  return (
    <>
      {/* ══ Sticky section nav ════════════════════════════════════════════
          Replaces the horizontal stepper: chips stay reachable from anywhere
          on the page, and `topInset` parks them flush under the (content-
          driven) topbar instead of guessing its height.

          `data-print="screen"` below is the print contract: everything the
          teacher works *with* carries it, and the sheet below carries
          `data-print="page"`. `window.print()` renders the whole page, so
          anything untagged ends up on the paper. */}
      <nav
        aria-label={ms.editor.sectionNav}
        data-print="screen"
        className="sticky z-20 mb-4 flex items-center gap-1.5 overflow-x-auto rounded-[14px] border border-border bg-surface/95 px-2 py-2 shadow-xs backdrop-blur-md"
        style={{ top: topInset }}
      >
        {STEPS.map((s, i) => {
          const done = stepDone[i];
          const current = active === i;
          return (
            <button
              key={s.key}
              type="button"
              onClick={() => goTo(i)}
              aria-current={current ? "step" : undefined}
              className={cn(
                "flex shrink-0 items-center gap-2 rounded-full border px-3 py-1.5 text-[12.5px] font-semibold transition-colors",
                current
                  ? "border-primary-soft-2 bg-primary-soft text-primary-ink"
                  : "border-border bg-surface text-ink-3 hover:border-border-strong hover:text-ink-2",
              )}
            >
              <span
                className={cn(
                  "grid h-5 w-5 shrink-0 place-items-center rounded-full text-[10.5px] font-bold",
                  done
                    ? "bg-success text-white"
                    : current
                      ? "bg-primary text-white"
                      : "bg-surface-3 text-ink-4",
                )}
              >
                {done ? <Check className="h-3 w-3" strokeWidth={3} aria-hidden /> : i + 1}
              </span>
              {s.title}
            </button>
          );
        })}
        <button
          type="button"
          onClick={toggleDock}
          className="ml-auto hidden shrink-0 items-center gap-1.5 rounded-full border border-border bg-surface px-3 py-1.5 text-[12.5px] font-semibold text-ink-3 transition-colors hover:border-border-strong hover:text-ink-2 xl:flex"
        >
          {dockOpen ? ms.editor.hidePreview : ms.editor.showPreview}
        </button>
      </nav>

      <div
        data-print="screen"
        className={cn("grid gap-6", dockOpen && "xl:grid-cols-[1fr_390px]")}
      >
        {/* `min-w-0` is load-bearing: grid items default to `min-width: auto`,
            so nowrap content would blow the track out and scroll the whole page
            sideways (it did, at 390/1280/1440). */}
        <div
          className={cn("flex min-w-0 flex-col gap-3", tab === "preview" && "hidden xl:flex")}
        >
          {/* Below xl the preview can never sit beside the form, so it becomes
              a tab instead of stacking thousands of pixels below the fields it
              is meant to preview. `xl:hidden` keeps this out of the docked
              layout without a media-query hook (and thus without hydration
              churn on first paint). */}
          <div className="flex gap-2 xl:hidden">
            {(
              [
                ["form", ms.editor.tabForm],
                ["preview", ms.editor.tabPreview],
              ] as const
            ).map(([key, label]) => (
              <button
                key={key}
                type="button"
                onClick={() => setTab(key)}
                aria-pressed={tab === key}
                className={cn(
                  "flex-1 rounded-[10px] border px-3 py-2 text-[13px] font-semibold transition-colors",
                  tab === key
                    ? "border-primary-soft-2 bg-primary-soft text-primary-ink"
                    : "border-border bg-surface text-ink-3 hover:border-border-strong",
                )}
              >
                {label}
              </button>
            ))}
          </div>

          {/* Document identity + completeness: one card, nothing nested.
              The editor is an action, not a nav destination, so it carries its
              own way back and says whether this is a new plan or a saved one
              before the teacher starts reading fields. */}
          <section className="rounded-[14px] border border-border bg-surface px-4 py-4 shadow-sm">
            <div className="mb-2 flex flex-wrap items-center justify-between gap-2">
              <Link
                href="/minggu"
                className="inline-flex items-center gap-1.5 text-[12.5px] font-semibold text-ink-3 transition-colors hover:text-primary-ink"
              >
                <ArrowLeft className="h-3.5 w-3.5" strokeWidth={2.2} aria-hidden />
                {ms.nav.minggu}
              </Link>
              {persisted ? (
                <StatusBadge status={live.status} grade={live.grade} />
              ) : (
                <Badge variant="neutral">RPH baharu</Badge>
              )}
            </div>
            <div className="min-w-0">
              <h2 className="text-[15.5px] font-bold tracking-[-0.3px]">
                {`${live.classNames.join(", ")} · ${live.subjectName}`}
              </h2>
              <p className="text-[12.5px] text-ink-3">
                <span className="num">
                  {longDate(live.planDate)} · {live.slotTime}
                </span>
              </p>
            </div>
            {/* The reason has to live beside the fields being fixed, not only
                in a notification that can scroll out of the feed. */}
            {persisted?.status === "returned" && persisted.reviewComment && (
              <div
                role="status"
                className="mt-3.5 rounded-[11px] border border-danger-line bg-danger-soft px-3.5 py-3 text-[12.5px] leading-[1.55] text-danger-ink"
              >
                <p className="font-semibold">
                  Catatan penyemak
                  {persisted.reviewerName ? ` · ${persisted.reviewerName}` : ""}
                </p>
                <p className="mt-1 whitespace-pre-wrap">{persisted.reviewComment}</p>
                <p className="mt-1 text-[11.5px] opacity-80">
                  Sila baiki perkara di atas, kemudian hantar semula melalui Arkib.
                </p>
              </div>
            )}
            {persisted && (persisted.reviewHistory?.length ?? 0) > 0 && (
              <div className="mt-3.5">
                <ReviewHistory
                  // While the plan is still returned, the newest comment is
                  // already in the banner above; after resubmission the banner
                  // is gone, so the history includes that round again.
                  reviews={
                    persisted.status === "returned"
                      ? persisted.reviewHistory?.slice(1)
                      : persisted.reviewHistory
                  }
                  title={
                    persisted.status === "returned"
                      ? "Maklum balas terdahulu"
                      : "Sejarah maklum balas"
                  }
                />
              </div>
            )}
            {persisted && (persisted.feedbackNotes?.length ?? 0) > 0 && (
              <div className="mt-3.5">
                <FeedbackNotes notes={persisted.feedbackNotes} />
              </div>
            )}
            <div className="mt-3.5 border-t border-dashed border-border pt-3.5">
              {/* Completeness - flat, not a box: count, meter, then the exact gaps.
                Each gap is a link to the field that fixes it (WCAG G139). */}
              <div className="mb-0">
                <div className="mb-2 flex flex-wrap items-center gap-x-2 gap-y-1">
                  <span className="text-[13.5px] font-semibold">{ms.editor.completeness}</span>
                  <span className="num text-[12.5px] text-ink-3">
                    - {doneCount} daripada 4 bahagian · {score}%
                  </span>
                  <HelpHint label="Kelengkapan dokumen">
                    Empat bahagian wajib mengikut borang RPH sekolah: (1) Standard Kandungan +
                    Standard Pembelajaran, (2) objektif + Kriteria Kejayaan, (3)
                    sekurang-kurangnya satu Aktiviti PdPC, (4) refleksi. Setiap bahagian = 25%.
                    Bimbingan Dan Kaunseling tidak memerlukan DSKP.
                  </HelpHint>
                  <span className="ml-auto">
                    <Badge variant={ready ? "success" : "warning"}>
                      {ready ? ms.editor.ready : ms.editor.notReady}
                    </Badge>
                  </span>
                </div>

                <Progress value={score} tone={ready ? "success" : "primary"} />

                {allNotes.length > 0 && (
                  <ul
                    className="mt-2 flex flex-col gap-0.5"
                    aria-label={ms.editor.attentionLabel}
                  >
                    {allNotes.map((n) => (
                      <li key={n.text}>
                        <button
                          type="button"
                          onClick={() => goTo(n.section, n.field)}
                          className={cn(
                            "group flex w-full items-baseline gap-2 rounded-md py-1 text-left transition-colors hover:text-primary-ink",
                            n.blocking ? "text-ink-2" : "text-ink-3",
                          )}
                        >
                          <span
                            aria-hidden
                            className={n.blocking ? "text-warning-ink" : "text-ink-4"}
                          >
                            •
                          </span>
                          <span className="text-[12.5px]">{n.text}</span>
                          <span className="ml-auto shrink-0 text-[11.5px] text-ink-4 group-hover:text-primary-ink">
                            {STEPS[n.section]?.title} →
                          </span>
                        </button>
                      </li>
                    ))}
                  </ul>
                )}
              </div>
            </div>
          </section>

          {/* The four sections. Only the open ones mount their fields, so a
              collapsed section costs nothing and the whole document structure
              stays on screen at once. */}
          {STEPS.map((s, i) => (
            <SectionCard
              key={s.key}
              index={i}
              title={s.title}
              sub={s.sub}
              done={stepDone[i] ?? false}
              open={open.has(i)}
              onToggle={() => toggleSection(i)}
              scrollMarginTop={topInset + 56}
              disabled={locked || (i === 1 && dskpExempt)}
            >
              {i === 0 && (
                <StepProfil
                  doc={live}
                  payload={payload}
                  onPatch={update}
                  onPayload={updatePayload}
                />
              )}
              {i === 1 && (
                <StepDskp
                  payload={payload}
                  onPatch={updatePayload}
                  disabled={locked || dskpExempt}
                  exempt={dskpExempt}
                />
              )}
              {i === 2 && <StepPdPc payload={payload} onPatch={updatePayload} />}
              {i === 3 && <StepRefleksi payload={payload} onPatch={updatePayload} />}
            </SectionCard>
          ))}
        </div>

        {/* The section nav and the action bar are sticky but the preview was
            not, so by Bahagian 3 the "live preview" had scrolled off the top
            and the teacher was filling in a form with nothing to look at. It
            now sticks under the nav for as long as the form column is beside
            it, with its own scrollbar for a long plan - and only while it is
            the docked column, since as a tab below `xl` it *is* the page. */}
        <div
          className={cn(
            "min-w-0 self-start",
            dockOpen && "xl:sticky xl:overflow-y-auto",
            previewCls,
          )}
          style={
            dockOpen
              ? {
                  top: topInset + 72,
                  maxHeight: `calc(100vh - ${topInset + 96}px)`,
                }
              : undefined
          }
        >
          {/* The tab bar lives in the *form* column, so this is the only way
              back once the preview takes over on a phone. `xl:hidden` keeps it
              out of the docked layout. */}
          <button
            type="button"
            onClick={() => setTab("form")}
            className="mb-3 flex w-full items-center justify-center gap-2 rounded-[10px] border border-border bg-surface px-3 py-2.5 text-[13px] font-semibold text-ink-2 shadow-xs transition-colors hover:bg-surface-3 xl:hidden"
          >
            <ArrowLeft className="h-4 w-4" strokeWidth={1.9} aria-hidden />
            {ms.editor.backToForm}
          </button>

          <div className="mb-3 flex items-center gap-1.5">
            <span className="text-[12.5px] font-bold tracking-[0.6px] text-ink-4 uppercase">
              {ms.editor.preview}
            </span>
            <span className="h-px flex-1 bg-border" aria-hidden />
            {/* Print and export write a record of a plan that exists. */}
            <Button
              variant="ghost"
              size="sm"
              onClick={() => {
                // Browser print → "Save as PDF". Works offline, and RphPaper is
                // styled at KPM proportions (§4.2(8) print/PDF fidelity).
                toast.info("Pilih “Simpan sebagai PDF” dalam dialog cetak");
                window.print();
              }}
            >
              <Download className="h-4 w-4" strokeWidth={1.9} aria-hidden />
              PDF
            </Button>
            <Button variant="ghost" size="sm" onClick={() => void exportDocx(live)}>
              <FileDown className="h-4 w-4" strokeWidth={1.9} aria-hidden />
              DOCX
            </Button>
          </div>

          {/* The preview is a narrow column - 390px docked at xl, and the full
              width of a phone. At a fixed 20% the label cell came out at 48px
              of text space, where "Standard" needs ~54, so every label broke
              mid-word: "Standar d / Kandun gan", "NAM A". The compact variant
              lets the table size its own columns - the same thing `/semakan`
              does for its mobile dialog - and it is scoped to `@media screen`,
              so paper keeps the fixed 20% of the school's form. */}
          <RphPaper {...sheetProps} compact />
        </div>
      </div>

      {conflict && (
        <div
          data-print="screen"
          role="alert"
          className="mb-3 flex flex-wrap items-center gap-3 rounded-[12px] border border-danger-line bg-danger-soft px-4 py-3 text-[13px] text-danger-ink"
        >
          <p className="min-w-0 flex-1 leading-[1.55]">
            <b>{conflict.message}</b> Kandungan anda masih di sini.
          </p>
          <Button
            size="sm"
            variant="secondary"
            onClick={() => router.push(`/editor/${conflict.id}`)}
          >
            Buka RPH sedia ada
          </Button>
          <Button size="sm" variant="ghost" onClick={() => setConflict(null)}>
            Teruskan menyunting
          </Button>
        </div>
      )}

      {/* ══ Single sticky action bar ═════════════════════════════════════
          Save state lives here (not 300px up in the header) next to the one
          primary action. No Back/Next: the section nav is the navigation, and
          no "Simpan draf" - autosave is the save. */}
      <div
        data-print="screen"
        className="sticky bottom-14 z-10 flex flex-wrap items-center gap-3 rounded-[14px] border border-border bg-surface px-4 py-3 shadow-sm lg:bottom-0"
      >
        <span className="inline-flex items-center gap-1.5 text-[12.5px] font-medium text-ink-3">
          <span
            className={cn(
              "h-1.75 w-1.75 rounded-full",
              creating || saving
                ? "bg-warning"
                : persisted && !dirty
                  ? "bg-success"
                  : "bg-ink-4",
            )}
            aria-hidden
          />
          {creating || saving
            ? "Menyimpan…"
            : persisted && !dirty
              ? ms.status.saving
              : "Belum disimpan"}
        </span>

        {/* The editor saves. Submission lives in Arkib, where a teacher can
            send one plan or a whole week with the completeness consequences in
            front of them. */}
        {persisted ? (
          outOfTeacherHands ? (
            /* A submitted plan belongs to the reviewer and an approved one is
               sealed. The fields are disabled; the only move left is to start
               the next plan from it. */
            <div className="ml-auto flex flex-wrap items-center gap-2.5">
              <span className="text-[12px] text-ink-3">
                {live.status === "approved"
                  ? "Telah disahkan - baca sahaja."
                  : "Telah dihantar - baca sahaja sehingga dikembalikan."}
              </span>
              <Button onClick={() => router.push(`/editor?copy=${live.id}`)}>
                <Copy className="h-4 w-4" strokeWidth={1.9} aria-hidden />
                {ms.editor.copy}
              </Button>
            </div>
          ) : dirty ? (
            <Button className="ml-auto" disabled={saving} onClick={() => void saveChanges()}>
              <Save className="h-4 w-4" strokeWidth={1.9} aria-hidden />
              {saving ? "Menyimpan…" : "Simpan perubahan"}
            </Button>
          ) : (
            <Button
              className="ml-auto"
              variant="secondary"
              onClick={() => router.push("/arkib")}
            >
              Hantar melalui Arkib
            </Button>
          )
        ) : (
          <Button className="ml-auto" disabled={creating} onClick={() => void savePlan()}>
            <Save className="h-4 w-4" strokeWidth={1.9} aria-hidden />
            {creating ? "Menyimpan…" : "Simpan rancangan"}
          </Button>
        )}
      </div>

      {/* The artefact. `hidden` on screen - it is not a preview, it is the
          thing the printer takes - and `@media print` in globals.css makes it
          the whole page. A second instance on purpose: the on-screen sheet
          lives inside the `data-print="screen"` dock, so it is hidden when
          printing, and the preview may not be mounted at all (dock closed, or
          a phone on its form tab) while the teacher still expects the PDF
          button to produce the form. Same props, therefore the same
          document. */}
      <div data-print="page" className="hidden">
        <RphPaper {...sheetProps} />
      </div>
    </>
  );
}

/**
 * One collapsible section of the RPH.
 *
 * The header always shows "Bahagian n · <name>" plus a status pill, so the
 * whole document is scannable while collapsed - a teacher should be able to
 * read what is missing without opening anything. Content only mounts when
 * open, so a collapsed section costs nothing.
 */
function SectionCard({
  index,
  title,
  sub,
  done,
  open,
  onToggle,
  scrollMarginTop,
  disabled = false,
  children,
}: {
  index: number;
  title: string;
  sub: string;
  done: boolean;
  open: boolean;
  onToggle: () => void;
  scrollMarginTop: number;
  /** A submitted or approved plan is read-only. */
  disabled?: boolean;
  children: React.ReactNode;
}) {
  return (
    <section
      id={`bahagian-${index}`}
      // Clears the topbar + section nav when a note deep-links here.
      style={{ scrollMarginTop }}
      className="overflow-hidden rounded-[14px] border border-border bg-surface shadow-sm"
    >
      <h3>
        <button
          type="button"
          aria-expanded={open}
          onClick={onToggle}
          className="flex w-full items-center gap-3 px-4 py-3.5 text-left transition-colors hover:bg-surface-2"
        >
          <span
            className={cn(
              "grid h-7 w-7 shrink-0 place-items-center rounded-full border text-xs font-bold",
              done
                ? "border-success bg-success text-white"
                : "border-border-strong bg-surface-2 text-ink-3",
            )}
            aria-hidden
          >
            {done ? <Check className="h-3.5 w-3.5" strokeWidth={3} /> : index + 1}
          </span>
          <span className="min-w-0 flex-1">
            <span className="block truncate text-[14.5px] font-bold tracking-[-0.15px]">
              Bahagian {index + 1} · {title}
            </span>
            <span className="block truncate text-[11.5px] text-ink-4">{sub}</span>
          </span>
          <Badge variant={done ? "success" : "warning"} dot={false} className="max-sm:px-1.5">
            {/* On a phone the pill drops to a dot. "Belum lengkap" is 105px of
                the 294px the card has, which squeezed the title to "Bahagian 2
                · …" - and the section name is the only thing saying which card
                this is. The circle already turns green with a tick when the
                section is complete, so an amber dot is enough to say "not
                yet". */}
            <span className="max-sm:hidden">
              {done ? ms.editor.sectionDone : ms.editor.notReady}
            </span>
            <span
              className="hidden h-1.5 w-1.5 rounded-full bg-current max-sm:block"
              aria-hidden
            />
          </Badge>
          <ChevronDown
            className={cn(
              "h-4 w-4 shrink-0 text-ink-4 transition-transform",
              open && "rotate-180",
            )}
            strokeWidth={2}
            aria-hidden
          />
        </button>
      </h3>
      {open && (
        <fieldset
          disabled={disabled}
          className="m-0 min-w-0 border-t border-border px-4 py-4 disabled:opacity-70"
        >
          {children}
        </fieldset>
      )}
    </section>
  );
}

/* ══ Step 1 · Profil ═══════════════════════════════════════════════════ */

/**
 * Sort the class list and de-duplicate it, keeping the names parallel - the
 * same canonical form `sync_rph` writes server-side, so a client-side overlap
 * check agrees with the server's unique index. Names come from the school's
 * live list first, falling back to the names already on the document for a
 * class that has since been archived.
 */
function canonicalClasses(
  ids: string[],
  names: string[],
  classes: { id: string; nama: string }[],
): { classIds: string[]; classNames: string[] } {
  const known = new Map(classes.map((c) => [c.id, c.nama]));
  const byId = new Map<string, string>();
  ids.forEach((id, i) => {
    if (id && !byId.has(id)) byId.set(id, known.get(id) ?? names[i] ?? "");
  });
  const sorted = [...byId.entries()].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  return { classIds: sorted.map(([id]) => id), classNames: sorted.map(([, n]) => n) };
}

function StepProfil({
  doc,
  payload,
  onPatch,
  onPayload,
}: {
  doc: RphDocument;
  payload: RphPayload;
  onPatch: (p: Partial<RphDocument>) => void;
  onPayload: (p: Partial<RphPayload>) => void;
}) {
  // Live lists, not fixtures: a subject or class the administrator switches off
  // must stop appearing here, and one they add must show up without a redeploy.
  const { items: classes } = useSchoolClasses();
  const { items: subjects } = useSchoolSubjects();

  // A plan written against a class or subject that has since been archived
  // still has to render its own value - otherwise the tick list would silently
  // drop a class the plan still covers, and the next save would not change
  // anything the user could see.
  const classOptions = React.useMemo(() => {
    const missing = doc.classIds.filter((id) => !classes.some((c) => c.id === id));
    if (missing.length === 0) return classes;
    return [
      ...classes,
      ...doc.classIds
        .map((id, i) => ({ id, nama: doc.classNames[i] ?? "", session: doc.session }))
        .filter((c) => missing.includes(c.id) && c.id),
    ];
  }, [classes, doc.classIds, doc.classNames, doc.session]);

  const subjectOptions = React.useMemo(() => {
    if (subjects.some((s) => s.code === doc.subjectCode)) return subjects;
    return [
      ...subjects,
      { code: doc.subjectCode, nama: doc.subjectName, curriculum: "KSSR" as const },
    ];
  }, [subjects, doc.subjectCode, doc.subjectName]);

  /**
   * Which week this plan files under, and whether that can still be changed.
   *
   * The week is a choice while the plan is a draft - a week missed to illness
   * still had lessons, and the RPH for them is still owed. Once it has been
   * sent it stops being one: the archive, the compliance figures and the
   * printed sheets all key on `week_no`, so moving it afterwards would
   * silently rewrite what a past week's totals say.
   *
   * A plan from another school year is locked too, and for a different
   * reason - its week numbers belong to that year's calendar, and the picker
   * lists this one's.
   */
  const weekLocked = doc.status !== "draft" || doc.session !== currentSession();
  const days = schoolDays(doc.weekNo);
  const weeks = weekOptions();

  return (
    <div>
      <div className={cn("grid gap-3", "sm:grid-cols-2 lg:grid-cols-4")}>
        <div>
          <Label htmlFor="f-14796">{ms.editor.subject}</Label>
          <Select
            id="f-14796"
            value={doc.subjectCode}
            onChange={(e) => {
              const code = e.target.value;
              const name = subjects.find((s) => s.code === code)?.nama ?? doc.subjectName;
              onPatch({ subjectCode: code, subjectName: name });
            }}
          >
            {subjectOptions.map((s) => (
              <option key={s.code} value={s.code}>
                {s.nama}
              </option>
            ))}
          </Select>
        </div>
        {/* Only a plan files under a class, inside a week, on a date. */}
        <div className="min-w-0">
          {/* A tick list, not a select: a plan is filed once for every class
                  it covers, so choosing "5 Amanah and 5 Bidara" is one document
                  covering both, not a copy for each. One class must stay - a
                  plan with none has no school week to file under - so the last
                  remaining tick cannot be unticked until another is. */}
          <fieldset className="rounded-[10px] border border-border bg-surface-2/40 px-3 py-2.5">
            <legend className="px-0 text-[12.5px] font-semibold text-ink-2">
              {ms.editor.class}
            </legend>
            <div className="grid max-h-36 grid-cols-2 content-start gap-x-3 gap-y-1.5 overflow-y-auto">
              {classOptions.map((c) => {
                const checked = doc.classIds.includes(c.id);
                return (
                  <label
                    key={c.id}
                    className="flex min-w-0 items-center gap-2 text-[13px] text-ink-2"
                  >
                    <input
                      type="checkbox"
                      checked={checked}
                      disabled={checked && doc.classIds.length === 1}
                      onChange={(e) => {
                        if (e.target.checked) {
                          onPatch(
                            canonicalClasses([...doc.classIds, c.id], doc.classNames, classes),
                          );
                        } else {
                          const i = doc.classIds.indexOf(c.id);
                          const ids = doc.classIds.filter((id) => id !== c.id);
                          const names = doc.classNames.filter((_, j) => j !== i);
                          onPatch({ classIds: ids, classNames: names });
                        }
                      }}
                    />
                    {c.nama}
                  </label>
                );
              })}
            </div>
          </fieldset>
          <p className="mt-1.5 text-[11.5px] text-ink-4">
            Tandakan semua kelas yang terlibat dalam rancangan ini - satu RPH untuk beberapa
            kelas.
          </p>
        </div>
        <div>
          <Label htmlFor="f-week">{ms.editor.week}</Label>
          <Select
            id="f-week"
            value={String(doc.weekNo)}
            disabled={weekLocked}
            title={weekLocked ? "Minggu ditetapkan apabila RPH dihantar" : undefined}
            onChange={(e) => {
              const week = Number(e.target.value);
              const chosen = weeks.find((o) => o.week === week);
              if (!chosen) return;
              // A plan belongs to one week. Moving it carries the date with
              // it, unless the date already falls inside the week chosen.
              const inside = doc.planDate >= chosen.monday && doc.planDate <= chosen.friday;
              onPatch(inside ? { weekNo: week } : { weekNo: week, planDate: chosen.monday });
            }}
          >
            {weeks.map((o) => (
              <option key={o.week} value={o.week}>
                {o.label}
              </option>
            ))}
          </Select>
          {/* Stated where it is offered: a week that has gone still had
              lessons, and their RPH is still owed. */}
          <p className="mt-1.5 text-[11.5px] text-ink-4">{ms.editor.weekHint}</p>
        </div>
        <div>
          <Label htmlFor="f-807586">{ms.editor.date}</Label>
          <Input
            id="f-807586"
            type="date"
            className="num"
            value={doc.planDate}
            // Offered inside the week the plan files under - Monday to
            // Friday, the days the school teaches.
            min={days[0]}
            max={days[4]}
            disabled={weekLocked}
            title={weekLocked ? "Tarikh ditetapkan apabila RPH dihantar" : undefined}
            onChange={(e) => {
              const iso = e.target.value;
              if (!iso) return;
              // The week follows the date, so the two can never disagree: a
              // teacher who sets last Tuesday files under last Tuesday's
              // week, and the printed page says what the totals count.
              const week = weekOfIso(iso);
              onPatch(
                week === doc.weekNo ? { planDate: iso } : { planDate: iso, weekNo: week },
              );
            }}
          />
        </div>
      </div>

      <div className="mt-3.5 grid gap-3 sm:grid-cols-3">
        {/* A lesson time is a fact about one lesson. */}
        <div>
          <Label htmlFor="f-795300">{ms.editor.time}</Label>
          <Input
            id="f-795300"
            type="time"
            className="num"
            value={doc.slotTime}
            onChange={(e) => onPatch({ slotTime: e.target.value })}
          />
        </div>
        <div>
          {/* Masa Tamat. The printed form has it, so the plan has to carry it
              - a single start time leaves the page to invent an end time. */}
          <Label htmlFor="f-masa-tamat">Masa Tamat</Label>
          <Input
            id="f-masa-tamat"
            type="time"
            className="num"
            value={doc.slotTimeEnd}
            onChange={(e) => onPatch({ slotTimeEnd: e.target.value })}
          />
        </div>
        <div>
          <Label htmlFor="f-995730">Fasa / Tema</Label>
          <Input
            id="f-995730"
            value={payload.fasa_tema ?? ""}
            onChange={(e) => onPayload({ fasa_tema: e.target.value })}
          />
        </div>
        <div>
          <Label htmlFor="f-bidang">Bidang</Label>
          <Input
            id="f-bidang"
            value={payload.bidang ?? ""}
            onChange={(e) => onPayload({ bidang: e.target.value })}
          />
        </div>
        <div>
          <Label htmlFor="f-tajuk">Tajuk</Label>
          <Input
            id="f-tajuk"
            value={payload.tajuk ?? ""}
            onChange={(e) => onPayload({ tajuk: e.target.value })}
          />
        </div>
      </div>
    </div>
  );
}

/* ══ Step 2 · DSKP ════════════════════════════════════════════════════ */

function StepDskp({
  payload,
  onPatch,
  disabled = false,
  exempt = false,
}: {
  payload: RphPayload;
  onPatch: (p: Partial<RphPayload>) => void;
  disabled?: boolean;
  exempt?: boolean;
}) {
  return (
    <div className="grid gap-4 md:grid-cols-2">
      {exempt && (
        <p className="rounded-[10px] border border-info-line bg-info-soft px-3 py-2 text-[12.5px] leading-[1.55] text-info-ink md:col-span-2">
          Bahagian DSKP tidak diperlukan untuk mata pelajaran Bimbingan Dan Kaunseling.
        </p>
      )}
      {/* The two standards together - they are the pair KSSR codes, and they
          read as one thing. */}
      <div>
        <Label required={!exempt} htmlFor="f-188949">
          {ms.editor.standardKandungan}
        </Label>
        <Input
          id="f-188949"
          value={payload.standard_kandungan}
          disabled={disabled}
          onChange={(e) => onPatch({ standard_kandungan: e.target.value })}
        />
        {!exempt && payload.standard_kandungan.trim() === "" && (
          <FieldError>Standard Kandungan diperlukan sebelum dihantar.</FieldError>
        )}

        <div className="mt-3.5">
          <Label required={!exempt} htmlFor="f-907255">
            {ms.editor.standardPembelajaran}
          </Label>
          <Input
            id="f-907255"
            value={payload.standard_pembelajaran}
            disabled={disabled}
            onChange={(e) => onPatch({ standard_pembelajaran: e.target.value })}
          />
          {!exempt && payload.standard_pembelajaran.trim() === "" && (
            <FieldError>Standard Pembelajaran diperlukan sebelum dihantar.</FieldError>
          )}
        </div>
      </div>

      {/* Objektif and Kriteria Kejayaan are both derived from those standards,
          so they belong together and opposite them. They used to sit one above
          the other in the right-hand column while Standard Kandungan sat alone
          on the left, which left a card-high hole beside it. */}
      <div>
        <Label required={!exempt} htmlFor="f-675227">
          {ms.editor.objective}
        </Label>
        <Textarea
          id="f-675227"
          value={payload.objektif}
          disabled={disabled}
          onChange={(e) => onPatch({ objektif: e.target.value })}
        />
        {!exempt && payload.objektif.trim() === "" && (
          <FieldError>Objektif diperlukan sebelum dihantar.</FieldError>
        )}

        <div className="mt-3.5">
          <Label required={!exempt} htmlFor="f-kriteria">
            {ms.editor.successCriteria}
          </Label>
          <Textarea
            id="f-kriteria"
            value={payload.kriteria_kejayaan}
            disabled={disabled}
            onChange={(e) => onPatch({ kriteria_kejayaan: e.target.value })}
          />
          {!exempt && payload.kriteria_kejayaan.trim() === "" && (
            <FieldError>Kriteria Kejayaan diperlukan sebelum dihantar.</FieldError>
          )}
        </div>
      </div>
    </div>
  );
}

/* ══ Step 3 · PdPc ════════════════════════════════════════════════════ */

function StepPdPc({
  payload,
  onPatch,
}: {
  payload: RphPayload;
  onPatch: (p: Partial<RphPayload>) => void;
}) {
  /**
   * One box, one line per activity - which is all the printed form has: a list
   * of names, not a row per activity with controls beside it. The shape
   * between the two lives in `aktivitiToText` / `aktivitiFromText`, where the
   * round-trip is pinned by a test.
   */
  const text = aktivitiToText(payload.aktiviti);

  const setText = (value: string) => onPatch({ aktiviti: aktivitiFromText(value) });

  const empty = payload.aktiviti.every((a) => a.nama.trim() === "");

  return (
    <div>
      <Label className="mb-0" required htmlFor="f-aktiviti">
        {ms.editor.activities}
      </Label>
      <Textarea
        id="f-aktiviti"
        value={text}
        onChange={(e) => setText(e.target.value)}
        rows={Math.max(6, payload.aktiviti.length + 1)}
      />
      {empty && (
        <FieldError>Sekurang-kurangnya satu aktiviti diperlukan sebelum dihantar.</FieldError>
      )}
    </div>
  );
}

/* ══ Step 4 · Refleksi ════════════════════════════════════════════════ */

function StepRefleksi({
  payload,
  onPatch,
}: {
  payload: RphPayload;
  onPatch: (p: Partial<RphPayload>) => void;
}) {
  // One field, not a pair. The printed form has a Refleksi row and nothing
  // else in this section - Intervensi and EMK were on the KPM circular, not on
  // the school's template, so requiring them meant filling in content that
  // could never appear on the page anyone reads.
  return (
    <div>
      <Label required htmlFor="f-270580">
        {ms.editor.reflection}
      </Label>
      <Textarea
        id="f-270580"
        value={payload.refleksi}
        onChange={(e) => onPatch({ refleksi: e.target.value })}
      />
      {payload.refleksi.trim() === "" && (
        <FieldError>Refleksi diperlukan sebelum dihantar.</FieldError>
      )}
    </div>
  );
}
