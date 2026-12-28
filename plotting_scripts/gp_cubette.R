#!/usr/bin/env Rscript
# Input: data/raw/<experiment>/*.tsv + data/cubette_metadata.xlsx -> Output: results/sg_band/<sample>_GP_values_sg_band.csv, results/sg_band/native_GP_sg_band.csv

# ──────────────────────────────────────────────────────────────────────────
# LAURDAN GP ANALYSIS
#
# Computes and visualises C-Laurdan GP for one or more Cubette experiments.
# For each sample it can produce:
#
#   plot_over_time   : GP vs. elapsed time, colour-coded by temperature,
#                      annotated with pressure at each step.
#                      Outputs: figures/gp_over_time/<sample>_GP_over_time_*.pdf
#                               results/sg_band/<sample>_GP_values_sg_band.csv
#
#   plot_landscape   : GP as a P/T contour landscape (MBA interpolation),
#                      with optional GIF animation.
#                      Outputs: figures/gp_landscape/<sample>_lgp_landscape_*.pdf
#
#   export_native_gp : GP interpolated at each experiment's native P/T from
#                      the same MBA surface, one row per experiment (metadata +
#                      native GP), inserted into
#                      results/sg_band/native_GP_sg_band.csv
#
# GP METHOD (sg_band):
#   Blank-subtract, Savitzky-Golay smooth (poly = 3, window = 101), then take
#   the trapezoid-integrated band average over blue (420-460 nm) and green
#   (470-510 nm); GP = (blue - green) / (blue + green).
#
# BATCH PROCESSING:
#   Set run_all_samples <- TRUE to process every experiment folder in data/raw/
#   (skipping old/ and tests/), or list folder names in samples <- c(...)
#
# Run from the project root:
#   Rscript scripts/gp_cubette.R
#
# Edited: 12/28/2026
# ──────────────────────────────────────────────────────────────────────────

# Load packages (messages suppressed to keep the console readable)
suppressPackageStartupMessages({
  library(tidyverse)
  library(lubridate)
  library(stringr)
  library(ggrepel)     # non-overlapping pressure labels on the over-time plot
  library(readr)
  library(signal)      # sgolayfilt() for Savitzky-Golay smoothing
  library(ggpubr)
  library(gridExtra)   # stacks state + contour panels in GIF frames
  library(MBA)         # multilevel B-spline interpolation for the landscape
  library(magick)      # assembles GIF frames
  library(readxl)
  library(shadowtext)  # outlined "*" marker for native P/T
})

# ============================================================
# OUTPUT SELECTION
# ============================================================
# Switch each output on or off.

plot_over_time   <- TRUE    # GP vs. elapsed time  (PDF + per-sample CSV)
plot_landscape   <- TRUE    # P/T contour landscape (PDF per sample)
export_native_gp <- TRUE    # GP at native P/T -> results/sg_band/native_GP_sg_band.csv

# ============================================================
# SHARED PARAMETERS
# ============================================================
# Which samples to run, where the data live, colour-scale mode, blank and
# file-name patterns, and the GP calculation settings.

# Which samples to run:
run_all_samples <- FALSE
samples         <- c("Evex_HI2608bw5c10_122226")
raw_data_root   <- "data/raw"
excluded_dirs   <- c("old", "tests")   # never treated as experiments (old/ = excluded runs; tests/ = bench tests)

# GP axis / colour scale — change ONE value to switch modes:
#   "auto"       per-plot autoscale (each experiment scaled independently)
#   "global"     auto-compute from ALL experiments in data/raw/ before plotting
#   c(min, max)  fixed manual limits, e.g. c(-0.6, 0.1)
gp_scale <- "global"
#gp_scale <- c(-0.6, 0.1)

# Blank substraction
subtract_blank <- TRUE
blank_pattern  <- "^blank_.*\\.tsv$"
pat_data       <- "^spectrum_.*\\.tsv$"

# Label used in output folder / file names (sg_band is the only GP method)
GP_method <- "sg_band"

# Savitzky–Golay parameters (smoothing filter for spectra)
sg_poly_order <- 3       # polynomial order
sg_window     <- 101     # window length (will be forced to odd)

# Band-averaged GP windows (nm)
blue_range  <- c(420, 460)
green_range <- c(470, 510)

# Spectral filters applied before smoothing
min_wl       <- 390   # drop wavelengths below this (nm)
thres_intens <- 1     # drop points with intensity below this (counts)

