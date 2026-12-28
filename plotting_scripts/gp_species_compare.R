#!/usr/bin/env Rscript
# Input: results/sg_band/native_GP_sg_band.csv + data/cubette_metadata.xlsx -> Output: figures/gp_compare/<prefix>_<subset>_vsPress[_cold]_<tag>.pdf, figures/gp_compare/<prefix>_<subset>_vsTemp[_shallow]_<tag>.pdf

# ──────────────────────────────────────────────────────────────────────────
# CROSS-SPECIES NATIVE GP COMPARISON
#
# Plots the GP interpolated at each experiment's native pressure/temperature
# (from gp_cubette.R, export_native_gp = TRUE) against:
#   1) native pressure    — points coloured by native temperature
#   2) native temperature — points coloured by native pressure
#
# Every plot from one run (combined + per-group) shares the same x and y
# limits so they can be compared directly.
#
# Optional confound-reducing subsets, as in tmd_analysis.R (deep = cold, so
# native pressure and temperature co-vary):
#   GP vs pressure    also plotted for cold species only    (temp  < 7.5 °C)
#   GP vs temperature also plotted for shallow species only (depth < 200 m)
#
# PGLS regressions are planned but not yet implemented —
# see the placeholder section near the end.
#
# Run from the project root:
#   Rscript scripts/gp_species_compare.R
#
# Edited: 12/23/2026
# ──────────────────────────────────────────────────────────────────────────

# Load packages (messages suppressed to keep the console readable)
suppressPackageStartupMessages({
  library(tidyverse)
  library(readxl)
  library(ggrepel)   # non-overlapping species labels
})

# Pin dplyr verbs that other packages commonly mask (e.g. stats::filter)
filter <- dplyr::filter
select <- dplyr::select

# ============================================================
# OPTIONS
# ============================================================

# Set GP calculation method (currently, sg_band is the only one I'm using),
# metadata file name, and output directory name.
GP_method  <- "sg_band"
native_csv <- file.path("results", GP_method, paste0("native_GP_", GP_method, ".csv"))
meta_file  <- "data/cubette_metadata.xlsx"
output_dir <- "figures/gp_compare"

# ── Which native GP value to plot ───────────────────────────
# "native_GP"        : surface value at the native point, clamped to the
#                      measured P/T grid when the native point lies outside it
# "native_GP_extrap" : MBA surface extrapolated to the true native point
gp_col <- "native_GP"

# ── One point per experiment or per species ─────────────────
# "experiment" : one point per experiment (replicate individuals shown separately)
# "species"    : species means of native P, T and GP; error bars = SE across
#                experiments (only for species with > 1 experiment).
point_level <- "experiment"

# ── Group / species filtering ───────────────────────────────
# NULL = no filter. Otherwise a character vector of values to keep.
# Groups in the metadata: "lobate", "beroid", "cydippid", "weirdo", "platyctene"
groups_include  <- NULL
# Species names exactly as in the metadata `species` column, e.g.
# c("Bolinopsis microptera", "Beroe cucumis")
species_include <- NULL

# TRUE: in addition to the combined plot, save one plot per group
plot_by_group <- TRUE

# ── Confound-reducing subsets (as in tmd_analysis.R) ────────
# Native depth and temperature co-vary (deep species are cold), so TRUE also
# saves, for the combined plot and each group plot:
#   GP vs pressure    restricted to cold species    (native temp  < cold_temp_max)
#     -> removes warm surface species, isolating the pressure effect
#   GP vs temperature restricted to shallow species (native depth < shallow_depth_max)
#     -> removes deep species that are uniformly cold, isolating the temperature effect
# With point_level = "species", the cut-offs apply to the species-mean temp/depth.
plot_subsets      <- TRUE
cold_temp_max     <- 7.5   # °C
shallow_depth_max <- 200   # m (metadata depth; MBA-cultured animals have depth 0)

# ── Points and labels ───────────────────────────────────────
label_points        <- TRUE   # label each point with its species name
label_size          <- 2.7    # label text size (mm)
mark_outside_range  <- FALSE   # open circle where the native point was outside the measured P/T grid

# ── Axis / colour limits ────────────────────────────────────
# NULL = computed once from all plotted data (after filtering, all groups), so
# the combined and per-group plots share identical axes. Set c(min, max) to fix.
GP_ylim    <- NULL            # e.g. c(-0.55, 0)
press_xlim <- NULL            # bar, e.g. c(0, 400)
temp_xlim  <- NULL            # °C,  e.g. c(0, 30)

# Colour-scale limits (fixed so colours mean the same thing in every plot)
temp_col_lim  <- c(0, 30)     # °C
press_col_lim <- c(0, 400)    # bar (~0-4000 m)

# ── Output ──────────────────────────────────────────────────
output_prefix <- "nativeGP"
plot_width    <- 8.5
plot_height   <- 6.5

# ============================================================
# LOAD AND CHECK DATA
# ============================================================
# Read the native-GP table written by gp_cubette.R, take species/group labels
# from the CURRENT metadata, and warn if the metadata depth/temp have changed
# since native GP was computed (native GP would then be at the wrong point).

