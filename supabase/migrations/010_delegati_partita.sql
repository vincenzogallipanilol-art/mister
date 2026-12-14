-- MISTER 010: delegati partita
-- Da eseguire nell'SQL Editor di Supabase dopo 001-009.
--
-- 1) RLS: un membro NON admin può scrivere in "docs" solo ciò che il client gli
--    permette già (ratings, rsvps, rosters, mvotes, notifs, feedback, fbvotes,
--    il proprio "links/<uid>" e il proprio "players/<pid>"). Prima (004) poteva
--    scrivere QUALSIASI riga. Gli admin passano da docs_admin_all (001), invariata.
-- 2) delegate_save_live(): il delegato salva la partita in corso (gol, assist, voti,
--    cronometro) senza poter toccare altro (squadre, delegati, audit).
-- 3) delegate_close_match(): il delegato chiude la scheda e avvia le votazioni
--    (48h) UNA SOLA VOLTA, con autore e orario registrati.
-- L'identità del delegato arriva da google_users.pid (non dai doc "links/*").
--
-- ROLLBACK RLS (se serve):
--   DROP POLICY docs_auth_insert ON public.docs; DROP POLICY docs_auth_update ON public.docs;
--   CREATE POLICY docs_auth_insert ON public.docs FOR INSERT TO authenticated WITH CHECK (public.is_member());
--   CREATE POLICY docs_auth_update ON public.docs FOR UPDATE TO authenticated USING (public.is_member()) WITH CHECK (public.is_member());

-- ============================================================
-- helper
-- ============================================================
CREATE OR REPLACE FUNCTION public.delegate_pid()
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT pid FROM google_users
  WHERE auth_uid = auth.uid() AND pid IS NOT NULL AND linked_at IS NOT NULL
$$;

CREATE OR REPLACE FUNCTION public.docs_member_can_write(p_col text, p_id text, p_data jsonb)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT public.is_member() AND (
    p_col IN ('ratings','rsvps','rosters','mvotes','notifs','feedback','fbvotes')
    OR (p_col = 'links' AND p_id = auth.uid()::text AND p_data->>'p' = public.delegate_pid())
    OR (p_col = 'players' AND p_id = public.my_pid())
  )
$$;

-- ============================================================
-- 1. RLS ristretta per i non admin
-- ============================================================
DROP POLICY IF EXISTS docs_auth_insert ON public.docs;
DROP POLICY IF EXISTS docs_auth_update ON public.docs;

CREATE POLICY docs_auth_insert ON public.docs
  FOR INSERT TO authenticated
  WITH CHECK (public.docs_member_can_write(col, id, data));

CREATE POLICY docs_auth_update ON public.docs
  FOR UPDATE TO authenticated
  USING (public.docs_member_can_write(col, id, data))
  WITH CHECK (public.docs_member_can_write(col, id, data));

