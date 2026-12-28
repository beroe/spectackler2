#!/usr/bin/env Rscript
# Input: results/sg_band/*_GP_values_sg_band.csv, results/sg_band/native_GP_sg_band.csv, data/cubette_metadata.xlsx, data/raw/<experiment>/ (first + last spectrum, blank), scripts/gp_explorer_template.html -> Output: figures/gp_explorer.html

# ──────────────────────────────────────────────────────────────────────────
# INTERACTIVE GP EXPLORER (single HTML file)
#
# Builds one self-contained-data HTML page (Plotly.js loaded from CDN) with a
# drop-down to switch between:
#   - Species comparison : native GP vs native pressure / temperature, with
#                          hover metadata; click a point to open that experiment
#   - One page per experiment, mirroring gp_summary_figure.R:
#       metadata card, P/T landscape (hover = interpolated GP anywhere on the
#       surface), GP over time (hover highlights the P/T point on the
#       landscape), start/end emission spectra
#
# GP is NOT recalculated: values come from the CSVs written by gp_cubette.R.
# The landscape surface is re-fit here with the same MBA call as gp_cubette.R
# (mba.surf, extend = TRUE, default n/m/h), so hover values match the PDFs.
#
# Run from the project root (after gp_cubette.R):
#   Rscript scripts/build_gp_explorer.R
#
# Edited: 12/22/2026
# ──────────────────────────────────────────────────────────────────────────

# Load packages (messages suppressed to keep the console readable)
suppressPackageStartupMessages({
  library(tidyverse)
  library(lubridate)
  library(readxl)
  library(signal)     # sgolayfilt() for the spectrum panels
  library(MBA)        # landscape surface (same as gp_cubette.R)
  library(jsonlite)   # embeds the data in the HTML page
})

filter <- dplyr::filter
select <- dplyr::select

# ============================================================
# OPTIONS
# ============================================================
# Paths, which experiments to include, and display settings that should
# match the PDF figures (GP scale, spectrum y-axis, SG smoothing, bands).

GP_method     <- "sg_band"
results_dir   <- file.path("results", GP_method)
native_csv    <- file.path(results_dir, paste0("native_GP_", GP_method, ".csv"))
meta_file     <- "data/cubette_metadata.xlsx"
raw_data_root <- "data/raw"
excluded_dirs <- c("old", "tests")
template_file <- "scripts/gp_explorer_template.html"
output_file   <- "figures/gp_explorer.html"

# Landscape grid resolution (values are identical at any resolution; this
# only sets how finely the surface is sampled for display/hover)
grid_n <- 100

# Steps: consecutive spectra averaged per P/T step (as in the PDFs)
n_measurements_per_step <- 3

# GP colour / y-axis limits: "global" = from all included experiment CSVs
# (+5% padding, same rule as gp_summary_figure.R), or c(min, max)
gp_scale <- "global"

# Spectrum panels (match gp_summary_figure.R)
intensity_lims   <- c(0, 2000)
sg_poly_order    <- 3
sg_window        <- 101
blue_band        <- c(420, 460)
green_band       <- c(470, 510)
blue_peak_range  <- c(430, 450)
green_peak_range <- c(485, 505)
spec_wl_range    <- c(400, 600)

# Comparison-plot colour limits (match gp_species_compare.R)
temp_col_lim  <- c(0, 30)
press_col_lim <- c(0, 400)

# Confound-reducing subset cut-offs offered in the comparison view
# (as in tmd_analysis.R / gp_species_compare.R)
cold_temp_max     <- 7.5   # °C  — "cold only" option on the GP-vs-pressure plot
shallow_depth_max <- 200   # m   — "shallow only" option on the GP-vs-temperature plot

# ============================================================
# HELPERS
# ============================================================
# Date/depth formatting for the metadata card (same rules as
# gp_summary_figure.R), blank reading, and spectrum loading + smoothing.

