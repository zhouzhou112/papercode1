function out = run_guangdong_pkg200_2025_benchmark()
%RUN_GUANGDONG_PKG200_2025_BENCHMARK Single-case Guangdong pkg200 benchmark.
% Runs Guangdong/S0/2025 with 200 retained packages and writes one summary row.

repo_root = fileparts(mfilename('fullpath'));
cd(repo_root);
addpath(genpath(repo_root));
try
    maxNumCompThreads('automatic');
catch
end

cfg0 = rev04_default_config();
summary_dir = fullfile(cfg0.output_root, 'benchmark_guangdong_pkg200_2025');
if ~isfolder(summary_dir), mkdir(summary_dir); end

run_id = char(datetime('now', 'Format', 'yyyyMMdd_HHmmss'));
summary_path = fullfile(summary_dir, sprintf('benchmark_%s.csv', run_id));

opts = struct();
opts.run_label = sprintf('bench_guangdong_pkg200_2025_%s', run_id);
opts.verbose = true;
opts.delivery_mode = 'monthly_hourly_band_asymmetric';
opts.max_packages_per_province_year = 200;
opts.max_packages_years = 2025;
opts.resume_completed_lp = false;
opts.dispatch_tiebreak_enable = false;
opts.solver_method = 2;
opts.solver_crossover = 0;
opts.solver_time_limit_s = 7200;
opts.solver_output_flag = 1;
opts.solver_log_to_file = true;

solver_threads = str2double(getenv('NUMBER_OF_PROCESSORS'));
if ~isfinite(solver_threads) || solver_threads < 1
    solver_threads = maxNumCompThreads;
end
opts.solver_threads = max(1, floor(solver_threads));

fprintf('[BenchmarkStart] Guangdong S0 2025 pkg200 run_id=%s threads=%d\n', run_id, opts.solver_threads);
wall_clock = tic;
run_out = rev04_run_monthlyband_experiment("Guangdong", "S0", 2025, opts);
wall_runtime_s = toc(wall_clock);

result_file = fullfile(run_out.output_dir, 'lp_results', 'result_S0_Guangdong_2025.mat');
S = load(result_file, 'r');
r = S.r;
row = benchmark_row(run_id, run_out.output_dir, result_file, r, wall_runtime_s);
writetable(row, summary_path);

out = struct('summary',row,'summary_path',summary_path,'output_dir',run_out.output_dir, ...
    'result_file',result_file,'run_output',run_out);
fprintf('[BenchmarkComplete] status=%s feasible=%d wall=%.2fs solver=%.2fs output_dir=%s\n', ...
    string(r.solver.status), logical(r.feasible), wall_runtime_s, scalar_field(r,'solver_runtime_s'), run_out.output_dir);
fprintf('[BenchmarkSummary] %s\n', summary_path);
end

function row = benchmark_row(run_id, output_dir, result_file, r, wall_runtime_s)
row = table(string(run_id), string(output_dir), string(result_file), logical(r.feasible), ...
    string(r.solver.status), wall_runtime_s, scalar_field(r,'solver_runtime_s'), ...
    solver_param(r,'Method'), solver_param(r,'Crossover'), solver_param(r,'Threads'), ...
    lp_param(r,'nvar'), lp_param(r,'Aeq_rows'), lp_param(r,'Aeq_nnz'), ...
    lp_param(r,'A_rows'), lp_param(r,'A_nnz'), ...
    scalar_field(r,'max_eq_residual'), scalar_field(r,'max_ineq_residual'), ...
    scalar_field(r,'site_energy_balance_max_abs'), scalar_field(r,'site_soc_residual_max_abs'), ...
    scalar_field(r,'site_curt_implicit_negative_violation_max_MW'), ...
    scalar_field(r,'site_curtailment_bound_violation_max_MW'), ...
    scalar_field(r,'grid_ramp_violation_max_MW'), ...
    scalar_field(r,'engineering_LCOE_USD_per_MWh'), ...
    'VariableNames',{'run_id','output_dir','result_file','feasible','solver_status', ...
    'wall_runtime_s','solver_runtime_s','solver_method','solver_crossover','solver_threads', ...
    'lp_nvar','lp_aeq_rows','lp_aeq_nnz','lp_a_rows','lp_a_nnz', ...
    'max_eq_residual','max_ineq_residual','site_energy_balance_max_abs', ...
    'site_soc_residual_max_abs','site_curt_implicit_negative_violation_max_MW', ...
    'site_curtailment_bound_violation_max_MW','grid_ramp_violation_max_MW', ...
    'engineering_LCOE_USD_per_MWh'});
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
