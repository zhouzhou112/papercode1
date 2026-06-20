# Unified LP Refactor Execution Report

## Scope

This report records the first implementation pass that moves project-side ramp
smoothing from per-package pre-optimization into the main Rev04 LP.

Requested CodeGraph note: no callable CodeGraph skill or MCP tool was available
in this Codex session. I used a local static code map instead, based on `rg`,
MATLAB file inspection, and smoke-test execution.

## Existing Code Structure

- `01_core_code/rev04_default_config.m`
  - Central configuration for delivery, project BESS, storage costs, solver, and
    screening.
- `01_core_code/rev04_build_site_packages.m`
  - Builds mutually exclusive site/turbine/package candidates for one
    province-year.
  - Before this refactor it called `rev04_smooth_project_profile_ramp_lp` and
    stored pre-smoothed package profiles.
- `01_core_code/rev04_solve_core_lp.m`
  - Main hourly LP.
  - Previously selected fixed package profiles through `P.profile_MW * x`.
  - Keeps province-level BESS, VRB, H2, P2H, shaped-delivery, frontier,
    diagnostic slack, and dispatch tie-break logic.
- `01_core_code/rev04_advance_asset_state.m`
  - Converts one solved year into fixed cohorts used by later years.
- `01_core_code/rev04_refresh_rdu_state.m`
  - Rebuilds fixed profile, raw profile, fixed curtailment, fixed costs, and
    used site fractions from vintage cohorts.
- `04_project_bess_ramp_service/rev04_smooth_project_profile_ramp_lp.m`
  - Old per-package ramp smoothing LP. It is retained for reference but is no
    longer called by the main package-building path.

## Documentation Corrections and Implementation Choices

- SOC closure: the old child LP used `cfg.project_bess.daily_closure_h`, default
  24 hours. The unified LP therefore uses daily cyclic site-BESS SOC, not annual
  cyclic SOC.
- Site BESS VOM: the old child LP only used a small flow penalty while sizing
  BESS, but project-BESS engineering cost was stored as annualized capacity
  cost. This pass adds `cfg.project_bess.site_vom_USD_per_MWh`, default `0`, so
  operation cost is explicit and does not silently change the original economic
  accounting.
- Site curtailment bound: the old child LP had `curt <= raw_pu`. This pass
  migrates that as `site_curt(i,t) <= RawProfile(i,t) * x_i`, even though it was
  not emphasized in the checklist.
- Grid export upper bound: default is `pgrid(i,t) <= Cap_i * x_i`, matching the
  old child LP `grid <= 1 pu`. A config flag
  `cfg.project_bess.allow_grid_output_above_wind_capacity` can switch to
  `pgrid <= Cap_i*x_i + PsiteBESS_i`, but remains `false` by default.
- Performance risk: the unified LP adds roughly `5*T*N + 2*N` variables and
  multiple `T*N` sparse constraint blocks. Full `N=200` province-year runs may be
  much larger than the previous main LP. Smoke tests should keep
  `cfg.screen.max_packages_per_province_year` small before full runs.

## Constraint and Objective Changes

### Package generation

- Removed the main-path call to `rev04_smooth_project_profile_ramp_lp`.
- `P.profile_MW` is now set equal to `P.raw_profile_MW` for compatibility only.
- `P.annual_cost_USDyr` is now pure wind annualized cost.
- `P.project_bess_P_MW`, `P.project_bess_E_MWh`,
  `P.project_bess_annual_cost_USDyr`, and `P.project_curt_MWh` are initialized
  to zero and no longer contain pre-optimized values.

### New main LP variables

- `pgrid(i,t)`: site/package grid injection after site-side BESS.
- `site_ch(i,t)`: site-BESS charge.
- `site_dis(i,t)`: site-BESS discharge.
- `site_soc(i,t)`: site-BESS state of charge.
- `site_curt(i,t)`: explicit project-side wind curtailment.
- `site_bess_P(i)`: site-BESS power capacity.
- `site_bess_E(i)`: site-BESS energy capacity.

All are continuous LP variables.

### Main hourly balance

Old:

```text
 Pdel_t + CurtSys_t + Bch_t - Bdis_t + ... = Fixed_t + sum_i Pprofile(i,t)*x_i
```

New:

```text
 Pdel_t + CurtSys_t + Bch_t - Bdis_t + ... = Fixed_t + sum_i pgrid(i,t)
```

### Site energy balance

Added for every package and hour:

```text
pgrid(i,t) + site_ch(i,t) + site_curt(i,t) - site_dis(i,t)
= RawProfile(i,t) * x_i
```

### Site SOC

Added daily cyclic SOC, matching the old child LP:

```text
site_soc(i,t) - site_soc(i,prev_daily_t)
- eta_ch * site_ch(i,t) + site_dis(i,t)/eta_dis = 0
```

### Site capacity and linkage constraints

Added:

```text
site_ch(i,t) <= site_bess_P(i)
site_dis(i,t) <= site_bess_P(i)
site_soc(i,t) <= site_bess_E(i)
site_bess_E(i) = duration_h * site_bess_P(i)
site_bess_P(i) <= site_bess_power_max_ratio * Cap_i * x_i
site_bess_E(i) <= site_bess_energy_max_ratio * Cap_i * x_i
```

### Site ramp and grid capacity

Added:

```text
|pgrid(i,t) - pgrid(i,t-1)| <= ramp_i * Cap_i * x_i
pgrid(i,t) <= Cap_i * x_i
site_curt(i,t) <= RawProfile(i,t) * x_i
```

### Annual curtailment

Old:

```text
sum_t CurtSys_t + sum_i P.project_curt_MWh_i*x_i
<= gamma * (FixedRawMWh + sum_i RawMWh_i*x_i) - FixedProjectCurtMWh
```

New:

```text
sum_t CurtSys_t + sum_i,t site_curt(i,t)
- gamma * sum_i RawMWh_i*x_i
<= gamma * FixedRawMWh - FixedProjectCurtMWh
```

### Objective and frontier engineering cost

- Added site-BESS power and energy annualized capacity cost.
- Added optional site-BESS VOM cost through `site_vom_USD_per_MWh`, default `0`.
- Because these costs are included in `f_engineering`, frontier threshold mode
  also includes site-BESS capacity and optional VOM costs.

## Asset-State Changes

`rev04_advance_asset_state.m` now stores new wind cohorts using:

- `result.pgrid_MW(:,i)` for fixed future project output profile.
- `result.site_curt_MWh_by_pkg(i)` for fixed project-side curtailment.
- `result.site_bess_P_add_MW(i)` and `result.site_bess_E_add_MWh(i)` for
  project-side BESS capacity.
- `result.site_bess_annual_cost_USDyr_by_pkg(i)` for fixed project-BESS annual
  cost.

Fallback logic remains for older result objects that do not contain the new
fields.

## Verification Completed

### Static checks

- `checkcode` found no syntax errors in modified files.
- Main path no longer calls `rev04_smooth_project_profile_ramp_lp`; remaining
  reference is the old function file itself.

### Package-generation smoke test

Settings:

```text
province = Guangxi
year = 2025
max_packages_per_province_year = 3
```

Results:

```text
P_N=3
PROFILE_RAW_MAX_ABS=0
PROJECT_BESS_P_SUM=0
PROJECT_CURT_SUM=0
SMOOTH_STATUS=unified_lp
```

### Unified LP smoke test

Settings:

```text
province = Guangxi
year = 2025
case = S0
max_packages_per_province_year = 1
diagnostic_slack = true
solver = Gurobi
```

Results:

```text
SMOKE_FEASIBLE=1
SOLVER_STATUS=OPTIMAL
NPKG=1
MAX_EQ=1.55535e-06
MAX_INEQ=2.10847e-07
SITE_BAL=2.38397e-07
SITE_SOC=1.55535e-06
SITE_RAMP_VIOL=2.10847e-07
GRID_CAP_VIOL=0
SITE_CURT_BOUND_VIOL=0
PROJECT_BESS_P=134.208
PROJECT_CURT=2.76655e-05
```

### Asset recursion smoke test

Results:

```text
COHORTS=1
FIXED_PROFILE_SUM=577933
RESULT_GRID_DISPATCH=577933
FIXED_PROJECT_CURT=2.76655e-05
RESULT_SITE_CURT=2.76655e-05
ADD_BESS_POWER=134.214
PROJECT_BESS_P=134.208
```

## Gurobi 13.0.2 Upgrade

Installed and verified a parallel Gurobi 13.0.2 tree without overwriting the
old Gurobi 12.0.1 directory.

```text
installer = tools/Gurobi-13.0.2-win64.msi
installer_md5 = C641A997E0B38AE9C45E70983C8B3451
official_md5_match = true
new_GUROBI_HOME = D:\sloftware\gurobi1302\gurobi1302\win64
old_GUROBI_HOME = D:\sloftware\groubi\win64
license_file = C:\gurobi\gurobi.lic
```

