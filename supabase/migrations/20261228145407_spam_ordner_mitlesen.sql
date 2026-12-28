-- Spam-Ordner beider Postfaecher mitlesen (28.12.2026). Start im Anzeigemodus: erkannte Mails werden nur festgehalten.
-- Fremde Mails werden nur gezaehlt (kein Absender, kein Betreff, keine Pruefsumme). Baut auf 20261228142437 auf.
DO $guard$
BEGIN
  IF to_regclass('public.spam_schalter') IS NOT NULL OR to_regclass('public.spam_mails') IS NOT NULL THEN
    RAISE EXCEPTION 'spam_* existiert schon';
  END IF;
  IF to_regprocedure('public.wr_mail_event(text,text,text,text,text,text,timestamptz,text)') IS NULL
     OR to_regprocedure('public.freemail_domain(text)') IS NULL THEN
    RAISE EXCEPTION 'Voraussetzung fehlt: wr_mail_event mit Doppelschutz oder freemail_domain';
  END IF;
END
$guard$;

-- DER Umschalter: genau eine Zeile. Aendern nur ueber spam_umschalten().
CREATE TABLE public.spam_schalter (
  id    boolean PRIMARY KEY DEFAULT true CHECK (id),
  modus text NOT NULL DEFAULT 'anzeige' CHECK (modus IN ('aus','anzeige','scharf')),
  ab    timestamptz NOT NULL                                   -- aeltere Mails werden nur gezaehlt
);
INSERT INTO public.spam_schalter (ab) VALUES ('2026-12-28 00:00:00+01');

-- Lebenszeichen. letzte_verbindung_am: letzte geglueckte Neuanmeldung samt Oeffnen des Ordners.
CREATE TABLE public.spam_postfach (
  postfach             text PRIMARY KEY CHECK (postfach IN ('viktoria','werteraum')),
  letzte_verbindung_am timestamptz,
  letzter_ausfall_am   timestamptz,
  letzte_mail_am       timestamptz
);
INSERT INTO public.spam_postfach (postfach) VALUES ('viktoria'), ('werteraum');

CREATE TABLE public.spam_zaehler (
  postfach   text NOT NULL REFERENCES public.spam_postfach(postfach),
  tag        date NOT NULL,
  fremd      int  NOT NULL DEFAULT 0,
  altbestand int  NOT NULL DEFAULT 0,
  erkannt    int  NOT NULL DEFAULT 0,
  PRIMARY KEY (postfach, tag)
);

-- Nur erkannte Mails. nutzlast liegt hier, bis die Mail den normalen Weg gegangen ist.
CREATE TABLE public.spam_mails (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  postfach    text NOT NULL REFERENCES public.spam_postfach(postfach),
  message_id  text NOT NULL,
  gesehen_am  timestamptz NOT NULL DEFAULT now(),
  beleg       text NOT NULL CHECK (beleg IN ('adresse','domain','zitat')),
  urteil      text NOT NULL CHECK (urteil IN ('festgehalten','uebernommen','schon_da','fehler')),
  nutzlast    jsonb,
  UNIQUE (postfach, message_id)
);
ALTER TABLE public.spam_schalter ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.spam_postfach ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.spam_zaehler  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.spam_mails    ENABLE ROW LEVEL SECURITY;
-- service_role ausdruecklich mit: die Default-Rechte gaeben sonst Schreibrecht auf den Umschalter.
REVOKE ALL ON public.spam_schalter, public.spam_postfach, public.spam_zaehler, public.spam_mails
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON SEQUENCE public.spam_mails_id_seq FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.spam_schalter, public.spam_postfach, public.spam_zaehler, public.spam_mails TO service_role;

