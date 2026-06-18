clear; clc;
% %%
% S = load('inner_inputs_2016_v2.mat');
% string(S.inner.demand.prov_names)
%%
cfg = struct();
cfg.IN_MAT = 'inner_inputs_2016_v3.mat';
cfg.scenario = "mid";
cfg.year_start = 2025;
cfg.year_end   = 2050;

% 全沿海省份：resolve_prov_list_local 中 cfg.prov_list=[] 表示运行全部省份。
% 如果只跑单省测试，再改成 "Zhejiang" 或 "Guangxi"。
cfg.prov_list = "Guangxi";  
cfg.verbose = true;

% 项目侧 BESS 爬坡约束
cfg.ramp_rate_site = 0.020;
cfg.site_bess_soc_closure_hours = 24; % short-duration project smoothing; daily cyclic

% 不要设置 cfg.absorb.alpha，让模型读取 prep 里保存的动态 alpha。
cfg.absorb = struct();
cfg.absorb.alpha = [];
cfg.absorb.enable = false;

cfg.delivery = struct();
cfg.delivery.mode = "deliverable_product_curve";
cfg.delivery.shape_type = "load_following";
cfg.delivery.enable_curtailment_cap = true;
cfg.delivery.curtailment_cap_frac = 0.10;
cfg.delivery.lambda_curtail_USD_per_MWh = 50;
cfg.delivery.enable_dev_pos_cap = false;
cfg.delivery.dev_pos_cap_frac = 0.30;
cfg.delivery.lambda_shape_pos_USD_per_MWh = 0;
cfg.delivery.lambda_shape_neg_USD_per_MWh = 0;
cfg.delivery.enforce_hourly_shape_exact = false;
cfg.delivery.lambda_shape_short_USD_per_MWh = 1000;
cfg.delivery.lambda_shape_over_USD_per_MWh = 100;
cfg.delivery.scale_shape_penalty_by_beta = true;
cfg.delivery.shape_credit_min_frac = 0.80;
cfg.delivery.lambda_credit_gap_USD_per_MWh = 1000;
cfg.delivery.lambda_shape_quality_slack_USD_per_MWh = 1000;
cfg.delivery.enable_excess_cap = true;
cfg.delivery.excess_cap_frac = 0.10;
cfg.delivery.lambda_excess_overcap_USD_per_MWh = 1000;
cfg.delivery.keep_legacy_Pabsorb_field = true;

cfg.sys_bess = struct();
cfg.sys_bess.enabled = true;
cfg.sys_bess.duration_h = 2;
cfg.sys_bess.RTE = 0.90;
cfg.sys_bess.enable_daily_soc_closure = true;
cfg.sys_bess.soc_closure_hours = 24; % hourly/intraday shaping; daily cyclic
cfg.sys_bess.enable_throughput_cap = true;
cfg.sys_bess.max_cycles_per_day = 1.0;

cfg.vrb = struct();
cfg.vrb.external_learning_mode = "modest_15pct_2050";
cfg.vrb.external_factor_years = [2025 2030 2035 2040 2045 2050];
cfg.vrb.external_factor_values = [1.00 0.97 0.94 0.90 0.87 0.85];
cfg.vrb.enable_power_cap = false;
cfg.vrb.enable_72h_soc_closure = true;
cfg.vrb.soc_closure_hours = 72; % main case: cross-day balancing; use 168h for sensitivity
cfg.vrb.enable_throughput_cap = true;
cfg.vrb.max_cycles_per_day = 1.0;

% H2 外层一体化与月度责任爬坡设置
if ~isfield(cfg, 'h2') || isempty(cfg.h2) || ~isstruct(cfg.h2)
    cfg.h2 = struct();
end
cfg.h2.enable = true;
cfg.h2.separate_monthly_lp = false;
cfg.h2.enable_monthly_credit_target = false;

% H2 技术最早可用年份：只是技术门槛，不代表月度责任满强度
cfg.h2.start_year = 2030;

% 月度目标分配方式
cfg.h2.target_alloc = "load_share";

% 月度缺口基准惩罚
% 实际有效惩罚 = 该值 × shape_weight
cfg.h2.lambda_monthly_deficit_USD_per_MWh = 1e5;
cfg.h2.enable_monthly_direction_gate = true;
cfg.h2.monthly_direction_gate_deadband_share = 0.01;
cfg.h2.monthly_direction_gate_neutral_mode = "zero";
cfg.h2.monthly_direction_gate_ref_method = "fixed_plus_unique_screened_candidates";
cfg.h2.enforce_implied_hourly_dis_power_cap = true;
cfg.h2.implied_hourly_dis_power_cap_tol_MW = 1e-6;

% 月度责任强度驱动方式：推荐用海风渗透率 rho，而不是年份
cfg.h2.monthly_shape_driver = "rho";
% 渗透率爬坡阈值
cfg.h2.rho_shape_start = 0.05;
cfg.h2.rho_shape_full  = 0.20;
cfg.h2.beta_shape_min = 0.25;
cfg.h2.beta_shape_max = 1.00;

% 兜底年份爬坡：仅在 rho 无法读取时使用
cfg.h2.monthly_shape_years  = [2025 2030 2035 2040 2045 2050];
cfg.h2.monthly_shape_weight = [0.25 0.45 0.60 0.75 0.90 1.00];

% Delivery-product responsibility configuration. These are the primary
% fields used by new code and outputs.
cfg.delivery.monthly_shape_driver = cfg.h2.monthly_shape_driver;
cfg.delivery.rho_shape_start = cfg.h2.rho_shape_start;
cfg.delivery.rho_shape_full = cfg.h2.rho_shape_full;
cfg.delivery.beta_shape_min = cfg.h2.beta_shape_min;
cfg.delivery.beta_shape_max = cfg.h2.beta_shape_max;
cfg.delivery.lambda_monthly_deficit_USD_per_MWh = cfg.h2.lambda_monthly_deficit_USD_per_MWh;

% Legacy aliases: monthly-shape delivery responsibility fields were
% historically placed under cfg.h2. New code should use cfg.delivery.*.

% 年度最终交付软上限：
% cap_frac = 0.15 表示允许 E_final <= 1.15 * Etarget；
% 超过这部分的电量进入 excess_overcap，并按 penalty 付成本。
cfg.excess.cap_frac = cfg.delivery.excess_cap_frac;
cfg.excess.penalty_USD_per_MWh = cfg.delivery.lambda_excess_overcap_USD_per_MWh;

% ---------- 正式 robust solver 设置 ----------
cfg.lp = struct();
cfg.lp.use_gurobi_if_available = true;
cfg.lp.solver = ""; % Nonempty manual value overrides automatic selection.
if strlength(string(cfg.lp.solver)) == 0
    if cfg.lp.use_gurobi_if_available && ~isempty(which('gurobi'))
        cfg.lp.solver = "gurobi";
    else
        cfg.lp.solver = "linprog";
    end
end
cfg.lp.retry_on_fail = true;
cfg.lp.primary_algorithm = "dual-simplex";
cfg.lp.fallback_algorithm = "interior-point";
cfg.lp.max_iterations = 2e5;
cfg.lp.constraint_tolerance = 1e-7;
cfg.lp.optimality_tolerance = 1e-7;

% 正式全沿海批量跑：关闭重型 debug。
cfg.lp.debug_on_fail = false;
cfg.lp.save_on_fail = false;

% 不打印所有省-年的 solver trials；仅 fallback/失败时提示。
cfg.lp.print_solver_trials = false;
cfg.lp.print_fallback_trials = true;

% ---------- 关闭浙江2035专用 debug ----------
cfg.debug_supply = false;
cfg.debug_slack  = false;
cfg.debug_supply_prov = "";
cfg.debug_supply_years = [];

cfg.debug = struct();
cfg.debug.fast_test = false;
cfg.debug.fast_test_keepN_eachMetric = 5;
cfg.debug.fast_test_save_results = false;
cfg.debug.test_mode = false;

% % 只诊断浙江 2035，不要全省全年打印
% cfg.debug_supply = true;
% cfg.debug_supply_prov = "Zhejiang";
% cfg.debug_supply_years = 2035;
% cfg.debug_slack = true;
% 
% cfg.lp.retry_on_fail = true;
% cfg.lp.debug_on_fail = false;
% cfg.lp.save_on_fail = false;
% cfg.lp.print_solver_trials = true;

% ============================================================
% 情景运行：S2 储能学习开启 + S0 储能学习关闭
% 说明：
% 1) S2 = storage learning，即储能成本内生学习；
% 2) S0 = no storage learning，即只冻结储能学习；
% 3) 如果你后续加入风电外生降本，S0 中也应保留风电外生降本，
%    这样 S0 vs S2 的差异才主要来自"储能学习"。
% ============================================================

run_all_learning_cases = true;  % true runs S0/S1/S2/S3; false runs S2 only

% Optional targeted QA/stability runner. It is inactive unless a
% REV03_TEST_* environment variable is set.
test_year = str2double(getenv('REV03_TEST_YEAR'));
test_year_start = str2double(getenv('REV03_TEST_YEAR_START'));
test_year_end = str2double(getenv('REV03_TEST_YEAR_END'));
test_keepn = str2double(getenv('REV03_TEST_KEEPN'));
test_gate = string(getenv('REV03_TEST_GATE'));
if isfinite(test_year) || isfinite(test_year_start) || isfinite(test_year_end) || isfinite(test_keepn) || strlength(test_gate) > 0
    cfg.debug.test_mode = true;
    cfg.prov_list = "Guangxi";
    if ~isfield(cfg,'screen') || ~isstruct(cfg.screen), cfg.screen = struct(); end
    if ~isfield(cfg.screen,'keepN_eachMetric'), cfg.screen.keepN_eachMetric = 150; end
    if isfinite(test_year), cfg.year_start = test_year; cfg.year_end = test_year; end
    if isfinite(test_year_start), cfg.year_start = test_year_start; end
    if isfinite(test_year_end), cfg.year_end = test_year_end; end
    if isfinite(test_keepn)
        cfg.screen.keepN_eachMetric = test_keepn;
    end
    if strlength(test_gate) > 0
        cfg.h2.enable_monthly_direction_gate = any(lower(test_gate) == ["true","1","on"]);
    end
    run_all_learning_cases = false;
    fprintf('[TARGETED TEST] Guangxi / %d-%d / S2 / keepN_eachMetric=%g / gate=%d\n', ...
        cfg.year_start, cfg.year_end, cfg.screen.keepN_eachMetric, cfg.h2.enable_monthly_direction_gate);
end

if cfg.debug.fast_test
    cfg.prov_list = "Guangxi";
    cfg.year_start = 2025;
    cfg.year_end = 2025;
    if ~isfield(cfg,'screen') || ~isstruct(cfg.screen)
        cfg.screen = struct();
    end
    cfg.screen.keepN_eachMetric = cfg.debug.fast_test_keepN_eachMetric;
    run_all_learning_cases = false;
    fprintf('[FAST TEST] Guangxi / 2025 / S2 / keepN_eachMetric=%d\n', ...
        cfg.screen.keepN_eachMetric);
end

if run_all_learning_cases
    cases = ["S0_no_learning", ...
             "S1_exogenous_only", ...
             "S2_exogenous_plus_endogenous", ...
             "S3_exogenous_plus_high_endogenous"];
else
    cases = "S2_exogenous_plus_endogenous";
end


%% ============================================================
%  运行前 QA：检查省-年 alpha、负荷、消纳窗口是否异常
% ============================================================

Sqa = load(cfg.IN_MAT, 'inner');
INqa = Sqa.inner;

if cfg.absorb.enable
T_absorb_QA = qa_absorb_inputs_before_run_local(INqa, cfg.prov_list, cfg.scenario);

disp(' ');
disp('================ 运行前 QA：alpha / demand / absorb window ================');
disp(T_absorb_QA);

bad_absorb = T_absorb_QA.Eload_TWh <= 1e-9 | ...
             T_absorb_QA.Alpha <= 0 | ...
             T_absorb_QA.Eabsorb_TWh <= 1e-9 | ...
             ~isfinite(T_absorb_QA.Eload_TWh) | ...
             ~isfinite(T_absorb_QA.Alpha) | ...
             ~isfinite(T_absorb_QA.Eabsorb_TWh);

if any(bad_absorb)
    disp(T_absorb_QA(bad_absorb, :));
    error(['[RUN-PRECHECK] Found zero/invalid demand, alpha, or absorb window before LP. ', ...
           'Fix inner_inputs_2016_v3.mat / prep script before running optimization.']);
end
else
    fprintf('[ABSORB] Disabled: legacy absorb-window precheck skipped.\n');
end
%%
RUNS = struct([]);
RESULTS_BY_CASE = struct();

for icase = 1:numel(cases)
    caseName = string(cases(icase));
    cfg_i = cfg;
    cfg_i.learning_case = caseName;
    cfg_i.no_storage_learning = caseName == "S0_no_learning";
    cfg_i.verbose = true;

    fprintf('\n================ RUN %s ================\n', caseName);
    res_i = run_coastal_2025_2050_ramp_learning_lp_v2_0512(cfg_i);

    RUNS(icase).Scenario = caseName; 
    RUNS(icase).Result   = res_i;
    RUNS(icase).Cfg      = cfg_i;
    RESULTS_BY_CASE.(matlab.lang.makeValidName(caseName)) = res_i;