# ============================================================
# OVER-TIME PARAMETERS  (used when plot_over_time = TRUE)
# ============================================================
# Output folder, time unit for the x-axis, and how many consecutive spectra
# make up one P/T step (averaged into a single point with SE error bars).

figures_dir_ot          <- "figures/gp_over_time"
time_unit               <- "mins"
n_measurements_per_step <- 3    # 1 or 3; set to 1 for per-spectrum (no averaging)

# ============================================================
# LANDSCAPE PARAMETERS  (used when plot_landscape = TRUE)
# ============================================================
# Output folder and whether to also build an animated GIF of the landscape
# filling in over the course of the experiment.

figures_dir_ls <- "figures/gp_landscape"
make_gif       <- FALSE   # TRUE = also export animated GIF

# ============================================================
# NATIVE-CONDITION GP NOTES  (used when export_native_gp = TRUE)
# ============================================================
# Evaluates the same MBA surface used for the landscape plot at each
# experiment's native P/T (depth -> pressure, collection temp) and upserts one
# row per experiment into results/sg_band/native_GP_sg_band.csv.
# If the native point lies outside the measured P/T grid (e.g. surface/MBA
# animals at ~1 bar when the lowest step is ~2 bar, or warm-water animals above
# the highest temperature step), native_GP is taken at the nearest edge of the
# grid (clamped) and native_GP_extrap gives the MBA extrapolation; the
# native_outside_range column says which axis was outside.

# ============================================================
# DERIVED TAGS  (do not edit)
# ============================================================
# Builds the suffix used in figure file names (e.g. "sg_band_global") and the
# results folder path from the settings above.

scale_tag <- if (is.numeric(gp_scale)) {
  paste0("scale_", gp_scale[1], "_", gp_scale[2])
} else {
  gp_scale
}
method_tag  <- paste(GP_method, scale_tag, sep = "_")
results_dir <- file.path("results", GP_method)

# ============================================================
# SHARED FUNCTIONS — DATA LOADING
# ============================================================
# Read every spectrum in an experiment folder into one long table (parsing
# timestamp, replicate index, pressure and temperature from each file name),
# read the blank spectrum, and subtract the blank from a spectrum.

# Reads all spectra in `dir` and attaches clock time, replicate, P (bar), T (°C)
read_spectra <- function(dir, pat) {
  files <- list.files(dir, pattern = pat, full.names = TRUE)
  if (length(files) == 0) return(tibble())
  
  spectra <- map_df(files, function(f) {
    readr::read_tsv(f, show_col_types = FALSE) %>%
      mutate(file = basename(f))
  })
  
  meta <- tibble(file = basename(files)) %>%
    mutate(
      parts = stringr::str_match(
        file,
        "spectrum_(\\d{8}T\\d+)_idx(\\d+)_P(-?[0-9]+)_T([0-9.]+)\\.tsv$"
      ),
      clock = suppressWarnings(
        lubridate::ymd_hms(stringr::str_sub(parts[, 2], 1, 15), tz = "UTC")
      ),
      rep   = as.integer(parts[, 3]),
      P_act = as.numeric(parts[, 4]) / 14.5038,   # psi → bar
      T_act = as.numeric(parts[, 5])
    ) %>%
    select(file, clock, rep, P_act, T_act)
  
  left_join(spectra, meta, by = "file")
}

# Returns the first blank file in `dir`, or NULL if there is none
read_blank <- function(dir, pat) {
  candidates <- list.files(dir, pattern = pat, full.names = TRUE)
  if (length(candidates) == 0) return(NULL)
  readr::read_tsv(candidates[1], show_col_types = FALSE)
}

# Interpolates the blank onto the spectrum's wavelengths and subtracts it
subtract_blank_if_enabled <- function(raw, blank) {
  if (!subtract_blank || is.null(blank)) return(raw)
  blank_i       <- approx(blank$Wavelength, blank$Intensity,
                          xout = raw$Wavelength, rule = 2)$y
  raw$Intensity <- raw$Intensity - blank_i
  raw
}

# ============================================================
# SHARED FUNCTIONS — GP CALCULATION
# ============================================================
# Turn one blank-subtracted spectrum into a single GP value (sg_band method),
# apply that to every spectrum in an experiment, and work out the GP colour
# limits and P/T axis limits used by the plots.

# Trapezoid-rule integral of y over x
trapz <- function(x, y) {
  idx <- order(x)
  x <- x[idx]; y <- y[idx]
  sum(diff(x) * (head(y, -1) + tail(y, -1)) / 2)
}

