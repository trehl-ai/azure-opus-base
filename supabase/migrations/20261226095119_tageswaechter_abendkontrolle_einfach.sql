-- Abendkontrolle (wr_tageswaechter): einfache Texte, Antworten und Termine gesammelt mit Namen (Entscheidung Tomi 26.12.2026, Doing bfbf1b92).
-- Fehlzuordnung nur fuer Kampagnenmails, Pool leer ist kein Alarm mehr, Info-Zeilen nur noch im Schluessel technik.
-- Wartende Schulen werden nur gezaehlt, wenn an einem Werktag noch keine Schulmail rausging. Rechte bleiben durch CREATE OR REPLACE erhalten.
SET LOCAL lock_timeout = '3s';
DO $vorher$
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.wr_tageswaechter()'::regprocedure)
     IS DISTINCT FROM '61a1648fe8decfbc63f9eb98eab7461d' THEN
    RAISE EXCEPTION 'Abbruch: wr_tageswaechter weicht vom gemessenen Stand ab';
  END IF;
END
$vorher$;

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
  -- 26.12.2026 (Doing bfbf1b92): einfache Texte, Antworten und Termine gesammelt mit Namen.
  c_claude constant text := ' Bitte diese Meldung in Claude einfügen.';
  v_wr_pause boolean; v_pause_bis date;
  v_wartende int := 0; v_schulmails int;
  v_antw_n int; v_antw_offen int; v_antw_namen text;
  v_term_n int; v_term_offen int; v_term_namen text;
  -- Meldefenster 21:00 bis 21:00 (Berlin): jede Antwort faellt in genau einen Abend.
  v_bis timestamptz := (v_heute_berlin + time '21:00') AT TIME ZONE 'Europe/Berlin';
  v_ab  timestamptz := ((v_heute_berlin - 1) + time '21:00') AT TIME ZONE 'Europe/Berlin';
  c_eigene constant text := '@([a-z0-9-]+\.)*(trehl-ai\.com|eo-ipso\.com|werteraum-schule\.de|viktoria-roadshow\.com)\M';  -- dazu alle Adressen aus users
  v_fo_erst_alarm boolean := false; v_fo_nf_alarm boolean := false;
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
     AND d.primary_contact_id IS DISTINCT FROM da.contact_id
     -- 26.12.2026: nur automatische Kampagnenmails. Die F&A-Erstmail (uuuW) schreibt keinen sequence_type,
     -- sie ist an auto_generated ohne Nutzer erkennbar. Einzelmails und Handmails zaehlen nicht.
     AND ((da.sequence_type IS NOT NULL AND da.sequence_type <> 'einzelmail')
          OR (da.sequence_type IS NULL AND da.auto_generated AND da.created_by_user_id IS NULL));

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

  -- 26.12.2026: Wartende Schulen ueber alle Schulwege, nur fuer Absenderdomains ohne Versandpause.
  -- Der Grundschul-Pool allein ist planmaessig leer und wuerde den Ausfall-Alarm stilllegen.
  v_wr_pause := public.versand_pausiert('werteraum-schule.de', v_heute_berlin);
  SELECT count(*) INTO v_schulmails FROM deal_activities da
   WHERE da.activity_type='email' AND da.deleted_at IS NULL
     AND (da.created_at AT TIME ZONE 'Europe/Berlin')::date = v_heute_berlin
     AND ((da.sequence_type IS NOT NULL AND da.sequence_type <> 'einzelmail' AND da.sequence_type NOT LIKE 'stiftung%')
          OR (da.sequence_type IS NULL AND da.auto_generated AND da.created_by_user_id IS NULL));
  -- Teure Zaehlung nur, wenn heute noch keine Schulmail raus ist; sonst bleibt v_wartende 0.
  IF v_wochentag <= 5 AND v_schulmails = 0 AND NOT v_wr_pause THEN
    v_wartende := v_wartende + CASE WHEN v_aktive > 0 THEN v_pool ELSE 0 END
                + (SELECT count(*) FROM get_due_second_mailings(100000, 100));
  END IF;
  IF v_wochentag <= 5 AND v_schulmails = 0 AND NOT v_vr_pause THEN
    v_wartende := v_wartende + (SELECT count(*) FROM get_fua_nachfass_candidates(100000, 100, 21))
                + (SELECT count(*) FROM get_fua_schulen_candidates(100000, 100));
  END IF;
  IF v_wr_pause AND v_vr_pause THEN
    SELECT min(b) INTO v_pause_bis FROM (SELECT max(vp.bis) AS b FROM versand_pausen vp
      WHERE v_heute_berlin BETWEEN vp.von AND vp.bis GROUP BY lower(btrim(vp.absender_domain))) x;
  END IF;

  -- 26.12.2026: Antworten seit gestern 21:00, je Schule/Stiftung einmal, ohne Testschule, eigene Absender und
  -- Abwesenheiten (Betreff-Muster wie wr_mail_event). Jede Antwort nur am Abend ihres Eingangs: lag sie zuerst in
  -- intake_unzugeordnet (Abgleich ueber message_id), zaehlt deren Eingang. Ohne message_id zaehlt die Aktivitaet selbst.
  SELECT count(*), string_agg(x.name, ', ' ORDER BY x.rn) FILTER (WHERE x.rn <= 8)
    INTO v_antw_n, v_antw_namen
    FROM (SELECT y.name, row_number() OVER (ORDER BY y.am, y.name) AS rn
            FROM (SELECT z.deal_id, min(z.am) AS am, min(z.name) AS name
                    FROM (SELECT a.deal_id, translate(coalesce(co.name, d.title), '_*`[', '') AS name,
                                 coalesce((SELECT min(u.created_at) FROM intake_unzugeordnet u
                                            WHERE u.message_id = nullif(btrim(a.metadata->>'message_id'), '')), a.created_at) AS am
                            FROM deal_activities a JOIN deals d ON d.id = a.deal_id
                            LEFT JOIN companies co ON co.id = d.company_id
                            LEFT JOIN contacts c ON c.id = a.contact_id
                           WHERE a.activity_type = 'email_reply' AND a.deleted_at IS NULL
                             AND a.created_at > v_ab - interval '30 days'
                             AND d.title NOT ILIKE 'ZZ TEST%'
                             AND coalesce(a.metadata->>'absender', a.metadata->>'sender_email', c.email, '') !~* c_eigene
                             AND NOT EXISTS (SELECT 1 FROM users us WHERE lower(us.email)
                                 = lower(btrim(coalesce(a.metadata->>'absender', a.metadata->>'sender_email', c.email), ' "<>')))
                             AND btrim(regexp_replace(coalesce(a.title,''), '^((AW|RE|WG|FW|FWD)\s*:\s*)+', '', 'i')) !~*
                                 '^(automatische antwort|automatic reply|autoreply|auto-reply|automatische eingangsbest|abwesenheit|abwesenheitsnotiz|out of office|out-of-office|ooo|urlaubsmeldung|auto\s*:)'
                         ) z
                   WHERE z.am >= v_ab AND z.am < v_bis
                   GROUP BY z.deal_id) y) x;
  -- Noch keiner Schule zugeordnet (Eingang seit gestern 21:00).
  SELECT count(*) FILTER (WHERE u.typ = 'reply' AND u.absender !~* c_eigene
           AND NOT EXISTS (SELECT 1 FROM users us WHERE lower(us.email) = lower(btrim(u.absender, ' "<>')))), count(*) FILTER (WHERE u.typ = 'cal_buchung')
    INTO v_antw_offen, v_term_offen
    FROM intake_unzugeordnet u
   WHERE u.status = 'offen' AND u.created_at >= v_ab AND u.created_at < v_bis;

  -- 26.12.2026: Termine = Cal.com-Buchung ODER Wechsel in die Stufe Terminiert, je Schule einmal.
  -- Datum und Ansprechpartner (aus dem Buchungstitel) nur bei Cal.com-Buchungen bekannt.
  SELECT count(*), string_agg(x.name || coalesce(', am ' || to_char(x.am AT TIME ZONE 'Europe/Berlin', 'DD.MM.'), '')
                                     || coalesce(' bei ' || x.bei, ''), '; ' ORDER BY x.rn) FILTER (WHERE x.rn <= 8)
    INTO v_term_n, v_term_namen
    FROM (SELECT translate(coalesce(co.name, b.schule, d.title), '_*`[', '') AS name, b.am, b.bei,
                 row_number() OVER (ORDER BY b.am NULLS LAST, d.id) AS rn
            FROM deals d LEFT JOIN companies co ON co.id = d.company_id
            LEFT JOIN LATERAL (SELECT m.due_date AS am, m.metadata->>'formular_schule' AS schule,
                                      translate(substring(m.title from '(?:between|zwischen)\s+(\S+\s+\S+)\s+(?:and|und)\s'), '_*`[', '') AS bei
                                 FROM deal_activities m
                                WHERE m.deal_id = d.id AND m.activity_type = 'meeting' AND m.deleted_at IS NULL
                                  AND m.metadata->>'cal_uid' IS NOT NULL AND m.title NOT LIKE '%[STORNIERT]%'
                                  AND m.created_at >= v_ab AND m.created_at < v_bis
                                ORDER BY m.created_at DESC LIMIT 1) b ON true
           WHERE d.title NOT ILIKE 'ZZ TEST%'
             AND d.id IN (SELECT m.deal_id FROM deal_activities m
                           WHERE m.activity_type = 'meeting' AND m.deleted_at IS NULL AND m.metadata->>'cal_uid' IS NOT NULL
                             AND m.title NOT LIKE '%[STORNIERT]%' AND m.created_at >= v_ab AND m.created_at < v_bis
                          UNION
                          SELECT a.entity_id FROM audit_log a
                           WHERE a.entity_type='deals' AND a.aktion='UPDATE' AND a.created_at >= v_ab AND a.created_at < v_bis
                             AND (a.details->'new'->>'pipeline_stage_id')::uuid = ANY(v_st_termin)
                             AND a.details->'old'->>'pipeline_stage_id' IS DISTINCT FROM a.details->'new'->>'pipeline_stage_id'
                             AND NOT coalesce((a.details->'old'->>'pipeline_id' IS DISTINCT FROM a.details->'new'->>'pipeline_id'
                                  AND (a.details->'old'->>'pipeline_id')::uuid = ANY(v_pipes)
                                  AND (a.details->'new'->>'pipeline_id')::uuid = ANY(v_pipes)), false))) x;

  -- ALARME (ein Satz was los ist, ein Satz was zu tun ist)
  IF v_fehlzuordnung > 0 THEN
    v_alarm := v_alarm || (CASE WHEN v_fehlzuordnung = 1 THEN 'Heute ist 1 Mail bei der falschen Schule oder Stiftung gespeichert.'
                 ELSE format('Heute sind %s Mails bei der falschen Schule oder Stiftung gespeichert.', v_fehlzuordnung) END || c_claude);
  END IF;

  -- Versandpause steckt in v_wartende: pausierte Absenderdomains zaehlen dort nicht mit.
  IF v_wochentag <= 5 AND v_wartende > 0 AND v_schulmails = 0 THEN
    v_ausfall := v_ausfall || (CASE WHEN v_wartende = 1 THEN 'Heute ging keine Mail an Schulen raus, obwohl 1 Schule wartet.'
                 ELSE format('Heute ging keine Mail an Schulen raus, obwohl %s Schulen warten.', v_wartende) END || c_claude);
  END IF;

  IF v_wochentag <= 5 AND NOT v_vr_pause AND coalesce(v_vr_rest, 0) > 0
     AND v_fo_erst_kand > 0 AND v_fo_erst_heute = 0 THEN
    v_fo_erst_alarm := true;
    v_ausfall := v_ausfall || ('Heute ging keine erste Mail an Stiftungen raus, obwohl welche warten.' || c_claude);
  END IF;

  IF v_wochentag <= 5 AND NOT v_vr_pause AND v_fo_nf_ab IS NOT NULL AND v_heute_berlin >= v_fo_nf_ab
     AND (coalesce(v_vr_rest, 0) > 0 OR v_fo_erst_heute > 0) AND v_fo_nf_kand > 0 AND v_fo_nf_heute = 0 THEN
    v_fo_nf_alarm := true;
    v_ausfall := v_ausfall || ('Heute ging keine Erinnerung an Stiftungen raus, obwohl welche warten.' || c_claude);
  END IF;

  IF v_mails >= 20 AND v_bounce_hart::numeric / v_mails > 0.08 THEN
    v_alarm := v_alarm || (format('Heute kamen %s von %s Mails nicht an, das sind zu viele.', v_bounce_hart, v_mails) || c_claude);
  END IF;

  IF v_domain_max > 3 THEN
    v_alarm := v_alarm || (format('Heute gingen %s Mails an Adressen mit der Endung %s, erlaubt sind 3.', v_domain_max, translate(v_domain_name, '_*`[', '')) || c_claude);
  END IF;

  IF v_segment_null > 0 THEN
    v_alarm := v_alarm || (CASE WHEN v_segment_null = 1 THEN 'Bei 1 Schule fehlt die Schulart, deshalb bekommt sie keine Mails.'
                 ELSE format('Bei %s Schulen fehlt die Schulart, deshalb bekommen sie keine Mails.', v_segment_null) END || c_claude);
  END IF;

  IF v_antw_n + v_antw_offen > 0 THEN
    v_alarm := v_alarm || (CASE WHEN v_antw_n + v_antw_offen = 1 THEN '1 neue Antwort: ' ELSE format('%s neue Antworten: ', v_antw_n + v_antw_offen) END
      || concat_ws(' sowie ', v_antw_namen || CASE WHEN v_antw_n > 8 THEN ' und weitere' ELSE '' END,
                   CASE WHEN v_antw_offen > 0 THEN format('%s noch ohne Zuordnung', v_antw_offen) END)
      || '. Bitte in Zu erledigen ansehen.');
  END IF;

  IF v_term_n > 0 THEN
    v_alarm := v_alarm || (CASE WHEN v_term_n = 1 THEN '1 neuer Termin: ' ELSE format('%s neue Termine: ', v_term_n) END
      || rtrim(v_term_namen || CASE WHEN v_term_n > 8 THEN ' und weitere' ELSE '' END, '.') || '. Du musst nichts tun.');
  END IF;

  IF v_term_offen > 0 THEN
    v_alarm := v_alarm || (CASE WHEN v_term_offen = 1 THEN '1 Termin ist noch keiner Schule sicher zugeordnet.'
                 ELSE format('%s Termine sind noch keiner Schule sicher zugeordnet.', v_term_offen) END || ' Bitte in Zu erledigen ansehen.');
  END IF;

  -- INFO (nur noch im Schluessel technik, nicht mehr im Text)
  IF v_pause_bis IS NOT NULL THEN
    v_info := v_info || format('Versandpause bis %s', to_char(v_pause_bis,'DD.MM.YYYY'));
  END IF;
  v_info := v_info || format('Wartende Schulen: %s | Schulmails heute: %s', v_wartende, v_schulmails);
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
                 THEN '✅ Abendkontrolle ' || to_char(v_heute_berlin,'DD.MM.YYYY') || ': alles in Ordnung.'
                 ELSE '🔔 Abendkontrolle ' || to_char(v_heute_berlin,'DD.MM.YYYY') || E'\n\n' || array_to_string(v_ausfall || v_alarm, E'\n\n')
            END;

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
    'foerderer_erst_alarm', v_fo_erst_alarm,
    'foerderer_nachfass_alarm', v_fo_nf_alarm,
    -- neu 26.12.2026
    'antworten_24h', v_antw_n, 'antworten_ohne_zuordnung_24h', v_antw_offen, 'termine_24h', v_term_n, 'termine_ohne_zuordnung_24h', v_term_offen,
    'schulen_wartend', v_wartende, 'schulmails_heute', v_schulmails, 'technik', array_to_string(v_info, E'\n')
  );
END
$function$;

DO $nachher$
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.wr_tageswaechter()'::regprocedure)
     IS DISTINCT FROM '2e1c8a4abf73abb00d35ce5acd11ca7e' THEN
    RAISE EXCEPTION 'Abbruch: neuer Stand entspricht nicht dem Entwurf';
  END IF;
  IF (SELECT proacl::text FROM pg_proc WHERE oid = 'public.wr_tageswaechter()'::regprocedure)
     IS DISTINCT FROM '{postgres=X/postgres,service_role=X/postgres}' THEN
    RAISE EXCEPTION 'Abbruch: Rechte haben sich geaendert';
  END IF;
END
$nachher$;