end

result = RUNS(1).Result;
if isfield(RESULTS_BY_CASE, 'S2_exogenous_plus_endogenous')
    result_S2 = RESULTS_BY_CASE.S2_exogenous_plus_endogenous;
else
    result_S2 = result;
end

%% 保存结果
save_result_mat = true;
if cfg.debug.fast_test || cfg.debug.test_mode
    save_result_mat = logical(cfg.debug.fast_test_save_results);
end
if save_result_mat
    if run_all_learning_cases
        result_file = 'result_storage_learning_cases_rev02_deliverable_product.mat';
    else
        result_file = 'result_storage_learning_cases_rev02_deliverable_product_S2_smoke.mat';
    end
    save(result_file, ...
        'RUNS', 'RESULTS_BY_CASE', 'result', 'result_S2', 'cfg', 'cases', '-v7.3');
end


%% 保存
% RESULT_MAT = 'result_run_coastal_2025_2050.mat';
% save(RESULT_MAT, 'result', '-v7.3');

%% ============================================================
% 统一诊断入口：支持一个或多个情景同时诊断
% ============================================================

% 读取 inner，用于 VRB 前 raw overflow 重构
Sdiag = load(cfg.IN_MAT, 'inner');
INdiag = Sdiag.inner;

% 控制是否打印逐月细表。逐月表很长，正式批量跑建议 false。
print_h2_trigger_detail = true;
print_h2_monthly_detail = false;

Tsum_all    = table();
TH2_all     = table();
Traw_all    = table();
TrawMon_all = table();
Tlearn_all  = table();
TS4_all     = table();

for ir = 1:numel(RUNS)

    scen = string(RUNS(ir).Scenario);
    res_i = RUNS(ir).Result;
    cfg_i = RUNS(ir).Cfg;

    fprintf('\n\n============================================================\n');
    fprintf('统一诊断：%s\n', scen);
    fprintf('============================================================\n');

    % ---------- A. 基础汇总 ----------
    Tsum_i = collect_basic_summary(res_i);
    Tsum_i = tag_table_with_scenario(Tsum_i, scen);
    Tsum_i = add_cumulative_storage_ratios(Tsum_i);

    Tsum_all = [Tsum_all; Tsum_i]; %#ok<AGROW>

    TS4_i = collect_s4_h2_revenue_postprocess(Tsum_i);
    TS4_all = [TS4_all; TS4_i]; %#ok<AGROW>

    disp(' ');
    disp("================ 基础汇总：储能配置、弃风、slack、LCOE ================");
    disp(Tsum_i(:, select_existing_vars(Tsum_i, { ...
        'Scenario','Year','Prov', ...
        'SolverStatus','SolverFailed','OuterExitflag','SolverTag', ...
         'UsedFallbackSolver','SolverTriedFallback','SolverNTrials', ...
        'Etarget_TWh','E_final_TWh','E_final_over_Etarget', ...
        'E_physical_direct_TWh','E_physical_final_TWh','E_credit_direct_TWh','E_credit_final_TWh', ...
        'E_physical_final_over_Etarget','E_credit_final_over_Etarget', ...
        'ExcessPhysical_TWh','ExcessCredit_TWh','Slack_TWh','Excess_TWh','ExcessRatio', ...
        'ExcessCapFrac','ExcessOverCap_TWh','CurtailmentRate','CurtailmentCapFrac', ...
        'ShapeDevPosRatio','ShapeDevNegRatio','ShapeDevAbsRatio','ShapeDevNetRatio', ...
        'DevPosCapFrac','MaxDevPosOverPshape', ...
        'BESS_project_P_MW','BESS_project_E_MWh','BESS_sys_P_MW','BESS_sys_E_MWh', ...
        'BESS_total_P_MW','BESS_total_E_MWh', ...
        'C_site_BESS_annual_USDyr','C_sys_BESS_annual_USDyr','C_BESS_total_annual_USDyr', ...
        'CostEngineeringBreakdownErr_USDyr', ...
        'VRB_P_MW','VRB_E_GWh','VRB_duration_h', ...
        'VRB_role_power_cap_MW','VRB_role_power_cap_gap_MW','VRB_role_power_cap_binding', ...
        'VRB_annual_charge_cycles','VRB_annual_discharge_cycles','VRB_soc_closure_error_MWh', ...
        'H2_P_MW','H2_E_GWh','H2_duration_h', ...
        'H2Charge_GWh','H2Dis_GWh','H2Loss_GWh','H2RoundtripEff','H2LossRate', ...
        'H2StartYear','H2Active','H2ShapeWeight','H2Rho', ...
        'H2ImpliedHourlyDisCapEnable','H2ImpliedDisPeak_MW','H2PowerCap_MW','H2DisPowerCapViolation_MW', ...
        'SimultaneousH2ChargeDischarge_MWh', ...
        'H2TargetFull_TWh','H2TargetEff_TWh','H2TargetEffShare','MonthlyUnmet_TWh', ...
        'CurtBeforeH2_GWh','CurtSys_GWh', ...
        'LCOE_main_USD_per_MWh','LCOE_objective_USD_per_MWh', ...
        'Penalty_total_USD_per_MWh_target','HourlyCoverageScore','MonthlyDeficitRate', ...
        'ShapeShortRate','CandidateCount','Solver','UseGurobiIfAvailable', ...
        'nChosen','W_new_GW','W_cum_GW', ...
        'BESS_to_Wcum','VRB_to_Wcum','H2P_to_Wcum', ...
        'VRB_P_util_ch','VRB_P_util_dis'})));

    run_basic_summary_QA(Tsum_i, cfg_i, scen);

    % ---------- B. LCOE 口径 ----------
    disp(' ');
    disp("================ LCOE 两种口径对比 ================");
    disp(Tsum_i(:, select_existing_vars(Tsum_i, { ...
        'Scenario','Year','Prov', ...
        'LCOE_main_USD_per_MWh','LCOE_objective_USD_per_MWh', ...
        'LCOE_actual_delivery_USD_per_MWh','Penalty_total_USD_per_MWh_target', ...
        'ExcessRatio','ExcessCapFrac','ExcessOverCap_TWh','LambdaExcessOverCap_USD_MWh'})));

    % ---------- C. H2 月度责任触发诊断 ----------
    if print_h2_trigger_detail
        print_h2_trigger_summary(res_i, scen);
    end

    % ---------- D. H2 年度能量核算 ----------
    TH2_i = collect_h2_energy_accounting(res_i);
    TH2_i = tag_table_with_scenario(TH2_i, scen);
    TH2_all = [TH2_all; TH2_i]; %#ok<AGROW>

    disp(' ');
    disp("================ H2 年度能量核算与 slack 分解 ================");
    disp(TH2_i);

    run_h2_energy_QA(TH2_i, scen);

    if print_h2_monthly_detail
        fprintf('\n================ H2 逐月细表：%s ================\n', scen);
        print_h2_monthly_detail(res_i);
    end

    % ---------- E. VRB 前小时级 raw overflow 诊断 ----------
    [Traw_i, TrawMon_i] = collect_raw_overflow_before_vrb(res_i, INdiag);

    Traw_i    = tag_table_with_scenario(Traw_i, scen);
    TrawMon_i = tag_table_with_scenario(TrawMon_i, scen);

    Traw_all    = [Traw_all; Traw_i]; %#ok<AGROW>
    TrawMon_all = [TrawMon_all; TrawMon_i]; %#ok<AGROW>

    disp(' ');
    disp("================ VRB 前小时级 raw overflow 汇总 ================");
    disp(Traw_i);

    run_vrb_raw_overflow_QA(Traw_i, scen);

    % ---------- F. Storage learning cost path ----------
    Tlearn_i = collect_learning_cost_summary(res_i);
    Tlearn_i = tag_table_with_scenario(Tlearn_i, scen);
    Tlearn_all = [Tlearn_all; Tlearn_i]; %#ok<AGROW>

    disp(' ');
    disp("================ Storage learning cost path ================");
    disp(Tlearn_i);

end

%% ============================================================
% 统一导出所有情景诊断结果
% ============================================================

Tsum_all = sortrows(Tsum_all, select_existing_vars(Tsum_all, {'Scenario','Prov','Year'}));

% writetable(Tsum_all,    'diag_all_basic_summary.csv');
% writetable(TH2_all,     'diag_all_h2_energy_accounting.csv');
% writetable(Traw_all,    'diag_all_raw_overflow_before_vrb_summary.csv');
% writetable(TrawMon_all, 'diag_all_raw_overflow_before_vrb_monthly.csv');
% 
% if exist('Tsolver_all','var')
%     writetable(Tsolver_all, 'diag_all_solver_audit.csv');
% end
% 
% save('diag_all_tables.mat', ...
%     'Tsum_all', 'TH2_all', 'Traw_all', 'TrawMon_all', ...
%     'Tsolver_all', 'Tsolver_attention', '-v7.3');


disp(' ');
disp("================ 所有情景基础汇总已合并 ================");
disp(Tsum_all(:, select_existing_vars(Tsum_all, { ...
    'Scenario','Year','Prov', ...
    'Etarget_TWh','E_credit_final_TWh','E_credit_final_over_Etarget', ...
    'E_physical_final_TWh','E_physical_final_over_Etarget','ExcessRatio', ...
    'ShapeDevPosRatio','ShapeDevAbsRatio','CurtailmentRate','MaxDevPosOverPshape', ...
    'BESS_sys_P_MW','BESS_sys_E_MWh','VRB_P_MW','H2_P_MW', ...
    'H2Charge_GWh','H2Dis_GWh','H2Loss_GWh', ...
    'LCOE_main_USD_per_MWh','LCOE_objective_USD_per_MWh', ...
    'Penalty_total_USD_per_MWh_target','HourlyCoverageScore','MonthlyDeficitRate', ...
    'W_new_GW','W_cum_GW'})));

disp(' ');
disp("================ Learning cost diagnostics ================");
disp(Tlearn_all);

disp(' ');
disp("================ S4 curtailed-wind hydrogen revenue postprocess ================");
disp(TS4_all(:, select_existing_vars(TS4_all, { ...
    'Scenario','Year','Prov','E_del_TWh','CurtSys_GWh','Cost_total_USDyr', ...
    'S4_curt_to_hydrogen_MWh','S4_H2_kg','S4_H2_revenue_USD', ...
    'S4_LCOE_with_H2_revenue_USD_MWh'})));

% ============================================================
% Solver audit：所有省-年求解器状态
% ============================================================

Tsolver_all = Tsum_all(:, select_existing_vars(Tsum_all, { ...
    'Scenario','Year','Prov', ...
    'SolverStatus','SolverFailed','OuterExitflag','SolverTag', ...
    'UsedFallbackSolver','SolverTriedFallback','SolverNTrials', ...
    'Etarget_TWh','E_del_TWh','Slack_TWh','LCOE_main_USD_per_MWh', ...
    'LCOE_objective_USD_per_MWh','Penalty_total_USD_per_MWh_target'}));

disp(' ');
disp("================ Solver audit：所有省-年求解器状态 ================");
disp(Tsolver_all);

bad_solver = false(height(Tsolver_all), 1);

if ismember('SolverFailed', Tsolver_all.Properties.VariableNames)
    bad_solver = bad_solver | Tsolver_all.SolverFailed;
end

if ismember('OuterExitflag', Tsolver_all.Properties.VariableNames)
    bad_solver = bad_solver | ...
        (isfinite(Tsolver_all.OuterExitflag) & Tsolver_all.OuterExitflag <= 0);
end

if ismember('UsedFallbackSolver', Tsolver_all.Properties.VariableNames)
    bad_solver = bad_solver | Tsolver_all.UsedFallbackSolver;
end

Tsolver_attention = Tsolver_all(bad_solver, :);

disp(' ');
disp("================ Solver audit：需要关注的省-年 ================");
if isempty(Tsolver_attention)
    disp("无 fallback 或失败省-年。");
else
    disp(Tsolver_attention);
end

% ============================================================
% S2 vs S0 学习效应对比表
% ============================================================

if any(Tsum_all.Scenario == "S2_exogenous_plus_endogenous") && ...
   any(Tsum_all.Scenario == "S0_no_learning")

    Tcompare_learning = compare_learning_vs_nolearning( ...
        Tsum_all, "S2_exogenous_plus_endogenous", "S0_no_learning");

    disp(' ');
    disp("================ S2 vs S0：储能学习效应对比 ================");
    disp(Tcompare_learning);

    % writetable(Tcompare_learning, 'diag_compare_S2_vs_S0_learning_effect.csv');
end

Tcase_compare = compare_learning_cases(Tsum_all);
if ~isempty(Tcase_compare)
    disp(' ');
    disp("================ S0/S1/S2/S3 comparison table ================");
    disp(Tcase_compare);
