clear; clc; close all;

RESULT_MAT = 'result_storage_learning_cases_rev02_deliverable_product.mat';

target_prov = "Guangxi";   % Current completed case: Guangxi S0/S1/S2/S3
target_case_main = "S2_exogenous_plus_endogenous";

plot_years_profile = [2030 2040 2050];
profile_hours_to_plot = 1:8760;
profile_hours_zoom = 1:168;

save_png = true;
save_pdf = true;
save_fig = true;

OUT_FIG = 'figures_storage_learning_rev02';
OUT_TAB = 'tables_storage_learning_rev02';

set(groot,'defaultAxesFontName','Times New Roman');
set(groot,'defaultTextFontName','Times New Roman');
LW = 1.6;

if ~isfile(RESULT_MAT)
    error('Result MAT file not found: %s', RESULT_MAT);
end
if ~exist(OUT_FIG, 'dir'), mkdir(OUT_FIG); end
if ~exist(OUT_TAB, 'dir'), mkdir(OUT_TAB); end

missing_warnings = strings(0,1);

fprintf('[LOAD] Reading %s\n', RESULT_MAT);
S = load(RESULT_MAT);
[runs, missing_warnings] = normalize_runs_from_loaded_struct(S, missing_warnings);

if isempty(runs)
    error('No readable result structure found. Tried RESULTS_BY_CASE, RUNS, result, and result_S2.');
end

scenario_names = string({runs.Scenario}).';
fprintf('[INFO] Scenarios read:\n');
disp(scenario_names);

[T_summary, T_storage, T_learning, missing_warnings] = collect_all_tables(runs, missing_warnings);
T_summary = add_wind_cumulative(T_summary);
T_Pshape_QA = build_pshape_qa_table(T_summary);

all_provs = unique(T_summary.Prov, 'stable');
fprintf('[INFO] Provinces read:\n');
disp(all_provs);

if ~any(all_provs == target_prov)
    fprintf('[ERROR] Available provinces are:\n');
    disp(all_provs);
    error('Target province "%s" not found in result file.', target_prov);
end

fprintf('[INFO] Year counts by scenario and province:\n');
for i = 1:numel(runs)
    scen = string(runs(i).Scenario);
    idx = T_summary.Scenario == scen;
    provs_i = unique(T_summary.Prov(idx), 'stable');
    for ip = 1:numel(provs_i)
        nyr = nnz(idx & T_summary.Prov == provs_i(ip));
        fprintf('  %s | %s: %d years\n', scen, provs_i(ip), nyr);
    end
end

T_S4 = table(); %#ok<NASGU> % Rev02 does not run S4 green-hydrogen sales.
[T_profile_QA, missing_warnings] = collect_profile_qa(runs, target_prov, target_case_main, 2050, missing_warnings, true);

write_table_both(T_summary, fullfile(OUT_TAB, 'T_summary'));
write_table_both(T_storage, fullfile(OUT_TAB, 'T_storage'));
write_table_both(T_learning, fullfile(OUT_TAB, 'T_learning'));
write_table_both(T_profile_QA, fullfile(OUT_TAB, 'T_profile_QA'));
write_table_both(T_Pshape_QA, fullfile(OUT_TAB, 'T_Pshape_QA'));

fprintf('[OUTPUT] Tables saved in: %s\n', fullfile(pwd, OUT_TAB));

plot_fig01_lcoe(T_summary, target_prov, OUT_FIG, save_png, save_pdf, save_fig, LW);
plot_fig02_wind(T_summary, target_prov, OUT_FIG, save_png, save_pdf, save_fig, LW);
plot_fig03_storage_s2(T_storage, target_prov, target_case_main, OUT_FIG, save_png, save_pdf, save_fig, LW);
plot_fig04_storage_compare(T_storage, target_prov, OUT_FIG, save_png, save_pdf, save_fig, LW);
plot_fig05_cost_path(T_learning, target_prov, OUT_FIG, save_png, save_pdf, save_fig, LW);
plot_fig06_profiles(runs, target_prov, target_case_main, profile_hours_to_plot, OUT_FIG, save_png, save_pdf, save_fig, LW, "annual8760");
plot_fig06_profiles(runs, target_prov, target_case_main, profile_hours_zoom, OUT_FIG, save_png, save_pdf, save_fig, LW, "zoom168");
plot_fig06b_system_bess(runs, target_prov, target_case_main, profile_hours_zoom, OUT_FIG, save_png, save_pdf, save_fig, LW);
plot_fig07_vrb(runs, target_prov, target_case_main, profile_hours_zoom, OUT_FIG, save_png, save_pdf, save_fig, LW);
plot_fig08_h2_monthly(runs, target_prov, target_case_main, OUT_FIG, save_png, save_pdf, save_fig, LW);
plot_fig09_vrb_diag(T_storage, target_prov, target_case_main, OUT_FIG, save_png, save_pdf, save_fig, LW);

fprintf('[OUTPUT] Figures saved in: %s\n', fullfile(pwd, OUT_FIG));

fprintf('\n[WARNINGS] Missing-field summary:\n');
if isempty(missing_warnings)
    fprintf('  None.\n');
else
    missing_warnings = unique(missing_warnings, 'stable');
    for i = 1:numel(missing_warnings)
        fprintf('  - %s\n', missing_warnings(i));
    end
end

function [runs, warns] = normalize_runs_from_loaded_struct(S, warns)
runs = struct('Scenario', {}, 'Result', {}, 'Cfg', {});

if isfield(S, 'RESULTS_BY_CASE') && isstruct(S.RESULTS_BY_CASE) && ~isempty(fieldnames(S.RESULTS_BY_CASE))
    fn = fieldnames(S.RESULTS_BY_CASE);
    for i = 1:numel(fn)
        runs(end+1).Scenario = string(fn{i}); %#ok<AGROW>
        runs(end).Result = S.RESULTS_BY_CASE.(fn{i});
        runs(end).Cfg = struct();
    end
    return;
end

if isfield(S, 'RUNS') && isstruct(S.RUNS) && ~isempty(S.RUNS)
    for i = 1:numel(S.RUNS)
        scen = getstr_any(S.RUNS(i), {'Scenario','scenario','Case','case','Name','name'}, "RUN_" + i);
        res = getfield_any(S.RUNS(i), {'Result','result','res'});
        if isempty(res)
            warns(end+1) = "RUNS entry missing Result/result field; skipped."; %#ok<AGROW>
            continue;
        end
        runs(end+1).Scenario = scen; %#ok<AGROW>
        runs(end).Result = res;
        runs(end).Cfg = getfield_any(S.RUNS(i), {'Cfg','cfg'}, struct());
    end
    if ~isempty(runs), return; end
end

if isfield(S, 'result')
    runs(end+1).Scenario = "result"; %#ok<AGROW>
    runs(end).Result = S.result;
    runs(end).Cfg = getfield_any(S, {'cfg'}, struct());
end
if isfield(S, 'result_S2')
    runs(end+1).Scenario = "S2_exogenous_plus_endogenous"; %#ok<AGROW>
    runs(end).Result = S.result_S2;
    runs(end).Cfg = getfield_any(S, {'cfg'}, struct());
end
end

function [T_summary, T_storage, T_learning, warns] = collect_all_tables(runs, warns)
T_summary = table();
T_storage = table();
T_learning = table();

for ir = 1:numel(runs)
    scen = string(runs(ir).Scenario);
    result = runs(ir).Result;

    [Ts, Tst, warns] = collect_summary_storage_one(result, scen, warns);
    Tl = collect_learning_one(result, scen);
    if isempty(Tl)
        warns(end+1) = "No learning cost_diag found for scenario " + scen + "."; %#ok<AGROW>
    end

    T_summary = [T_summary; Ts]; %#ok<AGROW>
    T_storage = [T_storage; Tst]; %#ok<AGROW>
    T_learning = [T_learning; Tl]; %#ok<AGROW>
end

if ~isempty(T_summary)
    T_summary = sortrows(T_summary, {'Scenario','Prov','Year'});
end
if ~isempty(T_storage)
    T_storage = sortrows(T_storage, {'Scenario','Prov','Year'});
end
if ~isempty(T_learning) && all(ismember({'Scenario','Year','Tech'}, T_learning.Properties.VariableNames))
    T_learning = sortrows(T_learning, {'Scenario','Year','Tech'});
end
end

function [Tsum, Tstor, warns] = collect_summary_storage_one(result, scen, warns)
rowsS = empty_summary_rows();
rowsE = empty_storage_rows();
rr = 0;

if ~isstruct(result) || ~isfield(result, 'year') || isempty(result.year)
    Tsum = table();
    Tstor = table();
    warns(end+1) = "Scenario " + scen + " has no result.year structure."; %#ok<AGROW>
    return;
end