-- Gehoert die Mail sicher zu uns? Ergebnis: adresse | domain | zitat | NULL
CREATE FUNCTION public.spam_beleg(p jsonb)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH m AS (
    SELECT lower(btrim(p ->> 'p_email')) AS adresse,                       -- Absender, bei Bounce der Empfaenger
           split_part(lower(btrim(p ->> 'p_email')), '@', 2) AS domain,
           p ->> 'p_typ' LIKE '%bounce' AS bounce,
           coalesce(p ->> 'text_body', '') AS txt,
           concat_ws(' ', p ->> 'in_reply_to', p ->> 'references_hdr') AS bezug
  )
  SELECT CASE
    -- eigene Domain als Absender (gefaelscht) und DMARC-Berichte nie
    WHEN m.domain ~ '(^|\.)(werteraum-schule\.de|viktoria-roadshow\.com|trehl-ai\.com)$'
      OR p ->> 'absender' ~* '(dmarc|@(.*\.)?(werteraum-schule\.de|viktoria-roadshow\.com|trehl-ai\.com)$)' THEN NULL
    WHEN EXISTS (SELECT 1 FROM contacts c WHERE c.deleted_at IS NULL AND lower(btrim(c.email)) = m.adresse
                  AND m.adresse <> '') THEN 'adresse'
    WHEN NOT m.bounce AND m.domain <> '' AND NOT freemail_domain(m.domain)
      AND (EXISTS (SELECT 1 FROM contacts c WHERE c.deleted_at IS NULL
                    AND split_part(lower(btrim(c.email)), '@', 2) = m.domain)
        OR EXISTS (SELECT 1 FROM companies f JOIN deals d ON d.company_id = f.id AND d.deleted_at IS NULL
                    WHERE f.deleted_at IS NULL AND split_part(lower(btrim(f.email)), '@', 2) = m.domain)) THEN 'domain'
    -- Zitat: unsere Link-Kennung eines echten Kontakts oder Bezug auf eine Message-ID unserer Domains.
    -- Unsere Adresse im Text allein zaehlt nicht, die steht auch in Phishing-Mails.
    WHEN m.bezug ~* '@(werteraum-schule\.de|viktoria-roadshow\.com)>'
      OR EXISTS (SELECT 1 FROM regexp_matches(m.txt, '/t/[^/[:space:]]+/([0-9a-f]{8})(?![0-9a-f])', 'gi') t
                   JOIN contacts c ON left(c.id::text, 8) = lower(t[1])) THEN 'zitat'
  END FROM m;
$function$;

