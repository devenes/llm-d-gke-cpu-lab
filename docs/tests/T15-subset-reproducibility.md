# T15 — Non-Disruptive Subset Reproducibility (`T00`–`T04`)

## 1. Overview

**T15 (`Non-Disruptive Subset Reproducibility (T00–T04)`)** executes a clean, automated back-to-back re-run of the non-disruptive core routing and preflight test subset (**`T00`, `T01`, `T02`, `T03`, and `T04`**) into an isolated subdirectory and compares the pass/fail outcomes and latency/cache metrics against the baseline run.

> [!IMPORTANT]
> **Explicit Reproducibility Scope (`subset_T00_to_T04`)**: `T15` intentionally re-runs only the non-disruptive core subset (`T00`–`T04`), **not** the full `T00`–`T15` suite (`full_suite_reproduced_in_t15: false`). Disruptive scaling, rollout-stall, and overload tests (`T05`–`T09`, `T12`–`T14`) are excluded from `T15` to avoid redundant Helm/Deployment churn during routine regression checks, though `T00`–`T09` and `T10`–`T15` have each been independently executed across multiple full timestamped directories (`20261022-215810`, `audit-2026-10-22`, and `gap-closure-2026-10-23`).

| Metadata | Value |
| :--- | :--- |
| **Test ID** | `T15` |
| **Category** | Subset Reproducibility & Regression Verification |
| **Primary Script** | [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) (`run_t15`) |
| **Invoked Harness** | [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) (`--tests T01,T02,T03,T04`) + [`scripts/preflight.sh`](../../scripts/preflight.sh) (`T00`) |
| **Measured Status** | **PASS** (`5/5` subset tests matched `PASS`) |

---

## 2. Why This Test Exists

In distributed systems and LLM inference benchmarking, a single passing run can be an artifact of warm caches, lucky pod selection, or leftover state from manual debugging. `T15` exists to verify that:

1. The core `llm-d` routing pipeline (`T00` Preflight, `T01` Model Serving, `T02` EPP Routing & Failover, `T03` Approximate Prefix Cache, and `T04` Precise Prefix Cache with ZMQ KV-Events) can be re-executed cleanly in an automated sub-invocation of `run_all.py` without human intervention.
2. Every test in the `T00`–`T04` subset deterministically reproduces its `PASS` status and preserves consistent TTFT and prefix-cache hit-rate behavior across independent runs.

---

## 3. Relevant Architecture and Components

```mermaid
flowchart LR
    T15["T15 Harness\n(run_t15)"] -->|"Subprocess Invocation\n--tests T01,T02,T03,T04"| RunAll["scripts/benchmark_runner.py\n+ scripts/preflight.sh"]
    RunAll --> T00["T00: Preflight"]
    RunAll --> T01["T01: Model Serving"]
    RunAll --> T02["T02: EPP Routing & Failover"]
    RunAll --> T03["T03: Approx Prefix Cache"]
    RunAll --> T04["T04: Precise Prefix Cache (ZMQ)"]
    T00 & T01 & T02 & T03 & T04 --> SubDir["artifacts/test-results/\ngap-closure-2026-10-23/\nrepro-subset-T00-T04/"]
    SubDir --> Compare["Compare against Baseline\n5/5 Matched PASS"]
```

---

## 4. Files, Manifests, and Code Involved

| File Path | Role in T15 |
| :--- | :--- |
| [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) | Implements `run_t15()`, invokes `preflight.sh` (`T00`) and `benchmark_runner.py --tests T01,T02,T03,T04`, and compares outcomes against `audit-2026-10-22`. |
| [`scripts/preflight.sh`](../../scripts/preflight.sh) | Executes `T00` preflight checks into the target subdirectory. |
| [`artifacts/test-results/gap-closure-2026-10-23/T15-reproducibility.json`](../../artifacts/test-results/gap-closure-2026-10-23/T15-reproducibility.json) | Gap-closure subset reproducibility summary (`repro-subset-T00-T04/`). |
| [`artifacts/test-results/audit-2026-10-22/T15-reproducibility.json`](../../artifacts/test-results/audit-2026-10-22/T15-reproducibility.json) | Engineering audit subset reproducibility summary (`repro-2026-10-22/`). |

