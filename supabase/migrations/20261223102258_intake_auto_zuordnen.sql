-- intake_auto_zuordnen: traegt nicht zugeordnete Antworten (intake_unzugeordnet) am richtigen Deal ein,
-- nur wenn token oder zitat den Deal eindeutig belegt. Aufrufer: taeglicher Kampagnen-Review.
-- domain allein ordnet nicht zu (Schultraeger-Domains koennen zu mehreren Schulen gehoeren): Grund 'nur_domain' mit
-- vorschlag_deal_id. domain ist Zusatzbeleg und Gegenprobe (anderer Deal: 'widerspruch_belege').
-- Keine Stufenaenderung, kein Opt-out, kein Vorschlag. Vorbild: verloren_stufe2_ausfuehren.
-- CREATE ohne OR REPLACE: eine schon vorhandene Fassung bricht die Migration ab.

CREATE FUNCTION public.intake_auto_zuordnen(p_ausfuehren boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c_pipelines constant uuid[] := ARRAY[
    '61b1b7e2-0d21-4ec0-a298-6fa12d9eb36e',  -- Werteraum - Schulen
    'ffcb34b3-7fa6-48b2-986d-2705ed6f730b',  -- Viktoria Rebensburg - Schulen
    '341c067d-39fe-46ae-82c7-33d6c55a2a60'   -- Viktoria Rebensburg - Stiftungen
  ]::uuid[];
  c_max     constant int := 30;
  v_liste   jsonb := '[]'::jsonb;
  v_ohne    jsonb := '[]'::jsonb;
  v_fehler  jsonb := '[]'::jsonb;
  v_n       int := 0;
  v_ok      int := 0;
  v_rows    int;
  v_status  text;
  v_kamp    uuid;
  v_i       intake_unzugeordnet%ROWTYPE;
  v_r       record;
BEGIN
  -- Kein paralleler Lauf (zweiter Aufruf in derselben Zeit bekommt 'laeuft_bereits').
  IF NOT pg_try_advisory_xact_lock(hashtext('intake_auto_zuordnen')) THEN
    RETURN jsonb_build_object('ok', false, 'status', 'laeuft_bereits');
  END IF;

  FOR v_r IN
    WITH roh AS MATERIALIZED (
      SELECT i.id, i.eingang_at, i.message_id, i.betreff, i.absender, i.zugeordnet_deal_id,
             lower(btrim(i.absender, E' \t\r\n''"<>')) AS adresse,
             lower(split_part(btrim(i.absender, E' \t\r\n''"<>'), '@', 2)) AS domain,
             s.n AS n_spiegel, s.klasse, s.txt
        FROM intake_unzugeordnet i
        CROSS JOIN LATERAL (
          SELECT count(*) AS n, min(k.klasse_regel) AS klasse,
                 min(coalesce(nullif(btrim(p.text_body), ''), p.html_body)) AS txt
            FROM postfach_spiegel p
            JOIN v_postfach_spiegel_klasse k ON k.id = p.id
           WHERE p.message_id = i.message_id) s
       WHERE i.status = 'offen' AND i.typ = 'reply'
    ),
    -- (i) token: /t/<slug>/<8 Hex> = Praefix der ID des Hauptkontakts
    token AS (
      SELECT r.id, array_agg(DISTINCT d.id) AS deals
        FROM roh r
        CROSS JOIN LATERAL regexp_matches(r.txt, '/t/[^/[:space:]]+/([0-9a-f]{8})(?![0-9a-f])', 'gi') m
        JOIN contacts c ON left(c.id::text, 8) = lower(m[1]) AND c.deleted_at IS NULL
        JOIN deals d    ON d.primary_contact_id = c.id AND d.deleted_at IS NULL
       GROUP BY r.id
    ),
    -- (ii) zitat: Mailadresse im Text = Adresse eines Hauptkontakts
    zitat AS (
      SELECT r.id, array_agg(DISTINCT d.id) AS deals
        FROM roh r
        CROSS JOIN LATERAL regexp_matches(r.txt, '[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}', 'gi') m
        JOIN contacts c ON lower(btrim(c.email)) = lower(m[1]) AND c.deleted_at IS NULL
        JOIN deals d    ON d.primary_contact_id = c.id AND d.deleted_at IS NULL
       GROUP BY r.id
    ),
    -- (iii) domain: Absender-Domain gehoert ueber alle aktiven Kontakte zu genau einer Firma und genau einem Deal
    dom_kontakt AS (
      SELECT r.id, c.id AS contact_id
        FROM roh r
        JOIN contacts c ON c.deleted_at IS NULL AND lower(split_part(btrim(c.email), '@', 2)) = r.domain
       WHERE r.domain <> ''
         AND r.domain !~ '^(gmail|googlemail|gmx|web|t-online|yahoo|hotmail|outlook|icloud|aol|freenet|posteo|mail)\.'
    ),
    dom_firma AS (
      SELECT k.id, k.contact_id, f.company_id
        FROM dom_kontakt k
        LEFT JOIN LATERAL (
          SELECT cc.company_id FROM company_contacts cc WHERE cc.contact_id = k.contact_id
          UNION
          SELECT d.company_id FROM deals d
           WHERE d.primary_contact_id = k.contact_id AND d.deleted_at IS NULL AND d.company_id IS NOT NULL) f ON true
    ),
    domain AS (
      SELECT f.id, array_agg(DISTINCT d.id) AS deals,
             -- Kontakt ohne Firma zaehlt als eigene Firma (im Zweifel mehrdeutig)
             count(DISTINCT coalesce(f.company_id, f.contact_id)) AS firmen
        FROM dom_firma f
        LEFT JOIN deals d ON d.deleted_at IS NULL
                         AND (d.company_id = f.company_id OR d.primary_contact_id = f.contact_id)
       GROUP BY f.id
    ),
    -- Eindeutigkeit ueber ALLE nicht geloeschten Deals (jede Pipeline, auch lost/won); erst danach Filter auf offen.
    treffer AS (
      SELECT r.*,
             CASE WHEN cardinality(t.deals) = 1 THEN t.deals[1] END AS d_token,
             CASE WHEN cardinality(z.deals) = 1 THEN z.deals[1] END AS d_zitat,
             CASE WHEN cardinality(o.deals) = 1 AND o.firmen = 1 THEN o.deals[1] END AS d_domain,
             coalesce(cardinality(t.deals) > 1, false) OR coalesce(cardinality(z.deals) > 1, false)
               OR coalesce(cardinality(o.deals) > 1 OR o.firmen > 1, false) AS mehrdeutig
        FROM roh r
        LEFT JOIN token t  ON t.id = r.id
        LEFT JOIN zitat z  ON z.id = r.id
        LEFT JOIN domain o ON o.id = r.id
    ),
    urteil AS (
      SELECT t.*, coalesce(t.d_token, t.d_zitat, t.d_domain) AS deal_id,
             (SELECT count(DISTINCT x) FROM unnest(ARRAY[t.d_token, t.d_zitat, t.d_domain]) x) AS n_deals,
             concat_ws('+', CASE WHEN t.d_token  IS NOT NULL THEN 'token'  END,
                            CASE WHEN t.d_zitat  IS NOT NULL THEN 'zitat'  END,
                            CASE WHEN t.d_domain IS NOT NULL THEN 'domain' END) AS beleg
        FROM treffer t
    )
    SELECT u.id AS intake_id, u.deal_id, u.beleg, d.primary_contact_id AS contact_id,
           CASE
             WHEN u.n_spiegel = 0 THEN 'kein_spiegel'
             WHEN u.n_spiegel > 1 THEN 'mehrere_spiegel'
             WHEN u.klasse <> 'antwort' THEN 'klasse_' || u.klasse
             WHEN EXISTS (SELECT 1 FROM deal_activities a WHERE a.metadata ->> 'message_id' = u.message_id)
               THEN 'schon_eingetragen'
             WHEN u.n_deals > 1 THEN 'widerspruch_belege'
             WHEN u.n_deals = 0 AND u.mehrdeutig THEN 'mehrdeutig'
             WHEN u.n_deals = 0 THEN 'kein_beleg'
             WHEN u.d_token IS NULL AND u.d_zitat IS NULL THEN 'nur_domain'
             WHEN d.status <> 'open' OR NOT (d.pipeline_id = ANY (c_pipelines)) THEN 'deal_nicht_offen'
             WHEN hk.id IS NULL THEN 'kein_hauptkontakt'
           END AS grund
      FROM urteil u
      LEFT JOIN deals d     ON d.id = u.deal_id
      LEFT JOIN contacts hk ON hk.id = d.primary_contact_id AND hk.deleted_at IS NULL
     ORDER BY u.eingang_at, u.id
  LOOP
    IF v_r.grund IS NULL AND v_n >= c_max THEN
      v_ohne := v_ohne || jsonb_build_object('intake_id', v_r.intake_id, 'grund', 'limit_' || c_max);
    ELSIF v_r.grund IS NULL THEN
      v_n := v_n + 1;
      v_liste := v_liste || jsonb_build_object('intake_id', v_r.intake_id, 'deal_id', v_r.deal_id, 'beleg', v_r.beleg);
    ELSE
      v_ohne := v_ohne || (jsonb_build_object('intake_id', v_r.intake_id, 'grund', v_r.grund)
                           || CASE WHEN v_r.grund = 'nur_domain'
                                   THEN jsonb_build_object('vorschlag_deal_id', v_r.deal_id) ELSE '{}'::jsonb END);
    END IF;
  END LOOP;

  IF NOT p_ausfuehren THEN
    RETURN jsonb_build_object('ok', true, 'modus', 'trockenlauf', 'kandidaten', v_n, 'ausgefuehrt', 0,
                              'fehler', v_fehler, 'liste', v_liste, 'offen_ohne_beleg', v_ohne);
  END IF;

  FOR v_r IN
    SELECT (e ->> 'intake_id')::uuid AS intake_id, (e ->> 'deal_id')::uuid AS deal_id, e ->> 'beleg' AS beleg
      FROM jsonb_array_elements(v_liste) e
  LOOP
    BEGIN  -- Teiltransaktion je Kandidat: ein Fehler nimmt nur diesen Kandidaten zurueck.
      -- Zeile sperren und erneut pruefen: ein Mensch kann sie inzwischen bearbeitet haben.
      SELECT * INTO v_i FROM intake_unzugeordnet WHERE id = v_r.intake_id AND status = 'offen' FOR UPDATE;
      IF NOT FOUND THEN RAISE EXCEPTION 'Intake nicht mehr offen'; END IF;
      IF EXISTS (SELECT 1 FROM deal_activities a WHERE a.metadata ->> 'message_id' = v_i.message_id) THEN
        RAISE EXCEPTION 'message_id schon eingetragen';
      END IF;

      -- Kampagne der letzten ausgehenden Mail vor der Antwort (gleiche Regel wie set_campaign_id_aus_mail).
      v_kamp := (SELECT a.campaign_id FROM deal_activities a
                  WHERE a.deal_id = v_r.deal_id AND a.activity_type = 'email' AND a.deleted_at IS NULL
                    AND a.campaign_id IS NOT NULL AND a.created_at <= v_i.eingang_at
                  ORDER BY a.created_at DESC LIMIT 1);

      INSERT INTO deal_activities (deal_id, contact_id, activity_type, title, description, status,
                                   auto_generated, created_at, campaign_id, metadata)
      SELECT d.id, d.primary_contact_id, 'email_reply', coalesce(nullif(btrim(v_i.betreff), ''), '(ohne Betreff)'),
             coalesce(nullif(btrim(p.text_body), ''), p.html_body), 'completed',
             true, v_i.eingang_at, v_kamp,
             jsonb_build_object('quelle', 'intake_unzugeordnet ' || v_i.id, 'absender', v_i.absender,
                                'message_id', v_i.message_id, 'beleg', v_r.beleg,
                                'nachgetragen_von', 'intake_auto_zuordnen')
        FROM deals d
        JOIN postfach_spiegel p ON p.message_id = v_i.message_id
       WHERE d.id = v_r.deal_id AND d.status = 'open' AND d.deleted_at IS NULL;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      IF v_rows <> 1 THEN RAISE EXCEPTION 'deal_activities: % Zeilen', v_rows; END IF;

      -- Erst NACH dem INSERT lesen: trg_wr_widerspruch setzt bei einem Widerspruch im Text bereits
      -- 'blocked_widerspruch'. Sperren, replied und terminated bleiben unberuehrt.
      SELECT c.id, c.outreach_status INTO v_i.zugeordnet_contact_id, v_status
        FROM deals d JOIN contacts c ON c.id = d.primary_contact_id AND c.deleted_at IS NULL
       WHERE d.id = v_r.deal_id
         FOR UPDATE OF c;
      IF NOT FOUND THEN RAISE EXCEPTION 'Hauptkontakt fehlt'; END IF;
      IF v_status IN ('email_sent', 'link_clicked', 'pending') THEN
        UPDATE contacts SET outreach_status = 'replied', updated_at = now()
         WHERE id = v_i.zugeordnet_contact_id;
        GET DIAGNOSTICS v_rows = ROW_COUNT;
        IF v_rows <> 1 THEN RAISE EXCEPTION 'contacts: % Zeilen', v_rows; END IF;
      END IF;

      -- erledigt_von bleibt NULL: kein Mensch.
      UPDATE intake_unzugeordnet
         SET status = 'zugeordnet', zugeordnet_deal_id = v_r.deal_id,
             zugeordnet_contact_id = v_i.zugeordnet_contact_id,
             notiz = 'automatisch, Beleg: ' || v_r.beleg, erledigt_at = now(), updated_at = now()
       WHERE id = v_i.id AND status = 'offen';
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      IF v_rows <> 1 THEN RAISE EXCEPTION 'intake_unzugeordnet: % Zeilen', v_rows; END IF;

      v_ok := v_ok + 1;
    EXCEPTION WHEN OTHERS THEN
      v_fehler := v_fehler || jsonb_build_object('intake_id', v_r.intake_id, 'deal_id', v_r.deal_id,
                                                 'fehler', SQLERRM, 'sqlstate', SQLSTATE);
    END;
  END LOOP;

  RETURN jsonb_build_object('ok', jsonb_array_length(v_fehler) = 0, 'modus', 'ausfuehren', 'kandidaten', v_n,
                            'ausgefuehrt', v_ok, 'fehler', v_fehler, 'liste', v_liste, 'offen_ohne_beleg', v_ohne);
END
$function$;

REVOKE ALL ON FUNCTION public.intake_auto_zuordnen(boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.intake_auto_zuordnen(boolean) TO service_role;