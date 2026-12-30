-- Single-session enforcement for staff / manager / virtual_manager accounts
ALTER TABLE public.staff_access
ADD COLUMN IF NOT EXISTS session_token TEXT DEFAULT '';

CREATE OR REPLACE FUNCTION public.claim_staff_session_token(p_session_token TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email TEXT;
  v_uid UUID;
  v_updated_id UUID;
BEGIN
  v_uid := auth.uid();
  v_email := lower(trim(coalesce(auth.jwt() ->> 'email', '')));
  IF v_uid IS NULL AND v_email = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Not authenticated');
  END IF;

  UPDATE public.staff_access
  SET session_token = coalesce(p_session_token, ''),
      updated_at = now()
  WHERE is_active IS NOT FALSE
    AND deleted_at IS NULL
    AND (
      (v_uid IS NOT NULL AND user_id = v_uid)
      OR (v_email <> '' AND lower(trim(coalesce(email, staff_email, ''))) = v_email)
    )
  RETURNING id INTO v_updated_id;

  IF v_updated_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'staff_access_not_found');
  END IF;

  RETURN jsonb_build_object('ok', true, 'id', v_updated_id, 'session_token', coalesce(p_session_token, ''));
END;
$$;

GRANT EXECUTE ON FUNCTION public.claim_staff_session_token(TEXT) TO authenticated;
