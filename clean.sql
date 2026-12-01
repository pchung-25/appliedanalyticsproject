-- clean.sql
-- Builds cleaned tables from raw_injuries, raw_rosters and raw_players.
-- Run by build_database.R. Every step keeps the raw tables untouched.

-- 1. Position lookup: roster position codes changed over time
--    (2012 uses ILB/OLB/FS/SS, 2016+ uses LB/DB/OL/DL), so map all to 8 groups.
DROP TABLE IF EXISTS position_map;
CREATE TABLE position_map (position TEXT PRIMARY KEY, pos_group TEXT);
INSERT INTO position_map VALUES
  ('QB','QB'),
  ('RB','RB'),('FB','RB'),
  ('WR','WR'),
  ('TE','TE'),
  ('T','OL'),('G','OL'),('C','OL'),('OL','OL'),('OT','OL'),('OG','OL'),
  ('DE','DL'),('DT','DL'),('NT','DL'),('DL','DL'),
  ('LB','LB'),('ILB','LB'),('OLB','LB'),('MLB','LB'),
  ('CB','DB'),('FS','DB'),('SS','DB'),('S','DB'),('SAF','DB'),('DB','DB'),
  ('K','ST'),('P','ST'),('LS','ST');

-- 2. Injury label cleanup: about 200 free-text labels mapped to body regions.
--    Non-injury entries (illness, personal, rest, COVID, suspension) are flagged
--    so they never count as an injury. Multi-injury labels take the first
--    region matched in the order below.
DROP TABLE IF EXISTS injury_clean;
CREATE TABLE injury_clean AS
SELECT season, week, team, gsis_id, full_name, report_status,
       report_primary_injury AS raw_label,
       CASE
         WHEN lbl = '' THEN NULL
         WHEN lbl LIKE '%not injury%' OR lbl LIKE '%illness%' OR lbl LIKE '%personal%'
           OR lbl LIKE '%covid%' OR lbl LIKE '%rest%' OR lbl LIKE '%suspension%'
           OR lbl LIKE '%reserve%' OR lbl LIKE '%flu%' OR lbl LIKE '%inactive%'
           OR lbl LIKE '%coach%' THEN 'Non-injury'
         WHEN lbl LIKE '%concussion%' OR lbl LIKE '%head%' THEN 'Head/Concussion'
         WHEN lbl LIKE '%knee%' OR lbl LIKE '%acl%' OR lbl LIKE '%mcl%' OR lbl LIKE '%patella%' THEN 'Knee'
         WHEN lbl LIKE '%ankle%' THEN 'Ankle'
         WHEN lbl LIKE '%hamstring%' THEN 'Hamstring'
         WHEN lbl LIKE '%achilles%' OR lbl LIKE '%calf%' OR lbl LIKE '%shin%' OR lbl LIKE '%fibula%'
           OR lbl LIKE '%tibia%' OR lbl LIKE '%leg%' THEN 'Lower leg/Achilles'
         WHEN lbl LIKE '%foot%' OR lbl LIKE '%toe%' OR lbl LIKE '%heel%' THEN 'Foot/Toe'
         WHEN lbl LIKE '%groin%' OR lbl LIKE '%hip%' OR lbl LIKE '%abdom%' OR lbl LIKE '%oblique%'
           OR lbl LIKE '%core%' OR lbl LIKE '%pelvi%' OR lbl LIKE '%glute%' OR lbl LIKE '%hernia%' THEN 'Hip/Groin/Core'
         WHEN lbl LIKE '%quad%' OR lbl LIKE '%thigh%' THEN 'Thigh/Quad'
         WHEN lbl LIKE '%shoulder%' OR lbl LIKE '%pec%' OR lbl LIKE '%clavicle%' OR lbl LIKE '%collarbone%' THEN 'Shoulder/Chest'
         WHEN lbl LIKE '%chest%' OR lbl LIKE '%rib%' THEN 'Shoulder/Chest'
         WHEN lbl LIKE '%back%' OR lbl LIKE '%neck%' OR lbl LIKE '%spine%' OR lbl LIKE '%stinger%' THEN 'Back/Neck'
         WHEN lbl LIKE '%hand%' OR lbl LIKE '%finger%' OR lbl LIKE '%thumb%' OR lbl LIKE '%wrist%'
           OR lbl LIKE '%elbow%' OR lbl LIKE '%arm%' OR lbl LIKE '%bicep%' OR lbl LIKE '%tricep%' THEN 'Arm/Hand'
         ELSE 'Other'
       END AS body_region
FROM (
  SELECT *, LOWER(TRIM(COALESCE(NULLIF(TRIM(report_primary_injury), ''),
                                NULLIF(TRIM(practice_primary_injury), ''), ''))) AS lbl
  FROM raw_injuries
  WHERE game_type = 'REG'
);

