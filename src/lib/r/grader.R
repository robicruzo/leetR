# leetR grading engine.
#
# Evaluated once into the global environment when the webR engine starts.
# Everything lives in the `.leetr` environment so user code can't trample it
# by accident (they'd have to go out of their way to touch `.leetr`).
#
# The JS side calls:
#   .leetr$grade(user_code, solution_code, tests_code, opts)
#   .leetr$run_examples(user_code, tests_code, fn_name)
# and converts the returned (plain) R list to JS.

.leetr <- new.env()

local(envir = .leetr, {

  `%||%` <- function(x, y) if (is.null(x)) y else x

  # ---------------------------------------------------------------------------
  # Structural checks (getParseData)
  # ---------------------------------------------------------------------------

  loop_tokens <- c(FOR = "for", WHILE = "while", REPEAT = "repeat")

  # Functions that can smuggle code past a static check.
  escape_hatches <- c("eval", "evalq", "parse", "str2lang", "str2expression",
                      "source", "sys.source", "do.call", "match.fun", "get", "get0",
                      "mget", "Recall")

  check_structure <- function(code, rules) {
    problems <- character()
    exprs <- tryCatch(parse(text = code, keep.source = TRUE), error = function(e) e)
    # Parse errors are reported when the code is run; nothing to check here.
    if (inherits(exprs, "error")) return(problems)
    pd <- utils::getParseData(exprs, includeText = TRUE)
    if (is.null(pd) || !nrow(pd)) return(problems)

    calls <- pd[pd$token == "SYMBOL_FUNCTION_CALL", c("text", "line1")]

    if (isTRUE(rules$no_loops)) {
      hits <- pd[pd$token %in% names(loop_tokens), ]
      for (i in seq_len(nrow(hits))) {
        problems <- c(problems, sprintf(
          "Line %d: `%s` loops are not allowed here. Think in whole vectors.",
          hits$line1[i], loop_tokens[[hits$token[i]]]
        ))
      }
      # Close the obvious loophole: building the loop as a string and eval()ing it.
      sneaky <- calls[calls$text %in% escape_hatches, ]
      for (i in seq_len(nrow(sneaky))) {
        problems <- c(problems, sprintf(
          "Line %d: `%s()` is not allowed in a no-loops challenge.",
          sneaky$line1[i], sneaky$text[i]
        ))
      }
    }

    for (fn in rules$forbid_call %||% character()) {
      lines <- calls$line1[calls$text == fn]
      if (length(lines)) {
        problems <- c(problems, sprintf(
          "Line %d: `%s()` is not allowed in this challenge.", lines[1], fn
        ))
      }
    }

    for (fn in rules$must_call %||% character()) {
      if (!fn %in% calls$text) {
        problems <- c(problems, sprintf("Your solution must use `%s()`.", fn))
      }
    }

    unique(problems)
  }

  # ---------------------------------------------------------------------------
  # Evaluation helpers
  # ---------------------------------------------------------------------------

  # Evaluate code in a fresh environment whose parent is the global env (so
  # attached packages like dplyr are visible) and return that environment.
  source_into <- function(code) {
    env <- new.env(parent = globalenv())
    eval(parse(text = code, keep.source = FALSE), envir = env)
    env
  }

  # Call `fn` with `args`, swallowing printed output, collecting warnings.
  safe_call <- function(fn, args) {
    warnings <- character()
    value <- NULL
    err <- NULL
    utils::capture.output(
      value <- tryCatch(
        withCallingHandlers(
          do.call(fn, args),
          warning = function(w) {
            warnings <<- c(warnings, conditionMessage(w))
            invokeRestart("muffleWarning")
          }
        ),
        error = function(e) { err <<- e; NULL }
      )
    )
    list(value = value, error = err, warnings = warnings)
  }

  sort_rows <- function(df) {
    if (!nrow(df) || !ncol(df)) return(df)
    keys <- lapply(df, function(col) if (is.list(col)) vapply(col, format, "") else col)
    out <- df[do.call(order, c(unname(keys), list(na.last = TRUE))), , drop = FALSE]
    rownames(out) <- NULL
    out
  }

  # waldo is thorough but slow on big tables: minutes for two 300,000-row
  # tables of different lengths. Above this many rows, find the differences
  # here and let waldo describe only the first few rows.
  big_rows <- 2000

  rows_that_differ <- function(x, y, tol) {
    if (is.numeric(x) && is.numeric(y)) {
      bad <- is.na(x) != is.na(y)
      both <- !is.na(x) & !is.na(y)
      bad[both] <- abs(x[both] - y[both]) > tol * pmax(1, abs(y[both]))
      which(bad)
    } else {
      which(!vctrs::vec_equal(x, y, na_equal = TRUE))
    }
  }

  compare_big <- function(got, want, opts) {
    n <- function(x) format(x, big.mark = ",")
    tol <- opts$tolerance %||% sqrt(.Machine$double.eps)
    out <- character()
    if (nrow(got) != nrow(want)) {
      out <- sprintf("Your result has %s rows; the expected result has %s.", n(nrow(got)), n(nrow(want)))
    }
    # Column names and types: compare the zero-row prototypes, which is instant.
    cols <- as.character(waldo::compare(
      vctrs::vec_ptype(got), vctrs::vec_ptype(want), x_arg = "yours", y_arg = "expected",
      tolerance = tol, ignore_attr = opts$ignore_attr %||% FALSE, max_diffs = 10
    ))
    if (length(cols)) out <- c(out, paste(c("The columns differ:", cols), collapse = "\n\n"))
    if (length(out)) return(out)
    rows <- sort(unique(unlist(lapply(names(want), function(nm) rows_that_differ(got[[nm]], want[[nm]], tol)))))
    if (!length(rows)) return(character())
    first <- head(rows, 10)
    c(sprintf("%s of %s rows differ. The first %d:", n(length(rows)), n(nrow(want)), length(first)),
      as.character(waldo::compare(got[first, , drop = FALSE], want[first, , drop = FALSE],
                                  x_arg = "yours", y_arg = "expected", tolerance = tol, max_diffs = 10)))
  }

  compare_values <- function(got, want, opts) {
    if (identical(opts$row_order, "ignore") && is.data.frame(got) && is.data.frame(want)) {
      got <- sort_rows(got)
      want <- sort_rows(want)
    }
    if (identical(opts$column_order, "ignore") && is.data.frame(got) && is.data.frame(want) &&
        setequal(names(got), names(want))) {
      got <- got[names(want)]
    }
    if (is.data.frame(got) && is.data.frame(want) && max(nrow(got), nrow(want)) > big_rows) {
      out <- compare_big(got, want, opts)
      if (!length(out) && !isFALSE(opts$strict_nan)) out <- nan_mismatch(got, want)
      return(paste(out, collapse = "\n\n"))
    }
    diff <- waldo::compare(
      got, want,
      x_arg = "yours", y_arg = "expected",
      tolerance = opts$tolerance %||% sqrt(.Machine$double.eps),
      ignore_attr = opts$ignore_attr %||% FALSE,
      max_diffs = 10
    )
    out <- as.character(diff)
    # waldo treats NaN and NA as equal once a numeric tolerance is set. In R
    # they are different values (and a classic bug), so check them strictly.
    if (!length(out) && !isFALSE(opts$strict_nan)) out <- nan_mismatch(got, want)
    paste(out, collapse = "\n\n")
  }

  nan_mismatch <- function(got, want, path = "") {
    if (is.double(got) && is.double(want) && length(got) == length(want)) {
      bad <- which(is.nan(got) != is.nan(want))
      if (length(bad)) {
        i <- bad[1]
        return(sprintf("`yours%s[%d]` is %s but `expected%s[%d]` is %s.",
                       path, i, format(got[i]), path, i, format(want[i])))
      }
    } else if (is.list(got) && is.list(want) && length(got) == length(want)) {
      nms <- names(want)
      for (j in seq_along(want)) {
        sub <- if (!is.null(nms) && nzchar(nms[j])) paste0("$", nms[j]) else sprintf("[[%d]]", j)
        m <- nan_mismatch(got[[j]], want[[j]], paste0(path, sub))
        if (length(m)) return(m)
      }
    }
    character()
  }

  describe_args <- function(args) {
    out <- utils::capture.output(
      for (nm in names(args)) {
        cat(nm, "=\n")
        print(args[[nm]])
      }
    )
    paste(out, collapse = "\n")
  }

  # Load tests.R. It must define `cases`: a list of
  #   list(name = "...", args = list(...), hidden = FALSE)
  # and may define `generate(i)` (returns an args list) plus `n_random`.
  load_tests <- function(tests_code) {
    env <- source_into(tests_code)
    cases <- get0("cases", envir = env, inherits = FALSE) %||% list()
    gen <- get0("generate", envir = env, inherits = FALSE)
    n_random <- get0("n_random", envir = env, inherits = FALSE) %||% 0L
    list(cases = cases, generate = gen, n_random = n_random)
  }

  # ---------------------------------------------------------------------------
  # Entry points
  # ---------------------------------------------------------------------------

  grade <- function(user_code, solution_code, tests_code, opts = list()) {
    fn_name <- opts$fn_name
    result <- list(
      passed = FALSE,
      structure = list(),
      cases = list(),
      error = NULL
    )

    # 1. Structural rules
    rules <- list(
      no_loops = isTRUE(opts$no_loops),
      must_call = unlist(opts$must_call),
      forbid_call = unlist(opts$forbid_call)
    )
    result$structure <- as.list(check_structure(user_code, rules))

    # 2. Load user code
    user_env <- tryCatch(source_into(user_code), error = function(e) e)
    if (inherits(user_env, "error")) {
      result$error <- paste("Error while running your code:", conditionMessage(user_env))
      return(result)
    }
    user_fn <- get0(fn_name, envir = user_env, inherits = FALSE)
    if (!is.function(user_fn)) {
      result$error <- sprintf("Define a function called `%s`.", fn_name)
      return(result)
    }

    ref_fn <- get(fn_name, envir = source_into(solution_code), inherits = FALSE)
    tests <- load_tests(tests_code)

    run_case <- function(name, args, hidden) {
      want <- safe_call(ref_fn, args)
      if (!is.null(want$error)) {
        stop(sprintf("Reference solution failed on case '%s': %s", name, conditionMessage(want$error)))
      }
      got <- safe_call(user_fn, args)
      detail <- ""
      status <- "pass"
      if (!is.null(got$error)) {
        status <- "error"
        detail <- conditionMessage(got$error)
      } else {
        detail <- compare_values(got$value, want$value, opts)
        if (nzchar(detail)) status <- "fail"
      }
      list(
        name = name,
        hidden = hidden,
        status = status,
        detail = if (hidden && status != "error") "" else detail,
        input = if (hidden || status == "pass") "" else describe_args(args)
      )
    }

    # 3. Fixed cases (visible examples + hidden edge cases)
    for (case in tests$cases) {
      result$cases[[length(result$cases) + 1]] <-
        run_case(case$name %||% "case", case$args, isTRUE(case$hidden))
    }

    # 4. Property tests: random inputs, user must agree with the reference.
    if (is.function(tests$generate) && tests$n_random > 0) {
      n_fail <- 0L
      first_fail <- NULL
      for (i in seq_len(tests$n_random)) {
        set.seed(i)
        args <- tests$generate(i)
        r <- run_case(sprintf("random #%d", i), args, hidden = FALSE)
        if (r$status != "pass") {
          n_fail <- n_fail + 1L
          if (is.null(first_fail)) first_fail <- r
        }
      }
      result$cases[[length(result$cases) + 1]] <- if (is.null(first_fail)) {
        list(name = sprintf("%d random inputs", tests$n_random), hidden = FALSE,
             status = "pass", detail = "", input = "")
      } else {
        first_fail$name <- sprintf("random inputs (%d of %d failed; first shown)",
                                   n_fail, tests$n_random)
        first_fail
      }
    }

    statuses <- vapply(result$cases, `[[`, "", "status")
    result$passed <- length(result$structure) == 0 && length(statuses) > 0 &&
      all(statuses == "pass")
    result
  }

  # "Run" button: source the user's code, then call their function on each
  # visible example and print the result. Output is captured by webR.
  run_examples <- function(user_code, tests_code, fn_name) {
    user_env <- source_into(user_code)
    user_fn <- get0(fn_name, envir = user_env, inherits = FALSE)
    if (!is.function(user_fn)) {
      message(sprintf("(Define a function called `%s` to see it run on the examples.)", fn_name))
      return(invisible(NULL))
    }
    tests <- load_tests(tests_code)
    for (case in tests$cases) {
      if (isTRUE(case$hidden)) next
      cat(sprintf("── %s(%s) ── %s\n", fn_name,
                  paste(names(case$args), collapse = ", "), case$name %||% ""))
      print(do.call(user_fn, case$args))
      cat("\n")
    }
    invisible(NULL)
  }

  # ===========================================================================
  # Pipeline ("snippet") challenges, used by the tracks.
  #
  # The learner writes code whose last value is the answer (usually a tibble),
  # working on a named dataset such as `penguins`. There is no function to
  # call, so instead of random inputs the grader re-runs both pieces of code on
  # a different sample of the dataset: an answer typed in by hand fails there.
  # ===========================================================================

  # Rules are checked on every terminal parse token, not only function calls,
  # so a challenge can forbid `|`, `.by` or a column name. This is the same
  # rule the content check applies to the reference solutions.
  token_problems <- function(code, forbid, require) {
    exprs <- tryCatch(parse(text = code, keep.source = TRUE), error = function(e) e)
    if (inherits(exprs, "error")) return(list(parse_error = conditionMessage(exprs), problems = character()))
    pd <- utils::getParseData(exprs)
    pd <- if (is.null(pd)) data.frame(text = character(), line1 = integer()) else pd[pd$terminal, ]
    problems <- character()
    for (tok in forbid) {
      lines <- pd$line1[pd$text == tok]
      if (length(lines)) problems <- c(problems, sprintf("Line %d: `%s` is not allowed in this challenge.", lines[1], tok))
    }
    for (tok in require) {
      if (!tok %in% pd$text) problems <- c(problems, sprintf("Your code must use `%s`.", tok))
    }
    list(parse_error = NULL, problems = problems)
  }

  # Evaluate code in a fresh environment (parent: global, where content/setup.R
  # was sourced) and return the value of its last expression. `data` optionally
  # rebinds dataset names, e.g. list(penguins = <a subsample>).
  eval_snippet <- function(code, data = list(), seed = 1L) {
    env <- new.env(parent = globalenv())
    for (nm in names(data)) assign(nm, data[[nm]], envir = env)
    exprs <- parse(text = code, keep.source = FALSE)
    if (!length(exprs)) stop("There is no code to run.", call. = FALSE)
    set.seed(seed) # so slice_sample() and friends agree between the two runs
    value <- NULL
    for (e in exprs) value <- eval(e, envir = env)
    value
  }

  safe_snippet <- function(code, data = list()) {
    err <- NULL
    value <- NULL
    utils::capture.output(
      value <- tryCatch(
        suppressMessages(withCallingHandlers(
          eval_snippet(code, data),
          warning = function(w) invokeRestart("muffleWarning")
        )),
        error = function(e) { err <<- e; NULL }
      )
    )
    list(value = value, error = err)
  }

  normalize <- function(x) {
    if (is.data.frame(x)) {
      x <- tibble::as_tibble(dplyr::ungroup(x))
      attr(x, "terms") <- NULL # left by broom::augment() and model.frame()
      # A column can carry names (map_dbl() over a named list), which a printed
      # table doesn't show. Don't mark an answer wrong for them.
      for (i in seq_along(x)) if (!is.data.frame(x[[i]]) && !is.null(names(x[[i]]))) x[[i]] <- unname(x[[i]])
    }
    x
  }

  # Half of the dataset, in the original row order. Half (not most) so that
  # extremes such as "the five heaviest" are likely to change.
  perturb <- function(df) {
    if (!is.data.frame(df) || nrow(df) < 5) return(NULL)
    set.seed(2026)
    df[sort(sample.int(nrow(df), floor(nrow(df) / 2))), , drop = FALSE]
  }

  # ---------------------------------------------------------------------------
  # Plots (Track 6). Two plots match when ggplot computes the same thing for
  # them: the same geoms in the same order, the same layer data after stats
  # and positions (only the columns that are drawn), the same facet panels and
  # the same axis ranges. Pixels are never compared, so different code that
  # draws the same plot passes. Labels and theme settings are compared only
  # when a challenge names them (compare: {labels: [title], theme: [...]}).
  # ---------------------------------------------------------------------------

  drawn_columns <- c("x", "y", "xmin", "xmax", "ymin", "ymax", "xend", "yend",
                     "colour", "fill", "alpha", "size", "shape", "linetype",
                     "linewidth", "label", "PANEL")

  # geom_col() and geom_bar(stat = "identity") draw the same bars.
  geom_name <- function(layer) {
    g <- class(layer$geom)[1]
    if (identical(g, "GeomCol")) "GeomBar" else g
  }
  geom_label <- function(g) paste0("geom_", tolower(sub("^Geom", "", g)))

  plot_parts <- function(p) {
    b <- suppressWarnings(suppressMessages(ggplot2::ggplot_build(p)))
    layout <- b$layout$layout
    list(
      geoms = unname(vapply(p$layers, geom_name, "")), # ggplot2 4.0 names its layers
      data = lapply(b$data, function(d) tibble::as_tibble(d[intersect(drawn_columns, names(d))])),
      panels = tibble::as_tibble(layout[setdiff(names(layout), c("SCALE_X", "SCALE_Y", "COORD"))]),
      ranges = lapply(b$layout$panel_params, function(pp) c(x = pp$x.range, y = pp$y.range)),
      labels = suppressWarnings(ggplot2::get_labs(p)),
      theme = p$theme
    )
  }

  fmt_range <- function(r) sprintf("x %s to %s, y %s to %s",
                                   format(signif(r[1], 4)), format(signif(r[2], 4)),
                                   format(signif(r[3], 4)), format(signif(r[4], 4)))

  compare_plots <- function(got, want, opts) {
    if (!inherits(got, "ggplot")) {
      return("Your code's last value is not a plot. End with the ggplot() code itself, not an assignment.")
    }
    g <- tryCatch(plot_parts(got), error = function(e) e)
    if (inherits(g, "error")) return(paste("Your plot could not be built:", conditionMessage(g)))
    w <- plot_parts(want)

    if (!identical(g$geoms, w$geoms)) {
      return(sprintf("Your plot's layers are %s; the expected layers are %s.",
                     if (length(g$geoms)) paste(geom_label(g$geoms), collapse = " + ") else "none",
                     paste(geom_label(w$geoms), collapse = " + ")))
    }
    if (nrow(g$panels) != nrow(w$panels) || !setequal(names(g$panels), names(w$panels))) {
      return(sprintf("Your plot has %d panel(s)%s; the expected plot has %d%s.",
                     nrow(g$panels), facet_note(g$panels), nrow(w$panels), facet_note(w$panels)))
    }
    out <- character()
    tol <- opts$tolerance %||% sqrt(.Machine$double.eps)
    for (i in seq_along(w$data)) {
      wd <- w$data[[i]]; gd <- g$data[[i]]
      lacking <- setdiff(names(wd), names(gd))
      extra <- setdiff(names(gd), names(wd))
      if (length(lacking) || length(extra)) {
        out <- c(out, sprintf("Layer %d (%s) draws %s; the expected layer draws %s.", i, geom_label(w$geoms[i]),
                              paste(setdiff(names(gd), "PANEL"), collapse = ", "),
                              paste(setdiff(names(wd), "PANEL"), collapse = ", ")))
        next
      }
      # Scale limits turn points outside them into NA (and drop them), which
      # is a classic surprise: say so plainly before showing the values.
      dropped <- vapply(intersect(c("x", "y"), names(wd)), function(a) sum(is.na(gd[[a]])) - sum(is.na(wd[[a]])), 0)
      if (any(dropped > 0)) {
        a <- names(dropped)[which.max(dropped)]
        out <- c(out, sprintf("Layer %d (%s): %d more of your points have no %s value, so they are not drawn. Limits on a scale remove the data outside them; coord_cartesian() zooms in without removing anything.",
                              i, geom_label(w$geoms[i]), max(dropped), a))
        next
      }
      d <- compare_values(gd[names(wd)], wd, list(row_order = "ignore", tolerance = tol))
      if (nzchar(d)) out <- c(out, sprintf("Layer %d (%s) computes different values:\n\n%s", i, geom_label(w$geoms[i]), d))
    }
    if (!length(out) && !isTRUE(all.equal(g$ranges, w$ranges, tolerance = 1e-6))) {
      out <- c(out, sprintf("The same points, but different axis ranges: yours %s; expected %s. Check limits, zooming and scales.",
                            fmt_range(g$ranges[[1]]), fmt_range(w$ranges[[1]])))
    }
    for (nm in unlist(opts$labels)) {
      gl <- g$labels[[nm]]; wl <- w$labels[[nm]]
      if (!identical(as.character(gl), as.character(wl))) {
        out <- c(out, sprintf("The %s label is %s; expected %s.", nm,
                              if (is.null(gl)) "missing" else sprintf("\"%s\"", gl), sprintf("\"%s\"", wl)))
      }
    }
    for (nm in unlist(opts$theme)) {
      gt <- g$theme[[nm]]; wt <- w$theme[[nm]]
      if (!identical(gt, wt)) {
        out <- c(out, sprintf("theme(%s = …) is %s; expected %s.", nm,
                              if (is.null(gt)) "not set" else paste(deparse(gt), collapse = ""), paste(deparse(wt), collapse = "")))
      }
    }
    paste(out, collapse = "\n\n")
  }

  facet_note <- function(panels) {
    vars <- setdiff(names(panels), c("PANEL", "ROW", "COL"))
    if (length(vars)) sprintf(" (faceted by %s)", paste(vars, collapse = ", ")) else ""
  }

  # opts: data ("penguins"), ignore_row_order, ignore_column_order, forbid,
  # require, robust; for plots also labels and theme (names to compare).
  # Returns the same shape as grade(), so the app shows both kinds alike.
  grade_snippet <- function(user_code, solution_code, opts = list()) {
    result <- list(passed = FALSE, structure = list(), cases = list(), error = NULL)
    cmp_opts <- list(row_order = if (isTRUE(opts$ignore_row_order)) "ignore" else "strict",
                     column_order = if (isTRUE(opts$ignore_column_order)) "ignore" else "strict")

    rules <- token_problems(user_code, unlist(opts$forbid), unlist(opts$require))
    if (!is.null(rules$parse_error)) {
      result$error <- paste("Your code does not parse:", rules$parse_error)
      return(result)
    }
    result$structure <- as.list(rules$problems)

    # `optional`: on a data sample the reference itself may fail (a small
    # table can lose a whole group); then that check is skipped, not failed.
    check <- function(name, data, optional = FALSE) {
      want <- safe_snippet(solution_code, data)
      if (!is.null(want$error)) {
        if (optional) return(NULL)
        stop(sprintf("The reference solution failed on '%s': %s", name, conditionMessage(want$error)))
      }
      got <- safe_snippet(user_code, data)
      if (!is.null(got$error)) {
        return(list(name = name, hidden = FALSE, status = "error",
                    detail = conditionMessage(got$error), input = ""))
      }
      detail <- if (inherits(want$value, "ggplot")) {
        compare_plots(got$value, want$value, opts)
      } else {
        compare_values(normalize(got$value), normalize(want$value), cmp_opts)
      }
      list(name = name, hidden = FALSE, status = if (nzchar(detail)) "fail" else "pass",
           detail = detail, input = "")
    }

    data_name <- opts$data %||% "penguins"
    main <- check(sprintf("Your result on %s", data_name), list())
    result$cases[[1]] <- main

    if (main$status == "pass" && !isFALSE(opts$robust)) {
      original <- get0(data_name, envir = globalenv())
      sub <- perturb(original)
      if (!is.null(sub)) {
        again <- check(sprintf("Same code on a different sample of %s (%d of %d rows)",
                               data_name, nrow(sub), nrow(original)),
                       stats::setNames(list(sub), data_name), optional = TRUE)
        if (!is.null(again) && again$status == "fail") {
          again$detail <- paste0(
            "Your code matches on the full data but not on a sample of it. ",
            "Does it depend on specific values or rows instead of computing them?\n\n",
            again$detail)
        }
        if (!is.null(again)) result$cases[[2]] <- again
      }
    }

    statuses <- vapply(result$cases, `[[`, "", "status")
    result$passed <- length(result$structure) == 0 && all(statuses == "pass")
    result
  }

  # "Run" for a snippet: evaluate it like the console does, printing each
  # visible value. Output, messages and warnings are captured by webR.
  run_snippet <- function(code) {
    env <- new.env(parent = globalenv())
    exprs <- parse(text = code, keep.source = FALSE)
    for (e in exprs) {
      res <- withVisible(eval(e, envir = env))
      if (res$visible) print(res$value)
    }
    invisible(NULL)
  }

  # ===========================================================================
  # Function challenges in the tracks (Track 7).
  #
  # The learner defines a function, and the grader makes the same calls to
  # theirs and to the reference. A call is R code, such as
  # `mean_by(penguins, species)`, not a list of ready-made arguments, so it
  # can pass bare column names. What counts as the result of a call is what a
  # user of the function would notice: its value or its error and, when a
  # challenge asks for it, its warnings and messages.
  # ===========================================================================

  # Evaluate one call where the functions in `env` are visible.
  try_call <- function(call, env, vars = list()) {
    here <- list2env(vars, parent = env)
    out <- list(value = NULL, error = NULL, warnings = character(), messages = character())
    set.seed(1)
    utils::capture.output(
      out$value <- tryCatch(
        withCallingHandlers(
          eval(parse(text = call, keep.source = FALSE), envir = here),
          warning = function(w) {
            out$warnings <<- c(out$warnings, conditionMessage(w))
            invokeRestart("muffleWarning")
          },
          message = function(m) {
            out$messages <<- c(out$messages, sub("\n$", "", conditionMessage(m)))
            invokeRestart("muffleMessage")
          }
        ),
        error = function(e) { out$error <<- conditionMessage(e); NULL }
      )
    )
    out
  }

  # Random results (Track 9): two correct simulations rarely agree exactly, so
  # a challenge can set `compare: {within: 0.02}`, or "10%" for a share of the
  # expected number. Numbers that close become the expected ones; everything
  # else (length, names, types, other columns) is still compared strictly.
  allowed_gap <- function(within, want) {
    if (is.character(within)) as.numeric(sub("%$", "", within)) / 100 * abs(want) else within
  }
  forgive_noise <- function(got, want, within) {
    if (is.null(within)) return(got)
    if (is.data.frame(got) && is.data.frame(want)) {
      if (nrow(got) != nrow(want)) return(got)
      for (col in intersect(names(got), names(want))) got[[col]] <- forgive_noise(got[[col]], want[[col]], within)
      return(got)
    }
    if (is.numeric(got) && is.numeric(want) && length(got) == length(want)) {
      close <- which(abs(got - want) <= allowed_gap(within, want))
      got[close] <- want[close]
    }
    got
  }

  print_value <- function(x) {
    if (inherits(x, "ggplot")) return("(a plot)")
    if (is.data.frame(x)) x <- normalize(x)
    paste(utils::capture.output(print(x)), collapse = "\n")
  }

  quoted <- function(x) paste0("\"", x, "\"", collapse = ", ")

  # NA and NA_real_ (or NA_character_) print the same, so a call that returns
  # one where the reference returns the other is not wrong. Give x the type of
  # y when both are plain vectors of nothing but NAs, also column by column.
  match_na_type <- function(x, y) {
    if (is.data.frame(x) && is.data.frame(y)) {
      for (col in intersect(names(x), names(y))) x[[col]] <- match_na_type(x[[col]], y[[col]])
      return(x)
    }
    blank <- function(v) is.atomic(v) && is.null(attributes(v)) && length(v) > 0 && all(is.na(v) & !is.nan(v))
    if (length(x) == length(y) && blank(x) && blank(y)) y else x
  }

  # "" when both calls behaved the same, or a description of the difference.
  compare_calls <- function(got, want, opts, cmp_opts) {
    text <- isTRUE(opts$condition_text)
    if (!is.null(want$error)) {
      if (is.null(got$error)) {
        return(paste0("This call should stop with an error, but yours returned:\n\n", print_value(got$value)))
      }
      if (text && !identical(got$error, want$error)) {
        return(sprintf("Your error message is %s; expected %s.", quoted(got$error), quoted(want$error)))
      }
      return("")
    }
    if (text || isTRUE(opts$conditions)) {
      for (kind in c("warnings", "messages")) {
        g <- got[[kind]]; w <- want[[kind]]
        one <- sub("s$", "", kind)
        if (length(w) && !length(g)) return(sprintf("This call should give a %s; yours gives none.", one))
        if (length(g) && !length(w)) return(sprintf("This call should give no %s; yours says %s.", one, quoted(g)))
        if (text && !identical(g, w)) return(sprintf("Your %s is %s; expected %s.", one, quoted(g), quoted(w)))
      }
    }
    if (inherits(want$value, "ggplot")) return(compare_plots(got$value, want$value, opts))
    want_value <- normalize(want$value)
    got_value <- forgive_noise(match_na_type(normalize(got$value), want_value), want_value, opts$within)
    out <- compare_values(got_value, want_value, cmp_opts)
    if (nzchar(out) && !is.null(opts$within)) {
      out <- paste0(out, "\n\n(A random result may be off by up to ", opts$within, ".)")
    }
    out
  }

  # opts: fn (the function's name), calls (shown to the learner), more (extra
  # calls, shown when they fail), random + random_call (code that makes random
  # variables, and the call that uses them), runs, conditions, condition_text,
  # and forbid, require, ignore_* as in grade_snippet().
  grade_calls <- function(user_code, solution_code, opts = list()) {
    result <- list(passed = FALSE, structure = list(), cases = list(), error = NULL)
    cmp_opts <- list(row_order = if (isTRUE(opts$ignore_row_order)) "ignore" else "strict",
                     column_order = if (isTRUE(opts$ignore_column_order)) "ignore" else "strict")

    rules <- token_problems(user_code, unlist(opts$forbid), unlist(opts$require))
    if (!is.null(rules$parse_error)) {
      result$error <- paste("Your code does not parse:", rules$parse_error)
      return(result)
    }
    result$structure <- as.list(rules$problems)

    user_env <- NULL
    utils::capture.output(user_env <- tryCatch(
      suppressWarnings(suppressMessages(source_into(user_code))), error = function(e) e))
    if (inherits(user_env, "error")) {
      result$error <- paste("Error while running your code:", conditionMessage(user_env))
      return(result)
    }
    if (!is.function(get0(opts$fn, envir = user_env, inherits = FALSE))) {
      result$error <- sprintf("Define a function called `%s`: %s <- function(…) …", opts$fn, opts$fn)
      return(result)
    }
    ref_env <- source_into(solution_code)

    check <- function(call, vars = list()) {
      got <- try_call(call, user_env, vars)
      want <- try_call(call, ref_env, vars)
      stopped <- !is.null(got$error) && is.null(want$error)
      detail <- if (stopped) got$error else compare_calls(got, want, opts, cmp_opts)
      list(name = call, hidden = FALSE,
           status = if (stopped) "error" else if (nzchar(detail)) "fail" else "pass",
           detail = detail, input = "")
    }

    for (call in unlist(opts$calls)) result$cases[[length(result$cases) + 1]] <- check(call)

    # The extra calls: one line when they all pass, else the first that fails.
    more <- lapply(unlist(opts$more), check)
    if (length(more)) {
      bad <- Filter(function(r) r$status != "pass", more)
      result$cases[[length(result$cases) + 1]] <- if (length(bad)) {
        bad[[1]]$name <- sprintf("%s (one of %d extra calls)", bad[[1]]$name, length(more))
        bad[[1]]
      } else {
        list(name = sprintf("%d extra call%s", length(more), if (length(more) > 1) "s" else ""),
             hidden = FALSE, status = "pass", detail = "", input = "")
      }
    }

    if (!is.null(opts$random)) {
      runs <- opts$runs %||% 20
      first_bad <- NULL
      n_bad <- 0L
      for (i in seq_len(runs)) {
        made <- new.env(parent = globalenv())
        set.seed(i)
        eval(parse(text = opts$random), envir = made)
        vars <- mget(ls(made), envir = made)
        r <- check(opts$random_call, vars)
        if (r$status != "pass") {
          n_bad <- n_bad + 1L
          if (is.null(first_bad)) { first_bad <- r; first_bad$input <- describe_args(vars) }
        }
      }
      result$cases[[length(result$cases) + 1]] <- if (is.null(first_bad)) {
        list(name = sprintf("%s with %d random inputs", opts$random_call, runs),
             hidden = FALSE, status = "pass", detail = "", input = "")
      } else {
        first_bad$name <- sprintf("%s with random inputs (%d of %d failed; first shown)", opts$random_call, n_bad, runs)
        first_bad
      }
    }

    statuses <- vapply(result$cases, `[[`, "", "status")
    result$passed <- length(result$structure) == 0 && length(statuses) > 0 && all(statuses == "pass")
    result
  }

  # "Run" for a function challenge: run the learner's code, then the example
  # calls, console style. An error in one call doesn't stop the next.
  run_calls <- function(code, fn, calls) {
    env <- new.env(parent = globalenv())
    for (e in parse(text = code, keep.source = FALSE)) {
      res <- withVisible(eval(e, envir = env))
      if (res$visible) print(res$value)
    }
    if (!is.function(get0(fn, envir = env, inherits = FALSE))) {
      message(sprintf("(Define a function called `%s` to see it run on the examples.)", fn))
      return(invisible(NULL))
    }
    show_calls(calls, env)
  }

  # `draw = FALSE` describes a plot in words instead of drawing it.
  show_calls <- function(calls, env, draw = TRUE) {
    for (call in calls) {
      cat("> ", call, "\n", sep = "")
      set.seed(1)
      tryCatch({
        res <- withVisible(eval(parse(text = call, keep.source = FALSE), envir = new.env(parent = env)))
        if (inherits(res$value, "ggplot") && !draw) {
          cat("A plot:", paste(geom_label(vapply(res$value$layers, geom_name, "")), collapse = " + "), "\n")
        } else if (res$visible) print(res$value)
      }, error = function(e) cat("Error: ", conditionMessage(e), "\n", sep = ""))
    }
    invisible(NULL)
  }

  # The same, as text, for the reference solution (used by the content check).
  transcript <- function(code, calls) {
    env <- source_into(code)
    paste(utils::capture.output(
      withCallingHandlers(
        show_calls(calls, env, draw = FALSE),
        warning = function(w) { cat("Warning: ", conditionMessage(w), "\n", sep = ""); invokeRestart("muffleWarning") },
        message = function(m) { cat(conditionMessage(m)); invokeRestart("muffleMessage") }
      )
    ), collapse = "\n")
  }
})