end

%% ============================================================
%  诊断 3：H2 月度缺口惩罚敏感性
%
%  目的：
%  判断 H2 过早出现是否主要由 cfg.h2.lambda_monthly_deficit_USD_per_MWh 控制。
%
%  使用方法：
%  1) 先保持 run_sensitivity = false，看前两个诊断；
%  2) 确认无报错后，把 run_sensitivity 改成 true；
%  3) 它会重新跑 3 次模型，时间会比较长。
% ============================================================

run_sensitivity = false;   % 确认要跑敏感性时改成 true

if run_sensitivity

    lambda_list = [1e4; 3e4; 1e5];

    sensResults = cell(numel(lambda_list), 1);
    Tsens_all = table();

    for il = 1:numel(lambda_list)

        cfg_i = cfg;

        if ~isfield(cfg_i, 'h2') || isempty(cfg_i.h2) || ~isstruct(cfg_i.h2)
            cfg_i.h2 = struct();
        end

        cfg_i.h2.lambda_monthly_deficit_USD_per_MWh = lambda_list(il);
        cfg_i.verbose = false;

        fprintf('\n================ H2 sensitivity: lambda = %.3g USD/MWh ================\n', lambda_list(il));

        res_i = run_coastal_2025_2050_ramp_learning_lp_v2_0512(cfg_i);
        sensResults{il} = res_i;

        Ti = collect_h2_sensitivity_summary(res_i, lambda_list(il));
        Tsens_all = [Tsens_all; Ti]; 

    end

    disp(' ');
    disp('================ 诊断 3：H2 月度缺口惩罚敏感性汇总 ================');
    disp(Tsens_all);

    writetable(Tsens_all, 'diag_h2_lambda_sensitivity_summary.csv');
    save('diag_h2_lambda_sensitivity_results.mat', ...
         'lambda_list', 'sensResults', 'Tsens_all', '-v7.3');

end


%% ============================================================
%  Local helper functions
%  注意：MATLAB 脚本中的 local functions 必须放在脚本最后
% ============================================================

function T = collect_basic_summary(result)
% collect_basic_summary
% -------------------------------------------------------------------------
% 全周期基础汇总：
% 1) 年度目标、最终交付、slack、超额交付；
% 2) BESS / VRB / H2 配置；
% 3) H2 月度责任爬坡诊断；
% 4) LCOE 口径；
% 5) VRB 相对 BESS 和风电装机的规模诊断。
% -------------------------------------------------------------------------

rows = struct([]);
rr = 0;

