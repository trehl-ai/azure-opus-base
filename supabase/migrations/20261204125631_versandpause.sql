-- Versandpause im Code (Doing 06055426, Entscheidung Tomi 24.11., KB 2ba9b11c):
-- versand_pausen + get_domain_tagesbudget (Rest 0) statt Workflows zu deaktivieren.
-- 1. versand_pausiert(domain, tag): neue Hilfsfunktion (STABLE, SECURITY DEFINER). Kein EXECUTE fuer
--    PUBLIC/anon/authenticated/service_role: alle Aufrufer sind SECURITY DEFINER (Eigentuemer postgres).
-- 2. get_domain_tagesbudget: pausierte Domain -> rest 0 (Signatur und Grants unveraendert). Damit stoppen
--    PH1X, MPu8, HYDA, kgFT, l5oY (n8n-Gates) und QrxV (get_einzelmails_faellig_v2 kappt auf rest).
-- 3. get_fua_schulen_candidates (uuuW, ohne Budget-Abfrage): pausierte Domain -> 0 Kandidaten.
-- 4. wr_tageswaechter: 'VERSAND AUSGEFALLEN' nicht, wenn beide Domains pausiert sind; Foerderer-Pause
--    (v_vr_pause) ebenfalls ueber versand_pausiert statt eigenem Vergleich.