for iy = 1:numel(result.year)
    yrNode = result.year(iy);
    y = getnum_any(yrNode, {'y','year','Year'}, NaN);
    if ~isfield(yrNode, 'prov') || isempty(yrNode.prov), continue; end

    for ip = 1:numel(yrNode.prov)
        pr = yrNode.prov(ip);
        s = getfield_any(pr, {'summary'}, struct());
        sys = getfield_any(pr, {'sys'}, struct());
        BESS = getfield_any(sys, {'BESS'}, struct());
        VRB = getfield_any(sys, {'VRB'}, struct());
        H2 = getfield_any(sys, {'H2'}, struct());

        rr = rr + 1;
        prov = getstr_any(pr, {'prov_name','Prov','prov','province','name'}, "unknown");

        Etarget_MWh = getnum_any_multi({pr, s, sys}, {'Etarget_MWh','E_target_MWh','target_MWh'}, NaN);
        E_del_MWh = getnum_any_multi({s, sys, pr}, {'E_del_sys_MWh','E_del_MWh','E_final_MWh','Edel_MWh'}, NaN);
        Slack_MWh = getnum_any_multi({s, sys, pr}, {'slack_MWh','Slack_MWh'}, NaN);
        Excess_MWh = getnum_any_multi({s, sys, pr}, {'excess_MWh','Excess_MWh'}, max(0, E_del_MWh - Etarget_MWh));
        ExcessRatio = getnum_any_multi({s, sys, pr}, {'excess_ratio','ExcessRatio'}, Excess_MWh / max(Etarget_MWh, 1e-9));
        CurtSys_MWh = getnum_any_multi({s, sys, pr}, {'E_curt_sys_MWh','E_curt_MWh','CurtSys_MWh'}, NaN);
        CurtBeforeH2_MWh = getnum_any_multi({s, sys, pr}, {'E_curt_before_H2_MWh','CurtBeforeH2_MWh'}, NaN);
        Cost_total_USDyr = getnum_any_multi({s, sys, pr}, {'C_invest_oper_annual_USDyr','C_total_annual_USDyr','Cost_total_USDyr','CostTotal_USDyr'}, NaN);
        LCOE_main = getnum_any_multi({s, sys, pr}, {'LCOE_main_USD_per_MWh'}, NaN);
        LCOE_objective = getnum_any_multi({s, sys, pr}, {'LCOE_objective_USD_per_MWh'}, NaN);
        LCOE_final = getnum_any_multi({s, sys, pr}, {'LCOE_actual_delivery_USD_per_MWh'}, NaN);
        Penalty_intensity = getnum_any_multi({s, sys, pr}, {'Penalty_total_USD_per_MWh_target'}, NaN);
        if ~isfinite(Cost_total_USDyr) && isfinite(LCOE_final) && isfinite(E_del_MWh)
            Cost_total_USDyr = LCOE_final * E_del_MWh;
        end

        nChosen = 0;
        W_new_GW = getnum_any_multi({s, sys, pr}, {'W_new_GW','Wnew_GW'}, NaN);
        if isfield(pr, 'chosen') && ~isempty(pr.chosen)
            nChosen = numel(pr.chosen);
            if ~isfinite(W_new_GW) && isfield(pr.chosen, 'W_MW')
                W_new_GW = sum(double([pr.chosen.W_MW]), 'omitnan') / 1e3;
            end
        end
        if ~isfinite(W_new_GW), W_new_GW = 0; end

        SolverTag = getstr_any(sys, {'outer_solver_tag','SolverTag','solver_tag'}, "");
        UsedFallbackSolver = getlogical_any(sys, {'outer_solver_used_fallback','UsedFallbackSolver'}, false);

        rowsS(rr).Scenario = scen;
        rowsS(rr).Prov = prov;
        rowsS(rr).Year = y;
        rowsS(rr).Etarget_TWh = Etarget_MWh / 1e6;
        Pshape_MW = getvec_any(sys, {'Pshape_MW'}, []);
        Pqual_MW = getvec_any(sys, {'Pqual_MW'}, []);
