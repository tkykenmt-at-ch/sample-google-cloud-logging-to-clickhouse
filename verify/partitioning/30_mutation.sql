-- Builds indexes for the newest partition of each table, as in "Apply to old rows one partition at a time" of the
-- advanced tuning page: a day (2026-10-31), a week (from 2026-10-26, 6 days of rows) and a month (2026-10).
--   1. a new bloom filter on InsertId (reads one column)
--   2. the existing text index on lower(Body), rebuilt (the heaviest index of L1)
-- ALTER returns at once and the mutation runs in the background. Wait until system.mutations shows is_done = 1,
-- then read the MutatePart rows of system.part_log (20_state.sql, query 3).
ALTER TABLE tune.part_day ADD INDEX IF NOT EXISTS idx_insert_id InsertId TYPE bloom_filter(0.01) GRANULARITY 1;
ALTER TABLE tune.part_week ADD INDEX IF NOT EXISTS idx_insert_id InsertId TYPE bloom_filter(0.01) GRANULARITY 1;
ALTER TABLE tune.part_month ADD INDEX IF NOT EXISTS idx_insert_id InsertId TYPE bloom_filter(0.01) GRANULARITY 1;
ALTER TABLE tune.part_day MATERIALIZE INDEX idx_insert_id IN PARTITION '2026-10-31';
ALTER TABLE tune.part_week MATERIALIZE INDEX idx_insert_id IN PARTITION '2026-10-26';
ALTER TABLE tune.part_month MATERIALIZE INDEX idx_insert_id IN PARTITION '202610';
ALTER TABLE tune.part_day MATERIALIZE INDEX idx_lower_body IN PARTITION '2026-10-31';
ALTER TABLE tune.part_week MATERIALIZE INDEX idx_lower_body IN PARTITION '2026-10-26';
ALTER TABLE tune.part_month MATERIALIZE INDEX idx_lower_body IN PARTITION '202610';