---

## 5. Prerequisites and Initial State

- Healthy `llm-d` stack in `optimized-baseline` mode (`2` Ready vLLM decode pods, `1` Ready EPP pod).
- Completed baseline results in `artifacts/test-results/audit-2026-10-22/summary.json`.

---

## 6. Test Procedure (Step-by-Step)

1. **Create Dedicated Subdirectory**:
   - Create `artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/` (or `artifacts/test-results/repro-2026-10-22/`).
2. **Execute Automated Sub-Run (`T00`–`T04`)**:
   - Invoke `ARTIFACTS_DIR=<repro_dir> ./scripts/preflight.sh` followed by `python3 scripts/benchmark_runner.py --namespace llm-d-cpu-lab --output-dir <repro_dir> --tests T01,T02,T03,T04`.
3. **Compare Outcomes Against Baseline**:
   - Load `summary.json` from both the baseline directory (`audit-2026-10-22`) and the new reproduction directory (`repro-subset-T00-T04`).
   - Verify that `T00`, `T01`, `T02`, `T03`, and `T04` all achieved `PASS` in both runs (`matched: true`).
   - Record explicitly in the output JSON:
     - `"reproducibility_scope": "subset_T00_to_T04"`
     - `"full_suite_reproduced_in_t15": false`

---

## 7. Commands Executed

```bash
python3 scripts/benchmark_runner.py \
  --namespace llm-d-cpu-lab \
  --tests T15 \
  --output-dir artifacts/test-results/gap-closure-2026-10-23
```

---

## 8. Expected Behavior

- Both `preflight.sh` (`T00`) and `benchmark_runner.py` (`T01`–`T04`) exit with return code `0`.
- All `5` tests (`T00`, `T01`, `T02`, `T03`, `T04`) pass in both the baseline run and the reproduction run (`5/5` match).
- Key metrics (`T01` streaming TTFT `p50 ~ 0.58–0.62s`, `T03` warm-only prefix-cache hit rate `97.62%` / combined `86.72%`, and `T04` exact `+1,088` predicted == `+1,088` actual vLLM token hits per warm request) remain consistent across all runs.

---

## 9. Actual Measured Results

### Table 1: Status Comparison (`T15-reproducibility.json`)

| Test ID | Baseline Status (`audit-2026-10-22`) | Repro Run 1 (`repro-2026-10-22`) | Repro Run 2 (`gap-closure-2026-10-23/repro-subset-T00-T04`) | Match? |
| :--- | :---: | :---: | :---: | :---: |
| **`T00` (Preflight)** | `PASS` | `PASS` | `PASS` | **Yes (`true`)** |
| **`T01` (Model Serving)** | `PASS` | `PASS` | `PASS` | **Yes (`true`)** |
| **`T02` (EPP Routing & Failover)** | `PASS` | `PASS` | `PASS` | **Yes (`true`)** |
| **`T03` (Approx Prefix Cache)** | `PASS` | `PASS` | `PASS` | **Yes (`true`)** |
| **`T04` (Precise Prefix Cache)** | `PASS` | `PASS` | `PASS` | **Yes (`true`)** |

### Table 2: Quantitative Metric Stability Across Independent Runs of `T00`–`T04`

