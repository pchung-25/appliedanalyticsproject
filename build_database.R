# build_database.R
# Loads the raw nflverse CSVs into a SQLite database (nfl_injuries.db),
# then runs sql/clean.sql to build the cleaned tables used in analysis.Rmd.
#
# Data source: nflverse (https://github.com/nflverse/nflverse-data/releases)
#   injuries/injuries_YYYY.csv, weekly_rosters/roster_weekly_YYYY.csv, players/players.csv
# Set data_dir to the folder holding the downloaded CSVs.

library(DBI)
library(RSQLite)
library(data.table)

data_dir <- "data"
seasons  <- 2012:2024

con <- dbConnect(SQLite(), "nfl_injuries.db")

# ---- raw injuries --------------------------------------------------------
injury_cols <- c("season", "game_type", "team", "week", "gsis_id", "position",
                 "full_name", "report_primary_injury", "report_status",
                 "practice_primary_injury", "practice_status")
injuries <- NULL
for (s in seasons) {
  f <- file.path(data_dir, paste0("injuries_", s, ".csv"))
  injuries <- rbind(injuries, fread(f, select = injury_cols))
}
dbWriteTable(con, "raw_injuries", injuries, overwrite = TRUE)

# ---- raw weekly rosters --------------------------------------------------
roster_cols <- c("season", "game_type", "week", "team", "gsis_id", "full_name",
                 "position", "status", "status_description_abbr", "height",
                 "weight", "birth_date", "years_exp")
rosters <- NULL
for (s in seasons) {
  f <- file.path(data_dir, "rosters", paste0("roster_weekly_", s, ".csv"))
  r <- fread(f, select = roster_cols, colClasses = list(character = c("birth_date", "status_description_abbr")))
  rosters <- rbind(rosters, r)
}
dbWriteTable(con, "raw_rosters", rosters, overwrite = TRUE)

# ---- player crosswalk (fills missing birth dates / heights / weights) ----
players <- fread(file.path(data_dir, "players", "players.csv"),
                 select = c("gsis_id", "display_name", "birth_date", "height", "weight"),
                 colClasses = list(character = "birth_date"))
dbWriteTable(con, "raw_players", players, overwrite = TRUE)

# ---- run the cleaning SQL --------------------------------------------------
sql <- paste(readLines("sql/clean.sql"), collapse = "\n")
statements <- strsplit(sql, ";\\s*\n")[[1]]
for (st in statements) {
  st <- trimws(gsub("--[^\n]*", "", st))
  if (nchar(st) > 0) dbExecute(con, st)
}

for (t in dbListTables(con)) {
  n <- dbGetQuery(con, paste("SELECT COUNT(*) AS n FROM", t))$n
  cat(sprintf("%-22s %8d rows\n", t, n))
}
dbDisconnect(con)