Pcredit_MW = getvec_any(sys, {'P_final_MW','Pcredit_MW'}, []);
        Pdel_MW = getvec_any(sys, {'Pdel_MW','Puse_MW'}, []);
        Pwind_after_project_BESS_MW = getvec_any(s, ...
            {'Pwind_after_project_BESS_MW','BESS_after_profile_MW'}, []);
        delivery = getfield_any(sys, {'delivery'}, struct());
        Eshape_MWh = getnum_any(delivery, {'Eshape_MWh'}, NaN);
        rowsS(rr).Eshape_MWh = Eshape_MWh;
        rowsS(rr).Etarget_MWh = Etarget_MWh;
        rowsS(rr).Eshape_over_Etarget = Eshape_MWh / Etarget_MWh;
        rowsS(rr).Pshape_min_MW = safe_min(Pshape_MW);
        rowsS(rr).Pshape_max_MW = safe_max(Pshape_MW);
        rowsS(rr).Pshape_mean_MW = safe_mean(Pshape_MW);
        rowsS(rr).Pqual_max_MW = safe_max(Pqual_MW);
        rowsS(rr).Pqual_mean_MW = safe_mean(Pqual_MW);
        rowsS(rr).Pcredit_max_MW = safe_max(Pcredit_MW);
        rowsS(rr).Pcredit_mean_MW = safe_mean(Pcredit_MW);
        rowsS(rr).Pdel_min_MW = safe_min(Pdel_MW);
        rowsS(rr).Pdel_max_MW = safe_max(Pdel_MW);
        rowsS(rr).Pdel_mean_MW = safe_mean(Pdel_MW);
        rowsS(rr).Pwind_after_project_BESS_min_MW = safe_min(Pwind_after_project_BESS_MW);
        rowsS(rr).Pwind_after_project_BESS_max_MW = safe_max(Pwind_after_project_BESS_MW);
        rowsS(rr).Pwind_after_project_BESS_mean_MW = safe_mean(Pwind_after_project_BESS_MW);
        rowsS(rr).E_del_TWh = E_del_MWh / 1e6;
        rowsS(rr).Slack_TWh = Slack_MWh / 1e6;
        rowsS(rr).Excess_TWh = Excess_MWh / 1e6;
        rowsS(rr).ExcessRatio = ExcessRatio;
        rowsS(rr).CurtSys_GWh = CurtSys_MWh / 1e3;
        rowsS(rr).CurtBeforeH2_GWh = CurtBeforeH2_MWh / 1e3;
        rowsS(rr).LCOE_main_USD_per_MWh = LCOE_main;
        rowsS(rr).LCOE_objective_USD_per_MWh = LCOE_objective;
        rowsS(rr).LCOE_actual_delivery_USD_per_MWh = LCOE_final;
        rowsS(rr).Penalty_total_USD_per_MWh_target = Penalty_intensity;
        rowsS(rr).HourlyCoverageScore = getnum_any_multi({s, sys, delivery}, {'HourlyCoverageScore'}, NaN);
        rowsS(rr).ShapeShortRate = getnum_any_multi({s, sys, delivery}, {'ShapeShortRate'}, NaN);
        rowsS(rr).ShapeAbsDevRate = getnum_any_multi({s, sys, delivery}, {'ShapeAbsDevRate'}, NaN);
        rowsS(rr).MonthlyDeficitRate = getnum_any_multi({s, sys}, {'MonthlyDeficitRate'}, NaN);
        rowsS(rr).CostTotal_BillionUSDyr = Cost_total_USDyr / 1e9;
        rowsS(rr).Cost_total_USDyr = Cost_total_USDyr;
        rowsS(rr).nChosen = nChosen;
        rowsS(rr).W_new_GW = W_new_GW;
        rowsS(rr).W_cum_GW = NaN;
        rowsS(rr).SolverTag = SolverTag;
        rowsS(rr).UsedFallbackSolver = UsedFallbackSolver;

        H2_ch_MWh = getnum_any_multi({s, sys, H2}, {'E_h2_charge_MWh','H2_charge_MWh','E_charge_h2_MWh'}, NaN);
        H2_dis_MWh = getnum_any_multi({s, sys, H2}, {'E_del_h2_MWh','H2_discharge_MWh','E_discharge_h2_MWh','E_del_h2_MWh'}, NaN);
        H2_loss_MWh = getnum_any_multi({s, sys, H2}, {'E_h2_conversion_loss_MWh','H2_loss_MWh'}, NaN);
        if ~isfinite(H2_ch_MWh)
            H2_ch_MWh = monthly_sum_any(sys, {'H2_charge_MWh','charge_MWh'});
        end
        if ~isfinite(H2_dis_MWh)
            H2_dis_MWh = monthly_sum_any(sys, {'H2_discharge_MWh','discharge_MWh'});
        end
        if ~isfinite(H2_loss_MWh) && isfinite(H2_ch_MWh) && isfinite(H2_dis_MWh)
            H2_loss_MWh = max(0, H2_ch_MWh - H2_dis_MWh);
        end
        if ~isfinite(H2_ch_MWh) || ~isfinite(H2_dis_MWh) || ~isfinite(H2_loss_MWh)
            warns(end+1) = "H2 charge/discharge/loss missing for " + scen + " " + prov + " " + y + "; filled NaN where unavailable."; %#ok<AGROW>
        end

        rowsS(rr).DeliveryMode = getstr_any(delivery, {'mode'}, "");
        rowsS(rr).ShapeType = getstr_any(delivery, {'shape_type'}, "");
        rowsS(rr).ShapeDevPos_TWh = getnum_any_multi({s, delivery}, {'ShapeDevPos_TWh'}, NaN);
        rowsS(rr).ShapeDevNeg_TWh = getnum_any_multi({s, delivery}, {'ShapeDevNeg_TWh'}, NaN);
        rowsS(rr).ShapeDevAbs_TWh = getnum_any_multi({s, delivery}, {'ShapeDevAbs_TWh'}, NaN);
        rowsS(rr).ShapeDevNet_TWh = getnum_any_multi({s, delivery}, {'ShapeDevNet_TWh'}, NaN);
        rowsS(rr).ShapeDevPosRatio = getnum_any_multi({s, delivery}, {'ShapeDevPosRatio'}, NaN);
        rowsS(rr).ShapeDevNegRatio = getnum_any_multi({s, delivery}, {'ShapeDevNegRatio'}, NaN);
        rowsS(rr).ShapeDevAbsRatio = getnum_any_multi({s, delivery}, {'ShapeDevAbsRatio'}, NaN);
        rowsS(rr).ShapeDevNetRatio = getnum_any_multi({s, delivery}, {'ShapeDevNetRatio'}, NaN);
        rowsS(rr).CurtailmentRate = getnum_any_multi({s, delivery}, {'CurtailmentRate'}, NaN);
        rowsS(rr).CurtailmentCapFrac = getnum_any_multi({s, delivery}, {'CurtailmentCapFrac'}, NaN);
        rowsS(rr).DevPosCapFrac = getnum_any_multi({s, delivery}, {'DevPosCapFrac','dev_pos_cap_frac'}, NaN);
        rowsS(rr).MaxDevPosOverPshape = getnum_any_multi({s, delivery}, {'MaxDevPosOverPshape','max_dev_pos_over_pshape'}, NaN);
        rowsS(rr).E_physical_direct_TWh = getnum_any_multi({s, sys}, {'E_physical_direct_MWh'}, NaN) / 1e6;
        rowsS(rr).E_physical_final_TWh = getnum_any_multi({s, sys}, {'E_physical_final_MWh'}, NaN) / 1e6;
        rowsS(rr).E_credit_direct_TWh = getnum_any_multi({s, sys}, {'E_credit_direct_MWh'}, NaN) / 1e6;
        rowsS(rr).E_credit_final_TWh = getnum_any_multi({s, sys}, {'E_credit_final_MWh'}, NaN) / 1e6;
        rowsS(rr).E_physical_final_over_Etarget = getnum_any_multi({s, sys}, {'E_physical_final_over_Etarget'}, NaN);
        rowsS(rr).E_credit_final_over_Etarget = getnum_any_multi({s, sys}, {'E_credit_final_over_Etarget'}, NaN);
        rowsS(rr).Equal_MWh = getnum_any_multi({s, sys}, {'Equal_MWh'}, NaN);
        rowsS(rr).Equal_over_Etarget = getnum_any_multi({s, sys}, {'Equal_over_Etarget'}, NaN);
        rowsS(rr).E_credit_final_over_Equal = getnum_any_multi({s, sys}, {'E_credit_final_over_Equal'}, NaN);
        rowsS(rr).CreditGap_TWh = getnum_any_multi({s, sys}, {'CreditGap_MWh'}, NaN) / 1e6;
        rowsS(rr).CreditGapRatio_to_Etarget = getnum_any_multi({s, sys}, {'CreditGapRatio_to_Etarget'}, NaN);
        rowsS(rr).CreditGapRatio_to_Equal = getnum_any_multi({s, sys}, {'CreditGapRatio_to_Equal'}, NaN);
        rowsS(rr).Uncredited_TWh = getnum_any_multi({s, sys}, {'Uncredited_MWh'}, NaN) / 1e6;
        rowsS(rr).UncreditedRatio = getnum_any_multi({s, sys}, {'UncreditedRatio'}, NaN);
        rowsS(rr).LCOE_Target_InvestOnly_USD_MWh = getnum_any_multi({s, sys}, {'LCOE_Target_InvestOnly_USD_MWh'}, NaN);
        rowsS(rr).LCOE_PhysicalFinal_USD_MWh = getnum_any_multi({s, sys}, {'LCOE_PhysicalFinal_USD_MWh'}, NaN);
        rowsS(rr).LCOE_CreditFinal_USD_MWh = getnum_any_multi({s, sys}, {'LCOE_CreditFinal_USD_MWh'}, NaN);
        rowsS(rr).ExcessPhysical_TWh = getnum_any_multi({s, sys}, {'ExcessPhysical_MWh'}, NaN) / 1e6;
        rowsS(rr).ExcessCredit_TWh = getnum_any_multi({s, sys}, {'ExcessCredit_MWh'}, NaN) / 1e6;
        rowsS(rr).H2Charge_GWh = H2_ch_MWh / 1e3;
        rowsS(rr).H2Dis_GWh = H2_dis_MWh / 1e3;
        rowsS(rr).H2Loss_GWh = H2_loss_MWh / 1e3;

        rowsE(rr).Scenario = scen;
        rowsE(rr).Prov = prov;
        rowsE(rr).Year = y;
        BESSsys = getfield_any(sys, {'BESS_sys'}, struct());
        rowsE(rr).BESS_project_P_MW = getnum_any_multi({s}, {'BESS_project_P_MW'}, NaN);
        rowsE(rr).BESS_project_E_GWh = getnum_any_multi({s}, {'BESS_project_E_MWh'}, NaN) / 1e3;
        rowsE(rr).BESS_sys_P_MW = getnum_any_multi({s, BESSsys}, {'BESS_sys_P_MW','P_MW'}, NaN);
        rowsE(rr).BESS_sys_E_GWh = getnum_any_multi({s, BESSsys}, {'BESS_sys_E_MWh','E_MWh'}, NaN) / 1e3;
        rowsE(rr).BESS_P_MW = getnum_any_multi({s, BESS, sys}, {'BESS_total_P_MW','BESS_P_MW','P_MW'}, NaN);
        rowsE(rr).BESS_E_GWh = getnum_any_multi({s, BESS, sys}, {'BESS_total_E_MWh','BESS_E_MWh','E_MWh'}, NaN) / 1e3;
        rowsE(rr).VRB_P_MW = getnum_any_multi({s, VRB, sys}, {'VRB_P_MW','P_MW'}, NaN);
        rowsE(rr).VRB_E_GWh = getnum_any_multi({s, VRB, sys}, {'VRB_E_MWh','E_MWh'}, NaN) / 1e3;
        rowsE(rr).H2_P_MW = getnum_any_multi({s, H2, sys}, {'H2_P_MW','P_MW'}, NaN);
        rowsE(rr).H2_E_GWh = getnum_any_multi({s, H2, sys}, {'H2_E_MWh','E_MWh'}, NaN) / 1e3;
        rowsE(rr).H2Charge_GWh = H2_ch_MWh / 1e3;
        rowsE(rr).H2Dis_GWh = H2_dis_MWh / 1e3;
        rowsE(rr).H2Loss_GWh = H2_loss_MWh / 1e3;
        rowsE(rr).H2RoundtripEff = H2_dis_MWh / max(H2_ch_MWh, 1e-9);
        if ~isfinite(H2_ch_MWh) || H2_ch_MWh <= 1e-9
            rowsE(rr).H2RoundtripEff = NaN;
        end
        rowsE(rr).VRB_RoleCap_MW = getnum_any_multi({s, VRB}, {'VRB_RoleCap_MW','role_power_cap_MW'}, NaN);
        rowsE(rr).VRB_RoleGap_MW = getnum_any_multi({s, VRB}, {'VRB_RoleGap_MW','role_power_cap_gap_MW'}, NaN);
        rowsE(rr).VRB_CapBinding = getlogical_any_multi({s, VRB}, {'VRB_CapBinding','role_power_cap_binding'}, false);
        rowsE(rr).VRB_AnnualChargeCycles = getnum_any_multi({s, VRB}, {'VRB_AnnualChargeCycles','annual_charge_cycles'}, NaN);
        rowsE(rr).VRB_AnnualDischargeCycles = getnum_any_multi({s, VRB}, {'VRB_AnnualDischargeCycles','annual_discharge_cycles'}, NaN);
        rowsE(rr).VRB_SOC72_Error_MWh = getnum_any_multi({s, VRB}, {'VRB_SOC72_Error_MWh','max_abs_soc_closure_error_MWh','soc72_error_MWh'}, NaN);
    end
end

if rr == 0
    Tsum = table();
    Tstor = table();
else
    Tsum = struct2table(rowsS);
    Tstor = struct2table(rowsE);
end
end

function T = build_pshape_qa_table(T_summary)
qa_fields = { ...
    'Scenario','Prov','Year', ...
    'Eshape_MWh','Etarget_MWh','Eshape_over_Etarget', ...
    'Pshape_min_MW','Pshape_max_MW','Pshape_mean_MW', ...
    'Pqual_max_MW','Pqual_mean_MW','Pcredit_max_MW','Pcredit_mean_MW', ...
    'Pdel_min_MW','Pdel_max_MW','Pdel_mean_MW', ...
    'Equal_MWh','Equal_over_Etarget','E_credit_final_over_Equal', ...
    'CreditGap_TWh','CreditGapRatio_to_Etarget','CreditGapRatio_to_Equal', ...
    'Pwind_after_project_BESS_min_MW','Pwind_after_project_BESS_max_MW', ...
    'Pwind_after_project_BESS_mean_MW'};

if isempty(T_summary)
    T = table();
else
    T = T_summary(:, qa_fields);
end
end

