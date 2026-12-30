-- Migration: DB-level 60-second deduplication for attendance_logs
-- Prevents duplicate check-in/out inserts for the same employee + salon + work_date + type within 60 seconds (regardless of method: qr/nfc)
-- Date: 2026-12-30

CREATE OR REPLACE FUNCTION public.prevent_duplicate_attendance_60s()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_salon_id TEXT := COALESCE(NULLIF(TRIM(NEW.salon_id), ''), 'default');
  v_exists BOOLEAN := FALSE;
BEGIN
  SELECT EXISTS (
    SELECT 1
    FROM public.attendance_logs al
    WHERE al.salon_owner_id = NEW.salon_owner_id
      AND COALESCE(NULLIF(TRIM(al.salon_id), ''), 'default') = v_salon_id
      AND al.employee_id = NEW.employee_id
      AND al.work_date = NEW.work_date
      AND al.type = NEW.type
      AND al.created_at >= NOW() - INTERVAL '60 seconds'
  )
  INTO v_exists;

  IF v_exists THEN
    RAISE EXCEPTION 'Bạn vừa chấm công lượt này trong vòng 60 giây qua.' USING ERRCODE = 'P0001';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_prevent_duplicate_attendance_60s ON public.attendance_logs;
CREATE TRIGGER trg_prevent_duplicate_attendance_60s
  BEFORE INSERT ON public.attendance_logs
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_duplicate_attendance_60s();

NOTIFY pgrst, 'reload schema';
