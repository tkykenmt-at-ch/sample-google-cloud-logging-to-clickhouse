-- Three copies of the L1 table that differ only in the partition key: by day, by week and by month.
-- {{L1}} is a table with the L1 columns and indexes: gcl.gcl_logs_v1, or a copy of it.
-- Retention is 400 days on all three, as in the guide's default.
CREATE DATABASE IF NOT EXISTS tune;
CREATE TABLE IF NOT EXISTS tune.part_day AS {{L1}} ENGINE = MergeTree PARTITION BY toDate(Timestamp) ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp) TTL toDateTime(Timestamp) + INTERVAL 400 DAY SETTINGS ttl_only_drop_parts = 1, map_serialization_version = 'with_buckets', map_serialization_version_for_zero_level_parts = 'basic';
CREATE TABLE IF NOT EXISTS tune.part_week AS {{L1}} ENGINE = MergeTree PARTITION BY toMonday(Timestamp) ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp) TTL toDateTime(Timestamp) + INTERVAL 400 DAY SETTINGS ttl_only_drop_parts = 1, map_serialization_version = 'with_buckets', map_serialization_version_for_zero_level_parts = 'basic';
CREATE TABLE IF NOT EXISTS tune.part_month AS {{L1}} ENGINE = MergeTree PARTITION BY toYYYYMM(Timestamp) ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp) TTL toDateTime(Timestamp) + INTERVAL 400 DAY SETTINGS ttl_only_drop_parts = 1, map_serialization_version = 'with_buckets', map_serialization_version_for_zero_level_parts = 'basic';
