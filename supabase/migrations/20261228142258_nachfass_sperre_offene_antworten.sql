-- Nachfass-Sperre (28.12.2026, go Tomi): offene Antworten im Intake halten Nachfass, Einzelmail und Verloren-Pruefung an.
-- Bestehende Rechte bleiben erhalten (CREATE OR REPLACE). Sichtbar ueber get_nachfass_sperre_uebersicht().
DO $guard$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public.get_fua_nachfass_candidates(integer,integer,integer)', '124d55be8a8610e521b7d9a566316459'),
    ('public.get_vr_foerderer_nachfass_candidates(integer,integer,integer)', '4a51ad0789d2a4ab2a4988ac35ecdaf2'),
    ('public.get_vr_stiftungen_nachfass_candidates(integer,integer)', '70168d5f3d61ee6d3feefabf94af3092'),
    ('public.get_due_second_mailings(integer,integer)', '9a0a68af469842e59b4a5b9cffdda93e'),
    ('public.get_einzelmails_faellig_v2(integer)', 'a1e4f6660831e76e774ef4042aca0c21'),
    ('public.get_overdue_second_mailings()', '232ed3eedf3d8dc1b836524ab37bf995')) v(sig, soll)
  LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig)) IS DISTINCT FROM r.soll THEN
      RAISE EXCEPTION 'Guard: % weicht vom Recon-Stand % ab', r.sig, r.soll;
    END IF;
  END LOOP;
END
$guard$;