# Parse a metadata date that may arrive as Date, Excel serial, or text
parse_meta_date <- function(x) {
  if (length(x) == 0 || is.null(x) || all(is.na(x))) return(as.Date(NA))
  if (inherits(x, c("Date", "POSIXt"))) return(as.Date(x))
  if (is.numeric(x)) return(as.Date(x, origin = "1899-12-30"))
  s <- trimws(as.character(x))
  if (grepl("^\\d{5}(\\.\\d+)?$", s)) return(as.Date(floor(as.numeric(s)), origin = "1899-12-30"))
  if (grepl("^\\d{4}[-/.]\\d{1,2}[-/.]\\d{1,2}", s)) return(as.Date(suppressWarnings(ymd(substr(s, 1, 10)))))
  out <- suppressWarnings(as.Date(mdy(s)))
  if (is.na(out)) out <- suppressWarnings(as.Date(dmy(s)))
  out
}
fmt_date <- function(x) { d <- parse_meta_date(x); if (is.na(d)) "unknown" else format(d, "%m/%d/%Y") }

# Collection depth/temp strings, e.g. "Cultured at surface" for MBA animals
format_depth_temp <- function(depth_fig, depth, temp) {
  if (is.na(depth_fig) || depth_fig == "")
    return(list(depth = paste0(depth, " m"), temp = paste0(temp, " °C")))
  if (depth_fig == "MBA")
    return(list(depth = "Cultured at surface", temp = paste0("Cultured at ", temp, " °C")))
  if (depth_fig == "surface")
    return(list(depth = paste0("~surface (", depth, " m)"), temp = paste0(temp, " °C")))
  list(depth = paste0(depth_fig, " m"), temp = paste0(temp, " °C"))
}

na_str <- function(x) if (length(x) == 0 || is.na(x)) "" else as.character(x)

read_blank <- function(dir) {
  f <- list.files(dir, pattern = "^blank_.*\\.tsv$", full.names = TRUE)
  if (length(f) == 0) return(NULL)
  read_tsv(f[1], show_col_types = FALSE)
}

# Blank-subtract and SG-smooth one spectrum; return the 400-600 nm window,
# the SG peak wavelengths, and the experiment temperature from the file name
spectrum_panel_data <- function(f, blank) {
  s <- read_tsv(f, show_col_types = FALSE) %>%
    transmute(wl = as.numeric(Wavelength), raw = as.numeric(Intensity)) %>%
    arrange(wl)
  if (!is.null(blank))
    s$raw <- s$raw - approx(blank$Wavelength, blank$Intensity, xout = s$wl, rule = 2)$y
  win  <- if (sg_window %% 2 == 0) sg_window + 1 else sg_window
  s$sg <- signal::sgolayfilt(s$raw, p = sg_poly_order, n = win)

  pk <- function(r) { i <- which(s$wl >= r[1] & s$wl <= r[2]); s$wl[i[which.max(s$sg[i])]] }
  w  <- s %>% filter(wl >= spec_wl_range[1], wl <= spec_wl_range[2])
  list(
    T   = as.numeric(str_match(basename(f), "_T([0-9.]+)\\.tsv$")[, 2]),
    wl  = round(w$wl, 2), raw = round(w$raw, 1), sg = round(w$sg, 1),
    bpk = pk(blue_peak_range), gpk = pk(green_peak_range)
  )
}

# Average consecutive spectra into steps (same rule as gp_summary_figure.R)
make_steps <- function(gp) {
  gp %>%
    arrange(file_index) %>%
    mutate(step = ceiling(row_number() / n_measurements_per_step)) %>%
    group_by(step) %>%
    summarise(n     = sum(is.finite(GP)),
              se    = sd(GP, na.rm = TRUE) / sqrt(n),
              gp    = mean(GP, na.rm = TRUE),
              Ts    = mean(as.numeric(Timestamp)),
              P     = mean(Press_psi) / 14.5038,
              T     = mean(Temp), .groups = "drop") %>%
    mutate(t = (Ts - min(Ts)) / 60) %>%
    transmute(t = round(t, 2), T = round(T, 2), P = round(P, 2),
              gp = round(gp, 5), se = round(se, 5), n)
}