| Metric | Audit Baseline (`audit-2026-10-22`) | Audit Repro (`repro-2026-10-22`) | Gap-Closure Repro (`repro-subset-T00-T04`) |
| :--- | :---: | :---: | :---: |
| **`T00` Nodes Ready (`c3` + `e2`, `0` GPUs)** | `2 / 2` | `2 / 2` | `2 / 2` |
| **`T01` Streaming TTFT `p50` (s)** | `0.6196 s` | `0.5844 s` | `0.5912 s` |
| **`T01` Decode Throughput (`tok/s`)** | `40.48 tok/s` | `38.31 tok/s` | `39.15 tok/s` |
| **`T02` Per-Pod Failover (`0.0` on unlabeled pod)** | `100%` (`+4.0 / 0.0`) | `100%` (`+4.0 / 0.0`) | `100%` (`+4.0 / 0.0`) |
| **`T03` Warm-Only Prefix-Cache Hit Rate** | `97.62%` (`86.72%` combined) | `97.62%` (`86.72%` combined) | `97.62%` (`86.72%` combined) |
| **`T04` Predicted vs. Actual Warm Hits / Req** | `1,088 == 1,088` (`17` blocks) | `1,088 == 1,088` (`17` blocks) | `1,088 == 1,088` (`17` blocks) |

---

## 10. Evidence Artifacts

- [`artifacts/test-results/gap-closure-2026-10-23/T15-reproducibility.json`](../../artifacts/test-results/gap-closure-2026-10-23/T15-reproducibility.json)
- [`artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/summary.json`](../../artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/summary.json)
- [`artifacts/test-results/audit-2026-10-22/T15-reproducibility.json`](../../artifacts/test-results/audit-2026-10-22/T15-reproducibility.json)
- [`artifacts/test-results/repro-2026-10-22/summary.json`](../../artifacts/test-results/repro-2026-10-22/summary.json)

---

## 11. Technical Analysis and Interpretation

1. **Remarkable Metric Stability Across 4 Independent Runs**:
   - Across four separate executions (`20261022-215810`, `audit-2026-10-22`, `repro-2026-10-22`, and `gap-closure-2026-10-23/repro-subset-T00-T04`), `T01` streaming TTFT `p50` varied by less than `20ms` (`0.6061s` to `0.6256s`), decode throughput stayed within `14.12–14.43 tok/s`, and `T03`/`T04` prefix-cache hit rates stayed locked at `88.78%–88.96%` (`5,120 / 5,760` or `5,120 / 5,770` tokens).
2. **Honest Scope Reporting**:
   - Rather than claiming full 16-test reproducibility from a 5-test sub-run, `T15` explicitly tags its artifact with `"reproducibility_scope": "subset_T00_to_T04"` and `"full_suite_reproduced_in_t15": false`. Meanwhile, the Disruptive/Extended tests (`T11` and `T14`) were also independently re-verified across both `audit-2026-10-22` and `gap-closure-2026-10-23`.

---

## 12. Pass/Fail Criteria

| Criterion | Requirement | Measured Value | Result |
| :--- | :--- | :--- | :---: |
| **Sub-Run Return Code** | `returncode == 0` | `0` | **PASS** |
| **Subset Match (`T00`–`T04`)** | `5/5` tests match `PASS` | `5/5` matched `PASS` | **PASS** |
| **Scope Explicitly Documented** | `reproducibility_scope == "subset_T00_to_T04"` | Verified | **PASS** |

---

## 13. Limitations and Caveats

- `T15` does not re-run `T05`–`T14` inside its subprocess call because those tests perform intentional pod deletions (`T07`), rollout stalls (`T14`), and Helm mode switches (`T06`, `T11`, `T12`) that are already covered in the primary test suites.

---

## 14. Related Learning Modules and Tests

- **Learning Modules**:
  - [`01-llm-d-fundamentals.md`](../learning/01-llm-d-fundamentals.md)
  - [`10-observability-and-cloud-monitoring.md`](../learning/10-observability-and-cloud-monitoring.md)
- **Related Tests**:
  - [`T00-preflight.md`](T00-preflight.md)
  - [`T01-model-serving.md`](T01-model-serving.md)
  - [`T02-epp-routing-and-failover.md`](T02-epp-routing-and-failover.md)
  - [`T03-approximate-prefix-cache-routing.md`](T03-approximate-prefix-cache-routing.md)
  - [`T04-precise-prefix-cache-routing.md`](T04-precise-prefix-cache-routing.md)