MATLAB batch verification:

```text
WHICH_GUROBI=D:\sloftware\gurobi1302\gurobi1302\win64\matlab\gurobi.mexw64
Gurobi Optimizer version 13.0.2 build v13.0.2rc1
CPU = Intel Core i9-14900HX
Thread count = 24 physical cores, 32 logical processors
Threads = 32
STATUS=OPTIMAL
OBJ=1
```

User-level environment variables were updated so new shells and new MATLAB
sessions prefer Gurobi 13.0.2:

```text
GUROBI_HOME=D:\sloftware\gurobi1302\gurobi1302\win64
GRB_LICENSE_FILE=C:\gurobi\gurobi.lic
Path prepends D:\sloftware\gurobi1302\gurobi1302\win64\bin
```

MATLAB interface setup was also run from the new `matlab` directory and
persisted with `savepath`:

```text
gurobi_setup = installed
savepath_status = 0
which_gurobi = D:\sloftware\gurobi1302\gurobi1302\win64\matlab\gurobi.mexw64
```

Machine-level environment updates were not permitted by Windows registry
permissions in this Codex session, so project code now performs its own solver
path initialization. Added `rev04_configure_gurobi.m` and called it from
`rev04_run_monthlyband_experiment.m`.

Clean-process project helper verification:

```text
BEFORE_HOME=D:\sloftware\groubi\win64
AFTER_HOME=D:\sloftware\gurobi1302\gurobi1302\win64
WHICH_GUROBI=D:\sloftware\gurobi1302\gurobi1302\win64\matlab\gurobi.mexw64
STATUS=OPTIMAL
OBJ=1
```

`run_unified_lp_guangdong_pkg200.m` now prefers the Gurobi 13.0.2 installation
when present, falls back to the old Gurobi 12 directory only if needed, and sets
`opts.solver_threads` from `NUMBER_OF_PROCESSORS` so the local 32 logical CPUs
are passed to Gurobi.

## Guangdong pkg200 Run Status

The first full Guangdong `max_packages_per_province_year = 200` run was started
before the Gurobi 13 upgrade. It reached LP assembly for Guangdong 2025, but did
not produce a solve completion line.

```text
log_stdout = 01_core_code/outputs_monthlyband_01/logs/guangdong_pkg200_20260619_183642.out.log
log_stderr = 01_core_code/outputs_monthlyband_01/logs/guangdong_pkg200_20260619_183642.err.log
last_stdout = Rev04 Guangdong 2025: assembled 170.78s
stderr = ERROR: MATLAB error Exit Status: 0x00000001
```

No full-path scientific result should be interpreted from this aborted run. Per
the user instruction on 2026-06-19, do not start a new `pkg200` full run unless
explicitly requested later.

## A-Scope Model and Performance Fixes

This pass initially handled only the A-scope model/performance fixes. The
B-scope Gurobi 13 benchmark parameter surface was added in the follow-up pass;
see the benchmark section below.

### Constraint and objective changes

- Migrated `cfg.project_bess.flow_penalty` into the unified LP site-BESS
  objective:

```text
f(site_ch)  += flow_penalty
f(site_dis) += flow_penalty + site_vom_USD_per_MWh
```

- Added optional linear daily-cycle constraints, disabled by default:

```text
cfg.project_bess.enforce_max_cycles_per_day = false
0.5 * sum_day(site_ch + site_dis) <= max_cycles_per_day * site_bess_E
```

- Rebuilt the annual curtailment constraint with one triplet sparse
  construction rather than assigning the very long `idx.site_curt` slice into a
  single sparse row.

- Added LP-size diagnostics after matrix assembly and stored them in
  `result.lp_size`.

### Configuration and QA changes

- Updated revision and project-BESS mode:

```text
cfg.revision = rev04_unified_lp_site_bess_gurobi13
cfg.project_bess.mode = unified_lp
cfg.project_bess.ramp_cache_enable = false
```

- `qa_project_bess_ramp.csv` no longer uses `P.post_ramp_max` or
  `P.post_ramp_p95` as core QA fields. It now reports unified-LP diagnostics:
  `grid_ramp_violation_max_MW`, `grid_ramp_max_MW_per_h`,
  `site_energy_balance_max_abs`, `site_soc_residual_max_abs`,
  `site_grid_capacity_violation_max_MW`, and
  `site_curtailment_bound_violation_max_MW`.