if (!file.exists(native_csv))
  stop("Native GP table not found: ", native_csv,
       "\n  Run gp_cubette.R with export_native_gp = TRUE first.")

native <- read_csv(native_csv, show_col_types = FALSE)
meta   <- read_excel(meta_file)

if (!gp_col %in% names(native))
  stop("gp_col = '", gp_col, "' is not a column of ", native_csv)

# Experiments in the native table that are no longer in the metadata
stale <- setdiff(native$file_name, meta$file_name)
if (length(stale) > 0)
  warning("In native GP table but not in current metadata (dropped): ",
          paste(stale, collapse = ", "))

# Metadata experiments with no native GP yet (not run, or no raw data)
not_run <- setdiff(meta$file_name, native$file_name)
if (length(not_run) > 0)
  message("In metadata but no native GP yet (not plotted): ",
          paste(not_run, collapse = ", "))

dat <- native %>%
  select(file_name, depth_csv = depth, temp_csv = temp, native_P_bar,
         native_outside_range, GP = all_of(gp_col)) %>%
  inner_join(meta %>% select(file_name, species, sample_no, group, depth, temp),
             by = "file_name")

# Native conditions edited in the metadata after gp_cubette.R was run?
changed <- dat %>%
  filter(abs(depth_csv - depth) > 1e-6 | abs(temp_csv - temp) > 1e-6)
if (nrow(changed) > 0)
  warning("Depth/temp in metadata differ from those used for native GP — ",
          "rerun gp_cubette.R for: ", paste(changed$file_name, collapse = ", "))

dat <- dat %>%
  transmute(file_name, species, sample_no, group,
            native_P = native_P_bar,
            native_T = temp_csv,
            depth    = depth_csv,
            GP,
            outside  = !is.na(native_outside_range)) %>%
  filter(is.finite(GP))

# ============================================================
# FILTER: groups and species
# ============================================================
# Apply groups_include / species_include and report anything requested that
# isn't in the data (usually a typo).

if (!is.null(groups_include)) {
  miss <- setdiff(groups_include, dat$group)
  if (length(miss)) warning("groups_include not found: ", paste(miss, collapse = ", "))
  dat <- dat %>% filter(group %in% groups_include)
}
if (!is.null(species_include)) {
  miss <- setdiff(species_include, dat$species)
  if (length(miss)) warning("species_include not found: ", paste(miss, collapse = ", "))
  dat <- dat %>% filter(species %in% species_include)
}
if (nrow(dat) == 0) stop("No data left after filtering — check groups_include / species_include")

# ============================================================
# EXPERIMENT -> SPECIES MEANS (optional)
# ============================================================
# With point_level = "species", collapse replicate experiments of a species
# into one point (means of native P, T, GP; SE of GP across experiments).

if (point_level == "species") {
  plot_dat <- dat %>%
    group_by(species, group) %>%
    summarise(
      n        = n(),
      GP_se    = if (n() > 1) sd(GP) / sqrt(n()) else NA_real_,
      GP       = mean(GP),
      native_P = mean(native_P),
      native_T = mean(native_T),
      depth    = mean(depth),
      outside  = any(outside),
      .groups  = "drop"
    )
  level_tag <- "spmean"
} else if (point_level == "experiment") {
  plot_dat  <- dat %>% mutate(n = 1L, GP_se = NA_real_)
  level_tag <- "exp"
} else {
  stop("point_level must be 'experiment' or 'species'")
}

message(nrow(plot_dat), " points (", point_level, " level), ",
        n_distinct(plot_dat$species), " species, using ", gp_col)

# ============================================================
# SHARED AXIS LIMITS
# ============================================================
# Computed once from ALL plotted points (including error bars) so the
# combined plot and every per-group plot use identical axes.

pad_range <- function(x, frac = 0.05) {
  r <- range(x, na.rm = TRUE)
  r + c(-1, 1) * diff(r) * frac
}

if (is.null(GP_ylim)) {
  GP_ylim <- pad_range(c(plot_dat$GP,
                         plot_dat$GP - coalesce(plot_dat$GP_se, 0),
                         plot_dat$GP + coalesce(plot_dat$GP_se, 0)))
}
if (is.null(press_xlim)) press_xlim <- c(0, max(plot_dat$native_P) * 1.05)
if (is.null(temp_xlim))  temp_xlim  <- c(0, max(plot_dat$native_T) * 1.05)

message("Shared limits — GP: [", paste(round(GP_ylim, 3), collapse = ", "),
        "], pressure: [", paste(round(press_xlim, 1), collapse = ", "),
        "] bar, temperature: [", paste(round(temp_xlim, 1), collapse = ", "), "] °C")

# ============================================================
# PLOT HELPER
# ============================================================
# One scatter plot of native GP vs native P or T. Colour = the other native
# variable; open circles = native point outside the measured grid; optional
# SE bars (species means) and species labels.

gp_label <- if (gp_col == "native_GP") "native Laurdan GP" else "native Laurdan GP (extrapolated)"

