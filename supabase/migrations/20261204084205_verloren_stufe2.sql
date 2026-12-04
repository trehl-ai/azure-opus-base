-- Antwort-Assistent Stufe 2 fuer Vorschlaege der Art 'verloren' (Doing dd93811c, Freigabe Tomi 04.12.2026)
-- Der taegliche Review ruft verloren_stufe2_ausfuehren(true) auf. Ausgefuehrt werden nur Vorschlaege,
-- denen 24 h lang niemand widersprochen hat; alle Bedingungen stehen hart in dieser Funktion.
-- Die Entscheidung selbst laeuft ueber vorschlag_entscheiden (gleicher Weg wie der Klick in "Zu erledigen"),
-- mit der Nutzeridentitaet des Freigabe-Kontos 81de2da3 (admin), nur transaktionslokal gesetzt.

CREATE OR REPLACE FUNCTION public.verloren_stufe2_ausfuehren(p_ausfuehren boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $fn$
DECLARE
  c_konto  constant uuid := '81de2da3-eef1-4b20-955f-09aed66bc1a3';
  c_grund  constant text := 'Stufe 2: automatisch nach 24 h ohne Widerspruch (Freigabe Tomi 04.12.2026)';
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
       AND v.created_at <= now() - interval '24 hours'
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
             description = 'Stufe 2 automatisch: nach 24 h ohne Widerspruch ausgeführt (Freigabe Tomi 04.12.2026).'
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
$fn$;

REVOKE ALL ON FUNCTION public.verloren_stufe2_ausfuehren(boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verloren_stufe2_ausfuehren(boolean) TO service_role;
