-- Nachfass-Sperre bei Antwort: vier Nachfass-Funktionen liefern keinen Kandidaten mehr,
-- wenn am Deal nach der Erstmail (bzw. nach erstmail_neustart_ab) eine email_reply liegt.
-- Anlass: Deal 4626d7f8, Antwort 07.12., Nachfass trotzdem am 18.12.2026.

DO $guard$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public.get_fua_nachfass_candidates(integer,integer,integer)', 'd2e0fb9dab39b2759b1b2c5a09158021'),
    ('public.get_vr_foerderer_nachfass_candidates(integer,integer,integer)', '4f3c7e712881875c87c85a54031807c0'),
    ('public.get_vr_stiftungen_nachfass_candidates(integer,integer)', 'a95eab8579fc25430161a8e2705fd585'),
    ('public.get_due_second_mailings(integer,integer)', '9344a23b5dbb781c5e0490b9b37f2e50')
  ) v(sig, soll)
  LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig)) IS DISTINCT FROM r.soll THEN
      RAISE EXCEPTION 'Guard: % weicht vom Recon-Stand % ab', r.sig, r.soll;
    END IF;
  END LOOP;
END
$guard$;

CREATE OR REPLACE FUNCTION public.get_fua_nachfass_candidates(p_limit integer DEFAULT 35, p_domain_cap integer DEFAULT 3, p_min_tage integer DEFAULT 21)
 RETURNS TABLE(deal_id uuid, contact_id uuid, email text, anrede_final text, company_name text, segment text, bundesland text, outreach_status text, erst_am timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH fua_erst AS (
    SELECT da.deal_id, COALESCE(da.contact_id, d.primary_contact_id) AS contact_id, min(da.created_at) AS erst_am
    FROM deal_activities da
    JOIN deals d ON d.id = da.deal_id
    WHERE da.deleted_at IS NULL
      AND da.activity_type = 'email'
      AND da.campaign_id = '11da18f2-9ea8-4950-9d2a-42416f0aef39'::uuid   -- VR Fit & Aktiv — Schulen
    GROUP BY 1, 2
  ),
  -- Sperre ueber die ADRESSE (wie get_werteraum_candidates): bounce oder gesperrt an irgendeinem Kontakt.
  gesperrt AS (
    SELECT DISTINCT lower(btrim(c3.email)) AS mail
    FROM contacts c3
    WHERE c3.deleted_at IS NULL AND c3.email IS NOT NULL AND btrim(c3.email) <> ''
      AND (c3.bounce_at IS NOT NULL
           OR c3.outreach_status IN ('bounced','blocked_unklare_adresse','blocked_behoerde','blocked_widerspruch'))
  ),
  cand AS (
    SELECT f.deal_id, c.id AS contact_id, c.email, c.outreach_status, co.name AS company_name,
           d.segment, c.bundesland, f.erst_am,
           CASE
             WHEN COALESCE(NULLIF(btrim(c.first_name),''), NULLIF(btrim(c.last_name),'')) IS NULL
               OR btrim(c.last_name) ILIKE 'schulleitung'
               THEN anrede_team_oder_kollegium(co.name)
             WHEN c.anrede = 'Frau' THEN 'Sehr geehrte Frau ' || btrim(c.last_name)
             WHEN c.anrede = 'Herr' THEN 'Sehr geehrter Herr ' || btrim(c.last_name)
             ELSE 'Sehr geehrte/r ' || btrim(btrim(COALESCE(c.first_name,'')) || ' ' || btrim(COALESCE(c.last_name,'')))
           END AS anrede_final
    FROM fua_erst f
    JOIN deals d ON d.id = f.deal_id AND d.deleted_at IS NULL AND d.status = 'open'
    JOIN pipeline_stages ps ON ps.id = d.pipeline_stage_id
    JOIN contacts c ON c.id = f.contact_id AND c.deleted_at IS NULL
    LEFT JOIN companies co ON co.id = d.company_id
    WHERE c.email IS NOT NULL AND btrim(c.email) <> ''
      AND c.bounce_at IS NULL
      AND c.outreach_status IN ('email_sent','link_clicked')          -- Positivliste
      AND ps.name NOT IN ('Antwort erhalten','Terminiert','Angebot erstellt','Verhandlung',
                          'Gewonnen','Verloren','Blacklist','Wiedervorlage')
      AND (co.id IS NULL OR co.deleted_at IS NULL)
      AND NOT firma_ist_kunde(d.company_id, d.id)   -- 09.11.2026 Kundensperre
      AND d.segment IS DISTINCT FROM 'beruflich'   -- 17.11.2026: Berufsschulen (16–20 J.) passen nicht zu Fit & Aktiv Kl. 5–7, Entscheidung Tomi
      AND f.erst_am < now() - make_interval(days => p_min_tage)
      AND lower(btrim(c.email)) NOT IN (SELECT mail FROM gesperrt)
      AND NOT EXISTS (SELECT 1 FROM marketing_opt_out mo WHERE mo.email_normalized = lower(btrim(c.email)))
      -- Kein zweiter Kontakt vorhanden: weder WR-Nachfass (die 10 Leck-Schulen 23.-27.10.) noch F&A-Nachfass.
      AND NOT EXISTS (
        SELECT 1 FROM deal_activities x
        WHERE x.deal_id = f.deal_id AND x.deleted_at IS NULL AND x.activity_type = 'email'
          AND (x.sequence_type IN ('2nd_mailing','fua_nachfass') OR x.title ILIKE '2. Mailing%')
      )
      -- 23.12.2026: Wer nach der Erstmail geantwortet hat, bekommt keinen automatischen Nachfass.
      -- Bei erstmail_neustart_ab zaehlt der spaetere Zeitpunkt (GREATEST ignoriert NULL).
      AND NOT EXISTS (
        SELECT 1 FROM deal_activities r
        WHERE r.deal_id = f.deal_id AND r.deleted_at IS NULL AND r.activity_type = 'email_reply'
          AND r.created_at > GREATEST(f.erst_am, d.erstmail_neustart_ab)
      )
  ),
  dedup_email AS (
    SELECT DISTINCT ON (lower(email)) * FROM cand
    ORDER BY lower(email), (outreach_status = 'link_clicked') DESC, erst_am
  ),
  dedup_deal AS (
    SELECT DISTINCT ON (deal_id) * FROM dedup_email
    ORDER BY deal_id, (outreach_status = 'link_clicked') DESC, erst_am
  ),
  ranked AS (
    SELECT *, row_number() OVER (
      PARTITION BY lower(split_part(email,'@',2))
      ORDER BY (outreach_status = 'link_clicked') DESC, erst_am, contact_id) AS domain_rn
    FROM dedup_deal
  )
  SELECT deal_id, contact_id, email, anrede_final, company_name, segment, bundesland, outreach_status, erst_am
  FROM ranked
  WHERE domain_rn <= p_domain_cap
  ORDER BY (outreach_status = 'link_clicked') DESC, erst_am, contact_id
  LIMIT p_limit;
$function$;

CREATE OR REPLACE FUNCTION public.get_vr_foerderer_nachfass_candidates(p_limit integer DEFAULT 15, p_domain_cap integer DEFAULT 2, p_min_tage integer DEFAULT 14)
 RETURNS TABLE(deal_id uuid, contact_id uuid, email text, anrede_final text, company_name text, outreach_status text, erst_am timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH erst AS (
    SELECT da.deal_id, min(da.created_at) AS erst_am
    FROM deal_activities da
    WHERE da.deleted_at IS NULL AND da.activity_type = 'email'
      AND da.sequence_type = 'stiftung_erstmail_foerderer'
      AND da.campaign_id = 'c12ee0d1-5b66-4497-bfd3-73cdf1e19d94'::uuid
    GROUP BY 1
  ),
  gesperrt AS (
    SELECT DISTINCT lower(btrim(c3.email)) AS mail FROM contacts c3
    WHERE c3.deleted_at IS NULL AND c3.email IS NOT NULL AND btrim(c3.email) <> ''
      AND (c3.bounce_at IS NOT NULL
           OR c3.outreach_status IN ('bounced','blocked_unklare_adresse','blocked_behoerde','blocked_widerspruch'))
  ),
  cand AS (
    SELECT d.id AS deal_id, c.id AS contact_id, c.email, c.outreach_status, co.name AS company_name, e.erst_am,
      CASE
        WHEN COALESCE(NULLIF(btrim(c.first_name),''), NULLIF(btrim(c.last_name),'')) IS NULL
          THEN 'Sehr geehrte Damen und Herren'
        WHEN c.anrede = 'Frau' THEN 'Sehr geehrte Frau ' || btrim(c.last_name)
        WHEN c.anrede = 'Herr' THEN 'Sehr geehrter Herr ' || btrim(c.last_name)
        ELSE 'Sehr geehrte/r ' || btrim(btrim(COALESCE(c.first_name,'')) || ' ' || btrim(COALESCE(c.last_name,'')))
      END AS anrede_final
    FROM erst e
    JOIN deals d ON d.id = e.deal_id AND d.deleted_at IS NULL AND d.status = 'open'
      AND d.source = 'vr-foerderer-2611'
      AND d.pipeline_id = '341c067d-39fe-46ae-82c7-33d6c55a2a60'::uuid
    JOIN pipeline_stages ps ON ps.id = d.pipeline_stage_id AND ps.name = 'Infomaterial erhalten'
    JOIN contacts c ON c.id = d.primary_contact_id AND c.deleted_at IS NULL
    LEFT JOIN companies co ON co.id = d.company_id
    WHERE (e.erst_am AT TIME ZONE 'Europe/Berlin')::date <= (now() AT TIME ZONE 'Europe/Berlin')::date - p_min_tage
      AND c.email IS NOT NULL AND btrim(c.email) <> ''
      AND c.bounce_at IS NULL
      AND c.outreach_status IN ('email_sent','link_clicked')
      AND (co.id IS NULL OR co.deleted_at IS NULL)
      AND NOT firma_ist_kunde(d.company_id, d.id)
      AND lower(btrim(c.email)) NOT IN (SELECT mail FROM gesperrt)
      AND NOT EXISTS (SELECT 1 FROM marketing_opt_out mo WHERE mo.email_normalized = lower(btrim(c.email)))
      AND NOT EXISTS (SELECT 1 FROM deal_activities x WHERE x.deal_id = d.id AND x.deleted_at IS NULL
                      AND x.activity_type = 'email' AND x.sequence_type = 'stiftung_nachfass_foerderer')
      -- 23.12.2026: Wer nach der Erstmail geantwortet hat, bekommt keinen automatischen Nachfass.
      -- Bei erstmail_neustart_ab zaehlt der spaetere Zeitpunkt (GREATEST ignoriert NULL).
      AND NOT EXISTS (
        SELECT 1 FROM deal_activities r
        WHERE r.deal_id = d.id AND r.deleted_at IS NULL AND r.activity_type = 'email_reply'
          AND r.created_at > GREATEST(e.erst_am, d.erstmail_neustart_ab)
      )
  ),
  dedup AS (SELECT DISTINCT ON (lower(email)) * FROM cand ORDER BY lower(email), erst_am),
  ranked AS (
    SELECT *, row_number() OVER (PARTITION BY lower(split_part(email,'@',2)) ORDER BY erst_am, contact_id) AS domain_rn
    FROM dedup)
  SELECT deal_id, contact_id, email, anrede_final, company_name, outreach_status, erst_am
  FROM ranked WHERE domain_rn <= p_domain_cap
  ORDER BY erst_am, contact_id
  LIMIT p_limit;
$function$;

CREATE OR REPLACE FUNCTION public.get_vr_stiftungen_nachfass_candidates(p_limit integer DEFAULT 15, p_domain_cap integer DEFAULT 2)
 RETURNS TABLE(deal_id uuid, contact_id uuid, email text, anrede_final text, company_name text, outreach_status text, erst_am timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH erst AS (
    SELECT da.deal_id, min(da.created_at) AS erst_am
    FROM deal_activities da
    WHERE da.deleted_at IS NULL AND da.activity_type = 'email'
      AND da.campaign_id = 'c12ee0d1-5b66-4497-bfd3-73cdf1e19d94'::uuid   -- VR Fit & Aktiv — Stiftungen
    GROUP BY 1
  ),
  gesperrt AS (
    SELECT DISTINCT lower(btrim(c3.email)) AS mail FROM contacts c3
    WHERE c3.deleted_at IS NULL AND c3.email IS NOT NULL AND btrim(c3.email) <> ''
      AND (c3.bounce_at IS NOT NULL
           OR c3.outreach_status IN ('bounced','blocked_unklare_adresse','blocked_behoerde','blocked_widerspruch'))
  ),
  cand AS (
    SELECT e.deal_id, c.id AS contact_id, c.email, c.outreach_status, co.name AS company_name, e.erst_am,
      CASE
        WHEN COALESCE(NULLIF(btrim(c.first_name),''), NULLIF(btrim(c.last_name),'')) IS NULL
          THEN 'Sehr geehrte Damen und Herren'
        WHEN c.anrede = 'Frau' THEN 'Sehr geehrte Frau ' || btrim(c.last_name)
        WHEN c.anrede = 'Herr' THEN 'Sehr geehrter Herr ' || btrim(c.last_name)
        ELSE 'Sehr geehrte/r ' || btrim(btrim(COALESCE(c.first_name,'')) || ' ' || btrim(COALESCE(c.last_name,'')))
      END AS anrede_final
    FROM erst e
    JOIN deals d ON d.id = e.deal_id AND d.deleted_at IS NULL AND d.status = 'open'
      AND d.pipeline_id = '341c067d-39fe-46ae-82c7-33d6c55a2a60'::uuid
    JOIN pipeline_stages ps ON ps.id = d.pipeline_stage_id AND ps.name IN ('Qualifiziert','Infomaterial erhalten')
    JOIN contacts c ON c.id = d.primary_contact_id AND c.deleted_at IS NULL
    LEFT JOIN companies co ON co.id = d.company_id
    WHERE c.email IS NOT NULL AND btrim(c.email) <> ''
      AND c.bounce_at IS NULL
      AND c.outreach_status IN ('email_sent','link_clicked')
      AND (co.id IS NULL OR co.deleted_at IS NULL)
      AND NOT firma_ist_kunde(d.company_id, d.id)   -- 09.11.2026 Kundensperre
      AND d.source IS DISTINCT FROM 'vr-foerderer-2611'   -- 19.11.2026: Foerderer-Erstmail hat eigene Strecke, kein Sofort-Nachfass
      -- 16.11.2026: Kinderschutzbund-Ortsverbaende ausgeklammert (Domain UND Name):
      -- 3 von 15 Hard Bounces am 16.11., Vereine statt Foerderer. Entscheidung Tomi 16.11.
      AND lower(split_part(btrim(c.email),'@',2)) !~ '^(kinderschutzbund|dksb)'
      AND COALESCE(co.name,'') !~* '^(dksb|kinderschutzbund|deutscher kinderschutzbund)'
      AND lower(btrim(c.email)) NOT IN (SELECT mail FROM gesperrt)
      AND NOT EXISTS (SELECT 1 FROM marketing_opt_out mo WHERE mo.email_normalized = lower(btrim(c.email)))
      AND NOT EXISTS (SELECT 1 FROM deal_activities x WHERE x.deal_id = e.deal_id AND x.deleted_at IS NULL
                      AND x.activity_type = 'email' AND x.sequence_type = 'stiftung_nachfass')
      -- 23.12.2026: Wer nach der Erstmail geantwortet hat, bekommt keinen automatischen Nachfass.
      -- Bei erstmail_neustart_ab zaehlt der spaetere Zeitpunkt (GREATEST ignoriert NULL).
      AND NOT EXISTS (
        SELECT 1 FROM deal_activities r
        WHERE r.deal_id = e.deal_id AND r.deleted_at IS NULL AND r.activity_type = 'email_reply'
          AND r.created_at > GREATEST(e.erst_am, d.erstmail_neustart_ab)
      )
  ),
  dedup AS (SELECT DISTINCT ON (lower(email)) * FROM cand ORDER BY lower(email), (outreach_status='link_clicked') DESC, erst_am),
  ranked AS (
    SELECT *, row_number() OVER (PARTITION BY lower(split_part(email,'@',2))
                                 ORDER BY (outreach_status='link_clicked') DESC, erst_am, contact_id) AS domain_rn
    FROM dedup)
  SELECT deal_id, contact_id, email, anrede_final, company_name, outreach_status, erst_am
  FROM ranked WHERE domain_rn <= p_domain_cap
  ORDER BY (outreach_status='link_clicked') DESC, erst_am, contact_id
  LIMIT p_limit;
$function$;

CREATE OR REPLACE FUNCTION public.get_due_second_mailings(p_limit integer DEFAULT 50, p_domain_cap integer DEFAULT 3)
 RETURNS TABLE(scheduled_mailing_id uuid, deal_id uuid, deal_title text, contact_id uuid, first_name text, last_name text, anrede text, anrede_final text, email text, outreach_hook text, company_name text, bundesland text, segment text, utm_campaign text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH faellig AS (
    SELECT
      sm.id AS scheduled_mailing_id,
      d.id  AS deal_id,
      d.title AS deal_title,
      c.id  AS contact_id,
      c.first_name,
      c.last_name,
      c.anrede,
      CASE
        WHEN COALESCE(NULLIF(btrim(c.first_name),''), NULLIF(btrim(c.last_name),'')) IS NULL
          OR btrim(c.last_name) ILIKE 'schulleitung'
          -- Seit 18.09.2026 dieselbe Anrede-Logik wie im Erstversand: bei
          -- Firmennamen im NRW-Muster "Ort, Kuerzel Name" weicht sie auf
          -- "Liebes Kollegium" aus.
          THEN anrede_team_oder_kollegium(co.name)
        WHEN c.anrede = 'Frau' THEN 'Sehr geehrte Frau ' || btrim(c.last_name)
        WHEN c.anrede = 'Herr' THEN 'Sehr geehrter Herr ' || btrim(c.last_name)
        ELSE 'Sehr geehrte/r ' || btrim(btrim(COALESCE(c.first_name,'')) || ' ' || btrim(COALESCE(c.last_name,'')))
      END AS anrede_final,
      c.email,
      c.outreach_hook,
      co.name AS company_name,
      c.bundesland,
      d.segment,
      k.utm_campaign,
      sm.scheduled_at,
      -- Rang je Empfaengerdomain, in derselben Reihenfolge, in der auch
      -- ausgeliefert wird. lower(), weil Domains nicht case-sensitiv sind.
      row_number() OVER (
        PARTITION BY lower(split_part(c.email,'@',2))
        ORDER BY sm.scheduled_at ASC, sm.id
      ) AS domain_rn
    FROM scheduled_mailings sm
    JOIN deals d ON d.id = sm.deal_id
    JOIN pipeline_stages ps ON ps.id = d.pipeline_stage_id
    LEFT JOIN contacts c ON c.id = sm.contact_id
    LEFT JOIN companies co ON co.id = d.company_id
    LEFT JOIN LATERAL (
      SELECT p.utm_campaign
      FROM werteraum_kampagnen_plan p
      WHERE p.bundesland = c.bundesland
        AND p.segment = d.segment
        AND p.aktiv
      ORDER BY p.start_datum DESC, p.created_at DESC
      LIMIT 1
    ) k ON true
    WHERE sm.status = 'pending'
      AND sm.scheduled_at <= now()
      AND sm.mailing_type = '2nd_mailing'
      AND c.email IS NOT NULL
      AND c.email != ''
      AND c.deleted_at IS NULL
      AND d.deleted_at IS NULL
      AND co.deleted_at IS NULL
      AND c.bounce_at IS NULL
      AND COALESCE(c.outreach_status,'') NOT IN
          ('replied','terminated','blocked_widerspruch','blocked_behoerde','blocked_unklare_adresse')
      AND d.status = 'open'
      AND NOT firma_ist_kunde(d.company_id, d.id)   -- 09.11.2026 Kundensperre
      -- NEU 18.09.2026: 'Wiedervorlage' ergaenzt. Wer dort steht, wartet auf
      -- einen Menschen — heute frueh bekamen zwei Klicker eine dritte Mail
      -- statt eines Anrufs, weil die Stufe hier fehlte.
      AND ps.name NOT IN ('Antwort erhalten','Terminiert','Angebot erstellt','Verhandlung',
                          'Gewonnen','Verloren','Blacklist','Wiedervorlage')
      AND NOT EXISTS (
        SELECT 1 FROM marketing_opt_out mo
        WHERE mo.email_normalized = lower(btrim(c.email))
      )
      -- 23.12.2026: Wer nach der Erstmail geantwortet hat, bekommt keinen automatischen Nachfass.
      -- Bei erstmail_neustart_ab zaehlt der spaetere Zeitpunkt (GREATEST ignoriert NULL).
      -- Die Funktion kennt keine Erstmail: hier = aelteste nicht geloeschte E-Mail am Deal.
      -- Ohne E-Mail und ohne Neustart sperrt jede Antwort (-infinity).
      AND NOT EXISTS (
        SELECT 1 FROM deal_activities r
        WHERE r.deal_id = d.id AND r.deleted_at IS NULL AND r.activity_type = 'email_reply'
          AND r.created_at > COALESCE(GREATEST(
                (SELECT min(e.created_at) FROM deal_activities e
                 WHERE e.deal_id = d.id AND e.activity_type = 'email' AND e.deleted_at IS NULL),
                d.erstmail_neustart_ab), '-infinity'::timestamptz)
      )
  )
  SELECT scheduled_mailing_id, deal_id, deal_title, contact_id,
         first_name, last_name, anrede, anrede_final, email,
         outreach_hook, company_name, bundesland, segment, utm_campaign
  FROM faellig
  -- NEU 13.10.2026: Domain-Kappung. Wer heute nicht drankommt, bleibt
  -- pending und ruckt beim naechsten Lauf nach.
  WHERE domain_rn <= p_domain_cap
  ORDER BY scheduled_at ASC
  LIMIT p_limit;
$function$;