- Unified-LP runs default to `resume_completed_lp = false` unless explicitly
  overridden. If resume is requested, stale results lacking `pgrid_MW`,
  `site_bess_P_add_MW`, or `lp_size` are ignored and recomputed.

- Package screening remains unchanged by default. Added a documented optional
  metric, `raw_lcoe_plus_ramp_penalty`, for explicit sensitivity tests only.

### A-scope smoke tests

Default daily-cycle switch off:

```text
command = rev04_run_monthlyband_experiment('Guangxi','S0',2025,opts)
max_packages_per_province_year = 1
diagnostic_slack = true
delivery_mode = monthly_band
solver = Gurobi 13.0.2 barrier
solver_threads = 4
status = OPTIMAL
annual_constraints = 0.47 s
assembled = 0.51 s
solved = 3.44 s
nvar = 122677
Aeq = 43801 x 122677, nnz = 209074
A = 131432 x 122677, nnz = 322987
site_energy_balance_max_abs = 2.77601583321e-06
site_soc_residual_max_abs = 1.49780099498e-06
grid_ramp_violation_max_MW = 9.75248042323e-07
```

`rev04_validate_result` executed successfully on this smoke result. Expected
non-formal-test limitations:

```text
pass = 0
shape_coverage = 0
max_eq_residual = 2.7760e-06
max_ineq_residual = 9.7525e-07
site ramp/grid capacity/curtailment bound checks = pass
```

This smoke is only a code-path validation because `diagnostic_slack = true` and
only one package is retained.

Optional daily-cycle switch on:

```text
cfg.project_bess.enforce_max_cycles_per_day = true
status = OPTIMAL
A_rows = 184353
A_nnz = 481020
site_energy_balance_max_abs = 1.36523e-07
```

### Gurobi 13 GPU boundary

Official Gurobi 13 documentation says GPU use is controlled by `PDHGGPU=1`,
requires `Method=6` for PDHG, and only works if the Gurobi build and hardware
support GPU execution. Gurobi 13.0 supported GPU platforms are `linux64` and
`armlinux64` with NVIDIA hardware. The local `win64` installation can test
Gurobi 13 CPU barrier/simplex/PDHG, but not true GPU PDHG.

## B-Scope Solver Parameter Support

Added explicit Rev04 solver controls for Gurobi 13 benchmark runs:

```text
solver_output_flag
solver_threads
solver_method
solver_crossover
solver_time_limit_s
solver_numeric_focus
solver_presolve
solver_predual
solver_presparsify
solver_aggregate
solver_scaleflag
solver_barconvtol
solver_barhomogeneous
solver_pdhg_convtol
solver_pdhg_abstol
solver_pdhg_reltol
solver_pdhg_iterlimit
solver_pdhg_gpu
solver_log_to_file
solver_log_dir
```

`rev04_solve_core_lp.m` now records Gurobi parameters, solve runtime, LP size,
and per-stage log files. On Windows, `Method=6` with nonzero `PDHGGPU` is forced
back to `PDHGGPU=0` because this local `win64` installation cannot run true GPU
PDHG.

Added benchmark helpers:

```text
run_gurobi13_pkg50_benchmark.m
run_gurobi13_pkg50_benchmark_batch.m
```

The current benchmark wrapper is useful for exploratory runs, but it still
needs better failure telemetry: if `rev04_run_monthlyband_experiment` throws on
an infeasible or time-limited solve, the benchmark summary currently loses the
partial result details unless they are recovered from the output directory and
Gurobi log.

## Guangdong Stage-1 Baselines

Both Guangdong `S0/2025/pkg20` A-scope baselines solved to `OPTIMAL`.

| run | delivery mode | solver time | LP size | max eq residual | max ineq residual | engineering LCOE |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| `stage1_a_pkg20_monthly_band__Guangdong` | `monthly_band` | 97.92 s | `nvar=954904`, `Aeq nnz=1856934`, `A nnz=3135862` | `3.3159e-06` | `1.4548e-06` | 105.7701 USD/MWh |
| `stage1_a_pkg20_asymmetric__Guangdong` | `monthly_hourly_band_asymmetric` | 130.96 s | `nvar=954904`, `Aeq nnz=1856934`, `A nnz=3153382` | `1.6404e-06` | `7.1001e-07` | 110.6482 USD/MWh |

The asymmetric hourly band adds 17,520 inequality nonzeros/rows relative to the
monthly-band run and increases solve time by about 34%. This is measurable but
smaller than the package-count scaling observed in `pkg50`.