# ============================================================
# LOAD INPUTS
# ============================================================
# Metadata, native-GP table, and the list of experiments that have both a
# raw folder (not old/ or tests/) and a per-sample GP CSV.

meta   <- read_excel(meta_file)
native <- read_csv(native_csv, show_col_types = FALSE)

exp_dirs <- list.dirs(raw_data_root, full.names = FALSE, recursive = FALSE)
exp_dirs <- exp_dirs[nzchar(exp_dirs) & !exp_dirs %in% excluded_dirs]
csv_path <- function(s) file.path(results_dir, paste0(s, "_GP_values_", GP_method, ".csv"))
samples  <- exp_dirs[file.exists(csv_path(exp_dirs))]
missing  <- setdiff(exp_dirs, samples)
if (length(missing)) warning("No GP CSV (run gp_cubette.R) for: ", paste(missing, collapse = ", "))

gp_by_sample <- set_names(samples) %>%
  map(~ read_csv(csv_path(.x), show_col_types = FALSE) %>% filter(is.finite(GP)))

gp_lims <- if (is.numeric(gp_scale)) gp_scale else {
  all_gp <- unlist(map(gp_by_sample, "GP"))
  r <- range(all_gp); r + c(-1, 1) * diff(r) * 0.05
}
message(length(samples), " experiments; GP scale [", paste(round(gp_lims, 3), collapse = ", "), "]")

# ============================================================
# PER-EXPERIMENT DATA
# ============================================================
# For each experiment: metadata card fields, native point, MBA landscape
# grid, step means for the over-time plot, and start/end spectra.

experiments <- map(samples, function(s) {
  message("  ", s)
  gp  <- gp_by_sample[[s]]
  mr  <- meta %>% filter(file_name == s)
  nr  <- native %>% filter(file_name == s)
  has_meta <- nrow(mr) == 1

  # Landscape surface (same MBA call as gp_cubette.R contour_plot)
  pts  <- gp %>% transmute(T_act = Temp, P_act = Press_psi / 14.5038, gp = GP) %>% as.data.frame()
  surf <- MBA::mba.surf(pts, no.X = grid_n, no.Y = grid_n, extend = TRUE)$xyz.est

  # Start / end spectra (first and last file, as in the summary figure)
  dir_s  <- file.path(raw_data_root, s)
  files  <- sort(list.files(dir_s, pattern = "^spectrum_.*\\.tsv$", full.names = TRUE))
  blank  <- read_blank(dir_s)
  gp_ord <- gp %>% arrange(file_index)
  sp_start <- c(spectrum_panel_data(files[1], blank), gp = gp_ord$GP[1])
  sp_end   <- c(spectrum_panel_data(files[length(files)], blank), gp = gp_ord$GP[nrow(gp_ord)])

  dt <- if (has_meta) format_depth_temp(mr$depth_fig, mr$depth, mr$temp) else list(depth = "", temp = "")

  list(
    id        = s,
    species   = if (has_meta) mr$species else s,
    italic    = has_meta && isTRUE(trimws(mr$text) == "italic"),
    sample_no = if (has_meta) mr$sample_no else "",
    group     = if (has_meta) mr$group else "unassigned",
    header    = if (has_meta) list(
      `Experiment date`     = fmt_date(mr$exp_date),
      `GP calculation`      = "Blank subtraction, SG weighted band avg",
      `Tissue type`         = na_str(mr$type),
      `C-Laurdan`           = na_str(mr$claurdan),
      `Collection depth`    = dt$depth,
      `Collection temp`     = dt$temp,
      `Collection date`     = fmt_date(mr$col_date),
      `Collection location` = na_str(mr$col_loc),
      `Notes`               = na_str(mr$notes)
    ) else list(),
    native = if (nrow(nr) == 1) list(
      T = nr$temp, P = nr$native_P_bar, eval_T = nr$eval_T_C, eval_P = nr$eval_P_bar,
      gp = nr$native_GP, gp_extrap = nr$native_GP_extrap,
      flag = na_str(nr$native_outside_range)
    ) else NULL,
    range  = list(Tmin = min(pts$T_act), Tmax = max(pts$T_act),
                  Pmin = min(pts$P_act), Pmax = max(pts$P_act)),
    n_spectra = nrow(gp),
    grid   = list(x = round(surf$x, 3), y = round(surf$y, 3), z = round(t(surf$z), 4)),
    steps  = make_steps(gp),
    spectra = list(start = sp_start, end = sp_end)
  )
})