function rows = empty_summary_rows()
rows = struct('Scenario', {}, 'Prov', {}, 'Year', {}, 'Etarget_TWh', {}, 'E_del_TWh', {}, ...
    'Eshape_MWh', {}, 'Etarget_MWh', {}, 'Eshape_over_Etarget', {}, ...
    'Pshape_min_MW', {}, 'Pshape_max_MW', {}, 'Pshape_mean_MW', {}, ...
    'Pqual_max_MW', {}, 'Pqual_mean_MW', {}, 'Pcredit_max_MW', {}, 'Pcredit_mean_MW', {}, ...
    'Pdel_min_MW', {}, 'Pdel_max_MW', {}, 'Pdel_mean_MW', {}, ...
    'Pwind_after_project_BESS_min_MW', {}, 'Pwind_after_project_BESS_max_MW', {}, ...
    'Pwind_after_project_BESS_mean_MW', {}, ...
    'Slack_TWh', {}, 'Excess_TWh', {}, 'ExcessRatio', {}, 'CurtSys_GWh', {}, ...
    'CurtBeforeH2_GWh', {}, ...
    'LCOE_main_USD_per_MWh', {}, 'LCOE_objective_USD_per_MWh', {}, ...
    'LCOE_actual_delivery_USD_per_MWh', {}, 'Penalty_total_USD_per_MWh_target', {}, ...
    'HourlyCoverageScore', {}, 'ShapeShortRate', {}, 'ShapeAbsDevRate', {}, ...
    'MonthlyDeficitRate', {}, ...
    'CostTotal_BillionUSDyr', {}, 'Cost_total_USDyr', {}, 'nChosen', {}, ...
    'W_new_GW', {}, 'W_cum_GW', {}, ...
    'DeliveryMode', {}, 'ShapeType', {}, 'ShapeDevPos_TWh', {}, 'ShapeDevNeg_TWh', {}, ...
    'CurtailmentRate', {}, 'CurtailmentCapFrac', {}, ...
    'DevPosCapFrac', {}, 'MaxDevPosOverPshape', {}, ...
    'E_physical_direct_TWh', {}, 'E_physical_final_TWh', {}, ...
    'E_credit_direct_TWh', {}, 'E_credit_final_TWh', {}, ...
    'E_physical_final_over_Etarget', {}, 'E_credit_final_over_Etarget', {}, ...
    'Equal_MWh', {}, 'Equal_over_Etarget', {}, 'E_credit_final_over_Equal', {}, ...
    'CreditGap_TWh', {}, 'CreditGapRatio_to_Etarget', {}, 'CreditGapRatio_to_Equal', {}, ...
    'Uncredited_TWh', {}, 'UncreditedRatio', {}, ...
    'LCOE_Target_InvestOnly_USD_MWh', {}, 'LCOE_PhysicalFinal_USD_MWh', {}, ...
    'LCOE_CreditFinal_USD_MWh', {}, ...
    'ExcessPhysical_TWh', {}, 'ExcessCredit_TWh', {}, ...
    'H2Charge_GWh', {}, 'H2Dis_GWh', {}, 'H2Loss_GWh', {}, ...
    'SolverTag', {}, 'UsedFallbackSolver', {});
end

function rows = empty_storage_rows()
rows = struct('Scenario', {}, 'Prov', {}, 'Year', {}, ...
    'BESS_project_P_MW', {}, 'BESS_project_E_GWh', {}, ...
    'BESS_sys_P_MW', {}, 'BESS_sys_E_GWh', {}, ...
    'BESS_P_MW', {}, 'BESS_E_GWh', {}, ...
    'VRB_P_MW', {}, 'VRB_E_GWh', {}, 'H2_P_MW', {}, 'H2_E_GWh', {}, ...
    'H2Charge_GWh', {}, 'H2Dis_GWh', {}, 'H2Loss_GWh', {}, 'H2RoundtripEff', {}, ...
    'VRB_RoleCap_MW', {}, 'VRB_RoleGap_MW', {}, 'VRB_CapBinding', {}, ...
    'VRB_AnnualChargeCycles', {}, 'VRB_AnnualDischargeCycles', {}, 'VRB_SOC72_Error_MWh', {});
end

function T = collect_learning_one(result, scen)
rows = struct([]);
rr = 0;
if ~isstruct(result) || ~isfield(result, 'learning_history') || isempty(result.learning_history)
    T = table();
    return;
end
for iy = 1:numel(result.learning_history)
    lh = result.learning_history(iy);
    y = getnum_any(lh, {'year','Year','y'}, NaN);
    Td = getfield_any(lh, {'cost_diag','CostDiag','costDiagnostics'}, []);
    if isempty(Td), continue; end
    if isstruct(Td), Td = struct2table(Td); end
    if ~istable(Td), continue; end
    for it = 1:height(Td)
        rr = rr + 1;
        rows(rr).Scenario = scen; %#ok<AGROW>
        rows(rr).Year = y;
        rows(rr).Tech = gettabstr_any(Td, it, {'Tech','tech','Storage','storage'}, "");
        rows(rr).C_2025 = gettabnum_any(Td, it, {'C_2025','C2025','BaseCost','base_cost'}, NaN);
        rows(rr).ExternalFactor = gettabnum_any(Td, it, {'ExternalFactor','external_factor','ExtFactor'}, NaN);
        rows(rr).InternalMultiplier = gettabnum_any(Td, it, {'InternalMultiplier','internal_multiplier','InternalFactor'}, NaN);
        rows(rr).FinalCost = gettabnum_any(Td, it, {'FinalCost','final_cost','CostFinal','C_final'}, NaN);
        rows(rr).QModelCum_MWh = gettabnum_any(Td, it, {'QModelCum_MWh','Q_model_cum_MWh','Qcum_MWh','QCum_MWh'}, NaN);
        rows(rr).LearningCase = gettabstr_any(Td, it, {'LearningCase','learning_case'}, getstr_any(lh, {'learning_case'}, ""));
    end
end
if rr == 0
    T = table();
else
    T = struct2table(rows);
end
end

function T = add_wind_cumulative(T)
if isempty(T) || ~all(ismember({'Scenario','Prov','Year','W_new_GW'}, T.Properties.VariableNames))
    return;
end
T.W_cum_GW(:) = NaN;
for is = 1:numel(unique(T.Scenario, 'stable'))
    scens = unique(T.Scenario, 'stable');
    scen = scens(is);
    provs = unique(T.Prov(T.Scenario == scen), 'stable');
    for ip = 1:numel(provs)
        idx = find(T.Scenario == scen & T.Prov == provs(ip));
        [~, ord] = sort(T.Year(idx));
        idx = idx(ord);
        T.W_cum_GW(idx) = cumsum(T.W_new_GW(idx), 'omitnan');
    end
end
end

function [T, warns] = build_or_read_s4_table(S, T_summary, warns)
for nm = ["T_S4","TS4","TS4_all"]
    f = char(nm);
    if isfield(S, f) && istable(S.(f))
        T = S.(f);
        return;
    end
end

T = T_summary(:, intersect({'Scenario','Year','Prov','E_del_TWh','CurtSys_GWh','Cost_total_USDyr','LCOE_main_USD_per_MWh'}, ...
    T_summary.Properties.VariableNames, 'stable'));

if ~ismember('CurtSys_GWh', T.Properties.VariableNames)
    T.CurtSys_GWh = NaN(height(T),1);
    warns(end+1) = "S4: CurtSys_GWh missing; hydrogen output set to NaN."; %#ok<AGROW>
end
if ~ismember('Cost_total_USDyr', T.Properties.VariableNames)
    T.Cost_total_USDyr = NaN(height(T),1);
    warns(end+1) = "S4: Cost_total_USDyr missing; adjusted LCOE skipped as NaN."; %#ok<AGROW>
end
if ~ismember('E_del_TWh', T.Properties.VariableNames)
    T.E_del_TWh = NaN(height(T),1);
    warns(end+1) = "S4: E_del_TWh missing; adjusted LCOE skipped as NaN."; %#ok<AGROW>
end

H2_kWh_per_kg = 50;
H2_price_CNY_per_kg = 20;
FX_CNY_per_USD = 7.2;

E_curt_sys_MWh = T.CurtSys_GWh * 1e3;
T.S4_curt_to_hydrogen_MWh = E_curt_sys_MWh;
T.S4_H2_kg = E_curt_sys_MWh * 1000 / H2_kWh_per_kg;
T.S4_H2_kt = T.S4_H2_kg / 1e6;
T.S4_H2_revenue_CNY = T.S4_H2_kg * H2_price_CNY_per_kg;
T.S4_H2_revenue_USD = T.S4_H2_revenue_CNY / FX_CNY_per_USD;
T.S4_H2_revenue_millionUSD = T.S4_H2_revenue_USD / 1e6;
E_del_MWh = T.E_del_TWh * 1e6;
T.S4_LCOE_with_H2_revenue_USD_MWh = (T.Cost_total_USDyr - T.S4_H2_revenue_USD) ./ max(E_del_MWh, 1e-9);
bad = ~isfinite(T.Cost_total_USDyr) | ~isfinite(E_del_MWh);
T.S4_LCOE_with_H2_revenue_USD_MWh(bad) = NaN;
end

function [T, warns, D] = collect_profile_qa(runs, prov, scen, preferred_year, warns, doPrint)
if nargin < 6, doPrint = false; end
tolerance = 1e-6;

D = struct();
D.Scenario = string(scen);
D.Prov = string(prov);
D.Year = preferred_year;
D.rawBESS = [];
D.afterBESS = [];
D.Pabs = [];
D.Puse = [];
D.Pcredit = [];
D.Pqual = [];
D.dev_pos = [];
D.dev_neg = [];
D.dev_pos_cap_frac = NaN;
D.credit_gap = [];
D.Length_Puse_raw = 0;
D.vrb_ch = [];
D.vrb_dis = [];
D.besssys_ch = [];
D.besssys_dis = [];
D.curt = [];
D.UsedReconstructedPuse = false;
D.ValidPuseCurve = false;
D.CanPlotFigure6 = false;

[pr, y_plot] = find_profile_pr(runs, scen, prov, preferred_year);
D.Year = y_plot;

if isempty(pr)
    warns(end+1) = "[Figure 6] Target scenario/province/year profile result not found."; %#ok<AGROW>
    T = profile_qa_table_from_data(D);
    return;
end

summary = getfield_any(pr, {'summary'}, struct());
sys = getfield_any(pr, {'sys'}, struct());
VRB = getfield_any(sys, {'VRB'}, struct());