CREATE OR REPLACE FUNCTION public.versand_pausiert(p_domain text, p_tag date DEFAULT ((now() AT TIME ZONE 'Europe/Berlin'))::date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- true, wenn eine Zeile in versand_pausen die Absenderdomain an diesem Tag (Europe/Berlin) abdeckt.
  SELECT EXISTS (SELECT 1 FROM versand_pausen vp
                  WHERE lower(btrim(vp.absender_domain)) = lower(btrim(p_domain))
                    AND p_tag BETWEEN vp.von AND vp.bis);
$function$;

REVOKE ALL ON FUNCTION public.versand_pausiert(text, date) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_domain_tagesbudget(p_domain text DEFAULT NULL)
 RETURNS TABLE(absender_domain text, tageslimit integer, heute_versendet bigint,
               rest bigint, kampagnen text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT k.absender_domain,
         max(k.tageslimit) AS tageslimit,
         (SELECT count(*) FROM deal_activities a
          JOIN campaigns k2 ON k2.id = a.campaign_id
          WHERE a.activity_type = 'email' AND a.deleted_at IS NULL
            AND a.created_at::date = CURRENT_DATE
            AND k2.absender_domain = k.absender_domain) AS heute_versendet,
         -- 04.12.2026 Versandpause (Doing 06055426): pausierte Domain -> Rest 0, alle Gates stoppen.
         CASE WHEN public.versand_pausiert(k.absender_domain) THEN 0::bigint ELSE
         greatest(0, max(k.tageslimit) -
           (SELECT count(*) FROM deal_activities a
            JOIN campaigns k2 ON k2.id = a.campaign_id
            WHERE a.activity_type = 'email' AND a.deleted_at IS NULL
              AND a.created_at::date = CURRENT_DATE
              AND k2.absender_domain = k.absender_domain)) END AS rest,
         string_agg(k.name, ' | ' ORDER BY k.sortierung) AS kampagnen
  FROM campaigns k
  WHERE k.aktiv AND k.absender_domain IS NOT NULL
    AND (p_domain IS NULL OR k.absender_domain = p_domain)
  GROUP BY k.absender_domain
  ORDER BY k.absender_domain;
$function$;

CREATE OR REPLACE FUNCTION public.get_fua_schulen_candidates(p_limit integer DEFAULT 10, p_domain_cap integer DEFAULT 3)
 RETURNS TABLE(contact_id uuid, deal_id uuid, company_name text, first_name text, last_name text, anrede text, anrede_final text, email text, bundesland text, segment text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- Baustufe 2d: Die Pipeline kommt aus campaigns.pipeline_id der Kampagne
  -- 11da18f2 ("VR Fit & Aktiv — Schulen") statt aus einer festen WR-ID. Der Umzug nach
  -- "Viktoria Rebensburg - Schulen" schaltet allein ueber diese Zeile. pipeline_id NULL
  -- -> keine Kandidaten (fail closed). Kampagne per ID statt per Name.
  WITH kampagne AS (
    SELECT id, pipeline_id FROM campaigns WHERE id = '11da18f2-9ea8-4950-9d2a-42416f0aef39'
      -- 04.12.2026 Versandpause: pausierte Absenderdomain -> keine Kampagne -> 0 Kandidaten (uuuW fragt kein Budget ab).
      AND NOT public.versand_pausiert(absender_domain)
  ),
  roh AS (
    SELECT DISTINCT ON (lower(btrim(c.email)))
      c.id AS contact_id, d.id AS deal_id, co.name AS company_name,
      c.first_name, c.last_name, c.anrede,
      CASE
        WHEN COALESCE(NULLIF(btrim(c.first_name),''), NULLIF(btrim(c.last_name),'')) IS NULL
          OR btrim(c.last_name) ILIKE 'schulleitung'
          -- Siehe Kopfkommentar: bei "Ort, Kurzname" waere die Anrede unlesbar.
          THEN anrede_team_oder_kollegium(co.name)
        WHEN c.anrede = 'Frau' THEN 'Sehr geehrte Frau ' || btrim(c.last_name)
        WHEN c.anrede = 'Herr' THEN 'Sehr geehrter Herr ' || btrim(c.last_name)
        ELSE 'Sehr geehrte/r ' || btrim(btrim(COALESCE(c.first_name,'')) || ' ' || btrim(COALESCE(c.last_name,'')))
      END AS anrede_final,
      c.email, c.bundesland, d.segment,
      lower(split_part(c.email,'@',2)) AS domain,
      d.created_at
    FROM deals d
    JOIN contacts c ON c.id = d.primary_contact_id AND c.deleted_at IS NULL
    JOIN companies co ON co.id = d.company_id AND co.deleted_at IS NULL
    WHERE d.deleted_at IS NULL
      AND d.status = 'open'
      AND d.pipeline_id = (SELECT k0.pipeline_id FROM kampagne k0)
      AND d.segment IN ('weiterfuehrend','beruflich','foerderschule')
      AND c.email IS NOT NULL AND btrim(c.email) <> ''
      AND c.bounce_at IS NULL
      -- 21.10.2026: Positivliste statt Sperrliste. Nur pending ist anschreibbar; jeder
      -- andere Wert (pruefung_schulform, blocked_*, kuenftige Haltewerte) haelt den Versand
      -- auf. Bereits F&A-bemailte Kontakte schliesst zusaetzlich das NOT EXISTS unten aus.
      AND COALESCE(c.outreach_status,'pending') = 'pending'
      AND NOT firma_ist_kunde(d.company_id, d.id)   -- 09.11.2026 Kundensperre
      AND NOT EXISTS (
        SELECT 1 FROM marketing_opt_out mo
        WHERE mo.email_normalized = lower(btrim(c.email))
      )
      AND NOT EXISTS (
        SELECT 1 FROM deal_activities a, kampagne k
        WHERE a.deal_id = d.id AND a.campaign_id = k.id
          AND a.activity_type = 'email' AND a.deleted_at IS NULL
          -- B14 (Variante D): dieselbe Bedeutung wie in get_werteraum_candidates.
          AND a.created_at >= COALESCE(d.erstmail_neustart_ab, '-infinity'::timestamptz)
      )
      -- 26.10.2026 Adresssperre: eine Adresse bekommt die F&A-Erstmail nur einmal,
      -- auch wenn sie an mehreren Deals/Kontakten haengt (Dubletten, Sammelfirmen,
      -- Stadtpostfaecher). Vergleich ueber die aktuelle Kontaktadresse wie bereits_bemailt
      -- in get_werteraum_candidates (Empfaenger steht nicht an der Mail).
      AND NOT EXISTS (
        SELECT 1
        FROM deal_activities a2
        JOIN deals d2 ON d2.id = a2.deal_id
        JOIN contacts c2 ON c2.id = COALESCE(a2.contact_id, d2.primary_contact_id)
        CROSS JOIN kampagne k2
        WHERE a2.campaign_id = k2.id
          AND a2.activity_type = 'email'
          AND a2.deleted_at IS NULL
          AND a2.deal_id <> d.id
          AND a2.created_at >= COALESCE(d2.erstmail_neustart_ab, '-infinity'::timestamptz)
          AND lower(btrim(c2.email)) = lower(btrim(c.email))
      )
    ORDER BY lower(btrim(c.email)), d.created_at ASC
  ),
  gedeckelt AS (
    SELECT *, row_number() OVER (PARTITION BY domain ORDER BY created_at ASC) AS domain_rn
    FROM roh
  )
  SELECT contact_id, deal_id, company_name, first_name, last_name,
         anrede, anrede_final, email, bundesland, segment
  FROM gedeckelt
  WHERE domain_rn <= p_domain_cap
  ORDER BY created_at ASC
  LIMIT p_limit;
$function$;

CREATE OR REPLACE FUNCTION public.wr_tageswaechter()
 RETURNS json
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_pipeline uuid := '61b1b7e2-0d21-4ec0-a298-6fa12d9eb36e';
  -- Baustufe 2g: WerteRaum-Schulen + Pipeline der F&A-Kampagne 11da18f2 (campaigns.pipeline_id)
  v_pipes uuid[] := (ARRAY['61b1b7e2-0d21-4ec0-a298-6fa12d9eb36e'::uuid] || ARRAY(SELECT pipeline_id FROM campaigns WHERE id = '11da18f2-9ea8-4950-9d2a-42416f0aef39'::uuid AND pipeline_id IS NOT NULL));
  v_st_antwort uuid[];
  v_st_termin uuid[];
  v_stage_mailing uuid := 'eed128e9-373f-44a1-aaef-f705ce9511da';
  v_wochentag int := extract(isodow FROM current_date);
  v_mails int; v_bounce_hart int; v_bounce_soft int; v_replies int;
  v_klicks int; v_fehlzuordnung int; v_segment_null int;
  v_domain_max int; v_domain_name text; v_domain_kampagne text;
  v_mails_kampagnen text; v_budget_domains text;
  v_pool int; v_aktive int;
  v_neue_antworten int; v_neue_termine int;
  v_alarm text[] := ARRAY[]::text[];
  v_info text[] := ARRAY[]::text[];
  v_text text;
  -- 24.11.2026 Foerderer-Waechter (Entwurf): Ausfall von Erstmail (HYDA) und Nachfass (MPu8) an Werktagen.
  v_heute_berlin date := (now() AT TIME ZONE 'Europe/Berlin')::date;
  v_vr_pause boolean;
  v_vr_rest int;
  v_fo_erst_kand int; v_fo_erst_heute int;
  v_fo_nf_ab date; v_fo_nf_kand int; v_fo_nf_heute int;
  v_ausfall text[] := ARRAY[]::text[];  -- v2: Foerderer-Ausfall-Alarme, stehen im Text ganz oben
BEGIN
  -- Versand heute
  SELECT count(*) INTO v_mails FROM deal_activities
   WHERE activity_type='email' AND deleted_at IS NULL AND created_at::date = current_date;

  SELECT count(*) FILTER (WHERE metadata->>'typ' = 'hard_bounce'),
         count(*) FILTER (WHERE metadata->>'typ' = 'soft_bounce')
    INTO v_bounce_hart, v_bounce_soft
    FROM deal_activities
   WHERE activity_type='bounce' AND deleted_at IS NULL AND created_at::date = current_date;

  SELECT count(*) INTO v_replies FROM deal_activities
   WHERE activity_type='email_reply' AND deleted_at IS NULL AND created_at::date = current_date;

  SELECT count(*) INTO v_klicks FROM deal_activities
   WHERE activity_type='link_click' AND deleted_at IS NULL AND created_at::date = current_date;

  -- Integritaetswaechter
  SELECT count(*) INTO v_fehlzuordnung
    FROM deal_activities da JOIN deals d ON d.id = da.deal_id
   WHERE da.activity_type='email' AND da.deleted_at IS NULL
     AND da.created_at::date = current_date
     AND d.primary_contact_id IS DISTINCT FROM da.contact_id;

  SELECT count(*) INTO v_segment_null
    FROM deals d JOIN pipeline_stages ps ON ps.id = d.pipeline_stage_id
   WHERE d.pipeline_id = ANY(v_pipes) AND d.deleted_at IS NULL
     AND ps.is_outreach_source AND d.segment IS NULL
     AND EXISTS (SELECT 1 FROM werteraum_school_queue q WHERE q.deal_id = d.id);  -- 16.11.2026: Handdeals ohne Queue-Zeile sind kein Versandausfall (Doing 1a83e5a2)

  -- Domain-Cap je Kampagne: Erst- und Nachfassversand teilen sich eine campaign_id und
  -- werden ueber sequence_type getrennt (der Nachfass traegt kein metadata.subject).
  SELECT lower(split_part(c.email,'@',2)), count(*),
         coalesce(k.name, 'ohne Kampagne') || CASE WHEN da.sequence_type = '2nd_mailing' THEN ' · Nachfass' ELSE '' END
    INTO v_domain_name, v_domain_max, v_domain_kampagne
    FROM deal_activities da JOIN contacts c ON c.id = da.contact_id
    LEFT JOIN campaigns k ON k.id = da.campaign_id
   WHERE da.activity_type='email' AND da.deleted_at IS NULL
     AND da.created_at::date = current_date
   GROUP BY da.campaign_id, k.name, da.sequence_type = '2nd_mailing', 1
   ORDER BY 2 DESC, 1, 3 LIMIT 1;

  -- Versand je Kampagne fuer die Infozeile
  SELECT string_agg(label || ' ' || n, ', ' ORDER BY n DESC, label) INTO v_mails_kampagnen
    FROM (SELECT coalesce(k.name, 'ohne Kampagne') || CASE WHEN da.sequence_type = '2nd_mailing' THEN ' · Nachfass' ELSE '' END AS label,
                 count(*) AS n
            FROM deal_activities da LEFT JOIN campaigns k ON k.id = da.campaign_id
           WHERE da.activity_type='email' AND da.deleted_at IS NULL
             AND da.created_at::date = current_date
           GROUP BY da.campaign_id, k.name, da.sequence_type = '2nd_mailing') s;

  -- Tagesbudget gilt je Absenderdomain (wie get_domain_tagesbudget), nicht als Gesamtsumme
  SELECT string_agg(absender_domain || ' ' || n || '/' || lim, ', ' ORDER BY absender_domain) INTO v_budget_domains
    FROM (SELECT k.absender_domain, max(k.tageslimit) AS lim,
                 (SELECT count(*) FROM deal_activities a JOIN campaigns k2 ON k2.id = a.campaign_id
                   WHERE a.activity_type='email' AND a.deleted_at IS NULL
                     AND a.created_at::date = current_date
                     AND k2.absender_domain = k.absender_domain) AS n
            FROM campaigns k
           WHERE k.aktiv AND k.absender_domain IS NOT NULL
           GROUP BY k.absender_domain) b;

  -- Stage-Bewegungen der letzten 24h, die einen Menschen brauchen
  -- Baustufe 2g: Stufen ueber Name in allen Schul-Pipelines; ein Umzug zwischen diesen
  -- Pipelines (pipeline_id alt und neu in v_pipes) ist keine Stufenbewegung.
  v_st_antwort := ARRAY(SELECT id FROM pipeline_stages WHERE pipeline_id = ANY(v_pipes) AND name = 'Antwort erhalten');
  v_st_termin  := ARRAY(SELECT id FROM pipeline_stages WHERE pipeline_id = ANY(v_pipes) AND name = 'Terminiert');
  SELECT count(*) FILTER (WHERE (a.details->'new'->>'pipeline_stage_id')::uuid = ANY(v_st_antwort)),
         count(*) FILTER (WHERE (a.details->'new'->>'pipeline_stage_id')::uuid = ANY(v_st_termin))
    INTO v_neue_antworten, v_neue_termine
    FROM audit_log a
   WHERE a.entity_type='deals' AND a.aktion='UPDATE'
     AND a.created_at >= now() - interval '24 hours'
     AND a.details->'old'->>'pipeline_stage_id'
         IS DISTINCT FROM a.details->'new'->>'pipeline_stage_id'
     AND NOT coalesce((a.details->'old'->>'pipeline_id' IS DISTINCT FROM a.details->'new'->>'pipeline_id'
              AND (a.details->'old'->>'pipeline_id')::uuid = ANY(v_pipes)
              AND (a.details->'new'->>'pipeline_id')::uuid = ANY(v_pipes)), false);

  SELECT count(*) INTO v_aktive FROM get_werteraum_aktive_kampagnen();
  SELECT count(*) INTO v_pool FROM get_werteraum_candidates(100000, NULL, 'grundschule', 100);

  -- Foerderer (viktoria-roadshow.com): Pause aus versand_pausen, Budget aus get_domain_tagesbudget,
  -- Nachfass-Startdatum aus campaign_mailings.geplant_ab (Text Nr. 4, eb871f1f; NULL = nicht scharf).
  -- 04.12.2026: Pause ueber versand_pausiert (eine Logik fuer Budget, Kandidaten und Waechter).
  v_vr_pause := public.versand_pausiert('viktoria-roadshow.com', v_heute_berlin);
  SELECT b.rest INTO v_vr_rest FROM get_domain_tagesbudget('viktoria-roadshow.com') b;
  SELECT count(*) INTO v_fo_erst_kand FROM get_vr_foerderer_erst_candidates(1, 2);
  SELECT count(*) INTO v_fo_erst_heute FROM deal_activities
   WHERE activity_type='email' AND deleted_at IS NULL AND sequence_type='stiftung_erstmail_foerderer'
     AND (created_at AT TIME ZONE 'Europe/Berlin')::date = v_heute_berlin;
  SELECT (cm.geplant_ab AT TIME ZONE 'Europe/Berlin')::date INTO v_fo_nf_ab
    FROM campaign_mailings cm WHERE cm.id = 'eb871f1f-98fb-4849-b7b6-4ed7d8d1dd79'::uuid;
  SELECT count(*) INTO v_fo_nf_kand FROM get_vr_foerderer_nachfass_candidates(1, 2, 14);
  SELECT count(*) INTO v_fo_nf_heute FROM deal_activities
   WHERE activity_type='email' AND deleted_at IS NULL AND sequence_type='stiftung_nachfass_foerderer'
     AND (created_at AT TIME ZONE 'Europe/Berlin')::date = v_heute_berlin;

  -- ALARME
  IF v_fehlzuordnung > 0 THEN
    v_alarm := v_alarm || format('FEHLZUORDNUNG: %s Mails haengen am falschen Deal', v_fehlzuordnung);
  END IF;

  -- 04.12.2026 Versandpause: kein Ausfall-Alarm, wenn beide Absenderdomains pausiert sind.
  IF v_wochentag <= 5 AND v_aktive > 0 AND v_pool > 0 AND v_mails = 0
     AND NOT (public.versand_pausiert('werteraum-schule.de') AND public.versand_pausiert('viktoria-roadshow.com')) THEN
    v_alarm := v_alarm || format('VERSAND AUSGEFALLEN: 0 Mails an einem Werktag, obwohl %s Kandidaten bereitstehen', v_pool);
  END IF;

  IF v_wochentag <= 5 AND NOT v_vr_pause AND coalesce(v_vr_rest, 0) > 0
     AND v_fo_erst_kand > 0 AND v_fo_erst_heute = 0 THEN
    v_ausfall := v_ausfall || format('AUSFALL: FOERDERER-ERSTMAIL AUSGEFALLEN: 0 Mails heute, obwohl Kandidaten bereitstehen und das Budget viktoria-roadshow.com %s frei hat', v_vr_rest);
  END IF;

  IF v_wochentag <= 5 AND NOT v_vr_pause AND v_fo_nf_ab IS NOT NULL AND v_heute_berlin >= v_fo_nf_ab
     AND (coalesce(v_vr_rest, 0) > 0 OR v_fo_erst_heute > 0) AND v_fo_nf_kand > 0 AND v_fo_nf_heute = 0 THEN
    v_ausfall := v_ausfall || format('AUSFALL: FOERDERER-NACHFASS AUSGEFALLEN: 0 Mails heute, obwohl Kandidaten faellig sind und Budget war da (Rest %s, Foerderer-Erstmail heute %s)', v_vr_rest, v_fo_erst_heute);
  END IF;

  IF v_mails >= 20 AND v_bounce_hart::numeric / v_mails > 0.08 THEN
    v_alarm := v_alarm || format('BOUNCE-QUOTE %s von %s = %s Prozent. Ueber 20 Prozent gefaehrdet die Domain-Reputation.',
                                 v_bounce_hart, v_mails, round(100.0*v_bounce_hart/v_mails));
  END IF;

  IF v_domain_max > 3 THEN
    v_alarm := v_alarm || format('DOMAIN-CAP DURCHBROCHEN: %s Mails an %s in Kampagne %s (erlaubt 3)', v_domain_max, v_domain_name, v_domain_kampagne);
  END IF;

  IF v_segment_null > 0 THEN
    v_alarm := v_alarm || format('SEGMENT NULL bei %s Deals — die fallen stillschweigend aus dem Versand', v_segment_null);
  END IF;

  IF v_replies > 0 OR v_neue_antworten > 0 THEN
    v_alarm := v_alarm || format('ANTWORT VON EINER SCHULE: %s heute, %s Stage-Wechsel in 24h. Braucht einen Menschen.',
                                 v_replies, v_neue_antworten);
  END IF;

  IF v_neue_termine > 0 THEN
    v_alarm := v_alarm || format('TERMIN GEBUCHT: %s in 24h. Kalender pruefen.', v_neue_termine);
  END IF;

  IF v_pool < 60 THEN
    v_alarm := v_alarm || format('POOL LAEUFT LEER: nur noch %s Kandidaten gesamt', v_pool);
  END IF;

  -- INFO
  v_info := v_info || format('Mails heute: %s (%s)', v_mails, coalesce(v_mails_kampagnen, '—'));
  v_info := v_info || format('Tagesbudget je Absenderdomain: %s', coalesce(v_budget_domains, '—'));
  v_info := v_info || format('Bounces: %s hart, %s weich', v_bounce_hart, v_bounce_soft);
  v_info := v_info || format('Antworten: %s | Klicks: %s (Klicks sind womoeglich Gateway-Scanner)', v_replies, v_klicks);
  v_info := v_info || format('Pool Grundschule: %s | aktive Kampagnen: %s', v_pool, v_aktive);
  v_info := v_info || format('Foerderer: Erstmail heute %s (Kandidaten %s) | Nachfass heute %s (faellig %s, scharf ab %s)%s',
                             v_fo_erst_heute, CASE WHEN v_fo_erst_kand > 0 THEN 'ja' ELSE 'nein' END,
                             v_fo_nf_heute, CASE WHEN v_fo_nf_kand > 0 THEN 'ja' ELSE 'nein' END,
                             coalesce(to_char(v_fo_nf_ab,'DD.MM.YYYY'), 'nicht gesetzt'),
                             CASE WHEN v_vr_pause THEN ' | VERSANDPAUSE viktoria-roadshow.com' ELSE '' END);
  v_info := v_info || format('Groesste Empfaengerdomain heute je Kampagne: %s mit %s (%s)', coalesce(v_domain_name,'—'), coalesce(v_domain_max,0), coalesce(v_domain_kampagne,'—'));

  v_text := CASE WHEN array_length(v_ausfall,1) IS NULL AND array_length(v_alarm,1) IS NULL
                 THEN E'✅ WerteRaum Tageswaechter ' || to_char(current_date,'DD.MM.YYYY') || E' — alles im Rahmen\n\n'
                 ELSE CASE WHEN array_length(v_ausfall,1) IS NULL THEN '' ELSE array_to_string(v_ausfall, E'\n') || E'\n\n' END
                      || E'\U0001F6A8 WerteRaum Tageswaechter ' || to_char(current_date,'DD.MM.YYYY') || E'\n\n'
                      || CASE WHEN array_length(v_alarm,1) IS NULL THEN '' ELSE array_to_string(v_alarm, E'\n') || E'\n\n' END
            END
            || array_to_string(v_info, E'\n');

  RETURN json_build_object(
    'text', v_text,
    'alarm', coalesce(array_length(v_ausfall,1), 0) + coalesce(array_length(v_alarm,1), 0) > 0,
    'alarm_anzahl', coalesce(array_length(v_ausfall,1), 0) + coalesce(array_length(v_alarm,1), 0),
    'mails', v_mails, 'bounce_hart', v_bounce_hart, 'bounce_soft', v_bounce_soft,
    'replies', v_replies, 'klicks', v_klicks, 'pool', v_pool,
    'fehlzuordnung', v_fehlzuordnung, 'segment_null', v_segment_null,
    'domain_max', coalesce(v_domain_max,0), 'domain_name', v_domain_name, 'domain_kampagne', v_domain_kampagne,
    'neue_antworten_24h', v_neue_antworten, 'neue_termine_24h', v_neue_termine,
    'foerderer_pause', v_vr_pause, 'foerderer_budget_rest', v_vr_rest,
    'foerderer_erst_heute', v_fo_erst_heute, 'foerderer_erst_kandidaten', v_fo_erst_kand > 0,
    'foerderer_nachfass_heute', v_fo_nf_heute, 'foerderer_nachfass_faellig', v_fo_nf_kand > 0, 'foerderer_nachfass_scharf_ab', v_fo_nf_ab,
    'foerderer_erst_alarm', array_to_string(v_ausfall, '|') LIKE '%FOERDERER-ERSTMAIL AUSGEFALLEN%',
    'foerderer_nachfass_alarm', array_to_string(v_ausfall, '|') LIKE '%FOERDERER-NACHFASS AUSGEFALLEN%'
  );
END
$function$;
