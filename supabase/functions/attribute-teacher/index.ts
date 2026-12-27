import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

// Ordnet einen Feedback-Eintrag dem zuletzt beendeten Kurs (und damit dem
// tatsaechlich unterrichtenden Lehrer, auch bei Vertretung) an der jeweiligen
// bSport-Venue zu. Wird von index.html direkt nach dem Speichern eines
// Feedbacks aufgerufen. bSport-Zugangsdaten liegen ausschliesslich als
// Function-Secrets vor, nie im Client-Code.
//
// bsport API V2 (seit Dezember 2026, V1 endet am 15.01.2027). Zeitraum ueber
// starts_after und starts_before, beide inklusiv. In V2 ist teacher_id die
// eingeplante Hauptlehrkraft; wer den Kurs tatsaechlich gibt, ist die
// Vertretung (substitute_teacher_id), sonst die Hauptlehrkraft. Das entspricht
// teacher_id in V1.
//
// WICHTIG: GET /classes/ kennt keinen \"ordering\"-Parameter (gegen das
// offizielle Schema V2 verifiziert). Die Antwort
// kommt also in einer nicht garantierten Reihenfolge zurueck. Deshalb NIE nur
// den ersten Treffer nehmen, sondern immer explizit ueber alle Seiten das
// Maximum nach starts_at selbst bestimmen.
//
// WICHTIG (CORS): Diese Funktion wird direkt aus dem Browser heraus von
// feedback.yttp.de aufgerufen (anderer Origin als supabase.co). Browser
// schicken davor automatisch einen OPTIONS-Preflight-Request mit den
// tatsaechlich genutzten Headern (apikey, authorization, content-type).
// Ohne eine explizite OPTIONS-Antwort mit den passenden
// Access-Control-Allow-*-Headern schlaegt der Preflight fehl und der Browser
// sendet den eigentlichen POST-Request gar nicht erst ab -- das fuehrt zu
// einem stillen \"Failed to fetch\" ohne Server-Log fuer den POST selbst.
// Die CORS-Header muessen ausserdem auf JEDER Antwort (auch der echten
// POST-Antwort) gesetzt sein, nicht nur auf der OPTIONS-Antwort.

const CORS_HEADERS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function jsonResponse(body: unknown, status: number): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...CORS_HEADERS },
  });
}

const BSPORT_BASE = "https://public.production.bsport.io";
const MAX_PAGES = 10;

// SICHERHEIT: Der Aufruf kommt mit dem oeffentlichen Anon Key, also von
// jedem. Deshalb zaehlt aus der Anfrage nur die feedback_id. Studio und
// Zeitpunkt kommen aus dem gespeicherten Eintrag, und bearbeitet wird nur ein
// frischer Eintrag, der noch keinen attribution_status hat. Sonst liesse sich
// jede Bewertung nachtraeglich einer beliebigen Lehrkraft zuordnen.
// studio_slug und submitted_at schickt die Seite noch mit, sie werden ignoriert.
const MAX_ALTER_MS = 15 * 60 * 1000;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

interface RequestBody {
  feedback_id?: string;
}

interface BsportClass {
  id: number;
  teacher_id: number | null;
  substitute_teacher_id: number | null;
  starts_at: string;
  duration_in_minutes: number | null;
  is_canceled: boolean;
}

/** Lehrkraft, die den Kurs tatsaechlich gibt: Vertretung vor Hauptlehrkraft. */
function gebendeLehrkraft(cls: BsportClass): number | null {
  return cls.substitute_teacher_id ?? cls.teacher_id ?? null;
}

class BsportFehler extends Error {
  constructor(public status: number) {
    super(`bsport ${status}`);
  }
}

/**
 * Zugang zu bsport: ueber die YTTP Middleware oder direkt. Die Middleware gilt,
 * sobald MITTE_TOOL_API_SCHLUESSEL gesetzt ist. Zurueck geht es, indem man das
 * Secret entfernt.
 */
type Zugang = { companyId: number } & (
  | { url: string; schluessel: string }
  | { headers: Record<string, string> }
);

function liesZugang(companyId: number): Zugang | null {
  const schluessel = Deno.env.get("MITTE_TOOL_API_SCHLUESSEL")?.trim();
  if (schluessel) {
    const url = Deno.env.get("MITTE_TOOL_API_URL")?.trim() ?? "";
    return url.startsWith("https://") ? { companyId, url: url.replace(/\/+$/, ""), schluessel } : null;
  }
  const apiKey = Deno.env.get("BSPORT_API_KEY");
  if (!apiKey) return null;
  return {
    companyId,
    headers: {
      "X-Api-Key": apiKey,
      "X-Client-ID": Deno.env.get("BSPORT_CLIENT_ID") ?? "yttp",
      "X-Franchisor-ID": Deno.env.get("BSPORT_FRANCHISOR_ID") ?? "173",
      "X-Company-ID": String(companyId),
    },
  };
}

function fetchPage(
  zugang: Zugang,
  venueId: number,
  periodStart: string,
  periodEnd: string,
  page: number,
): Promise<Response> {
  if ("schluessel" in zugang) {
    return fetch(`${zugang.url}/v1/bsport/kurse`, {
      method: "POST",
      headers: { authorization: `Bearer ${zugang.schluessel}`, "content-type": "application/json" },
      body: JSON.stringify({
        studio: zugang.companyId,
        raum: venueId,
        von: periodStart,
        bis: periodEnd,
        seite: page,
      }),
    });
  }
  const url =
    `${BSPORT_BASE}/api/v2/management/classes/?venue_id=${venueId}` +
    `&starts_after=${encodeURIComponent(periodStart)}&starts_before=${encodeURIComponent(periodEnd)}` +
    `&page=${page}&page_size=100`;
  return fetch(url, { headers: zugang.headers });
}