## Partial Guangdong pkg50 Benchmark

Benchmark command context:

```text
province = Guangdong
scenario = S0
year = 2025
max_packages_per_province_year = 50
delivery_mode = monthly_hourly_band_asymmetric
dispatch_tiebreak_enable = false
solver_threads = 16
solver_time_limit_s = 1800
summary = 01_core_code/outputs_monthlyband_01/benchmark_gurobi13_pkg50/benchmark_summary.csv
```

Completed records:

| benchmark | status | runtime | method | crossover | LP size | key diagnostics |
| --- | --- | ---: | ---: | ---: | --- | --- |
| `barrier_baseline` | `OPTIMAL` | 536.24 s | 2 | 0 | `nvar=2268994`, `Aeq nnz=4463660`, `A nnz=7599648` | `max_eq=1.23e-06`, `max_ineq=3.20e-10`, LCOE 62.0969 USD/MWh |
| `auto` | `OPTIMAL` | 980.88 s | -1 | -1 | same | `max_eq=1.04e-07`, `max_ineq=4.02e-09`, LCOE 62.0969 USD/MWh |
| `dual_simplex` | `TIME_LIMIT` | 1800.01 s | 1 | 0 | same assembled LP | no feasible solution accepted by runner |

Gurobi log interpretation:

- All three completed groups reported a large matrix coefficient range warning:
  matrix coefficients approximately `[2e-09, 8e+03]`.
- Presolve removed only about 154k rows and 124k columns from a 4.06M-row,
  2.27M-column LP, so the model remains very large after presolve.
- `barrier_baseline` solved with barrier in 197 iterations and 533.81 s.
- `auto` selected barrier but also ran crossover. Barrier itself took 628.62 s;
  crossover added 346.03 s without changing the objective meaningfully.
- `dual_simplex` reached 1,024,366 iterations and stopped at the 1800 s time
  limit with large remaining primal infeasibility. It should not be used for
  this formulation at `pkg50`.
- `pdhg_cpu` and `aggressive_barrier` do not have valid records in this run.
  The wrapper printed `[BenchmarkStart] pdhg_cpu`, but no
  `bench_pkg50_04_pdhg_cpu__Guangdong` output directory or Gurobi log was
  created.

No new benchmark was started after the user requested on 2026-06-20 to stop
further testing and analyze existing records.

## Next Optimization Direction

Use `Method=2`, `Crossover=0`, and file logging as the current default for
large Rev04 unified LP runs. Do not use `Method=1` dual simplex on `pkg50+`
unless a short diagnostic time limit is explicitly desired.

Priority fixes before any larger run:

1. Add failure-tolerant benchmark telemetry. A time-limited solve should still
   write `solver_status`, runtime, LP size, objective bound if available, and
   Gurobi log path into the benchmark summary.
2. Run benchmark groups in separate MATLAB processes. This isolates any
   Gurobi/MATLAB failure and releases memory between parameter groups.
3. Add LP scaling diagnostics before solving. The coefficient range warning is
   now a real bottleneck signal. Record nonzero coefficient histograms for
   `Aeq`, `A`, and `f`, and identify rows/columns creating coefficients below
   about `1e-8`.
4. Rescale numerically weak rows and objective units while preserving scientific
   output units. Annual energy and curtailment rows are likely candidates
   because they mix hourly MW decisions with annual energy totals.
5. Treat package count as the main scaling lever. Going from `pkg20` to `pkg50`
   increased variables and constraint nonzeros by about 2.4x, while solve time
   increased about 4.1x relative to the `pkg20` asymmetric run.
6. Keep `pkg50` as the next meaningful development target. Do not restart
   `pkg200` until `pkg50` has stable telemetry, scaling diagnostics, and a
   reduced set of validated solver settings.

## Remaining Checks Before Full Scientific Runs

- Run a small path with at least two years to verify fixed project output
  propagates correctly after asset replacement.
- Keep `pkg5` or `pkg10` as smoke-test sizes for future structural edits, but
  use the completed `pkg20` and partial `pkg50` records above as the current
  performance baseline.
- Decide whether project-side site BESS should have nonzero VOM in formal
  economics. Current default preserves the old capacity-cost-only project-BESS
  accounting.
- If strict `1e-6` residual gates are required, test crossover only on a small
  smoke case first. The `pkg50` `auto` run shows crossover can add hundreds of
  seconds, so it should not be enabled by default for large runs.