D.rawBESS = get_required_vec(summary, 'BESS_raw_profile_MW');
D.afterBESS = get_required_vec(summary, 'BESS_after_profile_MW');
D.Pabs = get_required_vec(sys, 'Pshape_MW');
D.Puse = getvec_any(sys, {'P_preH2_MW','Puse_MW'}, []);
D.Pcredit = getvec_any(sys, {'P_final_MW','Pcredit_MW'}, []);
D.Pqual = get_required_vec(sys, 'Pqual_MW');
D.Length_Puse_raw = numel(D.Puse);
delivery = getfield_any(sys, {'delivery'}, struct());
D.dev_pos = getvec_any(delivery, {'dev_pos_MW'}, []);
D.dev_neg = getvec_any(delivery, {'dev_neg_MW'}, []);
D.dev_pos_cap_frac = getnum_any(delivery, 'dev_pos_cap_frac', NaN);
D.vrb_ch = get_required_vec(VRB, 'ch_MW');
D.vrb_dis = get_required_vec(VRB, 'dis_MW');
BESSsys = getfield_any(sys, {'BESS_sys'}, struct());
D.besssys_ch = getvec_any(BESSsys, {'ch_MW'}, zeros(size(D.Puse)));
D.besssys_dis = getvec_any(BESSsys, {'dis_MW'}, zeros(size(D.Puse)));
D.curt = get_required_vec(sys, 'curt_sys_MW');

core_ok = true;
if isempty(D.rawBESS)
    warning('[Figure 6] pr.summary.BESS_raw_profile_MW is missing. Skip Figure 6.');
    warns(end+1) = "[Figure 6] pr.summary.BESS_raw_profile_MW missing."; %#ok<AGROW>
    core_ok = false;
end
if isempty(D.afterBESS)
    warning('[Figure 6] pr.summary.BESS_after_profile_MW is missing. Skip Figure 6.');
    warns(end+1) = "[Figure 6] pr.summary.BESS_after_profile_MW missing."; %#ok<AGROW>
    core_ok = false;
end
if isempty(D.Pabs)
    warning('[Figure 6] pr.sys.Pshape_MW is missing. Skip Figure 6.');
    warns(end+1) = "[Figure 6] pr.sys.Pshape_MW missing."; %#ok<AGROW>
    core_ok = false;
end

Tprofile = numel(D.Pabs);
valid_core_dim = Tprofile > 0 && numel(D.rawBESS) == Tprofile && numel(D.afterBESS) == Tprofile && ...
    any(isfinite(D.rawBESS)) && any(isfinite(D.afterBESS)) && any(isfinite(D.Pabs));
if core_ok && ~valid_core_dim
    warning('[Figure 6] Core profile fields have invalid dimension. Skip Figure 6.');
    warns(end+1) = "[Figure 6] Core profile field dimension invalid."; %#ok<AGROW>
    core_ok = false;
end
D.CanPlotFigure6 = core_ok;

valid_direct_puse = numel(D.Puse) == Tprofile && any(isfinite(D.Puse));
if valid_direct_puse
    D.ValidPuseCurve = true;
else
    warning('[Figure 6] Pdel_MW field is missing or has invalid dimension. Skip Pdel curve.');
    warns(end+1) = "[Figure 6] Pdel_MW field is missing or has invalid dimension. Skip Pdel curve."; %#ok<AGROW>

    can_reconstruct = core_ok && numel(D.vrb_ch) == Tprofile && numel(D.vrb_dis) == Tprofile && numel(D.curt) == Tprofile;
    if can_reconstruct
        Puse_reconstructed = D.afterBESS + D.besssys_dis + D.vrb_dis - ...
            D.besssys_ch - D.vrb_ch - D.curt;
        D.Puse = Puse_reconstructed(:);
        D.UsedReconstructedPuse = true;
        D.ValidPuseCurve = true;
    end
end

if doPrint
    print_profile_qa(D);
end

T = profile_qa_table_from_data(D);
end

function x = get_required_vec(S, fieldName)
x = [];
if isstruct(S) && isfield(S, fieldName) && ~isempty(S.(fieldName)) && ...
        (isnumeric(S.(fieldName)) || islogical(S.(fieldName)))
    x = double(S.(fieldName)(:));
end
end

function print_profile_qa(D)
fprintf('\n[Figure 6 QA] %s %d\n', D.Prov, D.Year);
fprintf('length rawBESS    = %d\n', numel(D.rawBESS));
fprintf('length afterBESS  = %d\n', numel(D.afterBESS));
fprintf('length Pshape     = %d\n', numel(D.Pabs));
fprintf('length Pdel       = %d\n', D.Length_Puse_raw);
fprintf('length vrb_ch     = %d\n', numel(D.vrb_ch));
fprintf('length vrb_dis    = %d\n', numel(D.vrb_dis));
fprintf('length besssys_ch = %d\n', numel(D.besssys_ch));
fprintf('length besssys_dis= %d\n', numel(D.besssys_dis));
fprintf('length curt       = %d\n', numel(D.curt));

fprintf('Pdel min/max = %.3f / %.3f MW\n', safe_min(D.Puse), safe_max(D.Puse));
fprintf('Pshape min/max = %.3f / %.3f MW\n', safe_min(D.Pabs), safe_max(D.Pabs));
fprintf('max(Pdel - Pshape) = %.6f MW\n', safe_max_pair_diff(D.Puse, D.Pabs));

raw_reconstructed = [];
if numel(D.Puse) == numel(D.Pabs) && numel(D.vrb_ch) == numel(D.Pabs) && numel(D.vrb_dis) == numel(D.Pabs) && ...
        numel(D.besssys_ch) == numel(D.Pabs) && numel(D.besssys_dis) == numel(D.Pabs) && numel(D.curt) == numel(D.Pabs)
    raw_reconstructed = D.Puse + D.besssys_ch + D.vrb_ch - D.besssys_dis - D.vrb_dis + D.curt;
end
fprintf('max(abs(afterBESS - raw_reconstructed)) = %.6f MW\n', ...
    safe_max_abs_pair_diff(D.afterBESS, raw_reconstructed));
end

function T = profile_qa_table_from_data(D)
raw_reconstructed = [];
if numel(D.Puse) == numel(D.Pabs) && numel(D.vrb_ch) == numel(D.Pabs) && numel(D.vrb_dis) == numel(D.Pabs) && ...
        numel(D.besssys_ch) == numel(D.Pabs) && numel(D.besssys_dis) == numel(D.Pabs) && numel(D.curt) == numel(D.Pabs)
    raw_reconstructed = D.Puse + D.besssys_ch + D.vrb_ch - D.besssys_dis - D.vrb_dis + D.curt;
end

T = table( ...
    D.Scenario, D.Prov, D.Year, ...
    numel(D.rawBESS), numel(D.afterBESS), numel(D.Pabs), D.Length_Puse_raw, ...
    numel(D.vrb_ch), numel(D.vrb_dis), numel(D.curt), ...
    safe_min(D.Puse), safe_max(D.Puse), safe_min(D.Pabs), safe_max(D.Pabs), ...
    safe_max_pair_diff(D.Puse, D.Pabs), safe_max_abs_pair_diff(D.afterBESS, raw_reconstructed), ...
    logical(D.UsedReconstructedPuse), logical(D.ValidPuseCurve), ...
    'VariableNames', { ...
        'Scenario','Prov','Year', ...
        'Length_rawBESS','Length_afterBESS','Length_Pabs','Length_Puse', ...
        'Length_vrb_ch','Length_vrb_dis','Length_curt', ...
        'Pdel_min_MW','Pdel_max_MW','Pshape_min_MW','Pshape_max_MW', ...
        'Max_Pdel_minus_Pshape_MW','Max_afterBESS_minus_reconstructed_MW', ...
        'UsedReconstructedPuse','ValidPuseCurve'} ...
    );
end

function v = safe_min(x)
if isempty(x) || ~any(isfinite(x(:)))
    v = NaN;
else
    v = min(x(:), [], 'omitnan');
end
end

function v = safe_max(x)
if isempty(x) || ~any(isfinite(x(:)))
    v = NaN;
else
    v = max(x(:), [], 'omitnan');
end
end

function v = safe_mean(x)
if isempty(x) || ~any(isfinite(x(:)))
    v = NaN;
else
    v = mean(x(:), 'omitnan');
end
end

function v = safe_max_pair_diff(a, b)
if isempty(a) || isempty(b) || numel(a) ~= numel(b)
    v = NaN;
else
    v = max(a(:) - b(:), [], 'omitnan');
end
end

function v = safe_max_abs_pair_diff(a, b)
if isempty(a) || isempty(b) || numel(a) ~= numel(b)
    v = NaN;
else
    v = max(abs(a(:) - b(:)), [], 'omitnan');
end
end

function write_table_both(T, basepath)
if isempty(T)
    T = table();
end
writetable(T, string(basepath) + ".csv");
writetable(T, string(basepath) + ".xlsx");
fprintf('[TABLE] %s.csv / .xlsx\n', basepath);
end

function plot_fig01_lcoe(T, prov, outdir, save_png, save_pdf, save_fig, LW)
T = filter_prov(T, prov);
make_line_by_scenario(T, 'LCOE_main_USD_per_MWh', 'Main LCOE across learning scenarios - ' + prov, ...
    'Year', 'Main LCOE: investment + O&M only (USD/MWh)', fullfile(outdir, 'Fig01_LCOE_compare_S0_S1_S2_S3_' + prov), save_png, save_pdf, save_fig, LW);
if any(isfinite(T.LCOE_objective_USD_per_MWh))
    make_line_by_scenario(T, 'LCOE_objective_USD_per_MWh', 'Objective LCOE across learning scenarios - ' + prov, ...
        'Year', 'Objective LCOE: investment + O&M + penalties (USD/MWh)', fullfile(outdir, 'Fig01b_LCOE_objective_compare_S0_S1_S2_S3_' + prov), save_png, save_pdf, save_fig, LW);
end
end