for iy = 1:numel(result.year)

    y = result.year(iy).y;

    for ip = 1:numel(result.year(iy).prov)

        pr = result.year(iy).prov(ip);

        if isfield(pr, 'summary') && isstruct(pr.summary)
            s = pr.summary;
        else
            s = struct();
        end

        if isfield(pr, 'sys') && isstruct(pr.sys)
            sys = pr.sys;
        else
            sys = struct();
        end

        BESS = getsubstruct(sys, 'BESS');
        VRB  = getsubstruct(sys, 'VRB');
        H2   = getsubstruct(sys, 'H2');

        rr = rr + 1;

        rows(rr).Year = y;
        rows(rr).Prov = string(pr.prov_name);

        % ---------- solver status ----------
        rows(rr).SolverFailed = false;
        rows(rr).OuterExitflag = NaN;
        rows(rr).SolverTag = "";
        rows(rr).UsedFallbackSolver = false;
        rows(rr).SolverTriedFallback = false;
        rows(rr).SolverNTrials = NaN;
        rows(rr).SolverStatus = "unknown";
        
        if isfield(pr, 'sys') && isstruct(pr.sys)

            if isfield(pr.sys, 'solver_failed')
                rows(rr).SolverFailed = logical(pr.sys.solver_failed);
            end
        
            if isfield(pr.sys, 'outer_exitflag')
                rows(rr).OuterExitflag = double(pr.sys.outer_exitflag);
            elseif isfield(pr.sys, 'exitflag')
                rows(rr).OuterExitflag = double(pr.sys.exitflag);
            end
        
            if isfield(pr.sys, 'outer_solver_tag')
                rows(rr).SolverTag = string(pr.sys.outer_solver_tag);
            end
        
            if isfield(pr.sys, 'outer_solver_used_fallback')
                rows(rr).UsedFallbackSolver = logical(pr.sys.outer_solver_used_fallback);
            end
        
            if isfield(pr.sys, 'outer_solver_tried_fallback')
                rows(rr).SolverTriedFallback = logical(pr.sys.outer_solver_tried_fallback);
            end
        
            if isfield(pr.sys, 'outer_solver_n_trials')
                rows(rr).SolverNTrials = double(pr.sys.outer_solver_n_trials);
            end
        end
        
        if rows(rr).SolverFailed || ...
                (isfinite(rows(rr).OuterExitflag) && rows(rr).OuterExitflag <= 0)
            rows(rr).SolverStatus = "failed";
        elseif rows(rr).UsedFallbackSolver
            rows(rr).SolverStatus = "fallback_success";
        elseif isfinite(rows(rr).OuterExitflag) && rows(rr).OuterExitflag > 0
            rows(rr).SolverStatus = "primary_success";
        else
            rows(rr).SolverStatus = "unknown";
        end


        % ---------- 年度电量 ----------
        Etarget_MWh = getscalar(pr, sys, {'Etarget_MWh'}, NaN);
        E_final_MWh = getscalar(s, sys, {'E_final_MWh','E_del_sys_MWh','E_del_MWh'}, NaN);
        Slack_MWh   = getscalar(s, sys, {'slack_MWh'}, NaN);

        rows(rr).Etarget_TWh = Etarget_MWh / 1e6;
        rows(rr).E_del_TWh   = E_final_MWh / 1e6;
        rows(rr).E_final_TWh = E_final_MWh / 1e6;
        rows(rr).E_final_over_Etarget = E_final_MWh / max(Etarget_MWh, 1e-9);
        rows(rr).Slack_TWh   = Slack_MWh / 1e6;
        QA = getsubstruct(sys, 'QA');
        rows(rr).ProductEnergyGap_MWh = getscalar(s, QA, {'E_month_vs_P_final_gap_MWh'}, NaN);
        rows(rr).LoadShareSumError = getscalar(s, QA, {'load_share_sum_error'}, NaN);
        rows(rr).ThetaMonthSumMaxError = getscalar(s, QA, {'theta_month_sum_max_error'}, NaN);
        rows(rr).H2SOCBalanceMaxError_MWh = getscalar(s, QA, {'H2_soc_balance_max_error_MWh'}, NaN);
        rows(rr).DeliveryH2DoubleCountMaxError_MWh = getscalar(s, QA, {'delivery_H2_double_count_max_error_MWh'}, NaN);
        rows(rr).AnnualTargetSlack_MWh = getscalar(s, QA, {'AnnualTargetSlack_MWh'}, Slack_MWh);
        rows(rr).AnnualTargetViolation_MWh = getscalar(s, QA, {'AnnualTargetViolation_MWh'}, NaN);
        rows(rr).MonthlyDeficit_MWh = getscalar(s, QA, {'MonthlyDeficit_MWh'}, NaN);
        rows(rr).MonthlyDeficitRate = getscalar(s, QA, {'MonthlyDeficitRate'}, NaN);
        rows(rr).MonthlyReqMinViolation_MWh = getscalar(s, QA, {'MonthlyReqMinViolation_MWh'}, NaN);
        rows(rr).MonthlyProductBalanceMaxErr_MWh = getscalar(s, QA, {'MonthlyProductBalanceMaxErr_MWh'}, NaN);
        rows(rr).H2NoDoubleCountMaxViolation_MWh = getscalar(s, QA, {'H2NoDoubleCountMaxViolation_MWh'}, NaN);
        rows(rr).SimultaneousH2ChargeDischarge_MWh = getscalar(s, QA, {'SimultaneousH2ChargeDischarge_MWh'}, NaN);
        rows(rr).H2ChargeWhenMonthDeficit_MWh = getscalar(s, QA, {'H2ChargeWhenMonthDeficit_MWh'}, NaN);
        rows(rr).H2DischargeWhenMonthSurplus_MWh = getscalar(s, QA, {'H2DischargeWhenMonthSurplus_MWh'}, NaN);
        rows(rr).H2GateChargeInNeutral_MWh = getscalar(s, QA, {'H2GateChargeInNeutral_MWh'}, NaN);
        rows(rr).H2GateDischargeInNeutral_MWh = getscalar(s, QA, {'H2GateDischargeInNeutral_MWh'}, NaN);
        rows(rr).C_monthly_deficit_annual_USDyr = getscalar(s, sys, {'C_monthly_deficit_annual_USDyr'}, NaN);
        snap = getsubstruct(sys, 'config_snapshot');
        rows(rr).T = getscalar(s, snap, {'T'}, NaN);
        rows(rr).AbsorbEnable = logical(getscalar(s, snap, {'AbsorbEnable'}, false));
        rows(rr).H2GateEnable = logical(getscalar(s, snap, {'H2GateEnable'}, false));
        rows(rr).H2ImpliedHourlyDisCapEnable = logical(getscalar(s, snap, {'H2ImpliedHourlyDisCapEnable'}, false));
        rows(rr).H2ImpliedDisPeak_MW = getscalar(s, QA, {'H2ImpliedDisPeak_MW'}, NaN);
        rows(rr).H2PowerCap_MW = getscalar(s, QA, {'H2PowerCap_MW'}, NaN);
        rows(rr).H2DisPowerCapViolation_MW = getscalar(s, QA, {'H2DisPowerCapViolation_MW'}, NaN);
        rows(rr).H2GateRefMethod = "";
        if isfield(snap,'H2GateRefMethod'), rows(rr).H2GateRefMethod = string(snap.H2GateRefMethod); end
        rows(rr).SolverBackend = "";
        if isfield(snap,'SolverBackend'), rows(rr).SolverBackend = string(snap.SolverBackend); end
        rows(rr).Solver = "";
        if isfield(snap,'Solver'), rows(rr).Solver = string(snap.Solver); end
        rows(rr).UseGurobiIfAvailable = logical(getscalar(s, snap, {'UseGurobiIfAvailable'}, false));
        rows(rr).FastTest = logical(getscalar(s, snap, {'FastTest'}, false));
        rows(rr).CandidateCount = getscalar(s, snap, {'CandidateCount'}, NaN);
        rows(rr).CandidateUniqueCount = getscalar(s, snap, {'CandidateUniqueCount'}, NaN);
        rows(rr).CandidateDuplicateCount = getscalar(s, snap, {'CandidateDuplicateCount'}, NaN);
        rows(rr).ScreenKeepNEachMetric = getscalar(s, snap, {'ScreenKeepNEachMetric'}, NaN);
        rows(rr).LearningIncrementalOnly = logical(getscalar(s, QA, {'learning_uses_incremental_additions_only'}, false));

        % ---------- 超额交付 ----------
        rows(rr).Excess_TWh = getscalar(s, sys, {'excess_MWh'}, ...
            max(0, E_final_MWh - Etarget_MWh)) / 1e6;

        rows(rr).ExcessRatio = getscalar(s, sys, {'excess_ratio'}, ...
            max(0, E_final_MWh - Etarget_MWh) / max(Etarget_MWh, 1e-9));

        rows(rr).ExcessOverCap_TWh = getscalar(s, sys, {'excess_overcap_MWh'}, 0) / 1e6;
        rows(rr).ExcessCapFrac = getscalar(s, sys, {'excess_cap_frac'}, NaN);
        rows(rr).LambdaExcess_USD_MWh = getscalar(s, sys, {'lambda_excess_USD_per_MWh'}, NaN);
        rows(rr).LambdaExcessOverCap_USD_MWh = getscalar(s, sys, ...
            {'LambdaExcessOverCap_USD_MWh','lambda_excess_USD_per_MWh'}, NaN);

        % ---------- BESS ----------
        rows(rr).BESS_project_P_MW = getscalar(s, sys, {'BESS_project_P_MW'}, NaN);
        rows(rr).BESS_project_E_MWh = getscalar(s, sys, {'BESS_project_E_MWh'}, NaN);
        rows(rr).BESS_sys_P_MW = getscalar(s, getsubstruct(sys, 'BESS_sys'), {'BESS_sys_P_MW','P_MW'}, NaN);
        rows(rr).BESS_sys_E_MWh = getscalar(s, getsubstruct(sys, 'BESS_sys'), {'BESS_sys_E_MWh','E_MWh'}, NaN);
        rows(rr).BESS_total_P_MW = getscalar(s, sys, {'BESS_total_P_MW'}, NaN);
        rows(rr).BESS_total_E_MWh = getscalar(s, sys, {'BESS_total_E_MWh'}, NaN);
        rows(rr).BESS_P_MW = getscalar(s, BESS, {'BESS_P_MW','P_MW'}, NaN);
        rows(rr).BESS_E_GWh = getscalar(s, BESS, {'BESS_E_MWh','E_MWh'}, NaN) / 1e3;
        rows(rr).BESS_ramp1h_raw_max_MW = getscalar(s, BESS, {'BESS_ramp1h_raw_max_MW'}, NaN);
        rows(rr).BESS_ramp1h_after_max_MW = getscalar(s, BESS, {'BESS_ramp1h_after_max_MW'}, NaN);
        rows(rr).BESS_ramp1h_reduction_MW = getscalar(s, BESS, {'BESS_ramp1h_reduction_MW'}, NaN);
        rows(rr).BESS_vol3h_raw_max_MW = getscalar(s, BESS, {'BESS_vol3h_raw_max_MW'}, NaN);
        rows(rr).BESS_vol3h_after_max_MW = getscalar(s, BESS, {'BESS_vol3h_after_max_MW'}, NaN);
        rows(rr).BESS_vol3h_reduction_MW = getscalar(s, BESS, {'BESS_vol3h_reduction_MW'}, NaN);

        % ---------- VRB ----------
        rows(rr).VRB_P_MW = getscalar(s, VRB, {'VRB_P_MW','P_MW'}, NaN);
        rows(rr).VRB_E_GWh = getscalar(s, VRB, {'VRB_E_MWh','E_MWh'}, NaN) / 1e3;

        if isfinite(rows(rr).VRB_P_MW) && rows(rr).VRB_P_MW > 1e-9
            rows(rr).VRB_duration_h = rows(rr).VRB_E_GWh * 1e3 / rows(rr).VRB_P_MW;
        else
            rows(rr).VRB_duration_h = NaN;
        end
        rows(rr).VRB_role_cap_basis = "";
        if isfield(VRB, 'role_cap_basis')
            rows(rr).VRB_role_cap_basis = string(VRB.role_cap_basis);
        end
        rows(rr).VRB_role_power_cap_MW = getscalar(s, VRB, {'role_power_cap_MW'}, NaN);
        rows(rr).VRB_role_power_cap_gap_MW = getscalar(s, VRB, {'role_power_cap_gap_MW'}, NaN);
        rows(rr).VRB_role_power_cap_binding = logical(getscalar(s, VRB, {'role_power_cap_binding'}, false));
        rows(rr).VRB_annual_charge_cycles = getscalar(s, VRB, {'annual_charge_cycles'}, NaN);
        rows(rr).VRB_annual_discharge_cycles = getscalar(s, VRB, {'annual_discharge_cycles'}, NaN);
        rows(rr).VRB_max_cycles_per_day = getscalar(s, VRB, {'max_cycles_per_day'}, NaN);
        rows(rr).VRB_soc_closure_hours = getscalar(s, VRB, {'soc_closure_hours'}, NaN);
        rows(rr).VRB_soc_closure_error_MWh = getscalar(s, VRB, {'max_abs_soc_closure_error_MWh'}, NaN);

        % ---------- H2 ----------
        rows(rr).H2_P_MW = getscalar(s, H2, {'H2_P_MW','P_MW'}, NaN);
        rows(rr).H2_E_GWh = getscalar(s, H2, {'H2_E_MWh','E_MWh'}, NaN) / 1e3;

        H2_ch_MWh = getscalar(s, sys, {'E_h2_charge_MWh'}, ...
            monthly_sum_safe(sys, 'H2_charge_MWh'));

        H2_dis_MWh = getscalar(s, sys, {'E_del_h2_MWh'}, ...
            monthly_sum_safe(sys, 'H2_discharge_MWh'));

        rows(rr).H2Charge_GWh = H2_ch_MWh / 1e3;
        rows(rr).H2Dis_GWh = H2_dis_MWh / 1e3;

        if rows(rr).H2_P_MW > 1e-9
            rows(rr).H2_duration_h = rows(rr).H2_E_GWh * 1e3 / rows(rr).H2_P_MW;
        else
            rows(rr).H2_duration_h = NaN;
        end


        % 不优先读取 E_h2_conversion_loss_MWh，避免旧字段为 0 误导。
        rows(rr).H2Loss_GWh = max(0, H2_ch_MWh - H2_dis_MWh) / 1e3;

        if H2_ch_MWh > 1e-9
            rows(rr).H2RoundtripEff = H2_dis_MWh / H2_ch_MWh;
            rows(rr).H2LossRate = 1 - H2_dis_MWh / H2_ch_MWh;
        else
            rows(rr).H2RoundtripEff = NaN;
            rows(rr).H2LossRate = NaN;
        end

        % ---------- H2 月度责任爬坡 ----------
        rows(rr).H2StartYear = getscalar(s, sys, {'H2_start_year'}, NaN);
        rows(rr).H2Active = getscalar(s, sys, {'H2_active_in_outer'}, NaN);

        rows(rr).H2ShapeWeight = getscalar(s, sys, {'H2_monthly_shape_weight','H2_shape_weight'}, NaN);
        rows(rr).H2Rho = getscalar(s, sys, {'H2_rho_py'}, NaN);

        rows(rr).LambdaMDefBase_USD_MWh = getscalar(s, sys, ...
            {'lambda_mdef_base_USD_per_MWh'}, NaN);

        rows(rr).LambdaMDefEff_USD_MWh = getscalar(s, sys, ...
            {'lambda_mdef_effective_USD_per_MWh'}, NaN);

        rows(rr).H2TargetFull_TWh = monthly_sum_safe(sys, 'H2_target_full_MWh') / 1e6;
        rows(rr).H2TargetEff_TWh = monthly_sum_safe(sys, 'H2_target_MWh') / 1e6;

        if isfinite(rows(rr).H2TargetEff_TWh) && isfinite(rows(rr).Etarget_TWh) && rows(rr).Etarget_TWh > 1e-9
            rows(rr).H2TargetEffShare = rows(rr).H2TargetEff_TWh / rows(rr).Etarget_TWh;
        else
            rows(rr).H2TargetEffShare = NaN;
        end

        rows(rr).MonthlyUnmet_TWh = getscalar(s, sys, {'E_monthly_unmet_after_H2_MWh'}, ...
            monthly_sum_safe(sys, 'H2_monthly_deficit_MWh')) / 1e6;

        % ---------- 弃风 ----------
        rows(rr).CurtBeforeH2_GWh = getscalar(s, sys, {'E_curt_before_H2_MWh'}, 0) / 1e3;
        rows(rr).CurtSys_GWh = getscalar(s, sys, {'E_curt_sys_MWh','E_curt_MWh'}, 0) / 1e3;
        rows(rr).CurtailmentRate = getscalar(s, sys, {'CurtailmentRate'}, NaN);
        rows(rr).CurtailmentCapFrac = getscalar(s, sys, {'CurtailmentCapFrac'}, NaN);
        rows(rr).E_curt_sys_MWh = getscalar(s, sys, {'E_curt_sys_MWh','E_curt_MWh'}, NaN);

        % ---------- shape quality ----------
        rows(rr).ShapeDevPos_MWh = getscalar(s, sys, {'ShapeDevPos_MWh'}, NaN);
        rows(rr).ShapeDevNeg_MWh = getscalar(s, sys, {'ShapeDevNeg_MWh'}, NaN);
        rows(rr).ShapeDevAbs_MWh = getscalar(s, sys, {'ShapeDevAbs_MWh'}, NaN);
        rows(rr).ShapeDevNet_MWh = getscalar(s, sys, {'ShapeDevNet_MWh'}, NaN);
        rows(rr).ShapeDevPos_TWh = getscalar(s, sys, {'ShapeDevPos_TWh'}, NaN);
        rows(rr).ShapeDevNeg_TWh = getscalar(s, sys, {'ShapeDevNeg_TWh'}, NaN);
        rows(rr).ShapeDevAbs_TWh = getscalar(s, sys, {'ShapeDevAbs_TWh'}, NaN);
        rows(rr).ShapeDevNet_TWh = getscalar(s, sys, {'ShapeDevNet_TWh'}, NaN);
        rows(rr).ShapeDevPosRatio = getscalar(s, sys, {'ShapeDevPosRatio'}, NaN);
        rows(rr).ShapeDevNegRatio = getscalar(s, sys, {'ShapeDevNegRatio'}, NaN);
        rows(rr).ShapeDevAbsRatio = getscalar(s, sys, {'ShapeDevAbsRatio'}, NaN);
        rows(rr).ShapeDevNetRatio = getscalar(s, sys, {'ShapeDevNetRatio'}, NaN);
        rows(rr).ShapeShort_MWh = getscalar(s, sys, {'ShapeShort_MWh'}, NaN);
        rows(rr).ShapeOver_MWh = getscalar(s, sys, {'ShapeOver_MWh'}, NaN);
        rows(rr).ShapeAbsDev_MWh = getscalar(s, sys, {'ShapeAbsDev_MWh'}, NaN);
        rows(rr).ShapeShortRate = getscalar(s, sys, {'ShapeShortRate'}, NaN);
        rows(rr).ShapeOverRate = getscalar(s, sys, {'ShapeOverRate'}, NaN);
        rows(rr).ShapeAbsDevRate = getscalar(s, sys, {'ShapeAbsDevRate'}, NaN);
        rows(rr).HourlyCoverageScore = getscalar(s, sys, {'HourlyCoverageScore'}, NaN);
        rows(rr).HourlyMatchingScore = getscalar(s, sys, {'HourlyMatchingScore'}, NaN);
        delivery = getsubstruct(sys, 'delivery');
        rows(rr).DevPosCapFrac = getscalar(s, delivery, {'DevPosCapFrac','dev_pos_cap_frac'}, NaN);
        rows(rr).MaxDevPosOverPshape = getscalar(s, delivery, {'MaxDevPosOverPshape','max_dev_pos_over_pshape'}, NaN);
        rows(rr).E_physical_direct_TWh = getscalar(s, sys, {'E_physical_direct_MWh'}, NaN) / 1e6;
        rows(rr).E_physical_final_TWh = getscalar(s, sys, {'E_physical_final_MWh'}, NaN) / 1e6;
        rows(rr).E_credit_direct_TWh = getscalar(s, sys, {'E_credit_direct_MWh'}, NaN) / 1e6;
        rows(rr).E_credit_final_TWh = getscalar(s, sys, {'E_credit_final_MWh'}, NaN) / 1e6;
        rows(rr).E_physical_final_over_Etarget = getscalar(s, sys, {'E_physical_final_over_Etarget'}, NaN);
        rows(rr).E_credit_final_over_Etarget = getscalar(s, sys, {'E_credit_final_over_Etarget'}, NaN);
        rows(rr).ExcessPhysical_TWh = getscalar(s, sys, {'ExcessPhysical_MWh'}, NaN) / 1e6;
        rows(rr).ExcessCredit_TWh = getscalar(s, sys, {'ExcessCredit_MWh'}, NaN) / 1e6;

        % ---------- LCOE ----------
        rows(rr).Cost_total_USDyr = getscalar(s, sys, {'C_invest_oper_annual_USDyr','C_total_annual_USDyr'}, NaN);
        rows(rr).C_invest_oper_annual_USDyr = getscalar(s, sys, {'C_invest_oper_annual_USDyr'}, NaN);
        rows(rr).C_penalty_total_annual_USDyr = getscalar(s, sys, {'C_penalty_total_annual_USDyr'}, NaN);
        rows(rr).C_objective_annual_USDyr = getscalar(s, sys, {'C_objective_annual_USDyr'}, NaN);
        rows(rr).LCOE_main_USD_per_MWh = getscalar(s, sys, {'LCOE_main_USD_per_MWh','LCOE_sys_USD_per_MWh'}, NaN);
        rows(rr).LCOE_objective_USD_per_MWh = getscalar(s, sys, {'LCOE_objective_USD_per_MWh'}, NaN);
        rows(rr).LCOE_actual_delivery_USD_per_MWh = getscalar(s, sys, {'LCOE_actual_delivery_USD_per_MWh'}, NaN);
        rows(rr).Penalty_total_USD_per_MWh_target = getscalar(s, sys, {'Penalty_total_USD_per_MWh_target'}, NaN);
        rows(rr).Penalty_curtail_USD_per_MWh_target = getscalar(s, sys, {'Penalty_curtail_USD_per_MWh_target'}, NaN);
        rows(rr).Penalty_monthly_deficit_USD_per_MWh_target = getscalar(s, sys, {'Penalty_monthly_deficit_USD_per_MWh_target'}, NaN);
        rows(rr).Penalty_slack_USD_per_MWh_target = getscalar(s, sys, {'Penalty_slack_USD_per_MWh_target'}, NaN);
        rows(rr).Penalty_excess_USD_per_MWh_target = getscalar(s, sys, {'Penalty_excess_USD_per_MWh_target'}, NaN);
        rows(rr).Penalty_shape_USD_per_MWh_target = getscalar(s, sys, {'Penalty_shape_USD_per_MWh_target'}, NaN);
        rows(rr).C_wind_annual_USDyr = getscalar(s, sys, {'C_wind_annual_USDyr'}, NaN);
        rows(rr).C_site_BESS_annual_USDyr = getscalar(s, sys, {'C_site_BESS_annual_USDyr'}, NaN);
        rows(rr).C_sys_BESS_annual_USDyr = getscalar(s, sys, {'C_sys_BESS_annual_USDyr','C_BESS_sys_annual_USDyr'}, NaN);
        rows(rr).C_BESS_total_annual_USDyr = getscalar(s, sys, {'C_BESS_total_annual_USDyr'}, NaN);
        rows(rr).CostEngineeringBreakdownErr_USDyr = getscalar(s, QA, {'CostEngineeringBreakdownErr_USDyr'}, NaN);
        rows(rr).C_VRB_annual_USDyr = getscalar(s, sys, {'C_VRB_annual_USDyr'}, NaN);
        rows(rr).C_H2_annual_USDyr = getscalar(s, sys, {'C_H2_annual_USDyr'}, NaN);
        rows(rr).Penalty_monthly_deficit_USDyr = getscalar(s, sys, {'Penalty_monthly_deficit_USDyr'}, NaN);
        rows(rr).Penalty_shape_total_USDyr = getscalar(s, sys, {'Penalty_shape_total_USDyr'}, NaN);
        rows(rr).Penalty_slack_USDyr = getscalar(s, sys, {'Penalty_slack_USDyr'}, NaN);
        rows(rr).Penalty_excess_USDyr = getscalar(s, sys, {'Penalty_excess_USDyr'}, NaN);

        % Legacy aliases only. New summary consumers use the explicit fields above.
        rows(rr).LCOE_Final_USD_MWh = getscalar(s, sys, ...
            {'LCOE_actual_delivery_USD_per_MWh','LCOE_on_final_USD_per_MWh'}, NaN);

        rows(rr).LCOE_Target_USD_MWh = getscalar(s, sys, ...
            {'LCOE_objective_USD_per_MWh','LCOE_on_target_USD_per_MWh'}, NaN);

        if ~isfinite(rows(rr).Cost_total_USDyr) && ...
                isfinite(rows(rr).LCOE_actual_delivery_USD_per_MWh) && isfinite(E_final_MWh)
            rows(rr).Cost_total_USDyr = rows(rr).LCOE_actual_delivery_USD_per_MWh * E_final_MWh;
        end

        % ---------- 站点选择 ----------
        if isfield(pr, 'chosen') && ~isempty(pr.chosen)
            rows(rr).nChosen = numel(pr.chosen);
            rows(rr).W_new_GW = sum([pr.chosen.W_MW], 'omitnan') / 1e3;
        else
            rows(rr).nChosen = 0;
            rows(rr).W_new_GW = 0;
        end

        % ---------- VRB 规模诊断 ----------
        rows(rr).VRB_to_BESS_P = rows(rr).VRB_P_MW / max(rows(rr).BESS_P_MW, 1e-9);
        rows(rr).VRB_to_Wnew = rows(rr).VRB_P_MW / max(rows(rr).W_new_GW * 1e3, 1e-9);

        rows(rr).VRB_P_util_ch = NaN;
        rows(rr).VRB_P_util_dis = NaN;

        if isfield(VRB, 'ch_MW') && ~isempty(VRB.ch_MW)
            rows(rr).VRB_P_util_ch = max(double(VRB.ch_MW(:)), [], 'omitnan') / max(rows(rr).VRB_P_MW, 1e-9);
        end

        if isfield(VRB, 'dis_MW') && ~isempty(VRB.dis_MW)
            rows(rr).VRB_P_util_dis = max(double(VRB.dis_MW(:)), [], 'omitnan') / max(rows(rr).VRB_P_MW, 1e-9);
        end

    end
