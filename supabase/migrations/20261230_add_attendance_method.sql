-- Add attendance method column ('qr' or 'nfc') to attendance_logs
-- Backward-compatible: existing rows default to 'qr'
ALTER TABLE public.attendance_logs
ADD COLUMN IF NOT EXISTS method TEXT DEFAULT 'qr';