function plot_fig02_wind(T, prov, outdir, save_png, save_pdf, save_fig, LW)
T = filter_prov(T, prov);
figure('Name','Fig02 Wind capacity path');
tiledlayout(1,2, 'TileSpacing','compact', 'Padding','compact');
nexttile; plot_metric_lines(T, 'W_new_GW', LW); xlabel('Year'); ylabel('New wind capacity (GW)'); title('New capacity'); grid on; legend('Location','best');
nexttile; plot_metric_lines(T, 'W_cum_GW', LW); xlabel('Year'); ylabel('Cumulative wind capacity (GW)'); title('Cumulative capacity'); grid on; legend('Location','best');
sgtitle('Wind capacity path across learning scenarios - ' + prov);
save_figure(fullfile(outdir, 'Fig02_Wind_capacity_path_S0_S1_S2_S3_' + prov), save_png, save_pdf, save_fig);
end

function plot_fig03_storage_s2(T, prov, scen, outdir, save_png, save_pdf, save_fig, LW)
T = filter_prov_scen(T, prov, scen);
figure('Name','Fig03 Storage deployment S2');
tiledlayout(2,1, 'TileSpacing','compact', 'Padding','compact');
nexttile;
plot(T.Year, T.BESS_P_MW/1000, '-o', 'LineWidth', LW, 'DisplayName','BESS'); hold on;
if ismember('BESS_project_P_MW', T.Properties.VariableNames)
    plot(T.Year, T.BESS_project_P_MW/1000, ':o', 'LineWidth', LW, 'DisplayName','Project BESS');
end
if ismember('BESS_sys_P_MW', T.Properties.VariableNames)
    plot(T.Year, T.BESS_sys_P_MW/1000, ':s', 'LineWidth', LW, 'DisplayName','System BESS');
end
plot(T.Year, T.VRB_P_MW/1000, '-s', 'LineWidth', LW, 'DisplayName','VRB');
plot(T.Year, T.H2_P_MW/1000, '-^', 'LineWidth', LW, 'DisplayName','H2');
xlabel('Year'); ylabel('Power capacity (GW)'); title('Power capacity', 'Interpreter', 'none'); grid on; legend('Location','best', 'Interpreter', 'none');
nexttile;
plot(T.Year, T.BESS_E_GWh, '-o', 'LineWidth', LW, 'DisplayName','BESS'); hold on;
if ismember('BESS_project_E_GWh', T.Properties.VariableNames)
    plot(T.Year, T.BESS_project_E_GWh, ':o', 'LineWidth', LW, 'DisplayName','Project BESS');
end
if ismember('BESS_sys_E_GWh', T.Properties.VariableNames)
    plot(T.Year, T.BESS_sys_E_GWh, ':s', 'LineWidth', LW, 'DisplayName','System BESS');
end
plot(T.Year, T.VRB_E_GWh, '-s', 'LineWidth', LW, 'DisplayName','VRB');
plot(T.Year, T.H2_E_GWh, '-^', 'LineWidth', LW, 'DisplayName','H2');
xlabel('Year'); ylabel('Energy capacity (GWh)'); title('Energy capacity', 'Interpreter', 'none'); grid on; legend('Location','best', 'Interpreter', 'none');
sgtitle('Storage deployment path - S2 - ' + prov, 'Interpreter', 'none');
save_figure(fullfile(outdir, 'Fig03_Storage_deployment_S2_' + prov), save_png, save_pdf, save_fig);
end

function plot_fig04_storage_compare(T, prov, outdir, save_png, save_pdf, save_fig, LW)
T = filter_prov(T, prov);
if any(T.Year == 2050), yr = 2050; else, yr = max(T.Year); end
T = T(T.Year == yr, :);
figure('Name','Fig04 Storage compare');
tiledlayout(1,2, 'TileSpacing','compact', 'Padding','compact');
nexttile;
bar(categorical(T.Scenario), [T.BESS_project_P_MW T.BESS_sys_P_MW T.VRB_P_MW T.H2_P_MW] / 1000, 'grouped');
ylabel('Power capacity (GW)'); title(string(yr) + ' power', 'Interpreter', 'none'); grid on; legend({'Project BESS','System BESS','VRB','H2'}, 'Location','best', 'Interpreter', 'none'); xtickangle(25);
nexttile;
bar(categorical(T.Scenario), [T.BESS_project_E_GWh T.BESS_sys_E_GWh T.VRB_E_GWh T.H2_E_GWh], 'grouped');
ylabel('Energy capacity (GWh)'); title(string(yr) + ' energy', 'Interpreter', 'none'); grid on; legend({'Project BESS','System BESS','VRB','H2'}, 'Location','best', 'Interpreter', 'none'); xtickangle(25);
sgtitle('Storage deployment comparison - ' + prov, 'Interpreter', 'none');
save_figure(fullfile(outdir, 'Fig04_Storage_compare_S0_S1_S2_S3_' + prov), save_png, save_pdf, save_fig);
end

function plot_fig05_cost_path(T, prov, outdir, save_png, save_pdf, save_fig, LW)
if isempty(T)
    make_empty_figure('Storage learning cost diagnostics unavailable');
    save_figure(fullfile(outdir, 'Fig05_Storage_cost_path_S0_S1_S2_S3_' + prov), save_png, save_pdf, save_fig);
    return;
end
techs_all = unique(T.Tech, 'stable');
want = ["BESS","VRB","H2"];
techs = strings(0,1);
for i = 1:numel(want)
    hit = techs_all(contains(upper(techs_all), upper(want(i))));
    if ~isempty(hit), techs(end+1) = hit(1); end %#ok<AGROW>
end
if isempty(techs), techs = techs_all(1:min(3,numel(techs_all))); end

figure('Name','Fig05 Storage cost path');
tiledlayout(numel(techs),1, 'TileSpacing','compact', 'Padding','compact');
for it = 1:numel(techs)
    nexttile;
    plot_metric_lines(T(T.Tech == techs(it), :), 'FinalCost', LW);
    xlabel('Year'); ylabel('FinalCost'); title(techs(it) + ' model cost parameter'); grid on; legend('Location','best');
end
sgtitle('Storage cost path across learning scenarios - ' + prov);
save_figure(fullfile(outdir, 'Fig05_Storage_cost_path_S0_S1_S2_S3_' + prov), save_png, save_pdf, save_fig);
end

function plot_fig06_profiles(runs, prov, scen, hrs, outdir, save_png, save_pdf, save_fig, LW, filetag)
if nargin < 10, filetag = "profile"; end
[Tqa, ~, D] = collect_profile_qa(runs, prov, scen, 2050, strings(0,1), false);
if isempty(Tqa) || ~D.CanPlotFigure6
    warning('[Figure 6] Core profile fields unavailable. Skip Figure 6.');
    return;
end

h = hrs(:);
h = h(h >= 1 & h <= min([numel(D.rawBESS), numel(D.afterBESS), numel(D.Pabs)]));
if isempty(h)
    warning('[Figure 6] No valid hours to plot. Skip Figure 6.');
    return;
end

figure('Name','Fig06 Shaped delivery profiles');
tiledlayout(3,1, 'TileSpacing','compact', 'Padding','compact');

nexttile;
hold on; grid on; box on;
hRaw = plot(h, D.rawBESS(h), 'LineWidth', LW);
hAfter = plot(h, D.afterBESS(h), 'LineWidth', LW);
    legend_items = {'Raw wind output', 'After project BESS'};
legend_handles = [hRaw, hAfter];
if D.ValidPuseCurve
    hPuse = plot(h, D.Puse(h), '--', 'LineWidth', 1.8);
    if D.UsedReconstructedPuse
        legend_items{end+1} = 'P_preH2 system-side usable wind (reconstructed)'; %#ok<AGROW>
    else
        legend_items{end+1} = 'P_preH2 system-side usable wind'; %#ok<AGROW>
    end
    legend_handles(end+1) = hPuse; %#ok<AGROW>
end
if numel(D.Pcredit) == numel(D.Pabs)
    hPcredit = plot(h, D.Pcredit(h), '-.', 'LineWidth', 1.8);
    legend_items{end+1} = 'P_final final deliverable product'; %#ok<AGROW>
    legend_handles(end+1) = hPcredit; %#ok<AGROW>
end
hPabs = plot(h, D.Pabs(h), 'LineWidth', 1.8);

legend_items{end+1} = 'Load-shaped delivery target';
legend_handles(end+1) = hPabs;

xlabel('Hour of real year');
ylabel('Power (MW)');
title(sprintf('Final deliverable product shaped by offshore wind and storage - %s - %s - %d', char(string(scen)), char(string(prov)), D.Year), 'Interpreter', 'none');
legend(legend_handles, legend_items, 'Location', 'best', 'Interpreter', 'none');

nexttile;
hold on; grid on; box on;
plot_if_vec(h, D.curt, 'Curtailment', LW);
plot_if_vec(h, D.vrb_ch, 'VRB charge', LW);
plot_if_vec(h, D.vrb_dis, 'VRB discharge', LW);
xlabel('Hour of real year');
ylabel('Deviation (MW)');
title('Curtailment and VRB operation', 'Interpreter', 'none');
legend('Location','best', 'Interpreter', 'none');

nexttile;
hold on; grid on; box on;
plot_if_vec(h, D.besssys_ch, 'System BESS charge', LW);
plot_if_vec(h, D.besssys_dis, 'System BESS discharge', LW);
xlabel('Hour of real year');
ylabel('Power (MW)');
title('System BESS operation', 'Interpreter', 'none');
legend('Location','best', 'Interpreter', 'none');
set(gcf,'Color','w');

base = fullfile(outdir, 'Fig06_Final_deliverable_product_S2_' + string(prov) + '_' + string(D.Year) + '_' + string(filetag));
if D.UsedReconstructedPuse
    base = base + "_reconstructed";