# Mean intensity over a wavelength band = integral / band width
band_weighted_mean <- function(w, y, rng) {
  idx <- which(w >= rng[1] & w <= rng[2])
  if (length(idx) < 2) return(NA_real_)
  trapz(w[idx], y[idx]) / diff(rng)
}

# Filters, SG-smooths, and returns GP = (blue - green) / (blue + green)
compute_gp <- function(df) {
  df <- df %>% dplyr::filter(Wavelength >= min_wl, Intensity >= thres_intens)
  if (nrow(df) == 0) return(NA_real_)
  
  w <- df$Wavelength
  y <- df$Intensity
  
  win <- ifelse(sg_window %% 2 == 0, sg_window + 1, sg_window)
  y_smooth <- tryCatch(
    signal::sgolayfilt(y, p = sg_poly_order, n = win),
    error = function(e) rep(NA_real_, length(y))
  )
  if (all(is.na(y_smooth))) return(NA_real_)
  
  ib <- band_weighted_mean(w, y_smooth, blue_range)
  ig <- band_weighted_mean(w, y_smooth, green_range)
  if (!is.finite(ib + ig) || (ib + ig) == 0) return(NA_real_)
  (ib - ig) / (ib + ig)
}

# Returns one row per spectrum file with columns: file, clock, P_act, T_act, gp, file_index
build_gp_table <- function(raw) {
  raw %>%
    group_by(file, clock, P_act, T_act) %>%
    nest() %>%
    mutate(gp = map_dbl(data, compute_gp)) %>%
    select(-data) %>%
    dplyr::filter(is.finite(gp)) %>%
    arrange(clock) %>%
    mutate(file_index = row_number())
}

# GP range (plus 5% padding) across every experiment folder, for gp_scale = "global"
compute_global_gp_limits <- function(root) {
  all_dirs <- list.dirs(root, full.names = TRUE, recursive = FALSE)
  all_dirs <- all_dirs[!basename(all_dirs) %in% excluded_dirs]
  all_gp   <- numeric(0)
  
  for (d in all_dirs) {
    raw <- read_spectra(d, pat_data)
    if (nrow(raw) == 0) next
    b <- read_blank(d, blank_pattern)
    if (!is.null(b))
      raw <- raw %>% split(.$file) %>%
        lapply(subtract_blank_if_enabled, blank = b) %>% bind_rows()
    gp_vals <- build_gp_table(raw)$gp
    all_gp  <- c(all_gp, gp_vals[is.finite(gp_vals)])
  }
  
  if (length(all_gp) == 0) {
    warning("compute_global_gp_limits: no finite GP values found — falling back to auto")
    return(NULL)
  }
  pad <- diff(range(all_gp)) * 0.05
  c(min(all_gp) - pad, max(all_gp) + pad)
}

# Measured T and P range of one experiment (sets the landscape axes)
compute_pt_limits <- function(raw) {
  list(
    T_min = min(raw$T_act, na.rm = TRUE),
    T_max = max(raw$T_act, na.rm = TRUE),
    P_min = min(raw$P_act, na.rm = TRUE),
    P_max = max(raw$P_act, na.rm = TRUE)
  )
}

# ============================================================
# OVER-TIME FUNCTIONS
# ============================================================
# Compute GP for each spectrum in time order, average consecutive spectra
# into P/T steps, and draw the GP-vs-time plot.

# Reads spectrum files one at a time.
# Returns one row per spectrum: file_index, Timestamp, Press_psi, Temp, GP, time_min
build_ot_rows <- function(dir_data, blank) {
  files <- list.files(dir_data, pattern = pat_data, full.names = TRUE)
  if (length(files) == 0) return(NULL)
  
  map_dfr(seq_along(files), function(i) {
    f        <- files[i]
    spec_raw <- read_tsv(f, col_types = cols())
    spec_cor <- subtract_blank_if_enabled(spec_raw, blank)
    gp_val   <- compute_gp(spec_cor)
    
    m  <- str_match(basename(f),
                    "^spectrum_(\\d{8}T\\d+)_idx(\\d+)_P(-?[0-9]+)_T([0-9.]+)\\.tsv$")
    ts <- suppressWarnings(
      ymd_hms(str_replace(str_sub(m[1, 2], 1, 15), "T", " "), tz = "UTC")
    )
    
    tibble(
      file_index = i,
      Timestamp  = ts,
      Press_psi  = as.numeric(m[1, 4]),
      Temp       = as.numeric(m[1, 5]),
      GP         = gp_val
    )
  }) %>%
    arrange(Timestamp) %>%
    mutate(time_min = as.numeric(difftime(Timestamp, min(Timestamp), units = time_unit)))
}

