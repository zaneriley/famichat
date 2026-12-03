[
  # Ignoring CSP header file due to static environment check that triggers Dialyzer.
  # The compile-time check for dev environment causes a false positive in pattern matching.
  {"lib/famichat_web/plugs/csp_header.ex"}

  # Other old warnings are not ignored here: they are listed, without line
  # numbers, in lint-baseline/dialyzer.txt (see scripts/lint/dialyzer.sh).
]