# Drop-down order: group, then species, then experiment date
ord <- order(map_chr(experiments, "group"), map_chr(experiments, "species"), map_chr(experiments, "id"))
experiments <- experiments[ord]

# ============================================================
# SPECIES-COMPARISON DATA
# ============================================================
# One row per experiment with native P/T, both native GP values, and the
# metadata shown on hover. Labels come from the current metadata.

compare <- native %>%
  select(file_name, native_P = native_P_bar, native_T = temp,
         native_GP, native_GP_extrap, flag = native_outside_range) %>%
  inner_join(meta %>% select(file_name, species, sample_no, group, depth_fig, depth,
                             temp, col_loc, col_date), by = "file_name") %>%
  filter(file_name %in% samples) %>%
  rowwise() %>%
  mutate(depth_str = format_depth_temp(depth_fig, depth, temp)$depth,
         col_date  = fmt_date(col_date),
         flag      = na_str(flag)) %>%
  ungroup() %>%
  select(file_name, species, sample_no, group, col_loc, col_date, depth_str, depth,
         native_P, native_T, native_GP, native_GP_extrap, flag)

# ============================================================
# WRITE HTML
# ============================================================
# Serialise everything to JSON and drop it into the template.

payload <- list(
  generated      = format(Sys.time(), "%Y-%m-%d %H:%M"),
  gp_method      = GP_method,
  gp_lims        = gp_lims,
  intensity_lims = intensity_lims,
  bands          = list(blue = blue_band, green = green_band),
  temp_col_lim   = temp_col_lim,
  press_col_lim  = press_col_lim,
  cold_temp_max     = cold_temp_max,
  shallow_depth_max = shallow_depth_max,
  groups         = sort(unique(map_chr(experiments, "group"))),
  experiments    = experiments,
  compare        = unname(map(split(compare, seq_len(nrow(compare))), as.list))   # one object per row
)

json <- toJSON(payload, auto_unbox = TRUE, dataframe = "columns",
               na = "null", null = "null", digits = NA)
json <- gsub("</", "<\\\\/", json)   # never close the <script> tag early

template <- paste(readLines(template_file, warn = FALSE), collapse = "\n")
n_ph <- lengths(regmatches(template, gregexpr("__GP_DATA__", template, fixed = TRUE)))
if (n_ph != 1)
  stop("Template must contain the __GP_DATA__ placeholder exactly once (found ", n_ph, "): ", template_file)
# Split on the placeholder rather than sub(), so backslashes in the JSON are
# never interpreted as regex escapes
pos  <- regexpr("__GP_DATA__", template, fixed = TRUE)
html <- paste0(substr(template, 1, pos - 1), json,
               substr(template, pos + nchar("__GP_DATA__"), nchar(template)))

dir.create(dirname(output_file), showWarnings = FALSE, recursive = TRUE)
writeLines(html, output_file, useBytes = TRUE)
message("Saved: ", output_file, " (", round(file.size(output_file) / 1e6, 1), " MB)")
