function out = run_guangdong_pkg200_2025_fullcheck()
%RUN_GUANGDONG_PKG200_2025_FULLCHECK Formal Guangdong pkg200 feasibility check.
% Runs Guangdong/S0/2025 with the full formal LP constraints and no diagnostic
% slack, using a conservative automatic thread policy for local responsiveness.

repo_root = fileparts(mfilename('fullpath'));
cd(repo_root);
add_source_paths(repo_root);
try
    maxNumCompThreads('automatic');
catch
end

cfg0 = rev04_default_config();
summary_dir = fullfile(cfg0.output_root, 'benchmark_guangdong_pkg200_2025_fullcheck');
if ~isfolder(summary_dir), mkdir(summary_dir); end

run_id = char(datetime('now', 'Format', 'yyyyMMdd_HHmmss'));
summary_path = fullfile(summary_dir, sprintf('fullcheck_%s.csv', run_id));

opts = struct();
opts.run_label = sprintf('fullcheck_guangdong_pkg200_2025_%s', run_id);
opts.verbose = true;
opts.delivery_mode = 'monthly_hourly_band_asymmetric';
opts.max_packages_per_province_year = 200;
opts.max_packages_years = 2025;
opts.resume_completed_lp = false;
opts.diagnostic_slack = false;
opts.smooth_second_stage = false;
opts.dispatch_tiebreak_enable = false;
opts.compare_no_tiebreak = false;
opts.solver_method = 2;
opts.solver_crossover = 0;
opts.solver_time_limit_s = 7200;
opts.solver_output_flag = 1;
opts.solver_log_to_file = true;
opts.solver_threads = choose_conservative_threads();

fprintf('[FullCheckStart] Guangdong S0 2025 pkg200 run_id=%s threads=%d\n', run_id, opts.solver_threads);
fprintf('[FullCheckConfig] diagnostic_slack=0 dispatch_tiebreak=0 smooth_second_stage=0 resume=0 method=2 crossover=0\n');
wall_clock = tic;
run_out = rev04_run_monthlyband_experiment("Guangdong", "S0", 2025, opts);
wall_runtime_s = toc(wall_clock);

result_file = fullfile(run_out.output_dir, 'lp_results', 'result_S0_Guangdong_2025.mat');
S = load(result_file, 'r');
r = S.r;
row = fullcheck_row(run_id, run_out.output_dir, result_file, r, wall_runtime_s, opts);
writetable(row, summary_path);

out = struct('summary',row,'summary_path',summary_path,'output_dir',run_out.output_dir, ...
    'result_file',result_file,'run_output',run_out);
fprintf('[FullCheckComplete] status=%s feasible=%d wall=%.2fs solver=%.2fs output_dir=%s\n', ...
    string(r.solver.status), logical(r.feasible), wall_runtime_s, scalar_field(r,'solver_runtime_s'), run_out.output_dir);
fprintf('[FullCheckSummary] %s\n', summary_path);
end

function add_source_paths(repo_root)
dirs = {'01_core_code','02_inputs_initialization','03_cost_learning', ...
    '04_project_bess_ramp_service','05_results_qa','06_other_runners', ...
    '07_economic_frontier_milestone_d'};
for i = 1:numel(dirs)
    addpath(fullfile(repo_root, dirs{i}));
end
end

function n = choose_conservative_threads()
logical_threads = str2double(getenv('NUMBER_OF_PROCESSORS'));
if ~isfinite(logical_threads) || logical_threads < 1
    logical_threads = maxNumCompThreads;
end
% Keep enough headroom for the desktop while still using the high-throughput
% barrier setting validated during pkg50/pkg200 tests.
n = min(16, max(4, floor(double(logical_threads) * 0.5)));
end

