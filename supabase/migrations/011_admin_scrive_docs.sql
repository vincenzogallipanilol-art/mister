-- MISTER 011: l'admin deve poter scrivere QUALSIASI riga di "docs"
-- Da eseguire nell'SQL Editor di Supabase dopo 010.
-- Dopo la 010 un membro può scrivere solo alcune collezioni; l'admin passa dalla
-- policy docs_admin_all, che nel DB reale non risulta attiva (errore RLS su
-- matches/state). La ricreiamo e allineiamo is_admin() alla whitelist admin_emails.
--
-- ROLLBACK: DROP POLICY docs_admin_all ON public.docs;  (is_admin() torna a guardare solo profiles)

CREATE OR REPLACE FUNCTION public.is_admin() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM profiles WHERE id = auth.uid() AND role = 'admin')
      OR EXISTS (SELECT 1 FROM admin_emails
                 WHERE lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')))
$$;

DROP POLICY IF EXISTS docs_admin_all ON public.docs;
CREATE POLICY docs_admin_all ON public.docs
  FOR ALL TO authenticated
  USING (public.is_admin()) WITH CHECK (public.is_admin());

NOTIFY pgrst, 'reload schema';