end

T = struct2table(rows);

end


function T = collect_h2_energy_accounting(result)

rows = struct([]);
rr = 0;

for iy = 1:numel(result.year)

    y = result.year(iy).y;

    for ip = 1:numel(result.year(iy).prov)

        pr  = result.year(iy).prov(ip);
        sys = pr.sys;
        s   = pr.summary;

        rr = rr + 1;

        Etarget = getnum(pr, 'Etarget_MWh');

        E_before = getscalar(s, sys, {'E_del_before_H2_MWh', 'E_del_vrb_MWh'}, NaN);
        if ~isfinite(E_before)
            E_before = monthly_sum_safe(sys, 'Puse_MWh');
        end

        H2_ch = getscalar(s, sys, {'E_h2_charge_MWh'}, monthly_sum_safe(sys, 'H2_charge_MWh'));
        H2_dis = getscalar(s, sys, {'E_del_h2_MWh'}, monthly_sum_safe(sys, 'H2_discharge_MWh'));

        E_direct_after = getscalar(s, sys, {'E_del_direct_after_H2_MWh'}, ...
            monthly_sum_safe(sys, 'direct_after_H2_MWh'));

        E_final = getscalar(s, sys, {'E_del_sys_MWh','E_del_MWh'}, NaN);
        if ~isfinite(E_final)
            E_final = monthly_sum_safe(sys, 'final_delivery_after_H2_MWh');
        end

       % 不优先读取 sys.E_h2_conversion_loss_MWh，避免旧字段为 0 时误导诊断。
        H2_loss = max(0, H2_ch - H2_dis);

        monthly_unmet = getscalar(s, sys, {'E_monthly_unmet_after_H2_MWh'}, ...
            monthly_sum_safe(sys, 'H2_monthly_deficit_MWh'));

        slack_after = getscalar(s, sys, {'slack_MWh'}, max(0, Etarget - E_final));
        slack_before = getscalar(s, sys, {'slack_before_H2_MWh'}, max(0, Etarget - E_before));

        E_recon = E_before - H2_ch + H2_dis;

        excess_MWh = getscalar(s, sys, {'excess_MWh'}, max(0, E_final - Etarget));
        excess_ratio = getscalar(s, sys, {'excess_ratio'}, excess_MWh / max(Etarget, 1e-9));

        excess_cap_frac = getscalar(s, sys, {'excess_cap_frac'}, NaN);
        if isfinite(excess_cap_frac)
            soft_cap_MWh = (1 + excess_cap_frac) * Etarget;
        else
            soft_cap_MWh = NaN;
        end

        excess_overcap_MWh = getscalar(s, sys, {'excess_overcap_MWh'}, ...
            max(0, E_final - soft_cap_MWh));

        rows(rr).Year = y;
        rows(rr).Prov = string(pr.prov_name);

        rows(rr).Etarget_TWh = Etarget / 1e6;

        rows(rr).E_before_H2_TWh = E_before / 1e6;
        rows(rr).H2_charge_TWh   = H2_ch / 1e6;
        rows(rr).H2_discharge_TWh = H2_dis / 1e6;
        rows(rr).E_direct_after_H2_TWh = E_direct_after / 1e6;
        rows(rr).E_final_after_H2_TWh  = E_final / 1e6;

        rows(rr).H2_loss_TWh = H2_loss / 1e6;
        rows(rr).MonthlyUnmet_TWh = monthly_unmet / 1e6;

        rows(rr).Slack_before_H2_TWh = slack_before / 1e6;
        rows(rr).Slack_after_H2_TWh  = slack_after / 1e6;

        rows(rr).Excess_TWh = excess_MWh / 1e6;
        rows(rr).ExcessRatio = excess_ratio;
        rows(rr).SoftCap_TWh = soft_cap_MWh / 1e6;
        rows(rr).ExcessOverCap_GWh = excess_overcap_MWh / 1e3;

        rows(rr).H2Active = getscalar(s, sys, {'H2_active_in_outer'}, NaN);
        rows(rr).H2StartYear = getscalar(s, sys, {'H2_start_year'}, NaN);

        rows(rr).H2BalanceErr_MWh = abs(E_final - E_recon);
        rows(rr).SlackReconErr_MWh = abs(slack_after - max(0, Etarget - E_final));

        if slack_after > 1e-9
            rows(rr).H2Loss_to_Slack = H2_loss / slack_after;
        else
            rows(rr).H2Loss_to_Slack = NaN;
        end

        if H2_ch > 1e-9
            rows(rr).H2LossRate = H2_loss / H2_ch;
        else
            rows(rr).H2LossRate = NaN;
        end

    end
end

T = struct2table(rows);

end


% function print_h2_monthly_detail(result)
% 
% for iy = 1:numel(result.year)
% 
%     y = result.year(iy).y;
% 
%     for ip = 1:numel(result.year(iy).prov)
% 
%         pr = result.year(iy).prov(ip);
% 
%         if ~isfield(pr, 'sys') || ~isfield(pr.sys, 'monthly') || isempty(pr.sys.monthly)
%             fprintf('[%d %s] no monthly field.\n', y, string(pr.prov_name));
%             continue;
%         end
% 
%         mon = pr.sys.monthly;
% 
%         m = getvec(mon, 'month', 12, NaN);
% 
%         target_m = getvec(mon, 'H2_target_MWh', 12, NaN);
%         puse_m   = getvec(mon, 'Puse_MWh', 12, NaN);
%         ch_m     = getvec(mon, 'H2_charge_MWh', 12, 0);
%         dis_m    = getvec(mon, 'H2_discharge_MWh', 12, 0);
%         direct_m = getvec(mon, 'direct_after_H2_MWh', 12, NaN);
%         final_m  = getvec(mon, 'final_delivery_after_H2_MWh', 12, NaN);
%         mdef_m   = getvec(mon, 'H2_monthly_deficit_MWh', 12, 0);
%         soc_m    = getvec(mon, 'H2_soc_MWh', 12, 0);
% 
%         Tmon = table( ...
%             m(:), ...
%             target_m(:) / 1e3, ...
%             puse_m(:) / 1e3, ...
%             ch_m(:) / 1e3, ...
%             dis_m(:) / 1e3, ...
%             direct_m(:) / 1e3, ...
%             final_m(:) / 1e3, ...
%             mdef_m(:) / 1e3, ...
%             max(final_m(:) - target_m(:), 0) / 1e3, ...
%             (final_m(:) - target_m(:)) / 1e3, ...
%             soc_m(:) / 1e3, ...
%             'VariableNames', { ...
%                 'Month', ...
%                 'Target_GWh', ...
%                 'Puse_before_H2_GWh', ...
%                 'H2Charge_GWh', ...
%                 'H2Discharge_GWh', ...
%                 'DirectAfterH2_GWh', ...
%                 'FinalDelivery_GWh', ...
%                 'MonthlyDeficit_GWh', ...
%                 'MonthlyExcess_GWh', ...
%                 'FinalMinusTarget_GWh', ...
%                 'H2SOC_GWh'} ...
%         );
% 
%         fprintf('\n----- H2 monthly detail: %s, %d -----\n', string(pr.prov_name), y);
%         disp(Tmon);
% 
%     end
% end
% 
% end


function [Tsum, TmonAll] = collect_raw_overflow_before_vrb(result, IN)

nProvRun = numel(result.year(1).prov);

% 用 cell 保存逐年累计的已建包，避免不同年份 struct 字段顺序不一致导致拼接错误
builtPkgCells = cell(nProvRun, 1);
for ip = 1:nProvRun
    builtPkgCells{ip} = {};
end

rows = struct([]);
monRows = struct([]);
rr = 0;
mm = 0;

