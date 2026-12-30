-- Migration: Batch 1 critical fixes
-- 1. Include role = 'virtual_manager' in manager RLS & RPCs
-- 2. Merge deletedStaffItemIds tombstones and staffDayEntries items on server in save_manager_today_daily
-- Date: 2026-12-30

DROP POLICY IF EXISTS "user_settings_manager_select" ON public.user_settings;
CREATE POLICY "user_settings_manager_select" ON public.user_settings
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.staff_access sa
      WHERE sa.salon_owner_id = user_settings.user_id
        AND COALESCE(NULLIF(TRIM(sa.salon_id), ''), 'default') = COALESCE(NULLIF(TRIM(user_settings.salon_id), ''), 'default')
        AND (
          COALESCE(sa.is_manager, FALSE) = TRUE
          OR LOWER(COALESCE(sa.role, '')) IN ('manager', 'virtual_manager')
        )
        AND (
          LOWER(COALESCE(sa.email, '')) = LOWER(COALESCE(auth.jwt() ->> 'email', ''))
          OR LOWER(COALESCE(sa.staff_email, '')) = LOWER(COALESCE(auth.jwt() ->> 'email', ''))
        )
    )
  );

CREATE OR REPLACE FUNCTION public.get_manager_salon_snapshot(
  p_today DATE DEFAULT CURRENT_DATE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email TEXT := LOWER(TRIM(COALESCE(auth.jwt() ->> 'email', '')));
  v_owner_id UUID;
  v_salon_id TEXT;
  v_is_mgr BOOLEAN := FALSE;
  v_settings JSONB := NULL;
  v_today_data JSONB := NULL;
  v_month_start DATE := date_trunc('month', COALESCE(p_today, CURRENT_DATE))::date;
  v_month_end DATE := (date_trunc('month', COALESCE(p_today, CURRENT_DATE)) + INTERVAL '1 month - 1 day')::date;
  v_month_entries JSONB := '[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_email = '' THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  SELECT
    sa.salon_owner_id,
    COALESCE(NULLIF(TRIM(sa.salon_id), ''), 'default'),
    (
      COALESCE(sa.is_manager, FALSE) = TRUE
      OR LOWER(COALESCE(sa.role, '')) IN ('manager', 'virtual_manager')
    )
  INTO v_owner_id, v_salon_id, v_is_mgr
  FROM public.staff_access sa
  WHERE LOWER(TRIM(COALESCE(sa.email, ''))) = v_email
     OR LOWER(TRIM(COALESCE(sa.staff_email, ''))) = v_email
  LIMIT 1;

  IF v_owner_id IS NULL OR NOT v_is_mgr THEN
    RETURN jsonb_build_object('ok', FALSE, 'error', 'Không có quyền Quản lý.');
  END IF;

  SELECT us.data
  INTO v_settings
  FROM public.user_settings us
  WHERE us.user_id = v_owner_id
    AND COALESCE(NULLIF(TRIM(us.salon_id), ''), 'default') = v_salon_id
  ORDER BY us.updated_at DESC NULLS LAST
  LIMIT 1;

  SELECT dr.data
  INTO v_today_data
  FROM public.daily_records dr
  WHERE dr.user_id = v_owner_id
    AND COALESCE(NULLIF(TRIM(dr.salon_id), ''), 'default') = v_salon_id
    AND dr.work_date = COALESCE(p_today, CURRENT_DATE)
  LIMIT 1;

  SELECT COALESCE(
    jsonb_agg(entry_item),
    '[]'::jsonb
  )
  INTO v_month_entries
  FROM public.daily_records dr,
       LATERAL jsonb_array_elements(
         COALESCE(dr.data -> 'dailyEntries', '[]'::jsonb)
       ) AS entry_item
  WHERE dr.user_id = v_owner_id
    AND COALESCE(NULLIF(TRIM(dr.salon_id), ''), 'default') = v_salon_id
    AND dr.work_date BETWEEN v_month_start AND v_month_end;

  RETURN jsonb_build_object(
    'ok', TRUE,
    'salon_id', v_salon_id,
    'settings', v_settings,
    'today_data', v_today_data,
    'month_entries', v_month_entries
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_manager_salon_snapshot(DATE) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_manager_salon_snapshot(DATE) TO authenticated;

CREATE OR REPLACE FUNCTION public.save_manager_today_daily(
  p_work_date DATE,
  p_payload JSONB,
  p_affected_employee_ids JSONB DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email TEXT := LOWER(TRIM(COALESCE(auth.jwt() ->> 'email', '')));
  v_owner_id UUID;
  v_salon_id TEXT;
  v_is_mgr BOOLEAN := FALSE;
  v_existing JSONB := '{}'::jsonb;
  v_next JSONB;
  v_affected_ids TEXT[];
  v_arr_key TEXT;
  v_arr_keys TEXT[] := ARRAY['dailyEntries', 'bonuses', 'penalties', 'advances', 'zus', 'ratings'];
  v_merged_arr JSONB;
  v_merged_deleted JSONB := '{}'::jsonb;
  v_merged_staff_entries JSONB := '[]'::jsonb;
  v_closed_periods JSONB := '[]'::jsonb;
  v_work_date_str TEXT;
  v_has_locked_period BOOLEAN := FALSE;
BEGIN
  IF auth.uid() IS NULL OR v_email = '' THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  SELECT
    sa.salon_owner_id,
    COALESCE(NULLIF(TRIM(sa.salon_id), ''), 'default'),
    (
      COALESCE(sa.is_manager, FALSE) = TRUE
      OR LOWER(COALESCE(sa.role, '')) IN ('manager', 'virtual_manager')
    )
  INTO v_owner_id, v_salon_id, v_is_mgr
  FROM public.staff_access sa
  WHERE LOWER(TRIM(COALESCE(sa.email, ''))) = v_email
     OR LOWER(TRIM(COALESCE(sa.staff_email, ''))) = v_email
  LIMIT 1;

  IF v_owner_id IS NULL OR NOT v_is_mgr THEN
    RETURN jsonb_build_object('ok', FALSE, 'error', 'Không có quyền Quản lý.');
  END IF;

  IF p_work_date IS NULL OR p_work_date NOT IN (CURRENT_DATE, (NOW() AT TIME ZONE 'Europe/Warsaw')::date) THEN
    RETURN jsonb_build_object('ok', FALSE, 'error', 'Quản lý chỉ được chỉnh sửa dữ liệu trong ngày hiện tại.');
  END IF;

  v_work_date_str := to_char(p_work_date, 'YYYY-MM-DD');

  IF p_affected_employee_ids IS NOT NULL AND jsonb_typeof(p_affected_employee_ids) = 'array' AND jsonb_array_length(p_affected_employee_ids) > 0 THEN
    SELECT ARRAY_AGG(DISTINCT val)
    INTO v_affected_ids
    FROM jsonb_array_elements_text(p_affected_employee_ids) AS val
    WHERE NULLIF(TRIM(val), '') IS NOT NULL;
  END IF;

  SELECT COALESCE(us.data -> 'closedPeriods', '[]'::jsonb)
  INTO v_closed_periods
  FROM public.user_settings us
  WHERE us.user_id = v_owner_id
    AND COALESCE(NULLIF(TRIM(us.salon_id), ''), 'default') = v_salon_id
  ORDER BY us.updated_at DESC NULLS LAST
  LIMIT 1;

  IF v_affected_ids IS NOT NULL AND array_length(v_affected_ids, 1) > 0 AND jsonb_typeof(v_closed_periods) = 'array' THEN
    SELECT EXISTS (
      SELECT 1
      FROM jsonb_array_elements(v_closed_periods) AS cp
      WHERE COALESCE(cp ->> 'employeeId', '') = ANY(v_affected_ids)
        AND COALESCE(cp ->> 'status', '') IN ('locked', 'paid')
        AND v_work_date_str >= COALESCE(cp ->> 'startDate', '')
        AND v_work_date_str <= COALESCE(cp ->> 'endDate', '')
    )
    INTO v_has_locked_period;

    IF v_has_locked_period THEN
      RETURN jsonb_build_object('ok', FALSE, 'error', 'Ngày này nằm trong kỳ lương đã chốt của nhân viên, không thể lưu hoặc ghi đè.');
    END IF;
  END IF;

  SELECT COALESCE(dr.data, '{}'::jsonb)
  INTO v_existing
  FROM public.daily_records dr
  WHERE dr.user_id = v_owner_id
    AND COALESCE(NULLIF(TRIM(dr.salon_id), ''), 'default') = v_salon_id
    AND dr.work_date = p_work_date
  LIMIT 1;

  v_existing := COALESCE(v_existing, '{}'::jsonb);

  v_merged_deleted :=
    (CASE WHEN jsonb_typeof(v_existing -> 'deletedStaffItemIds') = 'object' THEN v_existing -> 'deletedStaffItemIds' ELSE '{}'::jsonb END)
    ||
    (CASE WHEN jsonb_typeof(p_payload -> 'deletedStaffItemIds') = 'object' THEN p_payload -> 'deletedStaffItemIds' ELSE '{}'::jsonb END);

  v_next := v_existing || jsonb_build_object(
    'dailyEntries', COALESCE(p_payload -> 'dailyEntries', v_existing -> 'dailyEntries', '[]'::jsonb),
    'staffDayEntries', COALESCE(p_payload -> 'staffDayEntries', v_existing -> 'staffDayEntries', '[]'::jsonb),
    'bonuses', COALESCE(p_payload -> 'bonuses', v_existing -> 'bonuses', '[]'::jsonb),
    'penalties', COALESCE(p_payload -> 'penalties', v_existing -> 'penalties', '[]'::jsonb),
    'advances', COALESCE(p_payload -> 'advances', v_existing -> 'advances', '[]'::jsonb),
    'zus', COALESCE(p_payload -> 'zus', v_existing -> 'zus', '[]'::jsonb),
    'ratings', COALESCE(p_payload -> 'ratings', v_existing -> 'ratings', '[]'::jsonb),
    'isSalonClosed', COALESCE(p_payload -> 'isSalonClosed', v_existing -> 'isSalonClosed', 'false'::jsonb),
    'salonClosedOverrides', COALESCE(p_payload -> 'salonClosedOverrides', v_existing -> 'salonClosedOverrides', 'null'::jsonb),
    'salonDailyFinance', COALESCE(p_payload -> 'salonDailyFinance', v_existing -> 'salonDailyFinance', 'null'::jsonb),
    'salonDailyExpenses', COALESCE(p_payload -> 'salonDailyExpenses', v_existing -> 'salonDailyExpenses', 'null'::jsonb),
    'salonDayNote', COALESCE(p_payload -> 'salonDayNote', v_existing -> 'salonDayNote', 'null'::jsonb)
  );

  IF v_merged_deleted <> '{}'::jsonb THEN
    v_next := jsonb_set(v_next, ARRAY['deletedStaffItemIds'], v_merged_deleted, TRUE);
  END IF;

  IF v_affected_ids IS NOT NULL AND array_length(v_affected_ids, 1) > 0 THEN
    FOREACH v_arr_key IN ARRAY v_arr_keys LOOP
      SELECT COALESCE(jsonb_agg(item), '[]'::jsonb)
      INTO v_merged_arr
      FROM (
        SELECT elem AS item
        FROM jsonb_array_elements(COALESCE(v_existing -> v_arr_key, '[]'::jsonb)) AS elem
        WHERE COALESCE(elem ->> 'employeeId', '') <> ALL(v_affected_ids)
        UNION ALL
        SELECT elem AS item
        FROM jsonb_array_elements(COALESCE(p_payload -> v_arr_key, '[]'::jsonb)) AS elem
        WHERE COALESCE(elem ->> 'employeeId', '') = ANY(v_affected_ids)
      ) AS combined;
      v_next := jsonb_set(v_next, ARRAY[v_arr_key], COALESCE(v_merged_arr, '[]'::jsonb), TRUE);
    END LOOP;

    -- Merge staffDayEntries by employeeId, and merge each affected employee's items by item.id + updatedAt
    WITH affected_emps AS (
      SELECT DISTINCT COALESCE(rec ->> 'employeeId', '') AS emp_id
      FROM (
        SELECT jsonb_array_elements(COALESCE(v_existing -> 'staffDayEntries', '[]'::jsonb)) AS rec
        UNION ALL
        SELECT jsonb_array_elements(COALESCE(p_payload -> 'staffDayEntries', '[]'::jsonb)) AS rec
      ) all_recs
      WHERE COALESCE(rec ->> 'employeeId', '') = ANY(v_affected_ids)
    ),
    merged_affected AS (
      SELECT
        COALESCE(inc.rec, ex.rec) || jsonb_build_object(
          'items',
          COALESCE((
            SELECT jsonb_agg(dedup.item)
            FROM (
              SELECT DISTINCT ON (COALESCE(it ->> 'id', md5(it::text)))
                it AS item
              FROM (
                SELECT it, 2 AS prio, COALESCE(it ->> 'updatedAt', '') AS ts
                FROM jsonb_array_elements(COALESCE(inc.rec -> 'items', '[]'::jsonb)) AS it
                UNION ALL
                SELECT it, 1 AS prio, COALESCE(it ->> 'updatedAt', '') AS ts
                FROM jsonb_array_elements(COALESCE(ex.rec -> 'items', '[]'::jsonb)) AS it
              ) combined_items
              WHERE NOT (v_merged_deleted ? COALESCE(it ->> 'id', ''))
              ORDER BY COALESCE(it ->> 'id', md5(it::text)), ts DESC, prio DESC
            ) dedup
          ), '[]'::jsonb)
        ) AS rec
      FROM affected_emps ae
      LEFT JOIN LATERAL (
        SELECT elem AS rec
        FROM jsonb_array_elements(COALESCE(v_existing -> 'staffDayEntries', '[]'::jsonb)) AS elem
        WHERE COALESCE(elem ->> 'employeeId', '') = ae.emp_id
        LIMIT 1
      ) ex ON TRUE
      LEFT JOIN LATERAL (
        SELECT elem AS rec
        FROM jsonb_array_elements(COALESCE(p_payload -> 'staffDayEntries', '[]'::jsonb)) AS elem
        WHERE COALESCE(elem ->> 'employeeId', '') = ae.emp_id
        LIMIT 1
      ) inc ON TRUE
    ),
    all_staff AS (
      SELECT elem AS rec
      FROM jsonb_array_elements(COALESCE(v_existing -> 'staffDayEntries', '[]'::jsonb)) AS elem
      WHERE COALESCE(elem ->> 'employeeId', '') <> ALL(v_affected_ids)
      UNION ALL
      SELECT rec FROM merged_affected
    )
    SELECT COALESCE(jsonb_agg(rec), '[]'::jsonb)
    INTO v_merged_staff_entries
    FROM all_staff;

    v_next := jsonb_set(v_next, ARRAY['staffDayEntries'], COALESCE(v_merged_staff_entries, '[]'::jsonb), TRUE);
  END IF;

  -- Always filter staffDayEntries items against deletedStaffItemIds tombstones
  IF v_merged_deleted <> '{}'::jsonb AND jsonb_typeof(v_next -> 'staffDayEntries') = 'array' THEN
    SELECT COALESCE(
      jsonb_agg(
        rec || jsonb_build_object(
          'items',
          COALESCE((
            SELECT jsonb_agg(it)
            FROM jsonb_array_elements(COALESCE(rec -> 'items', '[]'::jsonb)) AS it
            WHERE NOT (v_merged_deleted ? COALESCE(it ->> 'id', ''))
          ), '[]'::jsonb)
        )
      ),
      '[]'::jsonb
    )
    INTO v_merged_staff_entries
    FROM jsonb_array_elements(v_next -> 'staffDayEntries') AS rec;

    v_next := jsonb_set(v_next, ARRAY['staffDayEntries'], COALESCE(v_merged_staff_entries, '[]'::jsonb), TRUE);
  END IF;

  INSERT INTO public.daily_records (user_id, salon_id, work_date, data, updated_at)
  VALUES (v_owner_id, v_salon_id, p_work_date, v_next, NOW())
  ON CONFLICT (user_id, salon_id, work_date)
  DO UPDATE SET
    data = EXCLUDED.data,
    updated_at = NOW();

  RETURN jsonb_build_object('ok', TRUE, 'work_date', p_work_date, 'data', v_next);
END;
$$;

REVOKE ALL ON FUNCTION public.save_manager_today_daily(DATE, JSONB, JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.save_manager_today_daily(DATE, JSONB, JSONB) TO authenticated;

CREATE OR REPLACE FUNCTION public.save_manager_tip_payments(
  p_emp_tip_payments JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email TEXT := LOWER(TRIM(COALESCE(auth.jwt() ->> 'email', '')));
  v_owner_id UUID;
  v_salon_id TEXT;
  v_is_mgr BOOLEAN := FALSE;
  v_existing JSONB := '{}'::jsonb;
  v_next JSONB;
BEGIN
  IF auth.uid() IS NULL OR v_email = '' THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  SELECT
    sa.salon_owner_id,
    COALESCE(NULLIF(TRIM(sa.salon_id), ''), 'default'),
    (
      COALESCE(sa.is_manager, FALSE) = TRUE
      OR LOWER(COALESCE(sa.role, '')) IN ('manager', 'virtual_manager')
    )
  INTO v_owner_id, v_salon_id, v_is_mgr
  FROM public.staff_access sa
  WHERE LOWER(TRIM(COALESCE(sa.email, ''))) = v_email
     OR LOWER(TRIM(COALESCE(sa.staff_email, ''))) = v_email
  LIMIT 1;

  IF v_owner_id IS NULL OR NOT v_is_mgr THEN
    RETURN jsonb_build_object('ok', FALSE, 'error', 'Không có quyền Quản lý.');
  END IF;

  SELECT COALESCE(us.data, '{}'::jsonb)
  INTO v_existing
  FROM public.user_settings us
  WHERE us.user_id = v_owner_id
    AND COALESCE(NULLIF(TRIM(us.salon_id), ''), 'default') = v_salon_id
  ORDER BY us.updated_at DESC NULLS LAST
  LIMIT 1;

  v_existing := COALESCE(v_existing, '{}'::jsonb);
  v_next := v_existing || jsonb_build_object('empTipPayments', COALESCE(p_emp_tip_payments, '{}'::jsonb));

  UPDATE public.user_settings
  SET data = v_next, updated_at = NOW()
  WHERE user_id = v_owner_id
    AND COALESCE(NULLIF(TRIM(salon_id), ''), 'default') = v_salon_id;

  RETURN jsonb_build_object('ok', TRUE);
END;
$$;

REVOKE ALL ON FUNCTION public.save_manager_tip_payments(JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.save_manager_tip_payments(JSONB) TO authenticated;

CREATE OR REPLACE FUNCTION public.undo_manager_staff_close_day(
  p_employee_id TEXT,
  p_work_date DATE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email TEXT := LOWER(TRIM(COALESCE(auth.jwt() ->> 'email', '')));
  v_owner_id UUID;
  v_salon_id TEXT;
  v_is_mgr BOOLEAN := FALSE;
  v_today_warsaw DATE := (NOW() AT TIME ZONE 'Europe/Warsaw')::date;
  v_emp_id TEXT := TRIM(COALESCE(p_employee_id, ''));
  v_work_date_str TEXT;
  v_closed_periods JSONB := '[]'::jsonb;
  v_has_locked_period BOOLEAN := FALSE;
  v_existing JSONB := '{}'::jsonb;
  v_staff_arr JSONB := '[]'::jsonb;
  v_next_staff_arr JSONB := '[]'::jsonb;
  v_found BOOLEAN := FALSE;
  v_next JSONB;
BEGIN
  IF auth.uid() IS NULL OR v_email = '' THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  SELECT
    sa.salon_owner_id,
    COALESCE(NULLIF(TRIM(sa.salon_id), ''), 'default'),
    (
      COALESCE(sa.is_manager, FALSE) = TRUE
      OR LOWER(COALESCE(sa.role, '')) IN ('manager', 'virtual_manager')
    )
  INTO v_owner_id, v_salon_id, v_is_mgr
  FROM public.staff_access sa
  WHERE LOWER(TRIM(COALESCE(sa.email, ''))) = v_email
     OR LOWER(TRIM(COALESCE(sa.staff_email, ''))) = v_email
  LIMIT 1;

  IF v_owner_id IS NULL OR NOT v_is_mgr THEN
    RETURN jsonb_build_object('ok', FALSE, 'error', 'Không có quyền Quản lý.');
  END IF;

  IF v_emp_id = '' OR p_work_date IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'error', 'Thiếu thông tin nhân viên hoặc ngày cần hoàn tác.');
  END IF;

  IF NOT (
    (p_work_date BETWEEN (v_today_warsaw - INTERVAL '6 days')::date AND v_today_warsaw)
    OR (p_work_date BETWEEN (CURRENT_DATE - INTERVAL '6 days')::date AND CURRENT_DATE)
  ) THEN
    RETURN jsonb_build_object('ok', FALSE, 'error', 'Quản lý chỉ được hoàn tác chốt sổ trong phạm vi 7 ngày gần nhất.');
  END IF;

  v_work_date_str := to_char(p_work_date, 'YYYY-MM-DD');

  SELECT COALESCE(us.data -> 'closedPeriods', '[]'::jsonb)
  INTO v_closed_periods
  FROM public.user_settings us
  WHERE us.user_id = v_owner_id
    AND COALESCE(NULLIF(TRIM(us.salon_id), ''), 'default') = v_salon_id
  ORDER BY us.updated_at DESC NULLS LAST
  LIMIT 1;

  IF jsonb_typeof(v_closed_periods) = 'array' THEN
    SELECT EXISTS (
      SELECT 1
      FROM jsonb_array_elements(v_closed_periods) AS cp
      WHERE COALESCE(cp ->> 'employeeId', '') = v_emp_id
        AND COALESCE(cp ->> 'status', '') IN ('locked', 'paid')
        AND v_work_date_str >= COALESCE(cp ->> 'startDate', '')
        AND v_work_date_str <= COALESCE(cp ->> 'endDate', '')
    )
    INTO v_has_locked_period;

    IF v_has_locked_period THEN
      RETURN jsonb_build_object('ok', FALSE, 'error', 'Ngày này nằm trong kỳ lương đã chốt của nhân viên, không thể hoàn tác.');
    END IF;
  END IF;

  SELECT COALESCE(dr.data, '{}'::jsonb)
  INTO v_existing
  FROM public.daily_records dr
  WHERE dr.user_id = v_owner_id
    AND COALESCE(NULLIF(TRIM(dr.salon_id), ''), 'default') = v_salon_id
    AND dr.work_date = p_work_date
  LIMIT 1;

  v_staff_arr := COALESCE(v_existing -> 'staffDayEntries', '[]'::jsonb);
  IF jsonb_typeof(v_staff_arr) <> 'array' THEN
    v_staff_arr := '[]'::jsonb;
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM jsonb_array_elements(v_staff_arr) AS elem
    WHERE COALESCE(elem ->> 'employeeId', '') = v_emp_id
  )
  INTO v_found;

  IF NOT v_found THEN
    RETURN jsonb_build_object('ok', FALSE, 'error', 'Không tìm thấy bản ghi chốt sổ của nhân viên trong ngày này.');
  END IF;

  SELECT COALESCE(
    jsonb_agg(
      CASE
        WHEN COALESCE(elem ->> 'employeeId', '') = v_emp_id THEN
          elem || jsonb_build_object(
            'isClosed', FALSE,
            'closedAt', '',
            'unlockRequested', FALSE,
            'unlockRequestedAt', '',
            'reopenedFromClose', TRUE
          )
        ELSE elem
      END
    ),
    '[]'::jsonb
  )
  INTO v_next_staff_arr
  FROM jsonb_array_elements(v_staff_arr) AS elem;

  v_next := v_existing || jsonb_build_object('staffDayEntries', v_next_staff_arr);

  UPDATE public.daily_records
  SET data = v_next, updated_at = NOW()
  WHERE user_id = v_owner_id
    AND COALESCE(NULLIF(TRIM(salon_id), ''), 'default') = v_salon_id
    AND work_date = p_work_date;

  RETURN jsonb_build_object('ok', TRUE, 'work_date', p_work_date, 'data', v_next);
END;
$$;

REVOKE ALL ON FUNCTION public.undo_manager_staff_close_day(TEXT, DATE) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.undo_manager_staff_close_day(TEXT, DATE) TO authenticated;

NOTIFY pgrst, 'reload schema';