# Groups per-spectrum rows into steps and returns a data_plot-ready tibble
# with columns: gp, gp_sd, gp_se, n, time_min, P_act, T_act.
group_ot_steps <- function(rows, n_per_step) {
  if (n_per_step >= 2) {
    rows %>%
      arrange(file_index) %>%
      mutate(step_id = ceiling(row_number() / n_per_step)) %>%
      group_by(step_id) %>%
      summarise(
        n         = sum(is.finite(GP)),
        gp_sd     = sd(GP,        na.rm = TRUE),
        gp        = mean(GP,      na.rm = TRUE),
        Timestamp = as_datetime(mean(as.numeric(Timestamp), na.rm = TRUE), tz = "UTC"),
        Press_psi = mean(Press_psi, na.rm = TRUE),
        T_act     = mean(Temp,    na.rm = TRUE),
        .groups   = "drop"
      ) %>%
      mutate(
        gp_se    = gp_sd / sqrt(n),
        time_min = as.numeric(difftime(Timestamp, min(Timestamp), units = time_unit)),
        P_act    = Press_psi / 14.5038
      )
  } else {
    rows %>%
      mutate(
        step_id = row_number(),
        n       = 1L,
        gp      = GP,
        gp_sd   = NA_real_,
        gp_se   = NA_real_,
        T_act   = Temp,
        P_act   = Press_psi / 14.5038
      )
  }
}

# GP vs time, points coloured by temperature, SE error bars, pressure labels
plot_gp_over_time <- function(data_plot, sample_name, gp_limits) {
  ggplot(data_plot, aes(x = time_min, y = gp, color = T_act)) +
    { if (nrow(data_plot) > 1) geom_line(aes(group = 1), alpha = 0.4) } +
    geom_point(size = 2.8) +
    {
      if (any(is.finite(data_plot$gp_se)))
        geom_errorbar(aes(ymin = gp - gp_se, ymax = gp + gp_se),
                      width = 0.3, alpha = 0.6, color = "black")
    } +
    geom_text_repel(
      aes(label = paste0(round(P_act), " bar")),
      size = 3, max.overlaps = 30
    ) +
    scale_color_gradient(low = "blue", high = "red",
                         name = "temp (°C)", limits = c(0, 30)) +
    scale_y_continuous(limits = gp_limits) +
    scale_x_continuous(limits = c(0, 400)) +
    theme_bw() +
    theme(
      plot.title    = element_text(size = 20, colour = "black", face = "bold", hjust = 0.5),
      plot.subtitle = element_text(size = 13, colour = "grey30", hjust = 0.5),
      axis.title.x  = element_text(size = 20),
      axis.title.y  = element_text(size = 20),
      axis.text.x   = element_text(size = 18),
      axis.text.y   = element_text(size = 18)
    ) +
    labs(
      title    = sample_name,
      subtitle = paste(
        ifelse(subtract_blank, "blank-subtracted", "raw"),
        "| GP method:", GP_method,
        "| n =", n_measurements_per_step, "per step"
      ),
      x = paste0("time (", time_unit, ")"),
      y = "Laurdan GP"
    )
}

# ============================================================
# LANDSCAPE FUNCTIONS
# ============================================================
# Interpolate GP across the P/T plane with MBA and draw it as a filled
# contour map (with the native P/T "*" marker), save the static PDF, and
# optionally render one frame per spectrum and stitch them into a GIF.

# Small panel showing which P/T points have been visited (used in GIF frames)
state_plot <- function(raw, pt_lims) {
  raw %>%
    ggplot(aes(T_act, P_act, color = clock)) +
    geom_point(size = 2.2, alpha = 0.9) +
    scale_color_gradient(low = "black", high = "red", guide = "none") +
    scale_y_reverse() +
    coord_cartesian(
      xlim = c(pt_lims$T_min, pt_lims$T_max),
      ylim = c(pt_lims$P_min, pt_lims$P_max)
    ) +
    theme_pubr() +
    theme(
      legend.position = "none",
      plot.margin  = margin(5, 5, 5, 5),
      axis.title.x = element_text(size = 20),
      axis.title.y = element_text(size = 20),
      axis.text.x  = element_text(size = 18),
      axis.text.y  = element_text(size = 18),
      plot.title   = element_text(size = 16, hjust = 0.5)
    ) +
    labs(title = "Cubette state", x = "temperature (°C)", y = "pressure (bar)")
}

