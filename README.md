# Unattended fusion category search

This repository stores the results of a search for fusion categories with braided and pivotal structures while I'm away from the office (no holidays for office computer because I'm mean >:( ). 

| File | What it does |
|---|---|
| `run_ring.wls` | Computes one ring (same stages and checkpoints as `finding_cats.wl`) and exits |
| `make_codes.wls` | Writes `codes.txt`: the rings to do, one per line. Rank bound and skip list at the top |
| `supervise.sh` | Runs the rings one by one, handles crashes and stalls, pushes to GitHub |
| `fusion_search.conf.example` | Settings; copy to `fusion_search.conf` |

What `supervise.sh` does per ring:

- skips it if the folder has `summary.wxf` (done) or `failed.txt` (given up)
- crash: tries once more (resuming from the last finished stage), then writes `failed.txt` = `"crashed"`
- out of memory (`MemoryConstrained`): writes `failed.txt` = `"out of memory"` at once
- no file in the ring's folder written for 24 h: kills Mathematica, writes `failed.txt` = `"stalled"`
- Mathematica doesn't start at all (licence server unreachable, Anyonica missing): no ring is blamed; it waits and retries (1 h after 3 failures in a row)
- after every outcome: commit and push everything. If GitHub refuses the push, it pushes only the files directly in each ring folder (results, summary, `worker.log`, markers) plus each `log_*/log.nb`, and leaves the other small log files of those rings out from then on
- files over 95 MB: `.wxf` results are split into 90 MB pieces (`cat name.wxf.part-* > name.wxf` joins them); anything else is left out
- every outcome is a row in `status.csv`; `current.txt` is refreshed every 6 h while a ring runs