end
save_figure(base, save_png, save_pdf, save_fig);
end

function plot_fig06b_system_bess(runs, prov, scen, hrs, outdir, save_png, save_pdf, save_fig, LW)
[pr, y] = find_profile_pr(runs, scen, prov, 2050);
figure('Name','Fig06b System BESS operation');
if isempty(pr) || ~isfield(pr, 'sys') || ~isfield(pr.sys, 'BESS_sys')
    make_empty_figure('System BESS operation fields unavailable');
else
    BS = pr.sys.BESS_sys;
    ch = getvec_any(BS, {'ch_MW','charge_MW'}, []);
    dis = getvec_any(BS, {'dis_MW','discharge_MW'}, []);
    soc = getvec_any(BS, {'soc_MWh','SOC_MWh'}, []);
    n = max([numel(ch), numel(dis), numel(soc), max(hrs)]);
    h = hrs(hrs <= n);
    tiledlayout(2,1, 'TileSpacing','compact', 'Padding','compact');
    nexttile; hold on;
    plot_if_vec(h, ch, 'System BESS charge', LW);
    plot_if_vec(h, dis, 'System BESS discharge', LW);
    xlabel('Hour'); ylabel('Power (MW)'); title('System BESS charge/discharge', 'Interpreter', 'none'); grid on; legend('Location','best', 'Interpreter', 'none');
    nexttile;
    plot_if_vec(h, soc, 'System BESS SOC', LW);
    xlabel('Hour'); ylabel('SOC (MWh)'); title('System BESS SOC', 'Interpreter', 'none'); grid on; legend('Location','best', 'Interpreter', 'none');
    sgtitle('System BESS operation - S2 - ' + prov + ' - ' + string(y), 'Interpreter', 'none');
end
save_figure(fullfile(outdir, 'Fig06b_System_BESS_operation_S2_' + prov + '_' + string(y)), save_png, save_pdf, save_fig);
end

function plot_fig07_vrb(runs, prov, scen, hrs, outdir, save_png, save_pdf, save_fig, LW)
[pr, y] = find_profile_pr(runs, scen, prov, 2050);
figure('Name','Fig07 VRB operation');
if isempty(pr) || ~isfield(pr, 'sys') || ~isfield(pr.sys, 'VRB')
    make_empty_figure('VRB operation fields unavailable');
else
    VRB = pr.sys.VRB;
    ch = getvec_any(VRB, {'ch_MW','charge_MW'}, []);
    dis = getvec_any(VRB, {'dis_MW','discharge_MW'}, []);
    soc = getvec_any(VRB, {'soc_MWh','SOC_MWh'}, []);
    n = max([numel(ch), numel(dis), numel(soc), max(hrs)]);
    h = hrs(hrs <= n);
    tiledlayout(2,1, 'TileSpacing','compact', 'Padding','compact');
    nexttile; hold on;
    plot_if_vec(h, ch, 'VRB charge', LW);
    plot_if_vec(h, dis, 'VRB discharge', LW);
    xlabel('Hour'); ylabel('Power (MW)'); title('VRB charge/discharge', 'Interpreter', 'none'); grid on; legend('Location','best', 'Interpreter', 'none');
    nexttile;
    plot_if_vec(h, soc, 'VRB SOC', LW);
    xlabel('Hour'); ylabel('SOC (MWh)'); title('VRB SOC', 'Interpreter', 'none'); grid on; legend('Location','best', 'Interpreter', 'none');
    sgtitle('VRB operation - S2 - ' + prov + ' - ' + string(y), 'Interpreter', 'none');
end
save_figure(fullfile(outdir, 'Fig07_VRB_operation_S2_' + prov + '_' + string(y)), save_png, save_pdf, save_fig);
end

function plot_fig08_h2_monthly(runs, prov, scen, outdir, save_png, save_pdf, save_fig, LW)
years = [2045 2050];
figure('Name','Fig08 H2 monthly operation');
tiledlayout(2,1, 'TileSpacing','compact', 'Padding','compact');
anyData = false;
for iy = 1:numel(years)
    [pr, y] = find_profile_pr(runs, scen, prov, years(iy));
    nexttile; hold on;
    if ~isempty(pr) && isfield(pr, 'sys') && isfield(pr.sys, 'monthly')
        mon = pr.sys.monthly;
        ch = getvec_any(mon, {'H2_charge_MWh','charge_MWh'}, []) / 1e3;
        dis = getvec_any(mon, {'H2_discharge_MWh','discharge_MWh'}, []) / 1e3;
        soc = getvec_any(mon, {'H2_soc_MWh','soc_MWh'}, []) / 1e3;
        e_month = getvec_any(mon, {'E_month_MWh','Pdel_MWh'}, []) / 1e3;
        req = getvec_any(mon, {'monthly_delivery_req_MWh','H2_target_MWh'}, []) / 1e3;
        deficit = getvec_any(mon, {'monthly_deficit_MWh','H2_monthly_deficit_MWh'}, []) / 1e3;
        m = 1:max([numel(ch), numel(dis), numel(soc), numel(e_month), numel(req), numel(deficit), 12]);
        plot_if_vec(m, ch, 'Monthly H2 charge', LW);
        plot_if_vec(m, dis, 'Monthly H2 discharge', LW);
        plot_if_vec(m, soc, 'Monthly H2 SOC', LW);
        plot_if_vec(m, e_month, 'Final monthly delivery', LW);
        plot_if_vec(m, req, 'Monthly delivery responsibility', LW);
        plot_if_vec(m, deficit, 'Monthly delivery soft deficit', LW);
        anyData = anyData || any(isfinite([ch(:); dis(:); soc(:); e_month(:); req(:); deficit(:)]));
        title('H2 monthly operation - ' + string(y), 'Interpreter', 'none');
    else
        text(0.5, 0.5, 'H2 not deployed or monthly fields unavailable', 'HorizontalAlignment','center');
        title('H2 monthly operation - ' + string(years(iy)), 'Interpreter', 'none');
    end
    xlabel('Month'); ylabel('Energy (GWh)'); grid on; legend('Location','best', 'Interpreter', 'none');
end
if ~anyData
    sgtitle('H2 not deployed or monthly fields unavailable', 'Interpreter', 'none');
else
    sgtitle('H2 monthly operation - S2 - ' + prov, 'Interpreter', 'none');
end
save_figure(fullfile(outdir, 'Fig08_H2_monthly_operation_S2_' + prov), save_png, save_pdf, save_fig);
end

function plot_fig09_vrb_diag(T, prov, scen, outdir, save_png, save_pdf, save_fig, LW)
T = filter_prov_scen(T, prov, scen);
figure('Name','Fig09 VRB role cap diagnostics');
tiledlayout(2,1, 'TileSpacing','compact', 'Padding','compact');
nexttile; hold on;
plot(T.Year, T.VRB_P_MW, '-o', 'LineWidth', LW, 'DisplayName','VRB P');
plot(T.Year, T.VRB_RoleCap_MW, '-s', 'LineWidth', LW, 'DisplayName','VRB role cap');
xlabel('Year'); ylabel('MW'); title('VRB power and role cap'); grid on; legend('Location','best');
nexttile;
plot(T.Year, T.VRB_RoleGap_MW, '-o', 'LineWidth', LW, 'DisplayName','Role cap gap');
xlabel('Year'); ylabel('MW'); title('VRB role cap gap'); grid on; legend('Location','best');
sgtitle('VRB role cap diagnostics - S2 - ' + prov);
save_figure(fullfile(outdir, 'Fig09_VRB_role_cap_diagnostics_S2_' + prov), save_png, save_pdf, save_fig);
end

function plot_fig10_s4(TS4, Tsum, prov, outdir, save_png, save_pdf, save_fig, LW)
T = filter_prov(TS4, prov);
if any(T.Scenario == "S2_exogenous_plus_endogenous")
    T = T(T.Scenario == "S2_exogenous_plus_endogenous", :);
end
figure('Name','Fig10 S4 hydrogen revenue');
if isempty(T) || ~all(ismember({'CurtSys_GWh','S4_H2_kt','S4_H2_revenue_millionUSD'}, T.Properties.VariableNames))
    make_empty_figure('S4 fields unavailable');
else
    tiledlayout(2,2, 'TileSpacing','compact', 'Padding','compact');
    nexttile; plot(T.Year, T.CurtSys_GWh, '-o', 'LineWidth', LW); xlabel('Year'); ylabel('Curtailment (GWh)'); title('Curtailment'); grid on;
    nexttile; plot(T.Year, T.S4_H2_kt, '-o', 'LineWidth', LW); xlabel('Year'); ylabel('Hydrogen (kt-H2)'); title('Hydrogen output'); grid on;
    nexttile; plot(T.Year, T.S4_H2_revenue_millionUSD, '-o', 'LineWidth', LW); xlabel('Year'); ylabel('Revenue (million USD)'); title('Hydrogen revenue'); grid on;
    nexttile; hold on;
    if ismember('LCOE_main_USD_per_MWh', T.Properties.VariableNames)
        plot(T.Year, T.LCOE_main_USD_per_MWh, '-o', 'LineWidth', LW, 'DisplayName','S2 main LCOE');
    else
        S2 = filter_prov_scen(Tsum, prov, "S2_exogenous_plus_endogenous");
        plot(S2.Year, S2.LCOE_main_USD_per_MWh, '-o', 'LineWidth', LW, 'DisplayName','S2 main LCOE');
    end
    if ismember('S4_LCOE_with_H2_revenue_USD_MWh', T.Properties.VariableNames)
        plot(T.Year, T.S4_LCOE_with_H2_revenue_USD_MWh, '-s', 'LineWidth', LW, 'DisplayName','S4 adjusted LCOE');
    end
    xlabel('Year'); ylabel('LCOE (USD/MWh)'); title('LCOE comparison'); grid on; legend('Location','best');
    sgtitle('S4 curtailment-to-hydrogen postprocess - ' + prov);