async function fetchAllClasses(
  venueId: number,
  zugang: Zugang,
  periodStart: string,
  periodEnd: string,
): Promise<BsportClass[]> {
  const all: BsportClass[] = [];
  let page = 1;
  while (page <= MAX_PAGES) {
    const res = await fetchPage(zugang, venueId, periodStart, periodEnd, page);
    // Frueher brach die Schleife hier still ab, und das Feedback landete als
    // no_class_found. Ein Fehler von bsport muss als Fehler sichtbar sein.
    if (!res.ok) {
      await res.body?.cancel();
      throw new BsportFehler(res.status);
    }
    const daten = await res.json();
    // Die Middleware packt die Antwort in das Feld bsport und nennt nur die
    // Nummer der naechsten Seite, bsport nennt zusaetzlich den Link next.
    const json = "schluessel" in zugang ? daten.bsport : daten;
    if (!Array.isArray(json?.results)) throw new BsportFehler(422);
    const results: BsportClass[] = json.results;
    all.push(...results);
    if (!(json.next ?? json.next_page) || results.length === 0) break;
    page++;
  }
  return all;
}

// Findet unter den (nicht stornierten, bereits beendeten) Kursen denjenigen
// mit dem spaetesten Startzeitpunkt -- explizit selbst berechnet, nicht auf
// die Reihenfolge der API-Antwort verlassen.
function pickMostRecentCompleted(classes: BsportClass[], submittedAtMs: number): BsportClass | null {
  let best: BsportClass | null = null;
  let bestStartMs = -Infinity;
  for (const cls of classes) {
    if (cls.is_canceled) continue;
    const startMs = new Date(cls.starts_at).getTime();
    const endMs = startMs + (cls.duration_in_minutes ?? 0) * 60 * 1000;
    if (endMs <= submittedAtMs && startMs > bestStartMs) {
      best = cls;
      bestStartMs = startMs;
    }
  }
  return best;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: CORS_HEADERS });
  }

  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  let body: RequestBody;
  try {
    body = await req.json();
  } catch {
    return jsonResponse({ error: "Invalid JSON" }, 400);
  }

  const feedback_id = body?.feedback_id;
  if (typeof feedback_id !== "string" || !UUID_RE.test(feedback_id)) {
    return jsonResponse({ error: "Missing or invalid feedback_id" }, 400);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const supabase = createClient(supabaseUrl, serviceKey);

  const { data: eintrag, error: eintragErr } = await supabase
    .from("feedback")
    .select("id, studio_id, created_at, attribution_status")
    .eq("id", feedback_id)
    .maybeSingle();

  if (eintragErr || !eintrag) {
    return jsonResponse({ error: "Not found" }, 404);
  }
  if (eintrag.attribution_status !== null) {
    return jsonResponse({ status: "already_processed" }, 409);
  }
  const submittedAtMs = new Date(eintrag.created_at).getTime();
  if (!(Date.now() - submittedAtMs <= MAX_ALTER_MS)) {
    return jsonResponse({ status: "too_old" }, 409);
  }

  // Jede Aktualisierung nur, solange der Eintrag noch unbearbeitet ist.
  const setzeErgebnis = (felder: Record<string, unknown>) =>
    supabase.from("feedback").update(felder).eq("id", feedback_id).is("attribution_status", null);

  const { data: studio, error: studioErr } = await supabase
    .from("studios")
    .select("bsport_venue_id, bsport_company_id")
    .eq("id", eintrag.studio_id)
    .maybeSingle();

  if (studioErr || !studio?.bsport_venue_id || !studio?.bsport_company_id) {
    await setzeErgebnis({ attribution_status: "no_venue_mapping" });
    return jsonResponse({ status: "no_venue_mapping" }, 200);
  }

  const zugang = liesZugang(studio.bsport_company_id);

  if (!zugang) {
    await setzeErgebnis({ attribution_status: "bsport_not_configured" });
    return jsonResponse({ status: "bsport_not_configured" }, 200);
  }

  // Ohne Millisekunden, so nimmt es auch die Middleware.
  const zeitpunkt = (ms: number) => `${new Date(ms).toISOString().slice(0, 19)}Z`;
  const periodEnd = zeitpunkt(submittedAtMs);

  let matchedClass: BsportClass | null = null;
  try {
    for (const days of [2, 30, 180]) {
      const periodStart = zeitpunkt(submittedAtMs - days * 24 * 60 * 60 * 1000);
      const classes = await fetchAllClasses(studio.bsport_venue_id, zugang, periodStart, periodEnd);
      matchedClass = pickMostRecentCompleted(classes, submittedAtMs);
      if (matchedClass) break;
    }
  } catch (e) {
    const status = e instanceof BsportFehler ? e.status : 0;
    console.error(`attribute-teacher: bsport Abruf fehlgeschlagen, Status ${status}, Venue ${studio.bsport_venue_id}`);
    await setzeErgebnis({ attribution_status: "bsport_error" });
    return jsonResponse({ status: "bsport_error" }, 200);
  }

  if (!matchedClass) {
    await setzeErgebnis({ attribution_status: "no_class_found" });
    return jsonResponse({ status: "no_class_found" }, 200);
  }

  await setzeErgebnis({
    bsport_teacher_id: gebendeLehrkraft(matchedClass),
    bsport_class_id: matchedClass.id,
    bsport_class_started_at: matchedClass.starts_at,
    attribution_status: "matched",
  });

  return jsonResponse(
    { status: "matched", teacher_id: gebendeLehrkraft(matchedClass), class_id: matchedClass.id },
    200,
  );
});