CREATE FUNCTION public.freemail_domain(p_domain text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
AS $function$
  SELECT coalesce(lower(p_domain) ~ '^(gmail|googlemail|gmx|web|t-online|yahoo|ymail|hotmail|outlook|live|msn|icloud|me|mac|aol|freenet|posteo|mail|mailbox|proton|protonmail|arcor|online|onlinehome|vodafone|vodafonemail|kabelmail|unitybox|unity-mail|o2online|o2mail|1und1|versanet|netcologne|ewetel|ewe|osnanet|htp-tel|tiscali|email|t-online-mail|gmx-topmail)\.[a-z.]+$', false);
$function$;

CREATE FUNCTION public.nachfass_sperre_belege()
 RETURNS TABLE(intake_id uuid, eingang_at timestamp with time zone, deal_id uuid, hart boolean, grund text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- Je offener Antwort in intake_unzugeordnet: welche offenen Deals warten und warum.
  -- Ordnet nichts zu. Zeilen ohne Wirkung kommen mit deal_id NULL und dem Grund, warum nichts wartet.
  -- 1. Harter Beleg (Link-Kennung, Mailadresse im Text, Absenderadresse): nur die Deals dieses Kontakts warten.
  -- 2. Nur ohne harten Beleg zaehlt die Firmen-Domain: dann warten alle offenen Deals der Domain (Entscheid Tomi 28.12.2026).
  --    Keine Domain-Sperre durch automatische Antworten, Bounces, Berichte, eigene/Testmails und Freemail-Domains.
  WITH roh AS MATERIALIZED (
    SELECT i.id, i.eingang_at, s.txt, a.adressen,
           (coalesce(s.maschinell, false)
             OR btrim(regexp_replace(coalesce(i.betreff, ''), '^((AW|RE|WG|FW|FWD)\s*:\s*)+', '', 'i')) ~*
                '^\W*(automati(c|sche|sierte)\M|auto-?reply|abwesenheit|out[ -]of[ -](the )?office|ooo\M|urlaubsmeldung|auto\s*:|undeliver|mail delivery|delivery status|unzustellbar)'
             OR coalesce(i.betreff, '') ~* '(eingangsbest(ä|ae)tigung|empfangsbest(ä|ae)tigung|best(ä|ae)tigung des eingangs|(mail|nachricht|anfrage)\M.{0,60}\meingegangen)') AS automatisch,
           (coalesce(i.betreff, '') ~* '^\W*(intake-?)?test\M'
             OR EXISTS (SELECT 1 FROM unnest(a.adressen) x
                         WHERE split_part(x, '@', 2) IN ('eo-ipso.com', 'eo-ipso.de', 'trehl-ai.com',
                                                         'werteraum-schule.de', 'viktoria-roadshow.com'))) AS eigen
      FROM intake_unzugeordnet i
      CROSS JOIN LATERAL (
        SELECT array_agg(p.absender) AS absender, bool_or(k.klasse_regel <> 'antwort') AS maschinell,
               coalesce(string_agg(concat_ws(' ', p.text_body, p.html_body), ' '), '') AS txt
          FROM postfach_spiegel p JOIN v_postfach_spiegel_klasse k ON k.id = p.id
         WHERE p.message_id = i.message_id) s
      CROSS JOIN LATERAL (
        SELECT ARRAY(SELECT DISTINCT lower(btrim(x, E' \t\r\n''"<>'))
                       FROM unnest(ARRAY[i.absender] || s.absender) x WHERE x LIKE '%@%') AS adressen) a
     WHERE i.status = 'offen' AND i.typ = 'reply'
  ),
  hart_kontakt AS (
    SELECT r.id, c.id AS contact_id, 'Link-Kennung' AS grund
      FROM roh r CROSS JOIN LATERAL regexp_matches(r.txt, '/t/[^/[:space:]]+/([0-9a-f]{8})(?![0-9a-f])', 'gi') m
      JOIN contacts c ON left(c.id::text, 8) = lower(m[1])
    UNION
    SELECT r.id, c.id, 'Mailadresse im Text'
      FROM roh r CROSS JOIN LATERAL regexp_matches(r.txt, '[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}', 'gi') m
      JOIN contacts c ON lower(btrim(c.email)) = lower(m[1])
    UNION
    SELECT r.id, c.id, 'Absenderadresse'
      FROM roh r JOIN contacts c ON lower(btrim(c.email)) = ANY (r.adressen)
  ),
  hart AS (   -- alle Deals zum Kontakt, auch geschlossene: sie zeigen, dass die Antwort nicht zur ganzen Domain gehoert
    -- zwei Teilabfragen statt OR: mit OR dauerte der Abruf bei 40 offenen Zeilen 14 s
    SELECT h.id, h.contact_id, h.grund, d.id AS deal_id, d.status = 'open' AS offen, true AS hauptkontakt
      FROM hart_kontakt h JOIN deals d ON d.primary_contact_id = h.contact_id AND d.deleted_at IS NULL
    UNION
    SELECT h.id, h.contact_id, h.grund, d.id, d.status = 'open', false
      FROM hart_kontakt h
      JOIN company_contacts cc ON cc.contact_id = h.contact_id
      JOIN deals d ON d.company_id = cc.company_id AND d.deleted_at IS NULL
                  AND d.primary_contact_id IS DISTINCT FROM h.contact_id
  ),
  hart_wahl AS (  -- eigener offener Deal des Kontakts geht vor; sonst offene Deals seiner Firma
    SELECT h.*, bool_or(h.offen AND h.hauptkontakt) OVER (PARTITION BY h.id, h.contact_id) AS hat_eigenen
      FROM hart h
  ),
  absender_domain AS (
    SELECT DISTINCT r.id, split_part(a, '@', 2) AS domain
      FROM roh r CROSS JOIN LATERAL unnest(r.adressen) a
     WHERE split_part(a, '@', 2) <> ''
       AND NOT r.automatisch AND NOT r.eigen
       AND NOT freemail_domain(split_part(a, '@', 2))
       AND NOT EXISTS (SELECT 1 FROM hart h WHERE h.id = r.id)
  ),
  domain_kontakt AS MATERIALIZED (   -- je Domain nur einmal, egal wie viele Zeilen offen sind
    SELECT u.domain, c.id AS contact_id
      FROM (SELECT DISTINCT domain FROM absender_domain) u
      JOIN contacts c ON lower(split_part(btrim(c.email), '@', 2)) = u.domain
  ),
  domain_deal AS (
    SELECT k.domain, d.id AS deal_id
      FROM domain_kontakt k JOIN deals d ON d.primary_contact_id = k.contact_id AND d.deleted_at IS NULL AND d.status = 'open'
    UNION
    SELECT k.domain, d.id
      FROM domain_kontakt k
      JOIN company_contacts cc ON cc.contact_id = k.contact_id
      JOIN deals d ON d.company_id = cc.company_id AND d.deleted_at IS NULL AND d.status = 'open'
  ),
  weich AS (
    SELECT u.id, v.deal_id, 'nur Domain ' || u.domain AS grund
      FROM absender_domain u JOIN domain_deal v ON v.domain = u.domain
  ),
  alle AS (
    SELECT w.id, w.deal_id, true AS hart, string_agg(DISTINCT w.grund, ' + ') AS grund
      FROM hart_wahl w WHERE w.offen AND (w.hauptkontakt OR NOT w.hat_eigenen)
     GROUP BY w.id, w.deal_id
    UNION ALL
    SELECT w.id, w.deal_id, false, string_agg(w.grund, ' + ') FROM weich w GROUP BY w.id, w.deal_id
  )
  SELECT r.id, r.eingang_at, x.deal_id, coalesce(x.hart, false),
         coalesce(x.grund, 'keine Sperre: ' || CASE
           WHEN EXISTS (SELECT 1 FROM hart h WHERE h.id = r.id) THEN 'gehoert zu geschlossenem Deal'
           WHEN r.eigen THEN 'eigene oder Testmail'
           WHEN r.automatisch THEN 'automatische Antwort'
           WHEN EXISTS (SELECT 1 FROM unnest(r.adressen) a WHERE freemail_domain(split_part(a, '@', 2))) THEN 'Freemail ohne Beleg'
           ELSE 'kein passender Deal' END)
    FROM roh r LEFT JOIN alle x ON x.id = r.id;
$function$;

CREATE FUNCTION public.deals_mit_wartender_antwort()
 RETURNS TABLE(deal_id uuid, eingang_at timestamp with time zone, eingang_hart_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- Offene Deals, deren automatischer Versand wartet. eingang_hart_at: juengste Antwort mit hartem Beleg (sonst NULL).
  SELECT b.deal_id, max(b.eingang_at), max(b.eingang_at) FILTER (WHERE b.hart)
    FROM nachfass_sperre_belege() b
   WHERE b.deal_id IS NOT NULL
   GROUP BY b.deal_id;
$function$;

CREATE FUNCTION public.get_nachfass_sperre_uebersicht()
 RETURNS TABLE(intake_id uuid, eingang_at timestamp with time zone, absender text, betreff text, grund text,
               nur_domain boolean, wartende_deals integer, wartende_einzelmails integer, wartetage integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- Eine Zeile je offener Antwort, auch wenn sie nichts anhaelt. wartetage: seit Eintrag im Intake (Beginn der Sperre).
  SELECT i.id, i.eingang_at, i.absender, i.betreff, string_agg(DISTINCT b.grund, ' | '),
         count(b.deal_id) > 0 AND NOT bool_or(b.hart),
         count(b.deal_id)::int,
         (SELECT count(*)::int FROM einzelmailings e
           WHERE e.status = 'freigegeben' AND e.gesendet_am IS NULL AND i.eingang_at > e.created_at
             AND e.deal_id = ANY (array_agg(b.deal_id) FILTER (WHERE b.hart))),
         floor(extract(epoch FROM now() - i.created_at) / 86400)::int
    FROM nachfass_sperre_belege() b
    JOIN intake_unzugeordnet i ON i.id = b.intake_id
   GROUP BY i.id
   ORDER BY count(b.deal_id) DESC, i.eingang_at;
$function$;

REVOKE ALL ON FUNCTION public.freemail_domain(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.nachfass_sperre_belege() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.deals_mit_wartender_antwort() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_nachfass_sperre_uebersicht() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.freemail_domain(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.nachfass_sperre_belege() TO service_role;
GRANT EXECUTE ON FUNCTION public.deals_mit_wartender_antwort() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_nachfass_sperre_uebersicht() TO service_role;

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
      -- 28.12.2026: eine noch nicht zugeordnete Antwort im Intake haelt den Versand an
      AND NOT EXISTS (SELECT 1 FROM deals_mit_wartender_antwort() wa WHERE wa.deal_id = f.deal_id)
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
      -- 28.12.2026: eine noch nicht zugeordnete Antwort im Intake haelt den Versand an
      AND NOT EXISTS (SELECT 1 FROM deals_mit_wartender_antwort() wa WHERE wa.deal_id = d.id)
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
      -- 28.12.2026: eine noch nicht zugeordnete Antwort im Intake haelt den Versand an
      AND NOT EXISTS (SELECT 1 FROM deals_mit_wartender_antwort() wa WHERE wa.deal_id = e.deal_id)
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
      -- 28.12.2026: eine noch nicht zugeordnete Antwort im Intake haelt den Versand an
      AND NOT EXISTS (SELECT 1 FROM deals_mit_wartender_antwort() wa WHERE wa.deal_id = d.id)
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

CREATE OR REPLACE FUNCTION public.get_einzelmails_faellig_v2(p_limit integer DEFAULT 20)
 RETURNS TABLE(einzelmail_id uuid, deal_id uuid, contact_id uuid, email text, betreff text, text text,
               reihenfolge integer, absender_domain text, in_reply_to text, budget_rest bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $fn$
  WITH kand AS (
    SELECT e.*
    FROM einzelmailings e
    JOIN deals d ON d.id = e.deal_id AND d.deleted_at IS NULL AND d.status = 'open'
    JOIN pipeline_stages ps ON ps.id = d.pipeline_stage_id AND ps.name <> 'Blacklist'
    JOIN contacts c ON c.id = e.contact_id AND c.deleted_at IS NULL
    WHERE e.status = 'freigegeben'
      AND e.gesendet_am IS NULL
      -- Empfaenger gehoert zum Deal: Hauptkontakt oder Kontakt der Firma des Deals.
      AND (e.contact_id = d.primary_contact_id
           OR EXISTS (SELECT 1 FROM company_contacts cc
                      WHERE cc.company_id = d.company_id AND cc.contact_id = e.contact_id))
      AND lower(btrim(c.email)) = lower(btrim(e.email))
      AND c.bounce_at IS NULL
      AND coalesce(c.outreach_status,'') NOT LIKE 'blocked%'
      AND coalesce(c.outreach_status,'') <> 'bounced'
      AND NOT EXISTS (SELECT 1 FROM marketing_opt_out mo WHERE mo.email_normalized = lower(btrim(e.email)))
      AND NOT firma_ist_kunde(d.company_id, d.id)
      -- 28.12.2026: eine noch nicht zugeordnete Antwort haelt die Einzelmail nur mit hartem Beleg an, nie wegen der Domain
      AND NOT EXISTS (SELECT 1 FROM deals_mit_wartender_antwort() wa WHERE wa.deal_id = e.deal_id AND wa.eingang_hart_at > e.created_at)
      AND NOT EXISTS (SELECT 1 FROM deal_activities r
                      WHERE r.deal_id = e.deal_id AND r.deleted_at IS NULL
                        AND r.activity_type IN ('email_reply','meeting') AND r.created_at > e.created_at)
  ),
  budget AS (
    SELECT dom.absender_domain,
           coalesce((SELECT b.rest FROM get_domain_tagesbudget(dom.absender_domain) b), 0) AS rest
    FROM (SELECT DISTINCT k.absender_domain FROM kand k) dom
  ),
  rang AS (
    SELECT k.*, b.rest,
           row_number() OVER (PARTITION BY k.absender_domain
                              ORDER BY k.reihenfolge, k.freigegeben_am, k.id) AS rn
    FROM kand k JOIN budget b ON b.absender_domain = k.absender_domain
  )
  SELECT r.id, r.deal_id, r.contact_id, r.email, r.betreff, r.text, r.reihenfolge,
         r.absender_domain, r.in_reply_to, r.rest
  FROM rang r
  WHERE r.rn <= r.rest
  ORDER BY r.reihenfolge, r.freigegeben_am, r.id
  LIMIT p_limit;
$fn$;

CREATE OR REPLACE FUNCTION public.get_overdue_second_mailings()
 RETURNS TABLE(scheduled_mailing_id uuid, deal_id uuid, contact_id uuid)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- 21.09.2026: Die Auswahl pruefte bis heute weder Stufe noch Klicks noch Antworten.
  -- Am 21.09. gingen deshalb 5 Klicker mit "Grund: kein Interesse" auf Verloren; ohne diese
  -- Aenderung waeren bis 05.10. auch Deals in "Angebot erstellt", "Terminiert" und
  -- "Antwort erhalten" abgeschlossen worden (Simulation: 411 alt, 343 neu).
  -- POSITIVLISTE auf die Stufe: nur wer noch in "2. Mailing" steht, darf automatisch
  -- verloren gehen. Jede andere Stufe bedeutet: ein Mensch hat den Deal angefasst.
  SELECT sm.id, sm.deal_id, sm.contact_id
  FROM scheduled_mailings sm
  JOIN contacts c ON c.id = sm.contact_id
  JOIN deals d ON d.id = sm.deal_id
  WHERE sm.status = 'sent'
    AND sm.mailing_type = '2nd_mailing'
    AND sm.sent_at <= now() - interval '14 days'
    AND c.outreach_status NOT IN ('replied', 'terminated', 'link_clicked')
    AND d.deleted_at IS NULL
    AND d.status = 'open'
    AND d.pipeline_stage_id = '90c35866-ef9f-4dcf-be23-3e9ddecc1ae7'  -- "2. Mailing", Pipeline WerteRaum
    -- Regel 17.09.2026: Klicker werden angerufen, nicht abgeschlossen
    AND NOT EXISTS (
      SELECT 1 FROM deal_activities a
      WHERE a.deal_id = sm.deal_id AND a.deleted_at IS NULL
        AND a.activity_type IN ('link_click', 'termin_click'))
      -- 28.12.2026: eine noch nicht zugeordnete Antwort im Intake haelt den Versand an
      AND NOT EXISTS (SELECT 1 FROM deals_mit_wartender_antwort() wa WHERE wa.deal_id = sm.deal_id)
    -- eine verbuchte Antwort schuetzt auch dann, wenn outreach_status hinterherhinkt
    AND NOT EXISTS (
      SELECT 1 FROM deal_activities a
      WHERE a.deal_id = sm.deal_id AND a.deleted_at IS NULL
        AND a.activity_type = 'email_reply')
  ORDER BY sm.sent_at;
$function$;