for iy = 1:numel(result.year)

    y = result.year(iy).y;
    iy_all = result.year(iy).iy_all;

    w = double(IN.profiles.w_hours_y(iy_all, :)).';
    month = double(IN.timeslice.month(:));

    for ip = 1:nProvRun

        pr = result.year(iy).prov(ip);
        sys = pr.sys;

        % 先把当年新增 chosen 加入累计库。
        % 这样 Praw = 历史已建 + 当年新增，和当年 sys 的组合口径一致。
        if isfield(pr, 'chosen') && ~isempty(pr.chosen)
            for j = 1:numel(pr.chosen)
                builtPkgCells{ip}{end+1, 1} = pr.chosen(j);
            end
        end

        Pabs = double(sys.Pabsorb_MW(:));
        Tn = numel(Pabs);

        assert(numel(w) == Tn, 'w length mismatch in year %d.', y);
        assert(numel(month) == Tn, 'month length mismatch in year %d.', y);

        Praw = zeros(Tn, 1);

        for j = 1:numel(builtPkgCells{ip})
            p = builtPkgCells{ip}{j};

            if isfield(p, 'p_out_MW') && ~isempty(p.p_out_MW)
                pp = double(p.p_out_MW(:));
                assert(numel(pp) == Tn, 'p_out_MW length mismatch in year %d.', y);
                Praw = Praw + pp;
            end
        end

        Puse = getvec(sys, 'Puse_MW', Tn, 0);
        curt = getvec(sys, 'curt_sys_MW', Tn, 0);

        if isfield(sys, 'VRB') && isstruct(sys.VRB)
            chV  = getvec(sys.VRB, 'ch_MW', Tn, 0);
            disV = getvec(sys.VRB, 'dis_MW', Tn, 0);
        else
            chV  = zeros(Tn, 1);
            disV = zeros(Tn, 1);
        end

        raw_overflow_MW = max(Praw - Pabs, 0);
        raw_headroom_MW = max(Pabs - Praw, 0);

        % 外层功率平衡应满足：
        % Puse + chV - disV + curt = Praw
        power_balance_err = Puse + chV - disV + curt - Praw;

        rr = rr + 1;

        rows(rr).Year = y;
        rows(rr).Prov = string(pr.prov_name);

        rows(rr).RawEnergy_TWh = sum(Praw .* w, 'omitnan') / 1e6;
        rows(rr).AbsorbWindow_TWh = sum(Pabs .* w, 'omitnan') / 1e6;

        rows(rr).RawOverflow_GWh = sum(raw_overflow_MW .* w, 'omitnan') / 1e3;
        rows(rr).RawHeadroom_GWh = sum(raw_headroom_MW .* w, 'omitnan') / 1e3;

        rows(rr).VRBCharge_GWh = sum(chV .* w, 'omitnan') / 1e3;
        rows(rr).VRBDischarge_GWh = sum(disV .* w, 'omitnan') / 1e3;

        rows(rr).CurtBeforeH2_GWh = firstnum(sys, {'E_curt_before_H2_MWh'}, 0) / 1e3;
        rows(rr).CurtSys_GWh = firstnum(sys, {'E_curt_MWh'}, 0) / 1e3;

        rows(rr).BindingSlices = nnz(raw_overflow_MW > 1e-6);
        rows(rr).BindingEqHours_year = sum(w(raw_overflow_MW > 1e-6), 'omitnan');

        rows(rr).MaxRawOverflow_MW = max(raw_overflow_MW, [], 'omitnan');
        rows(rr).P95RawOverflow_MW = prctile(raw_overflow_MW, 95);

        rows(rr).VRB_P_MW = firstnum(sys.VRB, {'P_MW'}, 0);
        rows(rr).VRB_E_GWh = firstnum(sys.VRB, {'E_MWh'}, 0) / 1e3;

        rows(rr).PowerBalanceMaxAbsErr_MW = max(abs(power_balance_err), [], 'omitnan');

        if rows(rr).RawOverflow_GWh > 1e-9
            rows(rr).VRBCharge_to_RawOverflow = rows(rr).VRBCharge_GWh / rows(rr).RawOverflow_GWh;
        else
            rows(rr).VRBCharge_to_RawOverflow = NaN;
        end

        % 月度 raw overflow 诊断
        for m = 1:12

            idx = (month == m);

            mm = mm + 1;

            monRows(mm).Year = y;
            monRows(mm).Prov = string(pr.prov_name);
            monRows(mm).Month = m;

            monRows(mm).RawEnergy_GWh = sum(Praw(idx) .* w(idx), 'omitnan') / 1e3;
            monRows(mm).AbsorbWindow_GWh = sum(Pabs(idx) .* w(idx), 'omitnan') / 1e3;
            monRows(mm).RawOverflow_GWh = sum(raw_overflow_MW(idx) .* w(idx), 'omitnan') / 1e3;
            monRows(mm).RawHeadroom_GWh = sum(raw_headroom_MW(idx) .* w(idx), 'omitnan') / 1e3;
            monRows(mm).VRBCharge_GWh = sum(chV(idx) .* w(idx), 'omitnan') / 1e3;
            monRows(mm).VRBDischarge_GWh = sum(disV(idx) .* w(idx), 'omitnan') / 1e3;
            monRows(mm).BindingEqHours = sum(w(idx & raw_overflow_MW > 1e-6), 'omitnan');

        end

    end
end

Tsum = struct2table(rows);
TmonAll = struct2table(monRows);

end

function T = collect_learning_cost_summary(result)

rows = struct([]);
rr = 0;

if ~isfield(result, 'learning_history') || isempty(result.learning_history)
    T = table();
    return;
end

for iy = 1:numel(result.learning_history)
    lh = result.learning_history(iy);

    if isfield(lh, 'year')
        y = double(lh.year);
    else
        y = NaN;
    end

    if isfield(lh, 'cost_diag') && istable(lh.cost_diag)
        Td = lh.cost_diag;
    else
        continue;
    end

    for it = 1:height(Td)
        rr = rr + 1;
        rows(rr).Year = y;
        rows(rr).Tech = string(Td.Tech(it));
        rows(rr).C_2025 = gettabnum(Td, it, 'C_2025', NaN);
        rows(rr).ExternalFactor = gettabnum(Td, it, 'ExternalFactor', NaN);
        rows(rr).InternalMultiplier = gettabnum(Td, it, 'InternalMultiplier', NaN);
        rows(rr).FinalCost = gettabnum(Td, it, 'FinalCost', NaN);
        rows(rr).QModelCum_MWh = gettabnum(Td, it, 'QModelCum_MWh', NaN);
        rows(rr).LearningCase = "";
        if ismember('LearningCase', Td.Properties.VariableNames)
            rows(rr).LearningCase = string(Td.LearningCase(it));
        elseif isfield(lh, 'learning_case')
            rows(rr).LearningCase = string(lh.learning_case);
        end
    end
end

if rr == 0
    T = table();
else
    T = struct2table(rows);
end

end


function T = collect_s4_h2_revenue_postprocess(Tsum)

if isempty(Tsum)
    T = table();
    return;
end

T = Tsum(:, select_existing_vars(Tsum, { ...
    'Scenario','Year','Prov','Etarget_TWh','E_del_TWh','Cost_total_USDyr', ...
    'CurtSys_GWh','BESS_P_MW','BESS_E_GWh','VRB_P_MW','VRB_E_GWh', ...
    'H2_P_MW','H2_E_GWh'}));

H2_kWh_per_kg = 50;
H2_price_CNY_per_kg = 20;
FX_CNY_per_USD = 7.2;

if ~ismember('CurtSys_GWh', T.Properties.VariableNames)
    T.CurtSys_GWh = zeros(height(T), 1);
end
if ~ismember('Cost_total_USDyr', T.Properties.VariableNames)
    T.Cost_total_USDyr = NaN(height(T), 1);
end
if ~ismember('E_del_TWh', T.Properties.VariableNames)
    T.E_del_TWh = NaN(height(T), 1);
end

E_curt_MWh = max(0, T.CurtSys_GWh * 1e3);
E_del_MWh = T.E_del_TWh * 1e6;

T.S4_curt_to_hydrogen_MWh = E_curt_MWh;
T.S4_H2_kg = E_curt_MWh * 1000 / H2_kWh_per_kg;
T.S4_H2_revenue_USD = T.S4_H2_kg * H2_price_CNY_per_kg / FX_CNY_per_USD;
T.S4_LCOE_with_H2_revenue_USD_MWh = ...
    (T.Cost_total_USDyr - T.S4_H2_revenue_USD) ./ max(E_del_MWh, 1e-9);

assert(all(abs(T.S4_curt_to_hydrogen_MWh - E_curt_MWh) <= 1e-9 | isnan(E_curt_MWh)), ...
    'S4 postprocess changed curtailed energy unexpectedly.');

end


function Tcmp = compare_learning_cases(Tall)

if isempty(Tall) || ~all(ismember({'Scenario','Year','Prov'}, Tall.Properties.VariableNames))
    Tcmp = table();
    return;
end

cases = ["S0_no_learning", ...
         "S1_exogenous_only", ...
         "S2_exogenous_plus_endogenous", ...
         "S3_exogenous_plus_high_endogenous"];

metricNames = ["LCOE_main_USD_per_MWh","LCOE_objective_USD_per_MWh", ...
               "BESS_P_MW","VRB_P_MW","H2_P_MW", ...
               "CurtSys_GWh","H2Charge_GWh"];

keys = unique(Tall(:, {'Year','Prov'}), 'rows', 'stable');
rows = struct([]);
rr = 0;

for ik = 1:height(keys)
    rr = rr + 1;
    rows(rr).Year = keys.Year(ik);
    rows(rr).Prov = keys.Prov(ik);

    for ic = 1:numel(cases)
        scen = cases(ic);
        idx = Tall.Year == keys.Year(ik) & Tall.Prov == keys.Prov(ik) & Tall.Scenario == scen;
        suffix = regexprep(char(scen), '[^A-Za-z0-9]', '_');

        for im = 1:numel(metricNames)
            metric = char(metricNames(im));
            outName = [metric '_' suffix];
            if any(idx) && ismember(metric, Tall.Properties.VariableNames)
                j = find(idx, 1, 'first');
                rows(rr).(outName) = gettabnum(Tall, j, metric, NaN);
            else
                rows(rr).(outName) = NaN;
            end
        end
    end
end

if rr == 0
    Tcmp = table();
else
    Tcmp = struct2table(rows);
end

end


function T = collect_h2_sensitivity_summary(result, lambdaVal)

rows = struct([]);
rr = 0;

for iy = 1:numel(result.year)

    y = result.year(iy).y;

    for ip = 1:numel(result.year(iy).prov)

        pr  = result.year(iy).prov(ip);
        s   = pr.summary;
        sys = pr.sys;

        rr = rr + 1;

        Etarget_MWh = getnum(pr, 'Etarget_MWh');
        Efinal_MWh  = getscalar(s, sys, {'E_del_sys_MWh','E_del_MWh'}, NaN);

        excess_MWh = getscalar(s, sys, {'excess_MWh'}, max(0, Efinal_MWh - Etarget_MWh));
        excess_ratio = getscalar(s, sys, {'excess_ratio'}, excess_MWh / max(Etarget_MWh, 1e-9));

        rows(rr).Lambda_USD_per_MWh = lambdaVal;
        rows(rr).Year = y;
        rows(rr).Prov = string(pr.prov_name);

        rows(rr).Etarget_TWh = Etarget_MWh / 1e6;
        rows(rr).Edel_TWh = Efinal_MWh / 1e6;
        rows(rr).Slack_TWh = getscalar(s, sys, {'slack_MWh'}, NaN) / 1e6;

        rows(rr).Excess_TWh = excess_MWh / 1e6;
        rows(rr).ExcessRatio = excess_ratio;
        rows(rr).ExcessOverCap_GWh = getscalar(s, sys, {'excess_overcap_MWh'}, 0) / 1e3;

        rows(rr).H2Active = getscalar(s, sys, {'H2_active_in_outer'}, NaN);
        rows(rr).H2StartYear = getscalar(s, sys, {'H2_start_year'}, NaN);
        rows(rr).LambdaMDefEff_USD_MWh = getscalar(s, sys, {'lambda_mdef_effective_USD_per_MWh'}, NaN);

        rows(rr).VRB_P_MW = getscalar(s, sys.VRB, {'VRB_P_MW','P_MW'}, NaN);
        rows(rr).VRB_E_GWh = getscalar(s, sys.VRB, {'VRB_E_MWh','E_MWh'}, NaN) / 1e3;

        rows(rr).H2_P_MW = getscalar(s, sys.H2, {'H2_P_MW','P_MW'}, NaN);
        rows(rr).H2_E_GWh = getscalar(s, sys.H2, {'H2_E_MWh','E_MWh'}, NaN) / 1e3;

        rows(rr).H2Charge_TWh = getscalar(s, sys, {'E_h2_charge_MWh'}, monthly_sum_safe(sys, 'H2_charge_MWh')) / 1e6;
        rows(rr).H2Discharge_TWh = getscalar(s, sys, {'E_del_h2_MWh'}, monthly_sum_safe(sys, 'H2_discharge_MWh')) / 1e6;
        rows(rr).H2Loss_TWh = getscalar(s, sys, {'E_h2_conversion_loss_MWh'}, ...
            max(0, rows(rr).H2Charge_TWh*1e6 - rows(rr).H2Discharge_TWh*1e6)) / 1e6;

        rows(rr).MonthlyUnmet_TWh = getscalar(s, sys, {'E_monthly_unmet_after_H2_MWh'}, ...
            monthly_sum_safe(sys, 'H2_monthly_deficit_MWh')) / 1e6;

        rows(rr).LCOE_main_USD_per_MWh = getscalar(s, sys, {'LCOE_main_USD_per_MWh'}, NaN);
        rows(rr).LCOE_objective_USD_per_MWh = getscalar(s, sys, {'LCOE_objective_USD_per_MWh'}, NaN);

    end
end

T = struct2table(rows);

end


function v = getnum(S, f, defaultVal)
% getnum
% -------------------------------------------------------------------------
% 安全读取结构体中的数值/逻辑标量字段。
% 注意：本函数用于诊断表中的"标量字段"读取。
% 向量字段请使用 getvec。
% -------------------------------------------------------------------------

if nargin < 3
    defaultVal = NaN;
end

v = defaultVal;

if ~isstruct(S) || ~isfield(S, f) || isempty(S.(f))
    return;
end

raw = S.(f);

if ~(isnumeric(raw) || islogical(raw))
    return;
end

tmp = double(raw);

if isempty(tmp)
    return;
end

% 诊断表里 getnum 只用于标量。如果误传向量，取第一个有限值，避免 struct2table 出错。
tmp = tmp(:);
idx = find(isfinite(tmp), 1, 'first');

if ~isempty(idx)
    v = tmp(idx);
end

end

function v = firstnum(S, fields, defaultVal)
% firstnum
% -------------------------------------------------------------------------
% 在结构体 S 中按字段名列表顺序读取第一个有限数值/逻辑标量。
% 如果字段是向量，则取第一个有限值。
% -------------------------------------------------------------------------