end
save_figure(fullfile(outdir, 'Fig10_S4_curtailment_to_hydrogen_' + prov), save_png, save_pdf, save_fig);
end

function make_line_by_scenario(T, metric, ttl, xl, yl, base, save_png, save_pdf, save_fig, LW)
figure('Name', char(ttl));
plot_metric_lines(T, metric, LW);
xlabel(xl); ylabel(yl); title(ttl, 'Interpreter', 'none'); grid on; legend('Location','best', 'Interpreter', 'none');
save_figure(base, save_png, save_pdf, save_fig);
end

function plot_metric_lines(T, metric, LW)
scens = unique(T.Scenario, 'stable');
hold on;
for i = 1:numel(scens)
    Ti = T(T.Scenario == scens(i), :);
    if isempty(Ti) || ~ismember(metric, Ti.Properties.VariableNames), continue; end
    [x, ord] = sort(Ti.Year);
    y = Ti.(metric)(ord);
    plot(x, y, '-o', 'LineWidth', LW, 'DisplayName', char(scens(i)));
end
end

function save_figure(base, save_png, save_pdf, save_fig)
set(gcf,'Color','w');
try
    ax = findall(gcf, 'Type', 'Axes');
    for ia = 1:numel(ax)
        if isprop(ax(ia), 'Toolbar') && ~isempty(ax(ia).Toolbar)
            ax(ia).Toolbar.Visible = 'off';
        end
    end
catch
end
base = string(base);
if save_png
    exportgraphics(gcf, base + ".png", 'Resolution', 300);
end
if save_pdf
    exportgraphics(gcf, base + ".pdf", 'ContentType', 'vector');
end
if save_fig
    savefig(gcf, base + ".fig");
end
fprintf('[FIG] %s\n', char(base));
end

function T = filter_prov(T, prov)
if isempty(T), return; end
T = T(T.Prov == string(prov), :);
end

function T = filter_prov_scen(T, prov, scen)
T = filter_prov(T, prov);
if isempty(T), return; end
T = T(T.Scenario == string(scen), :);
end

function [pr, y] = find_profile_pr(runs, scen, prov, preferred_year)
pr = [];
y = preferred_year;
idxRun = find(string({runs.Scenario}) == string(scen), 1, 'first');
if isempty(idxRun)
    idxRun = find(contains(string({runs.Scenario}), matlab.lang.makeValidName(string(scen))), 1, 'first');
end
if isempty(idxRun), return; end
result = runs(idxRun).Result;
if ~isfield(result, 'year') || isempty(result.year), return; end
years = arrayfun(@(x) getnum_any(x, {'y','year','Year'}, NaN), result.year);
if any(years == preferred_year)
    iy = find(years == preferred_year, 1, 'first');
else
    [~, iy] = max(years);
end
y = years(iy);
if ~isfield(result.year(iy), 'prov'), return; end
for ip = 1:numel(result.year(iy).prov)
    p = result.year(iy).prov(ip);
    pname = getstr_any(p, {'prov_name','Prov','prov','province','name'}, "");
    if pname == string(prov)
        pr = p;
        return;
    end
end
end

function [raw, afterBESS, Puse, Pabsorb, h2final, note] = get_profile_curves(pr)
s = getfield_any(pr, {'summary'}, struct());
sys = getfield_any(pr, {'sys'}, struct());
VRB = getfield_any(sys, {'VRB'}, struct());
BESSsys = getfield_any(sys, {'BESS_sys'}, struct());
raw = getvec_any(s, {'BESS_raw_profile_MW','raw_profile_MW','Praw_MW'}, []);
afterBESS = getvec_any(s, {'BESS_after_profile_MW','after_BESS_profile_MW'}, []);
Puse = getvec_any(sys, {'P_preH2_MW','Puse_MW'}, []);
Pabsorb = getvec_any(sys, {'Pdelivery_target_MW','Pshape_MW','Pabsorb_MW'}, []);
curt = getvec_any(sys, {'curt_sys_MW'}, zeros(size(Puse)));
ch = getvec_any(VRB, {'ch_MW','charge_MW'}, zeros(size(Puse)));
dis = getvec_any(VRB, {'dis_MW','discharge_MW'}, zeros(size(Puse)));
chbs = getvec_any(BESSsys, {'ch_MW'}, zeros(size(Puse)));
disbs = getvec_any(BESSsys, {'dis_MW'}, zeros(size(Puse)));
h2final = getvec_any(sys, {'final_delivery_after_H2_MW','P_final_after_H2_MW'}, []);
note = "";
if isempty(raw) && ~isempty(Puse)
    raw = Puse + chbs + ch - disbs - dis + curt;
    note = "Raw after project BESS is reconstructed from Pdel plus system BESS/VRB net charge and curtailment.";
end
if isempty(afterBESS)
    afterBESS = raw;
end
end

function plot_if_vec(h, v, label, LW)
if isempty(v), return; end
v = double(v(:));
h = h(h <= numel(v));
if isempty(h), return; end
plot(h, v(h), 'LineWidth', LW, 'DisplayName', char(label));
end

function make_empty_figure(msg)
axis off;
text(0.5, 0.5, msg, 'HorizontalAlignment','center', 'FontSize', 12);
end

function v = getnum_any(S, field_candidates, defaultVal)
if nargin < 3, defaultVal = NaN; end
v = defaultVal;
if ~isstruct(S), return; end
fields = cellstr(string(field_candidates));
for i = 1:numel(fields)
    f = fields{i};
    if isfield(S, f) && ~isempty(S.(f)) && (isnumeric(S.(f)) || islogical(S.(f)))
        tmp = double(S.(f));
        tmp = tmp(:);
        j = find(isfinite(tmp), 1, 'first');
        if ~isempty(j)
            v = tmp(j);
            return;
        end
    end
end
end

function v = getnum_any_multi(Slist, fields, defaultVal)
if nargin < 3, defaultVal = NaN; end
v = defaultVal;
for i = 1:numel(Slist)
    v = getnum_any(Slist{i}, fields, NaN);
    if isfinite(v), return; end
end
v = defaultVal;
end

function v = getstr_any(S, field_candidates, defaultVal)
if nargin < 3, defaultVal = ""; end
v = string(defaultVal);
if ~isstruct(S), return; end
fields = cellstr(string(field_candidates));
for i = 1:numel(fields)
    f = fields{i};
    if isfield(S, f) && ~isempty(S.(f))
        raw = S.(f);
        if isstring(raw) || ischar(raw) || iscategorical(raw)
            tmp = string(raw);
            v = tmp(1);
            return;
        elseif isnumeric(raw) || islogical(raw)
            v = string(raw(1));
            return;
        end
    end
end
end

function v = getlogical_any(S, field_candidates, defaultVal)
if nargin < 3, defaultVal = false; end
v = logical(defaultVal);
n = getnum_any(S, field_candidates, NaN);
if isfinite(n)
    v = logical(n);
end
end

function v = getlogical_any_multi(Slist, fields, defaultVal)
if nargin < 3, defaultVal = false; end
v = logical(defaultVal);
for i = 1:numel(Slist)
    n = getnum_any(Slist{i}, fields, NaN);
    if isfinite(n)
        v = logical(n);
        return;
    end
end
end

function v = getfield_any(S, field_candidates, defaultVal)
if nargin < 3, defaultVal = []; end
v = defaultVal;
if ~isstruct(S), return; end
fields = cellstr(string(field_candidates));
for i = 1:numel(fields)
    f = fields{i};
    if isfield(S, f) && ~isempty(S.(f))
        v = S.(f);
        return;
    end
end
end

function v = getvec_any(S, field_candidates, defaultVal)
if nargin < 3, defaultVal = []; end
v = defaultVal;
if ~isstruct(S), return; end
fields = cellstr(string(field_candidates));
for i = 1:numel(fields)
    f = fields{i};
    if isfield(S, f) && ~isempty(S.(f)) && (isnumeric(S.(f)) || islogical(S.(f)))
        v = double(S.(f)(:));
        return;
    end
end
end

function v = monthly_sum_any(sys, field_candidates)
v = NaN;
mon = getfield_any(sys, {'monthly'}, struct());
if ~isstruct(mon), return; end
fields = cellstr(string(field_candidates));
for i = 1:numel(fields)
    x = getvec_any(mon, fields(i), []);
    if ~isempty(x)
        v = sum(x, 'omitnan');
        return;
    end
end
end

function v = gettabnum_any(T, row, fields, defaultVal)
if nargin < 4, defaultVal = NaN; end
v = defaultVal;
if ~istable(T), return; end
fields = cellstr(string(fields));
for i = 1:numel(fields)
    f = fields{i};
    if ismember(f, T.Properties.VariableNames)
        raw = T.(f)(row);
        if isnumeric(raw) || islogical(raw)
            v = double(raw(1));
            return;
        end
    end
end
end

function v = gettabstr_any(T, row, fields, defaultVal)
if nargin < 4, defaultVal = ""; end
v = string(defaultVal);
if ~istable(T), return; end
fields = cellstr(string(fields));
for i = 1:numel(fields)
    f = fields{i};
    if ismember(f, T.Properties.VariableNames)
        raw = T.(f)(row);
        if iscell(raw), raw = raw{1}; end
        if isstring(raw) || ischar(raw) || iscategorical(raw)
            v = string(raw);
            return;
        elseif isnumeric(raw) || islogical(raw)
            v = string(raw(1));
            return;
        end
    end
end
end