# MBA-interpolated GP surface over T (x) and P (y, reversed so depth goes down)
contour_plot <- function(gpdata, pt_lims, gp_limits, sample_name, native_pt = NULL) {
  
  # Fewer than 3 points (early GIF frames): draw empty axes instead of a surface
  if (nrow(gpdata) < 3) {
    return(
      ggplot() +
        scale_fill_viridis_c(limits = gp_limits, direction = -1, name = "Laurdan GP") +
        scale_y_reverse() +
        coord_cartesian(
          xlim = c(pt_lims$T_min, pt_lims$T_max),
          ylim = c(pt_lims$P_min, pt_lims$P_max)
        ) +
        theme_pubr() +
        labs(
          title    = sample_name,
          subtitle = paste(ifelse(subtract_blank, "blank-subtracted", "raw"),
                           "| GP method:", GP_method, "| fewer than 3 GP points"),
          x = "temperature (°C)", y = "pressure (bar)"
        )
    )
  }
  
  surf <- MBA::mba.surf(
    gpdata[, c("T_act", "P_act", "gp")],
    no.X = 150, no.Y = 150, extend = TRUE
  )
  grid <- surf$xyz.est
  tib  <- expand.grid(T_act = grid$x, P_act = grid$y) %>%
    mutate(gp = as.vector(grid$z)) %>%
    drop_na(gp)
  
  ggplot(tib, aes(T_act, P_act)) +
    geom_raster(aes(fill = gp), interpolate = TRUE) +
    geom_contour(aes(z = gp), color = "white", linewidth = 0.25) +
    geom_point(data = gpdata, aes(T_act, P_act), color = "black", size = 1.6) +
    {
      if (!is.null(native_pt))
        geom_shadowtext(
          data = data.frame(
            T_act = min(max(native_pt$T, pt_lims$T_min), pt_lims$T_max),
            P_act = min(max(native_pt$P, pt_lims$P_min), pt_lims$P_max)
          ),
          aes(T_act, P_act),
          label       = "*", family = "Helvetica", fontface = "bold",
          size        = 14, vjust = 0.77, # the asterisk sits in the upper part of text box, so vjust=0.77 puts it on the native point
          colour      = "black", bg.colour = "white", bg.r = 0.05,
          inherit.aes = FALSE
        )
    } +
    scale_fill_viridis_c(limits = gp_limits, direction = -1, name = "Laurdan GP") +
    scale_y_reverse() +
    coord_cartesian(
      xlim = c(pt_lims$T_min, pt_lims$T_max),
      ylim = c(pt_lims$P_min, pt_lims$P_max),
      clip = "off"   # don't cut the native marker / edge points at the panel border
    ) +
    theme_pubr() +
    theme(
      legend.position = "right",
      plot.title    = element_text(size = 20, colour = "black", face = "bold", hjust = 0.5),
      plot.subtitle = element_text(size = 13, colour = "grey30", hjust = 0.5),
      axis.title.x  = element_text(size = 20),
      axis.title.y  = element_text(size = 20),
      axis.text.x   = element_text(size = 18),
      axis.text.y   = element_text(size = 18)
    ) +
    labs(
      title    = sample_name,
      subtitle = paste(ifelse(subtract_blank, "blank-subtracted", "raw"),
                       "| GP method:", GP_method),
      x = "temperature (°C)", y = "pressure (bar)"
    )
}

# Computes GP for every spectrum, draws the contour plot, and saves the PDF
render_static <- function(raw, pt_lims, gp_limits, outfile, sample_name, native_pt = NULL) {
  gpdata <- build_gp_table(raw)
  if (is.null(gp_limits)) {
    pad       <- diff(range(gpdata$gp, na.rm = TRUE)) * 0.05
    gp_limits <- c(min(gpdata$gp, na.rm = TRUE) - pad, max(gpdata$gp, na.rm = TRUE) + pad)
  }
  p <- contour_plot(gpdata, pt_lims, gp_limits, sample_name, native_pt)
  print(p)
  ggsave(outfile, p, width = 6, height = 6, dpi = 300)
}

