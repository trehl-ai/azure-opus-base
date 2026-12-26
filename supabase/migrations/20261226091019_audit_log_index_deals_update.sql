-- Abendkontrolle (wr_tageswaechter) brach am 24. und 25.12.2026 um 21:00 mit 57014 ab: die 24-Stunden-Abfrage
-- auf audit_log liest die ganze Tabelle (107 MB). Teilindex fuer deals/UPDATE nach Zeit (Doing bfbf1b92).
SET LOCAL lock_timeout = '3s';
CREATE INDEX idx_audit_log_deals_update_created
  ON public.audit_log USING btree (created_at DESC)
  WHERE entity_type = 'deals' AND aktion = 'UPDATE';