function row = fullcheck_row(run_id, output_dir, result_file, r, wall_runtime_s, opts)
row = table(string(run_id), string(output_dir), string(result_file), ...
    logical(opts.diagnostic_slack), logical(opts.dispatch_tiebreak_enable), logical(opts.smooth_second_stage), ...
    logical(r.feasible), string(r.solver.status), wall_runtime_s, scalar_field(r,'solver_runtime_s'), ...
    solver_param(r,'Method'), solver_param(r,'Crossover'), solver_param(r,'Threads'), ...
    lp_param(r,'nvar'), lp_param(r,'Aeq_rows'), lp_param(r,'Aeq_nnz'), ...
    lp_param(r,'A_rows'), lp_param(r,'A_nnz'), ...
    lp_param(r,'matrix_min_abs'), lp_param(r,'matrix_max_abs'), lp_param(r,'matrix_coeff_range'), ...
    lp_param(r,'matrix_tiny_coeff_count'), scaling_param(r,'objective_tiny_coeff_count'), ...
    lp_param(r,'objective_coeff_range'), lp_param(r,'delivery_scale_MWh'), lp_param(r,'curtailment_scale_MWh'), ...
    scalar_field(r,'max_eq_residual'), scalar_field(r,'max_ineq_residual'), ...
    scalar_field(r,'site_energy_balance_max_abs'), scalar_field(r,'site_soc_residual_max_abs'), ...
    scalar_field(r,'site_curt_implicit_negative_violation_max_MW'), ...
    scalar_field(r,'site_curtailment_bound_violation_max_MW'), ...
    scalar_field(r,'grid_ramp_violation_max_MW'), ...
    scalar_field(r,'engineering_LCOE_USD_per_MWh'), scalar_field(r,'wind_cap_add_MW')/1000, ...
    scalar_field(r,'project_bess_P_add_MW')/1000, scalar_field(r,'project_bess_E_add_MWh')/1000, ...
    scalar_field(r,'curtailment_rate'), scalar_field(r,'delivery_MWh')/max(scalar_field(r,'Econtract_MWh'), eps), ...
    cost_param(r,'MonthlyBandDelta'), cost_param(r,'HourlyBandDeltaUp'), cost_param(r,'HourlyBandDeltaLow'), ...
    cost_param(r,'ProjectBESSSiteVOM_USD_per_MWh'), cost_param(r,'ProjectBESSSiteFlowPenalty_USD_per_MWh'), ...
    'VariableNames',{'run_id','output_dir','result_file','diagnostic_slack','dispatch_tiebreak', ...
    'smooth_second_stage','feasible','solver_status','wall_runtime_s','solver_runtime_s', ...
    'solver_method','solver_crossover','solver_threads','lp_nvar','lp_aeq_rows','lp_aeq_nnz', ...
    'lp_a_rows','lp_a_nnz','matrix_min_abs','matrix_max_abs','matrix_coeff_range', ...
    'matrix_tiny_coeff_count','objective_tiny_coeff_count','objective_coeff_range', ...
    'delivery_scale_MWh','curtailment_scale_MWh','max_eq_residual','max_ineq_residual', ...
    'site_energy_balance_max_abs','site_soc_residual_max_abs', ...
    'site_curt_implicit_negative_violation_max_MW','site_curtailment_bound_violation_max_MW', ...
    'grid_ramp_violation_max_MW','engineering_LCOE_USD_per_MWh','WindAdd_GW', ...
    'ProjectBESSAdd_GW','ProjectBESSAdd_GWh','CurtailmentRate','DeliveryToContract', ...
    'MonthlyBandDelta','HourlyBandDeltaUp','HourlyBandDeltaLow', ...
    'ProjectBESSSiteVOM_USD_per_MWh','ProjectBESSSiteFlowPenalty_USD_per_MWh'});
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

function v = scaling_param(r, name)
v = NaN;
if isfield(r,'lp_scaling') && isfield(r.lp_scaling, name)
    v = r.lp_scaling.(name);
end
end

function v = cost_param(r, name)
v = NaN;
if isfield(r,'cost_params') && isfield(r.cost_params, name)
    x = r.cost_params.(name);
    if ~isempty(x), v = double(x(1)); end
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