# One GIF frame: state panel on top, contour of data collected so far below
render_frame <- function(raw, pt_lims, gp_limits, outfile, sample_name,
                         time_label, native_pt = NULL) {
  gpdata  <- build_gp_table(raw)
  p_state <- state_plot(raw, pt_lims) +
    theme(axis.title = element_text(size = 16), axis.text = element_text(size = 14),
          plot.title = element_text(size = 16, hjust = 0))
  p_cont  <- contour_plot(gpdata, pt_lims, gp_limits, sample_name, native_pt) +
    ggtitle(sample_name, subtitle = paste("Time", time_label)) +
    theme(plot.title    = element_text(size = 16, hjust = 0),
          plot.subtitle = element_text(size = 14, hjust = 0),
          axis.title    = element_text(size = 16),
          axis.text     = element_text(size = 14))
  combined <- grid.arrange(p_state, p_cont, ncol = 1, heights = c(1, 2))
  ggsave(outfile, combined, width = 6.5, height = 9, dpi = 150)
}

# Renders a frame after each new spectrum (cumulative) and animates them
make_gp_gif <- function(raw, pt_lims, gp_limits, gif_out, sample_name, native_pt = NULL) {
  if (is.null(gp_limits)) {
    gp_all    <- build_gp_table(raw)$gp
    pad       <- diff(range(gp_all, na.rm = TRUE)) * 0.05
    gp_limits <- c(min(gp_all, na.rm = TRUE) - pad, max(gp_all, na.rm = TRUE) + pad)
  }
  
  raw_sorted <- raw %>% arrange(clock)
  times      <- sort(unique(raw_sorted$clock))
  frame_dir  <- file.path(figures_dir_ls, paste0(sample_name, "_gif_frames"))
  dir.create(frame_dir, showWarnings = FALSE)
  
  message("Rendering ", length(times), " GIF frames...")
  for (i in seq_along(times)) {
    frame_raw  <- raw_sorted[raw_sorted$clock <= times[i], ]
    frame_file <- file.path(frame_dir, sprintf("frame_%04d.png", i))
    render_frame(frame_raw, pt_lims, gp_limits, frame_file, sample_name,
                 format(times[i], "%H:%M:%S"), native_pt)
  }
  
  gif <- image_read(list.files(frame_dir, full.names = TRUE))
  gif <- image_animate(gif, fps = 10)
  image_write(gif, gif_out)
  message("GIF saved to ", gif_out)
}

# ============================================================
# NATIVE-CONDITION GP FUNCTIONS
# ============================================================
# Evaluate the MBA GP surface at an experiment's native P/T (clamped to the
# measured grid, plus an extrapolated value) and write/update that
# experiment's row in the native-GP CSV.

# gpdata: one row per spectrum with T_act (°C), P_act (bar), gp.
# Uses MBA::mba.points with the same defaults (n = 1, m = 1, h = 8) as the
# mba.surf call in contour_plot(), so the value matches the landscape plot.
estimate_native_gp <- function(gpdata, native_T, native_P) {
  d <- gpdata %>%
    dplyr::filter(is.finite(gp), is.finite(T_act), is.finite(P_act)) %>%
    select(T_act, P_act, gp) %>%
    as.data.frame()
  
  rng <- list(T_min = min(d$T_act), T_max = max(d$T_act),
              P_min = min(d$P_act), P_max = max(d$P_act))
  out <- tibble(P_min_bar = rng$P_min, P_max_bar = rng$P_max,
                T_min_C = rng$T_min, T_max_C = rng$T_max,
                eval_T_C = NA_real_, eval_P_bar = NA_real_,
                native_outside_range = NA_character_,
                native_GP = NA_real_, native_GP_extrap = NA_real_,
                n_spectra = nrow(d))
  
  if (nrow(d) < 3 || !is.finite(native_T) || !is.finite(native_P)) return(out)
  
  # Clamp the native point onto the measured grid
  eval_T <- min(max(native_T, rng$T_min), rng$T_max)
  eval_P <- min(max(native_P, rng$P_min), rng$P_max)
  
  flags <- c(
    if (native_P < rng$P_min) "P below range",
    if (native_P > rng$P_max) "P above range",
    if (native_T < rng$T_min) "T below range",
    if (native_T > rng$T_max) "T above range"
  )
  
  # extend = TRUE lets mba.points grow its domain to include an out-of-range
  # point (used only for the extrapolated value)
  gp_at <- function(tt, pp)
    MBA::mba.points(d, cbind(tt, pp), extend = TRUE, verbose = FALSE)$xyz.est[, 3]
  
  out %>% mutate(
    eval_T_C             = eval_T,
    eval_P_bar           = eval_P,
    native_outside_range = if (length(flags)) paste(flags, collapse = "; ") else NA_character_,
    native_GP            = gp_at(eval_T, eval_P),
    native_GP_extrap     = gp_at(native_T, native_P)
  )
}

