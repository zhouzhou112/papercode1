function row = rev04_result_row(r, scenario)
% Compact result table row; hourly dispatch remains outside summary files.

row=table(string(scenario),r.province,r.year,string(r.mode),string(r.delivery_mode),r.Econtract_MWh/1e6, ...
    r.delivery_MWh/1e6,r.wind_cap_add_MW/1000,r.wind_cap_total_MW/1000,r.project_bess_P_add_MW/1000, ...
    r.bess.P_total_MW/1000,r.bess.E_total_MWh/1000,r.vrb.P_total_MW/1000,r.vrb.E_total_MWh/1000, ...
    r.h2.el_P_add_MW/1000,r.h2.store_add_MWh/1000,r.p2h.P_add_MW/1000, ...
    r.shape_coverage,r.curtailment_rate,r.engineering_LCOE_USD_per_MWh, ...
    get_cost_param(r,'MonthlyBandDelta'),get_cost_param(r,'HourlyBandDelta'), ...
    get_cost_param(r,'HourlyBandDeltaUp'),get_cost_param(r,'HourlyBandDeltaLow'), ...
    get_tiebreak_param(r,'C_tiebreak_USD'),get_tiebreak_param(r,'share_of_engineering_cost'), ...
    get_tiebreak_flag(r,'share_warning'), ...
    r.cost.wind,r.cost.project_bess,r.cost.system_bess,r.cost.vrb,r.cost.h2,r.cost.operation, ...
    r.cost.p2h_revenue,r.cost.identity_residual,r.max_eq_residual,r.max_ineq_residual,string(r.solver.status), ...
    get_solver_param(r,'runtime_s'),get_solver_param(r,'method'),get_solver_param(r,'crossover'), ...
    get_solver_param(r,'threads'),get_lp_param(r,'nvar'),get_lp_param(r,'Aeq_rows'), ...
    get_lp_param(r,'Aeq_nnz'),get_lp_param(r,'A_rows'),get_lp_param(r,'A_nnz'), ...
    get_lp_scale_param(r,'matrix_min_abs'),get_lp_scale_param(r,'matrix_max_abs'), ...
    get_lp_scale_param(r,'matrix_coeff_range'),get_lp_scale_param(r,'matrix_tiny_coeff_count'), ...
    get_lp_scale_param(r,'objective_coeff_range'),get_lp_scale_flag(r,'warn_large_range'), ...
    get_cost_param(r,'VRB_E_CAPEX_USD_per_MWh'), ...
    get_smooth_param(r,'stage1_cost_USD'),get_smooth_param(r,'stage2_cost_USD'), ...
    get_smooth_param(r,'stage2_cost_change_frac'),string(get_smooth_status(r)), ...
    'VariableNames',{'Scenario','Province','Year','Mode','DeliveryMode','Contract_TWh','Delivery_TWh','WindAdd_GW','WindTotal_GW', ...
    'ProjectBESSAdd_GW','SystemBESS_GW','SystemBESS_GWh','VRB_GW','VRB_GWh','H2ElectrolyzerAdd_GW', ...
    'H2StorageAdd_GWh','P2HElectrolyzerAdd_GW','ShapeCoverage','CurtailmentRate','EngineeringLCOE_USD_per_MWh', ...
    'MonthlyBandDelta','HourlyBandDelta','HourlyBandDeltaUp','HourlyBandDeltaLow', ...
    'C_tiebreak_USD','TiebreakShareOfEngineeringCost','TiebreakShareWarning', ...
    'CostWind_USDyr','CostProjectBESS_USDyr','CostSystemBESS_USDyr','CostVRB_USDyr','CostH2_USDyr', ...
    'CostOperation_USDyr','P2HRevenue_USDyr','CostIdentityResidual','MaxEqResidual','MaxIneqResidual','SolverStatus', ...
    'SolverRuntime_s','SolverMethod','SolverCrossover','SolverThreads','LP_nvar','LP_AeqRows','LP_AeqNNZ','LP_ARows','LP_ANNZ', ...
    'LP_MatrixMinAbs','LP_MatrixMaxAbs','LP_MatrixCoeffRange','LP_MatrixTinyCoeffCount','LP_ObjectiveCoeffRange','LP_MatrixRangeWarning', ...
    'VRB_E_CAPEX_USD_per_MWh','Stage1Cost_USD','Stage2Cost_USD','Stage2CostChangeFrac','Stage2Status'});
end

function v = get_tiebreak_param(r, name)
v = NaN;
if isfield(r,'dispatch_tiebreak') && isfield(r.dispatch_tiebreak,name)
    v = r.dispatch_tiebreak.(name);
end
end

function v = get_tiebreak_flag(r, name)
v = false;
if isfield(r,'dispatch_tiebreak') && isfield(r.dispatch_tiebreak,name)
    v = logical(r.dispatch_tiebreak.(name));
end
end

function v = get_cost_param(r, name)
v = NaN;
if isfield(r,'cost_params') && isfield(r.cost_params,name)
    v = r.cost_params.(name);
end
end

function v = get_solver_param(r, name)
v = NaN;
name = string(name);
field_name = char(name);
if name == "runtime_s" && isfield(r,'solver_runtime_s')
    v = r.solver_runtime_s;
    return
end
if isfield(r,'solver') && isfield(r.solver,field_name)
    v = r.solver.(field_name);
elseif isfield(r,'solver_params_used') && isfield(r.solver_params_used,field_name)
    v = r.solver_params_used.(field_name);
elseif isfield(r,'solver_params_used')
    pname = lower(name);
    f = fieldnames(r.solver_params_used);
    for k = 1:numel(f)
        if lower(string(f{k})) == pname
            v = r.solver_params_used.(f{k});
            return
        end
    end
end
end

function v = get_lp_param(r, name)
v = NaN;
field_name = char(string(name));
if isfield(r,'lp_size') && isfield(r.lp_size,field_name)
    v = r.lp_size.(field_name);
end
end

function v = get_lp_scale_param(r, name)
v = NaN;
field_name = char(string(name));
if isfield(r,'lp_scaling') && isfield(r.lp_scaling,field_name)
    v = r.lp_scaling.(field_name);
elseif isfield(r,'lp_size') && isfield(r.lp_size,field_name)
    v = r.lp_size.(field_name);
end
end

function v = get_lp_scale_flag(r, name)
v = false;
field_name = char(string(name));
if isfield(r,'lp_scaling') && isfield(r.lp_scaling,field_name)
    v = logical(r.lp_scaling.(field_name));
end
end

function v = get_smooth_param(r, name)
v = NaN;
if isfield(r,'smooth') && isfield(r.smooth,name)
    v = r.smooth.(name);
end
end

function s = get_smooth_status(r)
s = "";
if isfield(r,'smooth') && isfield(r.smooth,'stage2_status')
    s = r.smooth.stage2_status;
end
end
