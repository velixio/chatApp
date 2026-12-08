-- The admin errors page reads crash, error and fault lines by time.
create index device_logs_level_at_idx on device_logs (level, at) where level in ('crash', 'error', 'fault');