# Replace this sample's row (if any) in the native-GP CSV and rewrite it,
# so running one sample at a time never drops the other experiments.
upsert_native_csv <- function(new_row, csv_path) {
  old <- if (file.exists(csv_path))
    read_csv(csv_path, show_col_types = FALSE, guess_max = 1000) %>%
    mutate(across(everything(), as.character))
  else NULL
  new_chr <- new_row %>% mutate(across(everything(), as.character))
  combined <- bind_rows(
    if (!is.null(old)) dplyr::filter(old, file_name != new_row$file_name[1]),
    new_chr
  ) %>%
    arrange(file_name) %>%
    type_convert(col_types = cols(.default = col_guess()))
  write_csv(combined, csv_path, na = "")
}

# ============================================================
# MAIN SETUP
# ============================================================
# Resolve and create output folders (refusing to write inside data/raw/),
# work out the GP colour limits, load the metadata (native depth/temp), and
# build the list of samples to process.

# Absolute paths; make sure no output folder sits inside the raw data
raw_data_root  <- normalizePath(raw_data_root,  mustWork = TRUE)
figures_dir_ot <- normalizePath(figures_dir_ot, mustWork = FALSE)
figures_dir_ls <- normalizePath(figures_dir_ls, mustWork = FALSE)
results_dir    <- normalizePath(results_dir,    mustWork = FALSE)

for (d in c(figures_dir_ot, figures_dir_ls, results_dir)) {
  if (startsWith(d, raw_data_root))
    stop("Output directory must not be inside raw_data_root: ", d)
}

# Create only the output folders that the selected outputs need
if (plot_over_time || export_native_gp) dir.create(results_dir, showWarnings = FALSE, recursive = TRUE)
if (plot_over_time) dir.create(figures_dir_ot, showWarnings = FALSE, recursive = TRUE)
if (plot_landscape) dir.create(figures_dir_ls, showWarnings = FALSE, recursive = TRUE)
native_csv <- file.path(results_dir, paste0("native_GP_", GP_method, ".csv"))

# Resolve GP axis / colour limits once before the loop
gp_limits_resolved <- if (is.numeric(gp_scale)) {
  gp_scale
} else if (gp_scale == "global") {
  message("Computing global GP limits from all experiments in ", raw_data_root, " ...")
  lims <- compute_global_gp_limits(raw_data_root)
  if (!is.null(lims))
    message("  GP scale: [", round(lims[1], 3), ", ", round(lims[2], 3), "]")
  lims
} else {
  NULL   # "auto" — computed per sample inside the loop
}

# Load native collection conditions from metadata (landscape marker + native GP)
meta <- NULL
if (plot_landscape || export_native_gp) {
  meta_file <- file.path(dirname(raw_data_root), "cubette_metadata.xlsx")
  if (file.exists(meta_file)) {
    meta <- read_excel(meta_file) %>%
      mutate(native_P = depth * 0.1006 + 1.013)   # depth (m) → absolute pressure (bar): hydrostatic + 1 atm
    message("Loaded metadata: ", basename(meta_file))
  } else {
    warning("cubette_metadata.xlsx not found at ", meta_file,
            " — native P/T marker and native GP export disabled")
  }
}

# Auto-detect experiment folders if requested
if (run_all_samples) {
  samples <- list.dirs(raw_data_root, full.names = FALSE, recursive = FALSE)
  samples <- samples[nzchar(samples) & !samples %in% excluded_dirs]
  message("run_all_samples = TRUE — found ", length(samples), " experiment folders")
}

# ============================================================
# MAIN LOOP
# ============================================================
# For each sample: load the blank, then make the over-time plot + per-sample
# CSV, the native-GP row, and the landscape plot (each only if switched on).

