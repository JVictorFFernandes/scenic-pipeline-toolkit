# scenic-pipeline-toolkit

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Shell](https://img.shields.io/badge/shell-bash-89e051.svg)](#)
[![Python](https://img.shields.io/badge/python-3.10%20%2F%203.11-blue.svg)](#)

`scenic-pipeline-toolkit` automates running
[pySCENIC](https://github.com/aertslab/pySCENIC) (`grn` + `ctx`) and
[pycistarget](https://github.com/aertslab/pycistarget) on Ubuntu. It
replaces hand-edited bash commands with a CSV-driven pipeline: point it at
your data and it installs the environments, discovers your files, and runs
each step with validation, live progress, and a final summary. Built to be
dataset-agnostic — the same commands work for any cell line or experiment,
only the generated config changes.

> [!TIP]
> **New here?** See the [User Guide](USER_GUIDE.md) for a step-by-step
> walkthrough from a clean machine to your first run. This README is a
> quick reference once you're set up.

## How it works

```mermaid
flowchart LR
    subgraph S1["1. Install"]
        direction LR
        Install["install_pyscenic_pycistarget.sh"] --> Verify["verify_installation.sh"]
    end

    subgraph S2["2. Configure"]
        direction LR
        Configure["generate_configs.py"] --> GrnCsv(["grn_runs.local.csv"]) & CtxCsv(["ctx_runs.local.csv"])
    end

    subgraph S3["3. Run grn"]
        Grn["run_pyscenic_grn.sh"]
    end

    subgraph S4["4. Run ctx"]
        Ctx["run_pyscenic_ctx.sh"]
    end

    subgraph S5["artifacts/&lt;project&gt;/ — outputs & logs"]
        direction LR
        Adj(["outs/adj/*.tsv"])
        Regulons(["outs/regs/*/*.csv"])
        Telemetry(["logs/ (log, summary, meta.json)"])
    end

    S1 --> S2
    GrnCsv --> Grn
    CtxCsv --> Ctx
    Grn --> Adj & Telemetry
    Adj --> Ctx
    Ctx --> Regulons & Telemetry
```

Numbers 1-4 match the sections below; the unnumbered "Outputs & Logs" box
summarizes the [Telemetry](#telemetry) section. `generate_configs.py` can
fan step 3 out into several independent replicates (see
[section 2](#2-configuring-a-run)), each still crossed with every TF in
step 4. `--dry-run`/`--force`/`--quiet` (steps 3-4) and
`--replicates`/`--no-seed` (step 2) aren't shown here to keep the diagram
readable — see their sections below.

## Requirements

- Ubuntu (or another Debian-based Linux); tested on WSL2 and bare servers.
- `sudo` access, for the one-time system dependency install.
- Your own expression matrix (`.loom`), TF list, and cisTarget
  `.feather`/`.tbl` files for `ctx` (see [section 7](#7-smoke-test-with-real-aertslab-files-optional)
  for a way to fetch small official reference files to try things out
  without your own data yet).

## 1. Installation

```bash
bash scripts/install/install_pyscenic_pycistarget.sh
bash scripts/install/verify_installation.sh
```

Installs Conda/Mamba (if missing) and two separate conda environments —
`scenic` (`pyscenic`) and `pycistarget` — kept apart because the two
packages need incompatible versions of `pandas`/`numpy`/`dask`. 

Both scripts are safe to re-run; `verify_installation.sh` should end with `Summary: ALL OK.`, and tells you exactly what to fix if not.

```bash
conda activate scenic       # to run grn/ctx (below)
conda activate pycistarget  # to work with pycistarget directly
```

## 2. Configuring a run

`scripts/generate_configs.py` discovers your data and writes the CSVs —
don't hand-edit them.

```bash
python scripts/generate_configs.py   # interactive prompts
python scripts/generate_configs.py --data-dir my_data --project my_project --cell-line HepG2 --run-id my_experiment --replicates 30   # scripted
```

| Finds in data folder            | Used for                        |
|----------------------------------|----------------------------------|
| one `.loom`                      | expression matrix                |
| one `*tfs*.txt`                  | candidate regulators (`grn`)     |
| `.feather`+`.tbl` pairs per TF, named `motifs_plus_<TF>...` (`.tbl` can also be `pptf_<TF>.tbl`) | one `ctx` run per TF |
| one extra generic pair (optional)| baseline `ctx` run (`--no-baseline` to skip) |

Each run adds a new, timestamped **file pair** to a stable `configs/`
folder — nothing is ever overwritten, so it builds up a full audit trail.
`logs/` and `outs/` are siblings of that `configs/` folder, so everything
about one project/cell-line lives together under one `artifacts/<project>/`
folder:

```
artifacts/<project>/[<cell-line>/]configs/grn_runs_<timestamp>.local.csv
artifacts/<project>/[<cell-line>/]configs/ctx_runs_<timestamp>.local.csv
artifacts/<project>/[<cell-line>/]logs/...          (written when you run grn/ctx)
artifacts/<project>/[<cell-line>/]outs/adj/...      (written by grn)
artifacts/<project>/[<cell-line>/]outs/regs/...     (written by ctx)
```

`--project` groups related runs together (e.g. all canonical-TF work);
`--cell-line` is optional, one more level of grouping (e.g. `HepG2`,
`K562`) — both are case-insensitive (`HepG2`/`hepg2`/`HEPG2` all resolve to
the same folder). This whole tree is gitignored (`artifacts/`) — it holds
real, machine-specific paths and run outputs. `artifacts/examples/*.example.csv`
is a separate, tracked set of templates for the smoke test, unrelated to
this per-project `artifacts/.../configs/` folder.

Results (`--outs-dir`, default the sibling `outs/` folder described above)
and this run's logs (written by `grn`/`ctx` into the sibling `logs/`
folder) follow this layout — see [Telemetry](#telemetry).

`--replicates N` runs `grn` independently N times, each crossed with every
TF for `ctx` — meant for a real server, not a laptop (see [Notes](#notes)).
Each replicate gets its own number as the seed, for reproducibility
(`--no-seed` to disable).

To split replicates across machines, give each one a different range:

```bash
python scripts/generate_configs.py ... --replicates 15                        # machine A: 1-15
python scripts/generate_configs.py ... --replicates 15 --replicate-start 16   # machine B: 16-30
```

Without `--replicate-start`, both machines would produce the same seeds, and
therefore the same networks.

If a TF is missing its `.feather` or `.tbl`, or a per-TF file has an unexpected
name, the generator stops without writing anything, so an incomplete copy of
the data doesn't silently run fewer TFs. Pass `--skip-incomplete` to go on
without them.

Other flags (`--nes-threshold`, `--mode`, `--outs-dir`, `--loom`/`--tfs`,
`--baseline-feather`/`--baseline-tbl`, ...) — see `--help`.

## 3. Running `pyscenic grn`

```bash
bash scripts/run_pyscenic_grn.sh <config.csv>
```

Streams `pyscenic`'s output live (also saved in full to a `.log` file
next to the config CSV — see [Telemetry](#telemetry)), then prints a
summary table with status, edge count, elapsed time, output size, and the
parameters used.

## 4. Running `pyscenic ctx`

```bash
bash scripts/run_pyscenic_ctx.sh <config.csv>
```

Same behavior as `grn`. With `--mode dask_multiprocessing` (the generator's
default) you'll also see `pyscenic`'s live `[####] | 42% Completed` progress
bar, plus a `[i/N]` counter across rows in the CSV.

## Telemetry

`grn`/`ctx` write their logs into a `logs/` folder that's a **sibling of the
`configs/` folder holding the CSV you ran** — e.g.
`artifacts/<project>/[<cell-line>/]logs/` — instead of one global folder, so
a project's configs, outputs, and everything that happened when it ran stay
together:

```
artifacts/<project>/[<cell-line>/]logs/<grn|ctx>_<run_id>.log
artifacts/<project>/[<cell-line>/]logs/<grn|ctx>_summary_<date>.csv
artifacts/<project>/[<cell-line>/]logs/<grn|ctx>_<run_id>.meta.json
```

The summary CSV has one row per run (`elapsed_seconds`, `output_size_bytes`,
the parameters used, `started_at`/`finished_at`); the `.meta.json` sidecar
has the same information plus the exact command, hostname, input checksums, and
edge count (`grn`) or motif and regulon counts (`ctx`) — handy for aggregating stats across many replicates
without re-parsing logs:

```json
{"run_id": "my_experiment", "status": "OK", "command": "pyscenic grn ...",
 "n_edges": 2495, "output_size_bytes": 79667, "elapsed_seconds": 12,
 "started_at": "2026-01-01T10:00:00-03:00", "finished_at": "2026-01-01T10:00:12-03:00",
 "hostname": "my-server", "log_file": "artifacts/my_project/logs/grn_my_experiment.log", "...": "..."}
```

For `ctx`, `n_motifs` counts the enriched TF+motif pairs (rows in the output)
and `n_regulons` counts the regulons they form, one per TF.

Results themselves follow the same project/cell-line layout by default:
`artifacts/<project>/[<cell-line>/]outs/adj/...` and `.../outs/regs/...` —
see [section 2](#2-configuring-a-run).

## 5. Flags

Both scripts accept:

| Flag         | Effect                                                              |
|--------------|----------------------------------------------------------------------|
| `--dry-run`  | Validate paths and print the command, without calling `pyscenic`.    |
| `--force`    | Reprocess a row even if its `output_path` already exists.            |
| `--quiet`    | Disable live streaming; write only to the log file (nohup/cron).     |

By default, a row is **skipped** if `output_path` already exists and was
produced with the same parameters and input files (compared by content, with
SHA-256). If something changed (e.g. another NES threshold under the same
`--run-id`, or an updated `.loom`), it's marked `FAIL_PARAMS` and the existing
file is kept.

An output only gets its final name when the run succeeds; until then it's a
hidden `.partial_*` file in the same folder. So `ctx` never picks up a network
that `grn` didn't finish, and an interrupted run is simply redone.

## 6. What to do when a run fails

| Status        | Meaning                                                              |
|---------------|-----------------------------------------------------------------------|
| `OK`          | Ran and the output passed validation.                                |
| `SKIPPED`     | Output already existed, wasn't redone.                                |
| `FAIL_INPUT`  | An input file in the CSV doesn't exist or is empty.                  |
| `FAIL_PARAMS` | The existing output came from other parameters or from input files with other content. Use another `--run-id`, or `--force` to replace it. |
| `FAIL_BUSY`   | Another process is already working on this run.                      |
| `FAIL_RUN`    | `pyscenic` exited with an error, or skipped part of the work (usually lack of memory: try fewer workers) — see the log next to the config. |
| `EMPTY`       | `ctx` ran fine, but no motif passed the NES threshold. Not a failure. |
| `FAIL_OUTPUT` | It ran, but the output is invalid (or, for `grn`, has no edges).     |

For any `FAIL_*`, check `<grn|ctx>_<run_id>.log` in the `logs/` folder next
to the config CSV you ran (see [Telemetry](#telemetry)) for the full
`pyscenic` stdout/stderr.

Some problems don't fail a run, but show up as a `[WARN]`, since they can be
legitimate. Check them before trusting the result:

- **Modules skipped** (`n_skipped_modules` in the `ctx` summary): 20% or more of
  a module's genes aren't in the `.feather`.
- **TF without a regulon**: it isn't in the `grn` network, or the output has
  nothing for it (which can also mean the `.tbl` is another TF's).
- **Less than half of the TF list in the network**: the list and the `.loom` may
  use different gene names.

Before the first row, both scripts check that `pyscenic` itself starts, and
stop right away (exit code 2) if it doesn't. If the error mentions
`CXXABI_... not found`, re-run the installer: it repairs the environment in
place.

## 7. Smoke test with real AERTSLAB files (optional)

Validates the full grn+ctx pipeline using the official cisTarget databases
([resources.aertslab.org](https://resources.aertslab.org/)) and a synthetic
dataset built from real genes/TFs — useful before you have your own data.

```bash
conda activate scenic
bash scripts/tests/setup_real_smoke_test.sh
bash scripts/run_pyscenic_grn.sh artifacts/examples/grn_smoke_test.csv
bash scripts/run_pyscenic_ctx.sh artifacts/examples/ctx_smoke_test.csv
```

Downloads ~390MB on first run. The expression is random noise, so this
confirms the *pipeline runs* correctly with real files — not that the
regulons found are biologically meaningful.

## Dask dashboard

`grn` runs on a local [Dask](https://www.dask.org/) cluster, which starts its
own web dashboard for the duration of the run (`ctx`, in its default mode,
doesn't have one). Open **http://localhost:8787**
in a browser while a run is in progress to see live task completion,
per-worker CPU/memory, and a task graph (if that port is taken, the
terminal output prints the port it fell back to). Optional — it closes
automatically when the run finishes.

## Project structure

```
scripts/install/                     installation scripts (pyscenic + pycistarget)
scripts/                              generic grn/ctx scripts + generate_configs.py + lib/common.sh
scripts/tests/                        smoke-test-only scripts (not part of a real run)
artifacts/examples/                   tracked example/smoke-test CSVs (see section 7) — gitignore exception
artifacts/<project>/[<cell-line>/]    real run configs/, logs/, and outs/, all together (not versioned)
references/                           original single-purpose bash scripts this toolkit
                                      generalizes — not meant to be run, kept for context
data/, downloads/                     input data (not versioned, see .gitignore)
```

## Notes

- `pyscenic grn` is memory-hungry: it fits a model per target gene using
  every candidate TF as a predictor, and each Dask worker needs RAM for its
  share of that. With a real TF list (thousands of candidates), this can
  exceed a laptop/WSL setup's available RAM per core, causing workers to be
  OOM-killed and restarted in a loop that never finishes. Run real
  (especially multi-replicate) experiments on a machine sized for the job.
- `pyscenic` and `pycistarget` have incompatible transitive dependencies
  (see [section 1](#1-installation)). Never `pip install pycistarget`
  inside the `scenic` environment; if that happens, recreate it:
  `conda env remove -n scenic -y` then rerun the installer.
- The `scenic` environment is installed from
  `scripts/install/requirements-scenic.txt`, with every package at an exact
  version, so results are comparable across machines. After pulling a change
  to that file, re-run the installer.
- `pyscenic 0.12.1` (2022) uses `np.object`/`np.bool`/`np.int`, removed by
  NumPy 1.24 — the installer pins `numpy==1.23.5` + `numba==0.56.4` +
  `llvmlite==0.39.1`. Don't upgrade numpy in that environment.
- pip's `numba`/`llvmlite` load the system's `libstdc++` first, which crashes
  `pyscenic` (`CXXABI_1.3.15 not found`) on machines where it's older than the
  conda one. The installer and the run scripts preload the environment's own
  copy (`LD_PRELOAD`), so nothing needs to be set by hand.
- `pyscenic grn` (via `arboreto`) breaks on Dask's `dask-expr` backend
  (default since 2024.03.0) — the installer pins `dask==2023.5.0` +
  `distributed==2023.5.0`. Don't upgrade dask in that environment either.

## Contributing

Issues and pull requests are welcome — open one to discuss a change or
propose a fix.

## Authors

<div align="center">
  <table>
    <tr>
      <td align="center">
        <a href="https://github.com/pleonlopes">
          <img src="https://github.com/pleonlopes.png" width="100px;" alt="Pedro Lopes"/><br />
          <sub><b>Pedro Lopes</b></sub>
        </a>
      </td>
      <td align="center">
        <a href="https://github.com/irlvinicius">
          <img src="https://github.com/irlvinicius.png" width="100px;" alt="Vinícius Vieira"/><br />
          <sub><b>Vinícius Vieira</b></sub>
        </a>
      </td>
      <td align="center">
        <a href="https://github.com/JVictorFFernandes">
          <img src="https://github.com/JVictorFFernandes.png" width="100px;" alt="Victor Fernandes"/><br />
          <sub><b>Victor Fernandes</b></sub>
        </a>
      </td>
    </tr>
  </table>
</div>

## License

[MIT](LICENSE)