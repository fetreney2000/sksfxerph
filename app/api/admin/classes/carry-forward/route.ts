import { type NextRequest, NextResponse } from "next/server";
import { z } from "zod";
import { requireAdministrator, schoolIdFor } from "@/lib/server/auth/guard";
import type { adminDb } from "@/lib/server/db";

/**
 * GET / POST /api/admin/classes/carry-forward - copy last session's classes.
 *
 * Classes are keyed by session, so rolling the school year over leaves the
 * editor with no classes to offer until every class is typed again. This is
 * the one-press way forward: the newest earlier session that has active
 * classes, and a copy of those rows into the running session. Existing names
 * in the current session are skipped rather than overwriting what the
 * administrator has already set up.
 */

const carrySchema = z.object({
  fromSession: z.string().trim().min(1, "Sesi diperlukan").max(20),
});

type AdminGate =
  | { error: NextResponse }
  | {
      db: ReturnType<typeof adminDb>;
      schoolId: string;
      session: string;
    };

async function adminGate(request: NextRequest): Promise<AdminGate> {
  const gate = await requireAdministrator(request);
  if ("error" in gate) return gate;

  const schoolId = await schoolIdFor(gate.db, gate.user.id);
  if (!schoolId) {
    return { error: NextResponse.json({ error: "Akaun ini tiada sekolah" }, { status: 400 }) };
  }

  const { data: setting, error } = await gate.db
    .from("school_setting")
    .select("current_session")
    .eq("school_id", schoolId)
    .maybeSingle();
  if (error) {
    console.error("[classes] carry session read failed:", error.message);
    return { error: NextResponse.json({ error: "Ralat pelayan." }, { status: 500 }) };
  }
  const session = (setting as { current_session: string } | null)?.current_session;
  if (!session) {
    return {
      error: NextResponse.json({ error: "Sesi sekolah tidak ditetapkan." }, { status: 409 }),
    };
  }

  return { db: gate.db, schoolId, session };
}

export async function GET(request: NextRequest): Promise<NextResponse> {
  const gate = await adminGate(request);
  if ("error" in gate) return gate.error;

  const { data, error } = await gate.db
    .from("class")
    .select("session")
    .eq("school_id", gate.schoolId)
    .eq("is_active", true)
    .lt("session", gate.session)
    .order("session", { ascending: false })
    .limit(1000);

  if (error) {
    console.error("[classes] carry lookup failed:", error.message);
    return NextResponse.json({ error: "Ralat pelayan." }, { status: 500 });
  }

  const rows = (data ?? []) as { session: string }[];
  const fromSession = rows[0]?.session ?? null;
  const count = fromSession === null ? 0 : rows.filter((r) => r.session === fromSession).length;
  return NextResponse.json({ fromSession, count });
}

export async function POST(request: NextRequest): Promise<NextResponse> {
  const gate = await adminGate(request);
  if ("error" in gate) return gate.error;

  let raw: unknown;
  try {
    raw = await request.json();
  } catch {
    return NextResponse.json({ error: "JSON tidak sah" }, { status: 400 });
  }
  const parsed = carrySchema.safeParse(raw);
  if (!parsed.success) {
    return NextResponse.json(
      { error: parsed.error.issues[0]?.message ?? "Data tidak sah" },
      { status: 422 },
    );
  }
  const fromSession = parsed.data.fromSession;
  if (fromSession === gate.session) {
    return NextResponse.json({ error: "Sesi semasa tidak perlu disalin." }, { status: 422 });
  }

  const { data: source, error: readErr } = await gate.db
    .from("class")
    .select("nama, tahun, tingkatan")
    .eq("school_id", gate.schoolId)
    .eq("session", fromSession)
    .eq("is_active", true)
    .order("nama", { ascending: true });

  if (readErr) {
    console.error("[classes] carry read failed:", readErr.message);
    return NextResponse.json({ error: "Ralat pelayan." }, { status: 500 });
  }

  let copied = 0;
  let skipped = 0;
  for (const c of (source ?? []) as {
    nama: string;
    tahun: number | null;
    tingkatan: number | null;
  }[]) {
    const { error: insertErr } = await gate.db.from("class").insert({
      school_id: gate.schoolId,
      nama: c.nama,
      tahun: c.tahun,
      tingkatan: c.tingkatan,
      session: gate.session,
      is_active: true,
    });
    if (insertErr) {
      if ((insertErr as { code?: string }).code === "23505") {
        skipped += 1;
        continue;
      }
      console.error("[classes] carry insert failed:", insertErr.message);
      return NextResponse.json({ error: "Ralat pelayan." }, { status: 500 });
    }
    copied += 1;
  }

  return NextResponse.json({ ok: true, fromSession, copied, skipped });
}
