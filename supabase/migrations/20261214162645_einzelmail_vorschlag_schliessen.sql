-- Offene Einzelmail-Vorschlaege automatisch schliessen, sobald die Mail gesendet oder zurueckgestellt wird.
-- gesendet        -> Vorschlag 'bestaetigt' (entschieden_von = freigegeben_von, falls in users)
-- zurueckgestellt -> Vorschlag 'abgelehnt'  (entschieden_von = auth.uid(), falls in users)
-- Deckt einzelmail_als_gesendet, einzelmail_als_gesendet_v2, einzelmail_zurueckstellen und
-- deal_verloren_setzen ab, ohne sie zu aendern. Ein Fehler hier bricht den Write auf einzelmailings nie ab.

CREATE OR REPLACE FUNCTION public.einzelmail_vorschlag_schliessen()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_status text;
  v_grund  text;
  v_von    uuid;
BEGIN
  BEGIN
    IF NEW.status = 'gesendet' THEN
      v_status := 'bestaetigt';
      v_grund  := 'Einzelmail gesendet ohne Vorschlags-Klick (automatisch geschlossen)';
      SELECT u.id INTO v_von FROM users u WHERE u.id = NEW.freigegeben_von;
    ELSIF NEW.status = 'zurueckgestellt' THEN
      v_status := 'abgelehnt';
      v_grund  := 'Einzelmail zurückgestellt (automatisch geschlossen)';
      SELECT u.id INTO v_von FROM users u WHERE u.id = auth.uid();
    ELSE
      RETURN NULL;
    END IF;

    UPDATE antwort_vorschlaege
       SET status = v_status, entschieden_am = now(), entschieden_von = v_von, entscheidung_grund = v_grund
     WHERE art = 'einzelmail' AND einzelmail_id = NEW.id AND status = 'offen';
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'einzelmail_vorschlag_schliessen(%): % %', NEW.id, SQLSTATE, SQLERRM;
  END;
  RETURN NULL;
END
$function$;

DROP TRIGGER IF EXISTS trg_einzelmail_vorschlag_schliessen ON public.einzelmailings;
CREATE TRIGGER trg_einzelmail_vorschlag_schliessen
  AFTER UPDATE OF status ON public.einzelmailings
  FOR EACH ROW
  WHEN (NEW.status IN ('gesendet', 'zurueckgestellt') AND OLD.status IS DISTINCT FROM NEW.status)
  EXECUTE FUNCTION public.einzelmail_vorschlag_schliessen();

REVOKE ALL ON FUNCTION public.einzelmail_vorschlag_schliessen() FROM PUBLIC, anon, authenticated;