-- ============================================================
-- 2. delegate_save_live(p_live): salva la partita in corso
-- ============================================================
CREATE OR REPLACE FUNCTION public.delegate_save_live(p_live jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_pid   text := public.delegate_pid();
  v_old   jsonb;
  v_new   jsonb;
  v_name  text;
  v_who   jsonb;
  v_audit jsonb;
  v_stage text;
  v_pl    jsonb;
  v_t     text;
BEGIN
  IF auth.uid() IS NULL OR v_pid IS NULL THEN RAISE EXCEPTION 'non autorizzato'; END IF;

  SELECT data->'data' INTO v_old FROM docs WHERE path = 'state/live' FOR UPDATE;
  IF v_old IS NULL OR jsonb_typeof(v_old) <> 'object' THEN
    RAISE EXCEPTION 'Nessuna partita in corso: le votazioni potrebbero essere già state avviate';
  END IF;
  IF NOT jsonb_exists(COALESCE(v_old->'delegates', '[]'::jsonb), v_pid) THEN
    RAISE EXCEPTION 'Non sei (più) delegato di questa partita';
  END IF;
  IF jsonb_typeof(p_live) <> 'object'
     OR jsonb_typeof(p_live->'events') IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_live->'events') > 300 THEN
    RAISE EXCEPTION 'dati partita non validi';
  END IF;

  v_stage := p_live->>'stage';
  IF v_stage IS NULL OR v_stage NOT IN ('live','rate') THEN v_stage := v_old->>'stage'; END IF;

  -- solo questi campi possono cambiare; squadre, delegati, mid, audit restano quelli del server
  v_new := v_old || jsonb_build_object(
    'stage',   v_stage,
    'events',  p_live->'events',
    'ratings', CASE WHEN jsonb_typeof(p_live->'ratings') = 'object' THEN p_live->'ratings' ELSE COALESCE(v_old->'ratings', '{}'::jsonb) END,
    'awards',  CASE WHEN jsonb_typeof(p_live->'awards')  = 'object' THEN p_live->'awards'  ELSE COALESCE(v_old->'awards',  '{}'::jsonb) END,
    'acc',     CASE WHEN jsonb_typeof(p_live->'acc') = 'number' THEN p_live->'acc' ELSE COALESCE(v_old->'acc', '0'::jsonb) END,
    'since',   CASE WHEN jsonb_typeof(p_live->'since') = 'number' THEN p_live->'since' ELSE 'null'::jsonb END
  );

  -- "played": solo sottoinsieme dei convocati originali
  FOREACH v_t IN ARRAY ARRAY['A','B'] LOOP
    IF jsonb_typeof(p_live->v_t->'played') = 'array' THEN
      SELECT COALESCE(jsonb_agg(x), '[]'::jsonb) INTO v_pl
      FROM jsonb_array_elements(p_live->v_t->'played') x
      WHERE jsonb_exists(COALESCE(v_old->v_t->'pids', '[]'::jsonb), x #>> '{}');
      v_new := jsonb_set(v_new, ARRAY[v_t,'played'], v_pl, true);
    END IF;
  END LOOP;

  -- audit minimo: primo inserimento del risultato + ultimo salvataggio
  SELECT data->>'name' INTO v_name FROM docs WHERE col = 'players' AND id = v_pid;
  v_who := jsonb_build_object(
    'by', v_pid, 'name', COALESCE(v_name, '?'),
    'at', (extract(epoch from clock_timestamp()) * 1000)::bigint);
  v_audit := COALESCE(v_old->'audit', '{}'::jsonb) || jsonb_build_object('last', v_who);
  IF NOT (v_audit ? 'result') AND jsonb_array_length(v_new->'events') > 0 THEN
    v_audit := v_audit || jsonb_build_object('result', v_who);
  END IF;
  v_new := v_new || jsonb_build_object('audit', v_audit);

  UPDATE docs SET data = jsonb_build_object('data', v_new) WHERE path = 'state/live';
  RETURN v_audit;
END;
$$;

-- ============================================================
-- 3. delegate_close_match(p_match, p_event): chiude la scheda e avvia le votazioni
-- ============================================================
CREATE OR REPLACE FUNCTION public.delegate_close_match(p_match jsonb, p_event text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_pid  text := public.delegate_pid();
  v_live jsonb;
  v_mid  text;
  v_ex   jsonb;
  v_name text;
  v_who  jsonb;
  v_now  bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint;
  v_m    jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_pid IS NULL THEN RAISE EXCEPTION 'non autorizzato'; END IF;
  IF jsonb_typeof(p_match) <> 'object' THEN RAISE EXCEPTION 'dati partita non validi'; END IF;
  v_mid := p_match->>'id';
  IF v_mid IS NULL OR v_mid = '' THEN RAISE EXCEPTION 'dati partita non validi'; END IF;

  SELECT data->'data' INTO v_live FROM docs WHERE path = 'state/live' FOR UPDATE;

  -- partita già chiusa: secondo tentativo bloccato con messaggio chiaro
  SELECT data INTO v_ex FROM docs WHERE path = 'matches/' || v_mid;
  IF v_ex IS NOT NULL THEN
    RAISE EXCEPTION 'Votazioni già avviate da % alle %',
      COALESCE(v_ex #>> '{audit,votes,name}', 'un altro delegato'),
      COALESCE(to_char(to_timestamp(((v_ex #>> '{audit,votes,at}')::bigint) / 1000.0) AT TIME ZONE 'Europe/Rome', 'HH24:MI'), '--:--');
  END IF;
  IF v_live IS NULL OR jsonb_typeof(v_live) <> 'object' THEN
    RAISE EXCEPTION 'Nessuna partita in corso: le votazioni sono già state avviate';
  END IF;
  IF NOT jsonb_exists(COALESCE(v_live->'delegates', '[]'::jsonb), v_pid) THEN
    RAISE EXCEPTION 'Non sei (più) delegato di questa partita';
  END IF;
  IF v_live->>'mid' IS DISTINCT FROM v_mid THEN
    RAISE EXCEPTION 'Partita non corrispondente a quella in corso';
  END IF;

  SELECT data->>'name' INTO v_name FROM docs WHERE col = 'players' AND id = v_pid;
  v_who := jsonb_build_object('by', v_pid, 'name', COALESCE(v_name, '?'), 'at', v_now);

  -- squadre, azioni, voti e premi arrivano dal server (non dal client)
  v_m := p_match || jsonb_build_object(
    'id',        v_mid,
    'format',    v_live->'format',
    'A',         v_live->'A',
    'B',         v_live->'B',
    'events',    COALESCE(v_live->'events',  '[]'::jsonb),
    'ratings',   COALESCE(v_live->'ratings', '{}'::jsonb),
    'awards',    COALESCE(v_live->'awards',  '{}'::jsonb),
    'delegates', COALESCE(v_live->'delegates', '[]'::jsonb),
    'vote',      jsonb_build_object('until', v_now + 48 * 3600 * 1000),
    'audit',     jsonb_build_object('result', v_live #> '{audit,result}', 'closed', v_who, 'votes', v_who)
  );

  INSERT INTO docs(path, col, id, data) VALUES ('matches/' || v_mid, 'matches', v_mid, v_m);
  UPDATE docs SET data = '{"data":null}'::jsonb WHERE path = 'state/live';

  UPDATE docs
     SET data = jsonb_set(jsonb_set(data, '{data,A}', 'null'::jsonb, true), '{data,B}', 'null'::jsonb, true)
   WHERE path = 'state/setup' AND jsonb_typeof(data->'data') = 'object';

  IF p_event IS NOT NULL AND p_event <> '' THEN
    UPDATE docs
       SET data = data || jsonb_build_object('status', 'closed', 'match', v_mid)
     WHERE path = 'events/' || p_event AND col = 'events'
       AND COALESCE(data->>'status', '') <> 'closed';
  END IF;

  RETURN v_m;
END;
$$;

REVOKE ALL ON FUNCTION public.delegate_save_live(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.delegate_close_match(jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delegate_save_live(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.delegate_close_match(jsonb, text) TO authenticated;

NOTIFY pgrst, 'reload schema';