if nargin < 3
    defaultVal = NaN;
end

v = defaultVal;

if ~isstruct(S)
    return;
end

if isstring(fields)
    fields = cellstr(fields);
elseif ischar(fields)
    fields = {fields};
end

for i = 1:numel(fields)

    f = fields{i};

    if isfield(S, f) && ~isempty(S.(f)) && ...
            (isnumeric(S.(f)) || islogical(S.(f)))

        tmp = double(S.(f));
        tmp = tmp(:);
        idx = find(isfinite(tmp), 1, 'first');

        if ~isempty(idx)
            v = tmp(idx);
            return;
        end
    end
end

end


function v = getscalar(S1, S2, fields, defaultVal)
% getscalar
% -------------------------------------------------------------------------
% 依次从 S1、S2 中读取第一个存在的数值/逻辑标量字段。
% 用于兼容：有些字段在 summary 里，有些字段只在 sys / sys.H2 / sys.VRB 里。
% -------------------------------------------------------------------------

if nargin < 4
    defaultVal = NaN;
end

v = firstnum(S1, fields, NaN);

if isfinite(v)
    return;
end

v = firstnum(S2, fields, defaultVal);

end


function v = monthly_sum_safe(sys, fieldName)
% monthly_sum_safe
% -------------------------------------------------------------------------
% 从 sys.monthly 中安全读取月度字段并求和。
% 字段不存在时返回 NaN，避免诊断脚本报错。
% -------------------------------------------------------------------------

v = NaN;

if ~isstruct(sys) || ~isfield(sys, 'monthly') || isempty(sys.monthly)
    return;
end

mon = sys.monthly;

if isfield(mon, fieldName) && ~isempty(mon.(fieldName)) && ...
        (isnumeric(mon.(fieldName)) || islogical(mon.(fieldName)))

    tmp = double(mon.(fieldName)(:));
    if any(isfinite(tmp))
        v = sum(tmp, 'omitnan');
    end
end

end


function Ssub = getsubstruct(S, f)
% getsubstruct
% -------------------------------------------------------------------------
% 安全读取嵌套结构体字段。例如 sys.VRB、sys.H2。
% 如果不存在，则返回空 struct，避免 sys.VRB 不存在时报错。
% -------------------------------------------------------------------------

Ssub = struct();

if isstruct(S) && isfield(S, f) && isstruct(S.(f))
    Ssub = S.(f);
end

end




function v = getvec(S, f, n, defaultVal)

if nargin < 4
    defaultVal = NaN;
end

if isstruct(S) && isfield(S, f) && ~isempty(S.(f)) && ...
        (isnumeric(S.(f)) || islogical(S.(f)))

    v = double(S.(f)(:));

    if numel(v) ~= n
        error('Field %s length mismatch: expected %d, got %d.', f, n, numel(v));
    end

else
    v = defaultVal .* ones(n, 1);
end

end


function T = tag_table_with_scenario(T, scen)

if isempty(T)
    T = table();
    return;
end

scen_col = repmat(string(scen), height(T), 1);

if ismember('Scenario', T.Properties.VariableNames)
    T.Scenario = scen_col;
else
    T = addvars(T, scen_col, 'Before', 1, 'NewVariableNames', 'Scenario');
end

end


function vars = select_existing_vars(T, candidates)

candidates = cellstr(string(candidates));
vars = candidates(ismember(candidates, T.Properties.VariableNames));

end


function T = add_cumulative_storage_ratios(T)

if isempty(T)
    return;
end

T = sortrows(T, select_existing_vars(T, {'Scenario','Prov','Year'}));

% ---------- ExcessOverCap 统一增加 GWh 口径 ----------
if ismember('ExcessOverCap_TWh', T.Properties.VariableNames) && ...
        ~ismember('ExcessOverCap_GWh', T.Properties.VariableNames)
    T.ExcessOverCap_GWh = T.ExcessOverCap_TWh * 1e3;
end

% ---------- 累计风电装机 ----------
if all(ismember({'Scenario','Prov','W_new_GW'}, T.Properties.VariableNames))
    T.W_cum_GW = zeros(height(T), 1);

    scen_list = unique(T.Scenario, 'stable');

    for is = 1:numel(scen_list)
        scen = scen_list(is);
        prov_list = unique(T.Prov(T.Scenario == scen), 'stable');

        for ip = 1:numel(prov_list)
            idx = T.Scenario == scen & T.Prov == prov_list(ip);
            [~, ord] = sort(T.Year(idx));
            idx_find = find(idx);
            idx_ord = idx_find(ord);

            T.W_cum_GW(idx_ord) = cumsum(T.W_new_GW(idx_ord), 'omitnan');
        end
    end
end

% ---------- 储能功率 / 累计风电装机 ----------
if ismember('W_cum_GW', T.Properties.VariableNames)

    if ismember('BESS_P_MW', T.Properties.VariableNames)
        T.BESS_to_Wcum = T.BESS_P_MW ./ max(T.W_cum_GW * 1e3, 1e-9);
    end

    if ismember('VRB_P_MW', T.Properties.VariableNames)
        T.VRB_to_Wcum = T.VRB_P_MW ./ max(T.W_cum_GW * 1e3, 1e-9);
    end

    if ismember('H2_P_MW', T.Properties.VariableNames)
        T.H2P_to_Wcum = T.H2_P_MW ./ max(T.W_cum_GW * 1e3, 1e-9);
    end
end

% ---------- H2 duration ----------
if ~ismember('H2_duration_h', T.Properties.VariableNames) && ...
        all(ismember({'H2_P_MW','H2_E_GWh'}, T.Properties.VariableNames))

    T.H2_duration_h = T.H2_E_GWh * 1e3 ./ max(T.H2_P_MW, 1e-9);
    T.H2_duration_h(T.H2_P_MW <= 1e-9) = NaN;
end

end


function run_basic_summary_QA(Tsum, cfg_i, scen)

fprintf('\n[QA] Basic summary checks for %s\n', scen);

product_qa_vars = {'ProductEnergyGap_MWh','LoadShareSumError','ThetaMonthSumMaxError', ...
    'H2SOCBalanceMaxError_MWh','DeliveryH2DoubleCountMaxError_MWh', ...
    'AnnualTargetViolation_MWh','MonthlyReqMinViolation_MWh', ...
    'MonthlyProductBalanceMaxErr_MWh','SimultaneousH2ChargeDischarge_MWh', ...
    'H2ChargeWhenMonthDeficit_MWh','H2DischargeWhenMonthSurplus_MWh', ...
    'H2GateChargeInNeutral_MWh','H2GateDischargeInNeutral_MWh'};
if all(ismember(product_qa_vars, Tsum.Properties.VariableNames))
    tol = 1e-4;
    bad = abs(Tsum.ProductEnergyGap_MWh) > tol | abs(Tsum.LoadShareSumError) > 1e-8 | ...
        abs(Tsum.ThetaMonthSumMaxError) > 1e-8 | abs(Tsum.H2SOCBalanceMaxError_MWh) > tol | ...
        abs(Tsum.DeliveryH2DoubleCountMaxError_MWh) > tol | ...
        abs(Tsum.AnnualTargetViolation_MWh) > tol | abs(Tsum.MonthlyReqMinViolation_MWh) > tol | ...
        abs(Tsum.MonthlyProductBalanceMaxErr_MWh) > tol | ...
        (Tsum.H2GateEnable & (abs(Tsum.SimultaneousH2ChargeDischarge_MWh) > tol | ...
        abs(Tsum.H2ChargeWhenMonthDeficit_MWh) > tol | abs(Tsum.H2DischargeWhenMonthSurplus_MWh) > tol | ...
        abs(Tsum.H2GateChargeInNeutral_MWh) > tol | abs(Tsum.H2GateDischargeInNeutral_MWh) > tol));
    if any(bad)
        warning('[%s][QA] Deliverable-product curve accounting check failed.', scen);
        disp(Tsum(bad, select_existing_vars(Tsum, [{'Scenario','Year','Prov'}, product_qa_vars])));
    else
        fprintf('[%s][QA] Deliverable-product curve accounting checks passed.\n', scen);
    end
end

% ---------- QA 1：H2TargetEffShare 与 H2ShapeWeight ----------
if ismember('Penalty_total_USD_per_MWh_target', Tsum.Properties.VariableNames)
    bad_penalty = isfinite(Tsum.Penalty_total_USD_per_MWh_target) & ...
        Tsum.Penalty_total_USD_per_MWh_target > 10;
    if any(bad_penalty)
        warning(['[%s][QA] Penalty terms are significant; check constraint pressure before ', ...
            'interpreting these rows as normal engineering solutions.'], scen);
        disp(Tsum(bad_penalty, select_existing_vars(Tsum, ...
            {'Scenario','Year','Prov','LCOE_main_USD_per_MWh', ...
            'LCOE_objective_USD_per_MWh','Penalty_total_USD_per_MWh_target', ...
            'MonthlyDeficitRate','ShapeShortRate','HourlyCoverageScore'})));
    end
end

if all(ismember({'H2ShapeWeight','H2TargetEffShare'}, Tsum.Properties.VariableNames))

    Tsum.H2ShapeTargetGap = Tsum.H2TargetEffShare - Tsum.H2ShapeWeight;

    % 注意：这里不建议用 1e-6，因为月度目标分配、数值四舍五入、
    % 以及有效责任量离散化会带来 1e-4~1e-3 量级差异。
    shape_tol = 5e-3;

    bad = isfinite(Tsum.H2ShapeTargetGap) & abs(Tsum.H2ShapeTargetGap) > shape_tol;

    if any(bad)
        warning('[%s][QA] H2TargetEffShare 与 H2ShapeWeight 差异超过 %.4g，请检查月度责任口径。', ...
            scen, shape_tol);
        disp(Tsum(bad, select_existing_vars(Tsum, ...
            {'Scenario','Year','Prov','H2ShapeWeight','H2TargetEffShare','H2ShapeTargetGap'})));
    else
        fprintf('[%s][QA] H2 月度责任量爬坡检查通过。\n', scen);
    end
end

% ---------- QA 2：H2 start_year 是否生效 ----------
if all(ismember({'Year','H2StartYear','H2Active','H2_P_MW','H2Charge_GWh'}, Tsum.Properties.VariableNames))

    early_h2 = Tsum.Year < Tsum.H2StartYear & ...
        (Tsum.H2Active > 0.5 | Tsum.H2_P_MW > 1e-6 | Tsum.H2Charge_GWh > 1e-6);

    if any(early_h2)
        warning('[%s][QA] 存在 H2 start_year 之前 H2 被启用或有容量/充电。', scen);
        disp(Tsum(early_h2, select_existing_vars(Tsum, ...
            {'Scenario','Year','Prov','H2StartYear','H2Active','H2_P_MW','H2_E_GWh','H2Charge_GWh'})));
    else
        fprintf('[%s][QA] H2 start_year 检查通过。\n', scen);
    end
end

% ---------- QA 3：年度超额软上限 ----------
if all(ismember({'ExcessRatio','ExcessCapFrac'}, Tsum.Properties.VariableNames))

    over_soft_cap = Tsum.ExcessRatio > Tsum.ExcessCapFrac + 1e-6;

    if any(over_soft_cap)
        fprintf('[%s][QA] 以下年份超过年度软上限，需看 ExcessOverCap 是否为正并进入惩罚：\n', scen);
        disp(Tsum(over_soft_cap, select_existing_vars(Tsum, ...
            {'Scenario','Year','Prov','Etarget_TWh','E_del_TWh','ExcessRatio', ...
            'ExcessCapFrac','ExcessOverCap_TWh','ExcessOverCap_GWh','LambdaExcess_USD_MWh'})));
    else
        fprintf('[%s][QA] 年度超额比例均未超过软上限。\n', scen);
    end
end

% ---------- QA 4：H2 duration ----------
h2_min_h = 720;
if isfield(cfg_i, 'h2') && isfield(cfg_i.h2, 'duration_min_h') && ...
        ~isempty(cfg_i.h2.duration_min_h)
    h2_min_h = double(cfg_i.h2.duration_min_h);
end

if all(ismember({'H2_P_MW','H2_duration_h'}, Tsum.Properties.VariableNames))

    bad_h2_duration = Tsum.H2_P_MW > 1e-6 & ...
        Tsum.H2_duration_h < h2_min_h * (1 - 1e-6);

    if any(bad_h2_duration)
        warning('[%s][QA] H2 duration 低于 duration_min_h=%.3g h，请检查 H2 容量约束。', ...
            scen, h2_min_h);
        disp(Tsum(bad_h2_duration, select_existing_vars(Tsum, ...
            {'Scenario','Year','Prov','H2_P_MW','H2_E_GWh','H2_duration_h'})));
    else
        fprintf('[%s][QA] H2 duration check passed.\n', scen);
    end
end