-- Traegt eine Mail auf demselben Weg ein wie der Posteingang: Spiegel, wr_mail_event, sonst intake_unzugeordnet.
CREATE FUNCTION public.spam_uebernehmen(p jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE r json; v_n int; v_ein timestamptz := coalesce((p ->> 'eingang_at')::timestamptz, now());
BEGIN
  INSERT INTO postfach_spiegel (postfach, message_id, eingang_at, absender, absender_name, empfaenger, betreff,
                                in_reply_to, references_hdr, text_body, kopfzeilen, quelle_workflow)
  VALUES (p ->> 'postfach', p ->> 'message_id', v_ein, p ->> 'absender', p ->> 'absender_name', p ->> 'empfaenger',
          p ->> 'p_subject', p ->> 'in_reply_to', p ->> 'references_hdr', p ->> 'text_body',
          coalesce(p -> 'kopfzeilen', '{}'::jsonb) || '{"x-eic-herkunft":"spam"}'::jsonb, 'spam_ordner')
  ON CONFLICT (postfach, message_id) DO NOTHING;

  r := wr_mail_event(p_email => p ->> 'p_email', p_typ => p ->> 'p_typ', p_subject => p ->> 'p_subject',
                     p_body => p ->> 'p_body', p_grund => p ->> 'p_grund', p_message_id => p ->> 'message_id',
                     p_eingang_at => v_ein, p_herkunft => 'spam');
  IF (r ->> 'duplikat')::boolean THEN RETURN 'schon_da'; END IF;
  IF NOT (r ->> 'ok')::boolean THEN
    INSERT INTO intake_unzugeordnet (eingang_at, absender, betreff, typ, grund, message_id, in_reply_to)
    VALUES (v_ein, coalesce(nullif(p ->> 'p_email', ''), p ->> 'absender', '(nicht erkannt)'), p ->> 'p_subject',
            p ->> 'p_typ', '[' || (p ->> 'postfach') || '] [kam aus dem Spam] ' || coalesce(r ->> 'fehler', ''),
            p ->> 'message_id', p ->> 'in_reply_to')
    ON CONFLICT (message_id) WHERE message_id IS NOT NULL DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n = 0 THEN RETURN 'schon_da'; END IF;
  END IF;
  RETURN 'uebernommen';
END
$function$;

-- Einziger Aufruf aus n8n je Mail.
CREATE FUNCTION public.spam_mail_eingang(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE s spam_schalter%ROWTYPE; v_pf text := p ->> 'postfach'; v_beleg text; v_art text; v_urteil text; v_id bigint;
        v_tag date := (now() AT TIME ZONE 'Europe/Berlin')::date;
BEGIN
  IF nullif(p ->> 'message_id', '') IS NULL THEN RAISE EXCEPTION 'message_id fehlt'; END IF;
  SELECT * INTO STRICT s FROM spam_schalter FOR SHARE;          -- wartet auf ein laufendes Umschalten
  IF s.modus = 'aus' THEN RETURN '{"ok":true,"urteil":"aus"}'::jsonb; END IF;
  UPDATE spam_postfach SET letzte_mail_am = now() WHERE postfach = v_pf;
  IF NOT FOUND THEN RAISE EXCEPTION 'postfach unbekannt'; END IF;

  v_beleg := spam_beleg(p);
  v_art := CASE WHEN v_beleg IS NULL THEN 'fremd'
                WHEN (p ->> 'eingang_at')::timestamptz < s.ab THEN 'altbestand' ELSE 'erkannt' END;
  IF v_art = 'erkannt' THEN
    INSERT INTO spam_mails (postfach, message_id, beleg, urteil, nutzlast)
    VALUES (v_pf, p ->> 'message_id', v_beleg, 'festgehalten', p)
    ON CONFLICT (postfach, message_id) DO NOTHING RETURNING id INTO v_id;
    IF v_id IS NULL THEN RETURN '{"ok":true,"urteil":"schon_gesehen"}'::jsonb; END IF;
  END IF;
  INSERT INTO spam_zaehler AS z (postfach, tag, fremd, altbestand, erkannt)
  VALUES (v_pf, v_tag, (v_art = 'fremd')::int, (v_art = 'altbestand')::int, (v_art = 'erkannt')::int)
  ON CONFLICT (postfach, tag) DO UPDATE SET fremd = z.fremd + excluded.fremd,
    altbestand = z.altbestand + excluded.altbestand, erkannt = z.erkannt + excluded.erkannt;
  IF v_art <> 'erkannt' THEN RETURN jsonb_build_object('ok', true, 'urteil', v_art); END IF;
  IF s.modus = 'anzeige' THEN RETURN '{"ok":true,"urteil":"festgehalten"}'::jsonb; END IF;

  v_urteil := spam_nachholen(v_id);
  RETURN jsonb_build_object('ok', v_urteil <> 'fehler', 'urteil', v_urteil);
END
$function$;

-- Eine festgehaltene Mail den normalen Weg schicken. Klappt es nicht, bleibt sie mit nutzlast liegen. Nur intern.
CREATE FUNCTION public.spam_nachholen(p_id bigint)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_p jsonb; v_u text;
BEGIN
  IF (SELECT modus FROM spam_schalter) <> 'scharf' THEN RAISE EXCEPTION 'nur im Modus scharf'; END IF;
  SELECT nutzlast INTO v_p FROM spam_mails WHERE id = p_id AND urteil IN ('festgehalten','fehler') FOR UPDATE;
  IF v_p IS NULL THEN RETURN 'schon_da'; END IF;
  BEGIN
    v_u := spam_uebernehmen(v_p);
  EXCEPTION WHEN OTHERS THEN v_u := 'fehler';
  END;
  UPDATE spam_mails SET urteil = v_u, nutzlast = CASE WHEN v_u = 'fehler' THEN nutzlast END WHERE id = p_id;
  RETURN v_u;
END
$function$;

-- Umschalten. Bei 'scharf' gehen alle festgehaltenen Mails einmalig den normalen Weg; erneut aufgerufen nur noch Fehler.
-- Bewusst ohne Recht fuer service_role: nur von Hand nach ausdruecklicher Freigabe.
CREATE FUNCTION public.spam_umschalten(p_modus text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE r record; v_u text; v_e jsonb := '{}';
BEGIN
  UPDATE spam_schalter SET modus = p_modus;
  IF p_modus = 'scharf' THEN
    FOR r IN SELECT id FROM spam_mails WHERE urteil IN ('festgehalten','fehler') ORDER BY id LOOP
      v_u := spam_nachholen(r.id);
      v_e := v_e || jsonb_build_object(v_u, coalesce((v_e ->> v_u)::int, 0) + 1);
    END LOOP;
  END IF;
  RETURN jsonb_build_object('modus', p_modus, 'nachgeholt', v_e);
END
$function$;

-- n8n meldet hier das Ergebnis der Verbindungsprobe (beide Postfaecher gemeinsam).
CREATE FUNCTION public.spam_lebenszeichen(p_ok boolean)
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH u AS (
    UPDATE spam_postfach SET letzte_verbindung_am = CASE WHEN p_ok THEN now() ELSE letzte_verbindung_am END,
                             letzter_ausfall_am   = CASE WHEN p_ok THEN letzter_ausfall_am ELSE now() END
     WHERE p_ok IS NOT NULL RETURNING 1)
  SELECT jsonb_build_object('ok', count(*) = 2) FROM u;
$function$;

-- Fuer den taeglichen Review, rein lesend. lebt: Verbindungsprobe juenger als 18 Stunden (Proben 09:30 und 17:30)
-- und seither kein Ausfall.
CREATE FUNCTION public.get_spam_uebersicht()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT jsonb_build_object(
    'modus', (SELECT modus FROM spam_schalter),
    'postfaecher', (SELECT jsonb_agg(jsonb_build_object(
        'postfach', b.postfach,
        'lebt', coalesce(b.letzte_verbindung_am > now() - interval '18 hours'
                         AND b.letzte_verbindung_am > coalesce(b.letzter_ausfall_am, '-infinity'), false),
        'letzte_verbindung_am', b.letzte_verbindung_am, 'letzter_ausfall_am', b.letzter_ausfall_am,
        'letzte_mail_am', b.letzte_mail_am,
        'zaehler_7_tage', (SELECT jsonb_build_object('fremd', coalesce(sum(z.fremd), 0), 'altbestand',
                                  coalesce(sum(z.altbestand), 0), 'erkannt', coalesce(sum(z.erkannt), 0))
                             FROM spam_zaehler z WHERE z.postfach = b.postfach AND z.tag > current_date - 7))
        ORDER BY b.postfach) FROM spam_postfach b),
    'festgehalten', (SELECT coalesce(jsonb_agg(jsonb_build_object(
        'id', m.id, 'postfach', m.postfach, 'gesehen_am', m.gesehen_am, 'beleg', m.beleg, 'urteil', m.urteil,
        'eingang_at', m.nutzlast ->> 'eingang_at', 'absender', m.nutzlast ->> 'absender',
        'betreff', m.nutzlast ->> 'p_subject', 'typ', m.nutzlast ->> 'p_typ',
        'auch_im_posteingang', EXISTS (SELECT 1 FROM postfach_spiegel s
                                        WHERE s.postfach = m.postfach AND s.message_id = m.message_id))
        ORDER BY m.id), '[]'::jsonb) FROM spam_mails m WHERE m.urteil IN ('festgehalten','fehler')));
$function$;

REVOKE ALL ON FUNCTION public.spam_beleg(jsonb), public.spam_uebernehmen(jsonb), public.spam_mail_eingang(jsonb),
  public.spam_nachholen(bigint), public.spam_umschalten(text), public.spam_lebenszeichen(boolean),
  public.get_spam_uebersicht() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.spam_mail_eingang(jsonb), public.spam_lebenszeichen(boolean),
  public.get_spam_uebersicht() TO service_role;