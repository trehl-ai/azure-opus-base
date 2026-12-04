-- set_deal_lost: EXECUTE nur noch fuer den Eigentuemer (Doing db321fac, 04.12.2026).
-- Luecke: SECURITY DEFINER ohne Zugriffspruefung, EXECUTE fuer authenticated -> jeder angemeldete Nutzer
-- konnte per REST jeden Deal auf verloren setzen und deal_verloren_setzen (PR #330) umgehen.
-- Aufrufer (gemessen 04.12.): deal_verloren_setzen und vorschlag_entscheiden (beide SECURITY DEFINER,
-- Eigentuemer postgres; verloren_stufe2_ausfuehren indirekt ueber vorschlag_entscheiden) -> brauchen keinen Grant.
-- Kein n8n-Aufrufer -> auch service_role entzogen. Frontend (LostReasonDialog) ruft im selben PR
-- deal_verloren_setzen statt set_deal_lost. Funktion selbst unveraendert.
REVOKE EXECUTE ON FUNCTION public.set_deal_lost(uuid, uuid, text) FROM PUBLIC, anon, authenticated, service_role;
