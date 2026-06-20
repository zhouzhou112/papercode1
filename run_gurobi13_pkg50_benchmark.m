function out = run_gurobi13_pkg50_benchmark()
%RUN_GUROBI13_PKG50_BENCHMARK Sequential Gurobi 13 parameter benchmark.
% Runs Guangdong/S0/2025 with 50 retained packages for five solver settings.

repo_root = fileparts(mfilename('fullpath'));
cd(repo_root);
addpath(genpath(repo_root));

cfg0 = rev04_default_config();
summary_dir = fullfile(cfg0.output_root, 'benchmark_gurobi13_pkg50');
if ~isfolder(summary_dir), mkdir(summary_dir); end
summary_path = fullfile(summary_dir, 'benchmark_summary.csv');

base = struct();
base.verbose = true;
base.max_packages_per_province_year = 50;
base.max_packages_years = 2025;
base.resume_completed_lp = false;
base.dispatch_tiebreak_enable = false;
base.delivery_mode = 'monthly_hourly_band_asymmetric';
base.solver_threads = 16;
base.solver_time_limit_s = 1800;
base.solver_output_flag = 1;
base.solver_log_to_file = true;

bench = struct([]);
bench(end+1).name = 'barrier_baseline';
bench(end).opts = struct('solver_method',2,'solver_crossover',0, ...
    'solver_presolve',-1,'solver_predual',-1,'solver_presparsify',-1);
bench(end+1).name = 'auto';
bench(end).opts = struct('solver_method',-1,'solver_crossover',-1);
bench(end+1).name = 'dual_simplex';
bench(end).opts = struct('solver_method',1,'solver_crossover',0);
bench(end+1).name = 'pdhg_cpu';
bench(end).opts = struct('solver_method',6,'solver_crossover',0, ...
    'solver_pdhg_convtol',1e-6,'solver_pdhg_abstol',1e-6, ...
    'solver_pdhg_reltol',1e-6,'solver_pdhg_gpu',0);
bench(end+1).name = 'aggressive_barrier';
bench(end).opts = struct('solver_method',2,'solver_crossover',0, ...
    'solver_presolve',2,'solver_predual',2,'solver_presparsify',2, ...
    'solver_barconvtol',1e-8);

rows = struct([]);
for k = 1:numel(bench)
    opts = base;
    opts.run_label = sprintf('bench_pkg50_%02d_%s', k, bench(k).name);
    fn = fieldnames(bench(k).opts);
    for j = 1:numel(fn)
        opts.(fn{j}) = bench(k).opts.(fn{j});
    end
    fprintf('[BenchmarkStart] %s\n', bench(k).name);
    try
        run_out = rev04_run_monthlyband_experiment("Guangdong","S0",2025,opts);
        result_file = fullfile(run_out.output_dir, 'lp_results', 'result_S0_Guangdong_2025.mat');
        S = load(result_file, 'r');
        rows = [rows; benchmark_row(bench(k).name, run_out.output_dir, S.r, "")]; %#ok<AGROW>
        fprintf('[BenchmarkComplete] %s status=%s runtime=%.2fs\n', ...
            bench(k).name, string(S.r.solver.status), scalar_field(S.r,'solver_runtime_s'));
    catch ME
        rows = [rows; benchmark_error_row(bench(k).name, ME)]; %#ok<AGROW>
        fprintf(2, '[BenchmarkError] %s: %s\n', bench(k).name, ME.message);
    end
    writetable(struct2table(rows), summary_path);
end

out = struct('summary',struct2table(rows),'summary_path',summary_path,'summary_dir',summary_dir);
fprintf('[BenchmarkSummary] %s\n', summary_path);
end

function row = benchmark_row(name, output_dir, r, error_message)
row = benchmark_error_template(name);
row.ok = true;
row.output_dir = string(output_dir);
row.error_message = string(error_message);
row.feasible = logical(r.feasible);
row.solver_status = string(r.solver.status);
row.solver_runtime_s = scalar_field(r,'solver_runtime_s');
row.solver_method = solver_param(r,'Method');
row.solver_crossover = solver_param(r,'Crossover');
row.solver_threads = solver_param(r,'Threads');
row.solver_presolve = solver_param(r,'Presolve');
row.solver_predual = solver_param(r,'PreDual');
row.solver_presparsify = solver_param(r,'PreSparsify');
row.solver_pdhg_gpu = solver_param(r,'PDHGGPU');
row.lp_nvar = lp_param(r,'nvar');
row.lp_aeq_rows = lp_param(r,'Aeq_rows');
row.lp_aeq_nnz = lp_param(r,'Aeq_nnz');
row.lp_a_rows = lp_param(r,'A_rows');
row.lp_a_nnz = lp_param(r,'A_nnz');
row.max_eq_residual = scalar_field(r,'max_eq_residual');
row.max_ineq_residual = scalar_field(r,'max_ineq_residual');
row.site_energy_balance_max_abs = scalar_field(r,'site_energy_balance_max_abs');
row.site_soc_residual_max_abs = scalar_field(r,'site_soc_residual_max_abs');
row.grid_ramp_violation_max_MW = scalar_field(r,'grid_ramp_violation_max_MW');
row.site_grid_capacity_violation_max_MW = scalar_field(r,'site_grid_capacity_violation_max_MW');
row.site_curtailment_bound_violation_max_MW = scalar_field(r,'site_curtailment_bound_violation_max_MW');
row.engineering_LCOE_USD_per_MWh = scalar_field(r,'engineering_LCOE_USD_per_MWh');
if isfield(r,'solver') && isfield(r.solver,'log_file')
    row.gurobi_log_file = string(r.solver.log_file);
end
end

function row = benchmark_error_row(name, ME)
row = benchmark_error_template(name);
row.error_message = string(ME.message);
end

function row = benchmark_error_template(name)
row = struct();
row.benchmark = string(name);
row.ok = false;
row.output_dir = "";
row.error_message = "";
row.feasible = false;
row.solver_status = "";
row.solver_runtime_s = NaN;
row.solver_method = NaN;
row.solver_crossover = NaN;
row.solver_threads = NaN;
row.solver_presolve = NaN;
row.solver_predual = NaN;
row.solver_presparsify = NaN;
row.solver_pdhg_gpu = NaN;
row.lp_nvar = NaN;
row.lp_aeq_rows = NaN;
row.lp_aeq_nnz = NaN;
row.lp_a_rows = NaN;
row.lp_a_nnz = NaN;
row.max_eq_residual = NaN;
row.max_ineq_residual = NaN;
row.site_energy_balance_max_abs = NaN;
row.site_soc_residual_max_abs = NaN;
row.grid_ramp_violation_max_MW = NaN;
row.site_grid_capacity_violation_max_MW = NaN;
row.site_curtailment_bound_violation_max_MW = NaN;
row.engineering_LCOE_USD_per_MWh = NaN;
row.gurobi_log_file = "";
end

function v = solver_param(r, name)
v = NaN;
if isfield(r,'solver_params_used') && isfield(r.solver_params_used, name)
    v = r.solver_params_used.(name);
end
end

function v = lp_param(r, name)
v = NaN;
if isfield(r,'lp_size') && isfield(r.lp_size, name)
    v = r.lp_size.(name);
end
end

function v = scalar_field(r, name)
v = NaN;
if isfield(r,name)
    x = r.(name);
    if ~isempty(x)
        v = double(x(1));
    end
end
end