-- 3. Clean weekly rosters: regular season only, position groups, bad weights
--    (0 lb) set to missing, missing birth dates / heights / weights filled from
--    the players crosswalk, age computed at Sept 1 of each season.
DROP TABLE IF EXISTS roster_clean;
CREATE TABLE roster_clean AS
SELECT r.season, r.week, r.team, r.gsis_id, r.full_name, r.status,
       pm.pos_group,
       COALESCE(NULLIF(r.height, 0), NULLIF(p.height, 0)) AS height_in,
       COALESCE(CASE WHEN r.weight >= 150 THEN r.weight END,
                CASE WHEN p.weight >= 150 THEN p.weight END) AS weight_lb,
       r.years_exp,
       (julianday(r.season || '-09-01') -
        julianday(COALESCE(NULLIF(r.birth_date, ''), NULLIF(p.birth_date, '')))) / 365.25 AS age
FROM raw_rosters r
LEFT JOIN position_map pm ON r.position = pm.position
LEFT JOIN raw_players p   ON r.gsis_id = p.gsis_id
WHERE r.game_type = 'REG' AND r.gsis_id IS NOT NULL AND r.gsis_id <> '';

-- 4. One row per player per season. Attributes come from the player's first
--    active week. active_weeks counts weeks on the game-day roster (ACT/INA).
DROP TABLE IF EXISTS player_season;
CREATE TABLE player_season AS
WITH active AS (
  SELECT *, ROW_NUMBER() OVER (PARTITION BY gsis_id, season ORDER BY week) AS rn
  FROM roster_clean
  WHERE status IN ('ACT', 'INA')
)
SELECT a.gsis_id, a.season, a.full_name, a.team, a.pos_group,
       a.height_in, a.weight_lb, a.years_exp, a.age,
       a.week AS first_active_week,
       (SELECT COUNT(DISTINCT week) FROM active b
         WHERE b.gsis_id = a.gsis_id AND b.season = a.season) AS active_weeks
FROM active a
WHERE a.rn = 1;

-- 5. Injured reserve placements. A placement is a reserve (RES) week that
--    comes after the player was active that season AND within 3 weeks of
--    appearing on the injury report with a real injury. Requiring the injury
--    report link filters out non-injury reserve lists (COVID, suspension),
--    which older rosters do not label.
DROP TABLE IF EXISTS ir_placement;
CREATE TABLE ir_placement AS
WITH res AS (
  SELECT r.gsis_id, r.season, r.week
  FROM roster_clean r
  JOIN player_season ps ON ps.gsis_id = r.gsis_id AND ps.season = r.season
  JOIN raw_rosters raw  ON raw.gsis_id = r.gsis_id AND raw.season = r.season
                       AND raw.week = r.week AND raw.game_type = 'REG'
  WHERE r.status = 'RES' AND r.week > ps.first_active_week
    AND COALESCE(raw.status_description_abbr, '') <> 'R59'   -- R59 = COVID-19 reserve list (2020-21 pattern)
),
linked AS (
  SELECT res.gsis_id, res.season, res.week AS ir_week, i.week AS report_week, i.body_region,
         ROW_NUMBER() OVER (PARTITION BY res.gsis_id, res.season
                            ORDER BY res.week, i.week DESC) AS rn
  FROM res
  JOIN injury_clean i
    ON i.gsis_id = res.gsis_id AND i.season = res.season
   AND i.week BETWEEN res.week - 3 AND res.week
   AND i.body_region IS NOT NULL AND i.body_region <> 'Non-injury'
)
SELECT gsis_id, season, ir_week, body_region
FROM linked WHERE rn = 1;

-- 6. Analysis table for the main question: what predicts an IR placement?
--    Seasons 2018-2024 only. Before 2017 the weekly rosters are close to a
--    season snapshot (a player's status almost never changes week to week),
--    so mid-season IR moves are invisible. 2017 is used only as the prior season.
--    prior_active_weeks = active weeks the season before (0 if not in the league),
--    used instead of current-season weeks, which IR itself would shrink.
DROP TABLE IF EXISTS ir_analysis;
CREATE TABLE ir_analysis AS
SELECT ps.gsis_id, ps.season, ps.full_name, ps.pos_group,
       ps.height_in, ps.weight_lb, ps.years_exp, ps.age,
       COALESCE(prev.active_weeks, 0) AS prior_active_weeks,
       CASE WHEN ir.gsis_id IS NOT NULL THEN 1 ELSE 0 END AS placed_ir,
       ir.body_region AS ir_body_region
FROM player_season ps
LEFT JOIN player_season prev ON prev.gsis_id = ps.gsis_id AND prev.season = ps.season - 1
LEFT JOIN ir_placement ir    ON ir.gsis_id = ps.gsis_id AND ir.season = ps.season
WHERE ps.season BETWEEN 2018 AND 2024
  AND ps.pos_group IS NOT NULL AND ps.pos_group <> 'ST';

-- 7. Career table for the closing question: is the player still active two
--    seasons later? Seasons 2018-2022 so every row has two years of follow-up.
DROP TABLE IF EXISTS career_outcome;
CREATE TABLE career_outcome AS
SELECT a.*,
       CASE WHEN f.gsis_id IS NOT NULL THEN 1 ELSE 0 END AS active_2yrs_later
FROM ir_analysis a
LEFT JOIN player_season f ON f.gsis_id = a.gsis_id AND f.season = a.season + 2
WHERE a.season BETWEEN 2018 AND 2022;
