-- Stufe 2 Wartezeit 24 h -> 20 h: Der Review laeuft ca. 10:01 Europe/Berlin, Vorschlaege entstehen ca. 10:05;
-- mit 24 h waeren sie beim naechsten Lauf erst 23,9 h alt und Stufe 2 griffe erst nach ca. 48 h.
-- Basis: Live-Definitionen (pg_get_functiondef) vom 14.12.2026. Rechte bleiben unveraendert (CREATE OR REPLACE).

CREATE OR REPLACE FUNCTION public.verloren_stufe2_ausfuehren(p_ausfuehren boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c_konto  constant uuid := '81de2da3-eef1-4b20-955f-09aed66bc1a3';
  c_grund  constant text := 'Stufe 2: automatisch nach 20 h (nächster Review-Lauf) ohne Widerspruch (Freigabe Tomi 04.12.2026)';
  c_stufen constant uuid[] := ARRAY[
    -- Werteraum - Schulen (61b1b7e2): Identifiziert, Mailing erhalten, 2. Mailing, Wiedervorlage, Antwort erhalten
    'e090b0f7-a646-494d-b069-2dcd0726c5f9','eed128e9-373f-44a1-aaef-f705ce9511da','90c35866-ef9f-4dcf-be23-3e9ddecc1ae7',
    'e152c133-d3c2-43f8-8e46-792933734fe3','ce17aedc-ec18-46b7-8f17-1ad6bd9f9115',
    -- Viktoria Rebensburg - Schulen (ffcb34b3, F&A): Identifiziert, Mailing erhalten, 2. Mailing, Antwort erhalten
    'e160d474-a1e3-41e6-abf4-417ea42a1f12','4d19e9f0-5a92-4fda-aec5-4fa06dc2a4e2','cdef1f33-d27b-47ca-b353-8255eea92632',
    'ae11b0dc-3319-45b4-b42c-c6a0edf93d53',
    -- Viktoria Rebensburg - Stiftungen (341c067d): Qualifiziert, Infomaterial erhalten, Wiedervorlage
    'e66eaa7f-3d06-4487-a550-59b5df07d502','e05eec0b-3cb2-4da4-bebb-64b742a38610','a79ab374-4603-457c-a196-584a20a88f46'
  ]::uuid[];
  v_liste   jsonb := '[]'::jsonb;
  v_fehler  jsonb := '[]'::jsonb;
  v_n       int := 0;
  v_ok      int := 0;
  v_res     jsonb;
  v_rows    int;
  v_claims  text;
  v_sub     text;
  r         record;
BEGIN
  -- Kein paralleler Lauf (zweiter Aufruf in derselben Zeit bekommt 'laeuft_bereits').
  IF NOT pg_try_advisory_xact_lock(hashtext('verloren_stufe2_ausfuehren')) THEN
    RETURN jsonb_build_object('ok', false, 'status', 'laeuft_bereits');
  END IF;

  FOR r IN
    SELECT v.id AS vorschlag_id, v.deal_id, ps.name AS stufe,
           round((extract(epoch FROM now() - v.created_at) / 3600)::numeric, 1) AS alter_h
      FROM antwort_vorschlaege v
      JOIN deals d            ON d.id = v.deal_id
      JOIN pipeline_stages ps ON ps.id = d.pipeline_stage_id
     WHERE v.status = 'offen'
       AND v.art = 'verloren'
       AND v.erstellt_von LIKE 'review %'
       AND v.created_at <= now() - interval '20 hours'
       AND v.reply_activity_id IS NOT NULL
       AND EXISTS (SELECT 1 FROM deal_activities a
                    WHERE a.id = v.reply_activity_id AND a.activity_type = 'email_reply' AND a.deleted_at IS NULL)
       AND d.status = 'open'
       AND d.deleted_at IS NULL
       AND d.pipeline_stage_id = ANY (c_stufen)
       AND NOT EXISTS (SELECT 1 FROM deal_activities a
                        WHERE a.deal_id = v.deal_id AND a.deleted_at IS NULL
                          AND a.activity_type = 'email_reply' AND a.created_at > v.created_at)
       AND NOT EXISTS (SELECT 1 FROM antwort_vorschlaege x
                        WHERE x.deal_id = v.deal_id AND x.status = 'abgelehnt'
                          AND coalesce(x.entschieden_am, x.created_at) > now() - interval '21 days')
     ORDER BY v.created_at
     LIMIT 30
  LOOP
    v_n := v_n + 1;
    v_liste := v_liste || jsonb_build_object('vorschlag_id', r.vorschlag_id, 'deal_id', r.deal_id,
                                             'stufe', r.stufe, 'alter_h', r.alter_h);
  END LOOP;

  IF NOT p_ausfuehren THEN
    RETURN jsonb_build_object('ok', true, 'modus', 'trockenlauf', 'kandidaten', v_n,
                              'ausgefuehrt', 0, 'fehler', v_fehler, 'liste', v_liste);
  END IF;

  -- Freigabe-Konto muss existieren, aktiv und admin sein, sonst nichts ausfuehren.
  IF NOT EXISTS (SELECT 1 FROM users u WHERE u.id = c_konto AND u.role = 'admin' AND coalesce(u.is_active, false)) THEN
    RETURN jsonb_build_object('ok', false, 'status', 'freigabe_konto_ungueltig', 'kandidaten', v_n,
                              'ausgefuehrt', 0, 'fehler', v_fehler, 'liste', v_liste);
  END IF;

  v_claims := current_setting('request.jwt.claims', true);
  v_sub    := current_setting('request.jwt.claim.sub', true);

  FOR r IN SELECT (e ->> 'vorschlag_id')::uuid AS vorschlag_id, (e ->> 'deal_id')::uuid AS deal_id
             FROM jsonb_array_elements(v_liste) e
  LOOP
    BEGIN  -- Teiltransaktion je Kandidat: ein Fehler nimmt nur diesen Kandidaten zurueck.
      PERFORM set_config('request.jwt.claims',
                         jsonb_build_object('sub', c_konto, 'role', 'authenticated')::text, true);
      PERFORM set_config('request.jwt.claim.sub', c_konto::text, true);

      v_res := public.vorschlag_entscheiden(r.vorschlag_id, 'bestaetigen');
      IF NOT coalesce((v_res ->> 'ok')::boolean, false) OR v_res ->> 'status' IS DISTINCT FROM 'bestaetigt' THEN
        RAISE EXCEPTION 'vorschlag_entscheiden: %', v_res::text;
      END IF;

      UPDATE antwort_vorschlaege SET entscheidung_grund = c_grund
       WHERE id = r.vorschlag_id AND status = 'bestaetigt';
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      IF v_rows <> 1 THEN RAISE EXCEPTION 'entscheidung_grund: % Zeilen', v_rows; END IF;

      -- Die von vorschlag_entscheiden im selben Aufruf angelegte Notiz (gleiche Transaktionszeit now()).
      UPDATE deal_activities
         SET title       = 'Vorschlag bestätigt (Stufe 2 automatisch): verloren',
             description = 'Stufe 2 automatisch: nach 20 h (nächster Review-Lauf) ohne Widerspruch ausgeführt (Freigabe Tomi 04.12.2026).'
                           || E'\n' || description,
             metadata    = metadata || jsonb_build_object('stufe2', true, 'quelle', 'verloren_stufe2_ausfuehren')
       WHERE deal_id = r.deal_id
         AND activity_type = 'note'
         AND metadata ->> 'vorschlag_id' = r.vorschlag_id::text
         AND created_at = now();
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      IF v_rows <> 1 THEN RAISE EXCEPTION 'Notiz: % Zeilen', v_rows; END IF;

      v_ok := v_ok + 1;
    EXCEPTION WHEN OTHERS THEN
      v_fehler := v_fehler || jsonb_build_object('vorschlag_id', r.vorschlag_id, 'deal_id', r.deal_id,
                                                 'fehler', SQLERRM, 'sqlstate', SQLSTATE);
    END;
  END LOOP;

  -- Nutzeridentitaet des Aufrufers wiederherstellen (gilt sonst bis Transaktionsende).
  PERFORM set_config('request.jwt.claims', coalesce(v_claims, ''), true);
  PERFORM set_config('request.jwt.claim.sub', coalesce(v_sub, ''), true);

  RETURN jsonb_build_object('ok', jsonb_array_length(v_fehler) = 0, 'modus', 'ausfuehren', 'kandidaten', v_n,
                            'ausgefuehrt', v_ok, 'fehler', v_fehler, 'liste', v_liste);
END
$function$;

CREATE OR REPLACE FUNCTION public.einzelmail_stufe2_freigeben(p_ausfuehren boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c_konto  constant uuid := '81de2da3-eef1-4b20-955f-09aed66bc1a3';
  c_grund  constant text := 'Stufe 2 Mail: automatisch nach 20 h (nächster Review-Lauf) ohne Widerspruch (Entscheidung Tomi 14.12.2026)';
  c_pipelines constant uuid[] := ARRAY[
    '61b1b7e2-0d21-4ec0-a298-6fa12d9eb36e',  -- Werteraum - Schulen
    'ffcb34b3-7fa6-48b2-986d-2705ed6f730b',  -- Viktoria Rebensburg - Schulen
    '341c067d-39fe-46ae-82c7-33d6c55a2a60'   -- Viktoria Rebensburg - Stiftungen
  ]::uuid[];
  c_stufen_aus constant uuid[] := ARRAY[
    -- Werteraum - Schulen (61b1b7e2): Terminiert, Angebot erstellt, Gewonnen
    '6cfd9d0a-cdfa-4048-b711-bf63bd4640b6','dfe22f01-ef2f-4f5e-80ff-29b485d16017','b088d711-a37b-4b00-abde-57f504567775',
    -- Viktoria Rebensburg - Schulen (ffcb34b3): Terminiert, Angebot erstellt, Gewonnen
    '7654b0bd-137d-48e5-bb0f-2e34419087d9','23c2ab90-3f25-460d-a1d1-6ce6b66f1df3','0f967d6e-8521-428e-b8b3-bd46df621ff4',
    -- Viktoria Rebensburg - Stiftungen (341c067d): Terminiert, Angebot erstellt, Gewonnen
    '2a52e33e-00f1-4f4c-a138-213b144fd33c','3138b0ba-eab8-4edd-97cc-3016f74891ff','f9d7d2d2-8d91-4bda-a12c-f1e77d30f2bd'
  ]::uuid[];
  c_betraege constant text[] := ARRAY['26.545','26.000','7.500','15.000','30.000'];
  -- Versandtag heute und naechster Werktag (Europe/Berlin; Fr +3, Sa +2, sonst +1).
  v_heute      date := (now() AT TIME ZONE 'Europe/Berlin')::date;
  v_naechster  date := v_heute + CASE extract(isodow FROM v_heute) WHEN 5 THEN 3 WHEN 6 THEN 2 ELSE 1 END;
  v_liste   jsonb := '[]'::jsonb;
  v_fehler  jsonb := '[]'::jsonb;
  v_n       int := 0;
  v_ok      int := 0;
  v_res     jsonb;
  v_rows    int;
  v_claims  text;
  v_sub     text;
  r         record;
BEGIN
  -- Kein paralleler Lauf (zweiter Aufruf in derselben Zeit bekommt 'laeuft_bereits').
  IF NOT pg_try_advisory_xact_lock(hashtext('einzelmail_stufe2_freigeben')) THEN
    RETURN jsonb_build_object('ok', false, 'status', 'laeuft_bereits');
  END IF;

  FOR r IN
    SELECT v.id AS vorschlag_id, v.einzelmail_id, v.deal_id, e.email,
           round((extract(epoch FROM now() - v.created_at) / 3600)::numeric, 1) AS alter_h
      FROM antwort_vorschlaege v
      JOIN einzelmailings e   ON e.id = v.einzelmail_id
      JOIN deals d            ON d.id = v.deal_id AND d.id = e.deal_id
      JOIN pipeline_stages ps ON ps.id = d.pipeline_stage_id
      JOIN contacts c         ON c.id = e.contact_id AND c.deleted_at IS NULL
     WHERE v.art = 'einzelmail'
       AND v.status = 'offen'
       AND v.erstellt_von LIKE 'review %'
       AND v.einzelmail_id IS NOT NULL
       AND v.created_at BETWEEN now() - interval '7 days' AND now() - interval '20 hours'
       -- Einzelmail: Review-Entwurf, 24 h unveraendert
       AND e.status = 'entwurf'
       AND e.gesendet_am IS NULL
       AND (e.hinweis LIKE 'Review %' OR e.hinweis LIKE 'Abschlussmail Review %')
       AND greatest(e.created_at, e.updated_at) <= now() - interval '20 hours'
       -- Deal: offen, ohne Projektleiter, nicht in Termin-/Angebots-/Gewonnen-Stufe, nicht Blacklist
       AND d.status = 'open'
       AND d.deleted_at IS NULL
       AND d.projektleiter_user_id IS NULL
       AND d.pipeline_id = ANY (c_pipelines)
       AND NOT (d.pipeline_stage_id = ANY (c_stufen_aus))
       AND ps.name <> 'Blacklist'
       -- Seit dem Vorschlag keine Antwort, kein Termin, keine Notiz eines Menschen
       AND NOT EXISTS (SELECT 1 FROM deal_activities a
                        WHERE a.deal_id = v.deal_id AND a.deleted_at IS NULL AND a.created_at > v.created_at
                          AND (a.activity_type IN ('email_reply','meeting')
                               OR (a.activity_type = 'note' AND a.created_by_user_id IS NOT NULL)))
       -- Kein Widerspruch am Deal in den letzten 21 Tagen
       AND NOT EXISTS (SELECT 1 FROM antwort_vorschlaege x
                        WHERE x.deal_id = v.deal_id AND x.status = 'abgelehnt'
                          AND coalesce(x.entschieden_am, x.created_at) > now() - interval '21 days')
       AND NOT EXISTS (SELECT 1 FROM einzelmailings z
                        WHERE z.deal_id = v.deal_id AND z.status = 'zurueckgestellt'
                          AND coalesce(z.updated_at, z.created_at) > now() - interval '21 days')
       -- Empfaenger: dieselben Bedingungen wie get_einzelmails_faellig_v2
       AND (e.contact_id = d.primary_contact_id
            OR EXISTS (SELECT 1 FROM company_contacts cc
                       WHERE cc.company_id = d.company_id AND cc.contact_id = e.contact_id))
       AND lower(btrim(c.email)) = lower(btrim(e.email))
       AND c.bounce_at IS NULL
       AND coalesce(c.outreach_status,'') NOT LIKE 'blocked%'
       AND coalesce(c.outreach_status,'') <> 'bounced'
       AND NOT EXISTS (SELECT 1 FROM marketing_opt_out mo WHERE mo.email_normalized = lower(btrim(e.email)))
       AND NOT firma_ist_kunde(d.company_id, d.id)
       -- Text: Pflichtbausteine, keine Platzhalter, kein HTML, kein Re:
       AND strpos(e.text, 'Kein Interesse? Eine kurze Antwort genügt') > 0
       AND strpos(e.text, 'Tomas Schwirkmann') > 0
       AND (strpos(e.text, 'cal.com/thomas-timmer/15-min-erstgesprach-werteraum') > 0
            OR strpos(e.text, 'cal.com/armin-schuster/15min-fit-und-aktiv') > 0)
       AND e.betreff NOT ILIKE 're:%'
       AND length(e.text) BETWEEN 200 AND 1800
       AND strpos(e.text, '[') = 0
       AND strpos(e.text, 'AUSFÜLLEN') = 0
       AND strpos(e.text, '<') = 0
       -- Betraege: jeder Betrag vor € / Euro aus der Freigabeliste; Waehrung vor der Zahl gar nicht
       AND NOT EXISTS (SELECT 1 FROM regexp_matches(e.text, '([0-9][0-9.,]*)[[:space:] ]*(?:€|Euro\M|EUR\M)', 'g') m
                        WHERE m[1] <> ALL (c_betraege))
       AND e.text !~ '(?:€|\mEuro|\mEUR)[[:space:] ]*[0-9]'
       -- Versandpause: dieselbe Quelle wie get_domain_tagesbudget (versand_pausiert), weder heute
       -- noch am naechsten Werktag pausiert (sonst laege die Freigabe ueber die Pause hinweg).
       AND NOT public.versand_pausiert(e.absender_domain, v_heute)
       AND NOT public.versand_pausiert(e.absender_domain, v_naechster)
     ORDER BY v.created_at
     LIMIT 5
  LOOP
    v_n := v_n + 1;
    v_liste := v_liste || jsonb_build_object('vorschlag_id', r.vorschlag_id, 'einzelmail_id', r.einzelmail_id,
                                             'deal_id', r.deal_id, 'email', r.email, 'alter_h', r.alter_h);
  END LOOP;

  IF NOT p_ausfuehren THEN
    RETURN jsonb_build_object('ok', true, 'modus', 'trockenlauf', 'kandidaten', v_n,
                              'ausgefuehrt', 0, 'fehler', v_fehler, 'liste', v_liste);
  END IF;

  -- Freigabe-Konto muss existieren, aktiv und admin sein, sonst nichts ausfuehren.
  IF NOT EXISTS (SELECT 1 FROM users u WHERE u.id = c_konto AND u.role = 'admin' AND coalesce(u.is_active, false)) THEN
    RETURN jsonb_build_object('ok', false, 'status', 'freigabe_konto_ungueltig', 'kandidaten', v_n,
                              'ausgefuehrt', 0, 'fehler', v_fehler, 'liste', v_liste);
  END IF;

  v_claims := current_setting('request.jwt.claims', true);
  v_sub    := current_setting('request.jwt.claim.sub', true);

  FOR r IN SELECT (e ->> 'vorschlag_id')::uuid AS vorschlag_id, (e ->> 'einzelmail_id')::uuid AS einzelmail_id,
                  (e ->> 'deal_id')::uuid AS deal_id
             FROM jsonb_array_elements(v_liste) e
  LOOP
    BEGIN  -- Teiltransaktion je Kandidat: ein Fehler nimmt nur diesen Kandidaten zurueck.
      PERFORM set_config('request.jwt.claims',
                         jsonb_build_object('sub', c_konto, 'role', 'authenticated')::text, true);
      PERFORM set_config('request.jwt.claim.sub', c_konto::text, true);

      v_res := public.vorschlag_entscheiden(r.vorschlag_id, 'bestaetigen', NULL, NULL, c_grund);
      IF NOT coalesce((v_res ->> 'ok')::boolean, false) OR v_res ->> 'status' IS DISTINCT FROM 'bestaetigt' THEN
        RAISE EXCEPTION 'vorschlag_entscheiden: %', v_res::text;
      END IF;

      -- Gegenprobe: Einzelmail ist jetzt durch das Freigabe-Konto freigegeben.
      PERFORM 1 FROM einzelmailings
        WHERE id = r.einzelmail_id AND status = 'freigegeben' AND freigegeben_von = c_konto;
      IF NOT FOUND THEN RAISE EXCEPTION 'einzelmail % nicht freigegeben', r.einzelmail_id; END IF;

      -- vorschlag_entscheiden speichert p_grund bei 'bestaetigen' nicht; wie im Vorbild nachtragen.
      UPDATE antwort_vorschlaege SET entscheidung_grund = c_grund
       WHERE id = r.vorschlag_id AND status = 'bestaetigt';
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      IF v_rows <> 1 THEN RAISE EXCEPTION 'entscheidung_grund: % Zeilen', v_rows; END IF;

      -- Die von vorschlag_entscheiden im selben Aufruf angelegte Notiz (gleiche Transaktionszeit now()).
      UPDATE deal_activities
         SET title       = 'Vorschlag bestätigt (Stufe 2 automatisch): einzelmail',
             description = 'Stufe 2 Mail automatisch: nach 20 h (nächster Review-Lauf) ohne Widerspruch freigegeben (Entscheidung Tomi 14.12.2026).'
                           || E'\n' || description,
             metadata    = metadata || jsonb_build_object('stufe2', true, 'quelle', 'einzelmail_stufe2_freigeben')
       WHERE deal_id = r.deal_id
         AND activity_type = 'note'
         AND metadata ->> 'vorschlag_id' = r.vorschlag_id::text
         AND created_at = now();
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      IF v_rows <> 1 THEN RAISE EXCEPTION 'Notiz: % Zeilen', v_rows; END IF;

      v_ok := v_ok + 1;
    EXCEPTION WHEN OTHERS THEN
      v_fehler := v_fehler || jsonb_build_object('vorschlag_id', r.vorschlag_id, 'einzelmail_id', r.einzelmail_id,
                                                 'deal_id', r.deal_id, 'fehler', SQLERRM, 'sqlstate', SQLSTATE);
    END;
  END LOOP;

  -- Nutzeridentitaet des Aufrufers wiederherstellen (gilt sonst bis Transaktionsende).
  PERFORM set_config('request.jwt.claims', coalesce(v_claims, ''), true);
  PERFORM set_config('request.jwt.claim.sub', coalesce(v_sub, ''), true);

  RETURN jsonb_build_object('ok', jsonb_array_length(v_fehler) = 0, 'modus', 'ausfuehren', 'kandidaten', v_n,
                            'ausgefuehrt', v_ok, 'fehler', v_fehler, 'liste', v_liste);
END
$function$;