make_native_plot <- function(d, axis = c("pressure", "temperature"), title_str) {
  axis <- match.arg(axis)
  
  if (axis == "pressure") {
    p <- ggplot(d, aes(x = native_P, y = GP, colour = native_T)) +
      scale_colour_gradient(low = "darkblue", high = "firebrick2",
                            limits = temp_col_lim, oob = scales::squish,
                            name = "native\ntemperature (°C)") +
      coord_cartesian(xlim = press_xlim, ylim = GP_ylim) +
      labs(x = "native pressure (bar)")
  } else {
    p <- ggplot(d, aes(x = native_T, y = GP, colour = native_P)) +
      scale_colour_gradient(low = "#66AEDF", high = "#132B43",
                            limits = press_col_lim, oob = scales::squish,
                            name = "native\npressure (bar)") +
      coord_cartesian(xlim = temp_xlim, ylim = GP_ylim) +
      labs(x = "native temperature (°C)")
  }
  
  if (any(is.finite(d$GP_se)))
    p <- p + geom_errorbar(data = filter(d, is.finite(GP_se)),
                           aes(ymin = GP - GP_se, ymax = GP + GP_se),
                           width = 0, linewidth = 0.6)
  
  if (mark_outside_range) {
    p <- p +
      geom_point(aes(shape = outside), size = 4, stroke = 1.2) +
      scale_shape_manual(values = c(`FALSE` = 16, `TRUE` = 1),
                         labels = c(`FALSE` = "within measured range",
                                    `TRUE`  = "outside measured range"),
                         name = NULL, drop = TRUE)
  } else {
    p <- p + geom_point(size = 4, stroke = 0)
  }
  
  if (label_points)
    p <- p + geom_text_repel(aes(label = species), colour = "grey20",
                             size = label_size, fontface = "italic",
                             box.padding = 0.4, point.padding = 0.3,
                             force = 3, max.time = 2, max.iter = 1e5,
                             max.overlaps = Inf, min.segment.length = 0,
                             segment.colour = "grey60", seed = 1)
  
  p +
    theme_bw(base_size = 14) +
    theme(axis.title = element_text(size = 16),
          axis.text  = element_text(size = 13),
          plot.title = element_text(size = 14, face = "bold")) +
    labs(y = gp_label, title = title_str)
}

# ============================================================
# SAVE HELPER
# ============================================================
# Make and save the pressure and temperature plots for one subset of points.

file_tag <- paste(gp_col, level_tag, sep = "_")

# Saves one plot; skips (with a message) if the subset has no points
save_one <- function(d, axis, title_str, file_stub) {
  if (nrow(d) == 0) { message("  No points for ", file_stub, " — skipping"); return(invisible()) }
  f <- file.path(output_dir, paste0(output_prefix, "_", file_stub, "_", file_tag, ".pdf"))
  ggsave(f, make_native_plot(d, axis, title_str),
         width = plot_width, height = plot_height, dpi = 300)
  message("  Saved: ", basename(f), " (n = ", nrow(d), ")")
}

# All-data pressure + temperature plots, plus the cold / shallow subsets
save_pair <- function(d, subset_name, title_label) {
  if (nrow(d) == 0) { message("  No data for ", subset_name, " — skipping"); return(invisible()) }
  
  save_one(d, "pressure",    paste0(title_label, ": native GP vs native pressure"),
           paste0(subset_name, "_vsPress"))
  save_one(d, "temperature", paste0(title_label, ": native GP vs native temperature"),
           paste0(subset_name, "_vsTemp"))
  
  if (plot_subsets) {
    save_one(filter(d, native_T < cold_temp_max), "pressure",
             paste0(title_label, ": native GP vs native pressure (cold only, < ", cold_temp_max, " °C)"),
             paste0(subset_name, "_vsPress_cold"))
    save_one(filter(d, depth < shallow_depth_max), "temperature",
             paste0(title_label, ": native GP vs native temperature (shallow only, < ", shallow_depth_max, " m)"),
             paste0(subset_name, "_vsTemp_shallow"))
  }
}

# ============================================================
# RUN
# ============================================================
# Combined plot of everything that passed the filters, then (optionally) one
# plot per group — all on the shared axes computed above. Subset plots use the
# same axes as the all-data plots.

dir.create(output_dir, showWarnings = FALSE, recursive = TRUE)

combined_name  <- if (is.null(groups_include)) "all" else paste(sort(groups_include), collapse = "_")
combined_title <- if (is.null(groups_include)) "All species" else paste(sort(groups_include), collapse = " + ")
if (!is.null(species_include)) {
  combined_name  <- paste0(combined_name, "_selected")
  combined_title <- paste0(combined_title, " (selected species)")
}

message("\nSaving combined plots...")
save_pair(plot_dat, combined_name, combined_title)

if (plot_by_group) {
  for (grp in sort(unique(na.omit(plot_dat$group)))) {
    message("Saving group: ", grp)
    save_pair(filter(plot_dat, group == grp), grp, grp)
  }
}

# ============================================================
# PGLS (planned — not yet implemented)
# ============================================================
# Will fit native GP ~ native pressure and native GP ~ native temperature at
# the species level (point_level = "species") using the phylogenetic tree,
# and add the fitted lines to the plots above.

message("\nDone.")