for (sample_name in samples) {
  
  message("\n── Processing: ", sample_name, " ──")
  dir_data <- file.path(raw_data_root, sample_name)
  if (!dir.exists(dir_data)) {
    warning("Directory not found, skipping: ", dir_data); next
  }
  
  # Load blank once — used by every output
  blank <- read_blank(dir_data, blank_pattern)
  if (subtract_blank && is.null(blank))
    warning("No blank file found in ", dir_data, " — skipping blank subtraction")
  
  rows <- NULL   # per-spectrum GP table; reused by the native-GP block
  
  # ── Over-time plot: GP per spectrum -> step averages -> PDF + CSV ──
  if (plot_over_time) {
    
    rows <- build_ot_rows(dir_data, blank)
    if (is.null(rows) || nrow(rows) == 0) {
      warning("No spectrum data for ", sample_name, " — skipping over-time plot")
    } else {
      data_plot  <- group_ot_steps(rows, n_measurements_per_step)
      gp_lims_ot <- if (is.null(gp_limits_resolved)) c(NA_real_, NA_real_) else gp_limits_resolved
      
      p_ot   <- plot_gp_over_time(data_plot, sample_name, gp_lims_ot)
      pdf_ot <- file.path(figures_dir_ot,
                          paste0(sample_name, "_GP_over_time_", method_tag, ".pdf"))
      csv_ot <- file.path(results_dir,
                          paste0(sample_name, "_GP_values_", GP_method, ".csv"))
      
      print(p_ot)
      ggsave(pdf_ot, p_ot, width = 9, height = 6, dpi = 300)
      write_csv(rows, csv_ot)
      message("Saved: ", pdf_ot)
      message("Saved: ", csv_ot)
    }
  }
  
  # ── Native-condition GP: MBA surface at native P/T -> native-GP CSV row ──
  if (export_native_gp && !is.null(meta)) {
    meta_row <- dplyr::filter(meta, file_name == sample_name)
    if (nrow(meta_row) != 1) {
      warning("Native GP: ", sample_name, " has ", nrow(meta_row),
              " rows in cubette_metadata.xlsx — skipped")
    } else {
      if (is.null(rows)) rows <- build_ot_rows(dir_data, blank)
      if (is.null(rows) || nrow(rows) == 0) {
        warning("Native GP: no spectrum data for ", sample_name, " — skipped")
      } else {
        gpdata_nat <- rows %>%
          transmute(T_act = Temp, P_act = Press_psi / 14.5038, gp = GP)
        est <- estimate_native_gp(gpdata_nat, meta_row$temp, meta_row$native_P)
        native_row <- bind_cols(
          meta_row %>% rename(native_P_bar = native_P),
          tibble(GP_method = GP_method),
          est
        )
        upsert_native_csv(native_row, native_csv)
        message("  native GP: ", round(est$native_GP, 4), " at ",
                round(est$eval_T_C, 2), " °C / ", round(est$eval_P_bar, 2), " bar",
                if (!is.na(est$native_outside_range))
                  paste0("  [", est$native_outside_range, "; extrapolated = ",
                         round(est$native_GP_extrap, 4), "]") else "")
        message("Saved: ", native_csv)
      }
    }
  }
  
  # ── Landscape plot: load + blank-subtract spectra -> MBA contour PDF (+ GIF) ──
  if (plot_landscape) {
    
    raw <- read_spectra(dir_data, pat_data)
    if (nrow(raw) == 0) {
      warning("No spectrum files found in ", dir_data, " — skipping landscape plot")
    } else {
      if (subtract_blank && !is.null(blank))
        raw <- raw %>%
          split(.$file) %>%
          lapply(subtract_blank_if_enabled, blank = blank) %>%
          bind_rows()
      
      pdf_ls <- file.path(figures_dir_ls,
                          paste0(sample_name, "_lgp_landscape_", method_tag, ".pdf"))
      gif_ls <- file.path(figures_dir_ls,
                          paste0(sample_name, "_lgp_landscape_", method_tag, ".gif"))
      
      # Native P/T for the "*" marker
      native_pt <- NULL
      if (!is.null(meta)) {
        meta_row <- dplyr::filter(meta, file_name == sample_name)
        if (nrow(meta_row) == 1 && !is.na(meta_row$depth)) {
          native_pt <- list(T = meta_row$temp, P = meta_row$native_P)
          message("  native conditions: ", round(meta_row$temp, 1), " °C / ",
                  round(meta_row$native_P, 1), " bar (", meta_row$depth, " m)")
        } else {
          message("  native conditions: not found in metadata — marker skipped")
        }
      }
      
      pt_lims <- compute_pt_limits(raw)
      render_static(raw, pt_lims, gp_limits_resolved, pdf_ls, sample_name, native_pt)
      message("Saved: ", pdf_ls)
      
      if (make_gif)
        make_gp_gif(raw, pt_lims, gp_limits_resolved, gif_ls, sample_name, native_pt)
    }
  }
}
