# Review probes (`@tag :review_probe`, ops_center B-1474) assert the DESIRED
# behaviour for the 2026-09 review findings and are EXPECTED to fail until
# their owning ticket ships. Excluded so the epic doesn't hold this suite red;
# the `--only review_probe` scoreboard is the epic's remaining-work number.
review_probe_requested? =
  Enum.any?(System.argv(), fn arg -> arg =~ "review_probe" end)

if !review_probe_requested? do
  IO.puts(":review_probe probes excluded (B-1474 scoreboard) — run `mix test --only review_probe`")
end

ExUnit.start(exclude: [:review_probe])