% ---------- QA 5：VRB 规模提醒 ----------
if all(ismember({'VRB_to_Wcum','VRB_P_util_ch','VRB_P_util_dis'}, Tsum.Properties.VariableNames))

    flag_large_vrb = Tsum.VRB_to_Wcum > 0.35;

    if any(flag_large_vrb)
        fprintf('[%s][QA] 以下年份 VRB/W_cum 较高，不一定是错误，但建议重点解释或做敏感性：\n', scen);
        disp(Tsum(flag_large_vrb, select_existing_vars(Tsum, ...
            {'Scenario','Year','Prov','W_cum_GW','VRB_P_MW','VRB_E_GWh', ...
            'VRB_to_Wcum','VRB_duration_h','VRB_P_util_ch','VRB_P_util_dis'})));
    else
        fprintf('[%s][QA] VRB/W_cum 未出现明显异常偏高。\n', scen);
    end
end

end


function run_h2_energy_QA(TH2, scen)

if isempty(TH2)
    fprintf('[%s][H2 QA] TH2 table is empty.\n', scen);
    return;
end

if ismember('H2BalanceErr_MWh', TH2.Properties.VariableNames)

    tol_balance_MWh = 1e-3;
    bad_balance = TH2.H2BalanceErr_MWh > tol_balance_MWh;

    if any(bad_balance)
        warning('[%s][H2 QA] 存在 E_final != E_before_H2 - H2_charge + H2_discharge 的年份。', scen);
        disp(TH2(bad_balance, :));
    else
        fprintf('[%s][H2 QA] 年度 H2 能量平衡检查通过。\n', scen);
    end
else
    fprintf('[%s][H2 QA] TH2 中没有 H2BalanceErr_MWh 字段，跳过能量平衡误差检查。\n', scen);
end

end


function run_vrb_raw_overflow_QA(Traw, scen)

if isempty(Traw)
    fprintf('[%s][VRB QA] Traw table is empty.\n', scen);
    return;
end

if all(ismember({'RawOverflow_GWh','VRBCharge_GWh'}, Traw.Properties.VariableNames))

    flag_vrb_without_overflow = ...
        Traw.RawOverflow_GWh < 1e-6 & ...
        Traw.VRBCharge_GWh > 1e-6;

    if any(flag_vrb_without_overflow)
        warning('[%s][VRB QA] 存在 RawOverflow≈0 但 VRBCharge>0 的年份。', scen);
        disp(Traw(flag_vrb_without_overflow, :));
    else
        fprintf('[%s][VRB QA] 未发现 RawOverflow≈0 但 VRBCharge>0 的异常年份。\n', scen);
    end
end

if ismember('PowerBalanceMaxAbsErr_MW', Traw.Properties.VariableNames)

    flag_balance_bad = Traw.PowerBalanceMaxAbsErr_MW > 1e-4;

    if any(flag_balance_bad)
        warning('[%s][VRB QA] 外层小时功率平衡误差偏大。', scen);
        disp(Traw(flag_balance_bad, :));
    else
        fprintf('[%s][VRB QA] Puse + chV - disV + curt 与 Praw 的功率平衡误差正常。\n', scen);
    end
end

end


function print_h2_trigger_summary(result, scen)

fprintf('\n================ H2 月度责任触发诊断：%s ================\n', scen);

for iy = 1:numel(result.year)

    y = result.year(iy).y;

    for ip = 1:numel(result.year(iy).prov)

        pr = result.year(iy).prov(ip);

        if ~isfield(pr, 'sys') || ~isstruct(pr.sys) || ...
                ~isfield(pr.sys, 'monthly') || isempty(pr.sys.monthly)
            continue;
        end

        sys = pr.sys;
        mon = sys.monthly;

        target_full = getvec(mon, 'H2_target_full_MWh', 12, NaN);
        target_eff  = getvec(mon, 'H2_target_MWh', 12, NaN);
        final_m     = getvec(mon, 'final_delivery_after_H2_MWh', 12, NaN);

        margin_eff = final_m - target_eff;
        ratio_to_full = final_m ./ max(target_full, 1e-9);

        [crit_theta, idx_min] = min(ratio_to_full);

        fprintf('\n[%s | %s | %d]\n', scen, string(pr.prov_name), y);

        if isfield(sys, 'H2_monthly_shape_weight')
            fprintf('H2 shape weight = %.4f\n', sys.H2_monthly_shape_weight);
        end

        fprintf('Effective target sum = %.3f TWh\n', sum(target_eff, 'omitnan') / 1e6);
        fprintf('Final delivery sum   = %.3f TWh\n', sum(final_m, 'omitnan') / 1e6);
        fprintf('Min monthly margin   = %.3f GWh\n', min(margin_eff, [], 'omitnan') / 1e3);
        fprintf('Critical theta approx = %.4f, binding-nearest month = %d\n', ...
            crit_theta, idx_min);

        Ttrigger = table( ...
            getvec(mon, 'month', 12, NaN), ...
            target_full / 1e3, ...
            target_eff / 1e3, ...
            final_m / 1e3, ...
            margin_eff / 1e3, ...
            ratio_to_full, ...
            'VariableNames', {'Month','TargetFull_GWh','TargetEff_GWh', ...
            'Final_GWh','MarginEff_GWh','Final_to_FullTarget'} ...
        );

        disp(Ttrigger);
    end
end

end


function Tcmp = compare_learning_vs_nolearning(Tall, scenS2, scenS0)

TL = Tall(Tall.Scenario == string(scenS2), :);
TN = Tall(Tall.Scenario == string(scenS0), :);

rows = struct([]);
rr = 0;

for i = 1:height(TL)

    idx = TN.Year == TL.Year(i) & TN.Prov == TL.Prov(i);

    if ~any(idx)
        continue;
    end

    j = find(idx, 1, 'first');
    rr = rr + 1;

    rows(rr).Year = TL.Year(i);
    rows(rr).Prov = TL.Prov(i);

    rows(rr).LCOE_main_S2 = gettabnum(TL, i, 'LCOE_main_USD_per_MWh', NaN);
    rows(rr).LCOE_main_S0 = gettabnum(TN, j, 'LCOE_main_USD_per_MWh', NaN);
    rows(rr).Delta_LCOE_main_S0_minus_S2 = rows(rr).LCOE_main_S0 - rows(rr).LCOE_main_S2;

    rows(rr).LCOE_objective_S2 = gettabnum(TL, i, 'LCOE_objective_USD_per_MWh', NaN);
    rows(rr).LCOE_objective_S0 = gettabnum(TN, j, 'LCOE_objective_USD_per_MWh', NaN);
    rows(rr).Delta_LCOE_objective_S0_minus_S2 = rows(rr).LCOE_objective_S0 - rows(rr).LCOE_objective_S2;

    rows(rr).W_new_GW_S2 = gettabnum(TL, i, 'W_new_GW', NaN);
    rows(rr).W_new_GW_S0 = gettabnum(TN, j, 'W_new_GW', NaN);
    rows(rr).Delta_W_new_GW_S2_minus_S0 = ...
        rows(rr).W_new_GW_S2 - rows(rr).W_new_GW_S0;

    rows(rr).VRB_P_MW_S2 = gettabnum(TL, i, 'VRB_P_MW', NaN);
    rows(rr).VRB_P_MW_S0 = gettabnum(TN, j, 'VRB_P_MW', NaN);
    rows(rr).Delta_VRB_P_MW_S2_minus_S0 = ...
        rows(rr).VRB_P_MW_S2 - rows(rr).VRB_P_MW_S0;

    rows(rr).H2_P_MW_S2 = gettabnum(TL, i, 'H2_P_MW', NaN);
    rows(rr).H2_P_MW_S0 = gettabnum(TN, j, 'H2_P_MW', NaN);
    rows(rr).Delta_H2_P_MW_S2_minus_S0 = ...
        rows(rr).H2_P_MW_S2 - rows(rr).H2_P_MW_S0;

    rows(rr).H2Charge_GWh_S2 = gettabnum(TL, i, 'H2Charge_GWh', NaN);
    rows(rr).H2Charge_GWh_S0 = gettabnum(TN, j, 'H2Charge_GWh', NaN);
    rows(rr).Delta_H2Charge_GWh_S2_minus_S0 = ...
        rows(rr).H2Charge_GWh_S2 - rows(rr).H2Charge_GWh_S0;

    rows(rr).ExcessRatio_S2 = gettabnum(TL, i, 'ExcessRatio', NaN);
    rows(rr).ExcessRatio_S0 = gettabnum(TN, j, 'ExcessRatio', NaN);
end

if rr == 0
    Tcmp = table();
else
    Tcmp = struct2table(rows);
end

end


function v = gettabnum(T, row, varName, defaultVal)

if nargin < 4
    defaultVal = NaN;
end

if istable(T) && row >= 1 && row <= height(T) && ...
        ismember(varName, T.Properties.VariableNames)

    x = T.(varName)(row);

    if isnumeric(x) || islogical(x)
        v = double(x);
    else
        v = defaultVal;
    end
else
    v = defaultVal;
end

end

function T = qa_absorb_inputs_before_run_local(IN, prov_list, scenario_name)
% qa_absorb_inputs_before_run_local
% -------------------------------------------------------------------------
% 在正式运行优化前检查：
% 1) 省份是否能匹配；
% 2) 每个规划年的省级负荷是否为正；
% 3) alpha_by_prov_year 是否为正；
% 4) alpha * demand 得到的年度消纳窗口是否为正。
% -------------------------------------------------------------------------

years = double(IN.CFG.YEARS(:));
nY = numel(years);

prov_names = string(IN.demand.prov_names(:));

if nargin < 2 || isempty(prov_list) || any(string(prov_list) == "all")
    pid_list = (1:numel(prov_names)).';
else
    req = string(prov_list(:));
    pid_list = zeros(numel(req), 1);
    for i = 1:numel(req)
        hit = find(prov_names == req(i), 1);
        if isempty(hit)
            error('[QA] Province "%s" not found in IN.demand.prov_names.', req(i));
        end
        pid_list(i) = hit;
    end
end

rows = struct([]);
rr = 0;

for ip = 1:numel(pid_list)
    pid = pid_list(ip);

    for iy = 1:nY
        y = years(iy);

        D = squeeze(double(IN.demand.D_MW(pid, iy, :)));
        D = D(:);

        w = get_year_weights_local(IN, iy);
        w = w(:);

        if numel(D) ~= numel(w)
            error('[QA] D_MW and w_hours length mismatch: prov=%s, year=%d, numel(D)=%d, numel(w)=%d.', ...
                prov_names(pid), y, numel(D), numel(w));
        end

        alpha = read_alpha_for_qa_local(IN, pid, iy, scenario_name);

        Pabs = alpha .* D;

        rr = rr + 1;
        rows(rr).Prov = prov_names(pid);
        rows(rr).Year = y;
        rows(rr).Alpha = alpha;
        rows(rr).D_min_MW = min(D, [], 'omitnan');
        rows(rr).D_max_MW = max(D, [], 'omitnan');
        rows(rr).Eload_TWh = sum(D .* w, 'omitnan') / 1e6;
        rows(rr).Eabsorb_TWh = sum(Pabs .* w, 'omitnan') / 1e6;
        rows(rr).AnyNaN_D = any(~isfinite(D));
        rows(rr).AnyNegative_D = any(D < -1e-9);
    end
end

T = struct2table(rows);

end


function w = get_year_weights_local(IN, iy)
% get_year_weights_local
% -------------------------------------------------------------------------
% 兼容 w_hours_y 为 [nYear x T] 或 [T x nYear] 的情况。
% -------------------------------------------------------------------------

W = double(IN.profiles.w_hours_y);

if ismatrix(W) && size(W, 1) >= iy
    w = W(iy, :).';
elseif ismatrix(W) && size(W, 2) >= iy
    w = W(:, iy);
else
    error('[QA] Cannot read IN.profiles.w_hours_y for iy=%d.', iy);
end

w = double(w(:));

end


function alpha = read_alpha_for_qa_local(IN, pid, iy, scenario_name)
% read_alpha_for_qa_local
% -------------------------------------------------------------------------
% 读取 alpha_by_prov_year，兼容矩阵或结构体存储。
% -------------------------------------------------------------------------

alpha = NaN;

if ~isfield(IN, 'absorb_window') || ~isfield(IN.absorb_window, 'alpha_by_prov_year')
    error('[QA] IN.absorb_window.alpha_by_prov_year not found.');
end

A = IN.absorb_window.alpha_by_prov_year;
sc = lower(string(scenario_name));

if isstruct(A)
    if isfield(A, sc)
        M = A.(sc);
    elseif isfield(A, 'mid')
        M = A.mid;
    else
        fn = fieldnames(A);
        M = A.(fn{1});
        warning('[QA] alpha_by_prov_year has no scenario "%s"; using field "%s".', sc, fn{1});
    end
else
    M = A;
end

M = double(M);

if pid > size(M,1) || iy > size(M,2)
    error('[QA] alpha_by_prov_year size mismatch: size=%dx%d, pid=%d, iy=%d.', ...
        size(M,1), size(M,2), pid, iy);
end

alpha = M(pid, iy);

end
