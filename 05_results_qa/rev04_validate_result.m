function qa = rev04_validate_result(r, cfg)
% Mathematical acceptance checks for a solved core LP.

assert(r.feasible,'Result is infeasible.');
qa=struct();
tol_MW = solver_tol(cfg,'acceptance_tol_MW',1e-2);
tol_frac = solver_tol(cfg,'acceptance_tol_frac',1e-5);
tol_solver = max([1e-5, 10*solver_tol(cfg,'feasibility_tol',1e-6), min(tol_MW,1e-3)]);
qa.tol_solver_residual = tol_solver;
qa.tol_physical_MW = tol_MW;
qa.tol_fraction = tol_frac;
qa.project_bess_ratio=r.project_bess_P_add_MW/max(r.wind_cap_add_MW,eps);
qa.system_storage_power_ratio=(r.bess.P_total_MW+r.vrb.P_total_MW)/max(r.wind_cap_add_MW,eps);
qa.cost_identity_abs=abs(r.cost.identity_residual);
qa.shape_coverage=r.shape_coverage;
qa.curtailment_rate=r.curtailment_rate;
qa.max_eq_residual=r.max_eq_residual;
qa.max_ineq_residual=r.max_ineq_residual;
site_bess_power_max_ratio = inf;
if isfield(cfg,'project_bess') && isfield(cfg.project_bess,'site_bess_power_max_ratio')
    site_bess_power_max_ratio = cfg.project_bess.site_bess_power_max_ratio;
end
qa.pass_project_bess=qa.project_bess_ratio <= site_bess_power_max_ratio+tol_frac;
qa.pass_system_storage_power=qa.system_storage_power_ratio <= cfg.run.max_system_storage_power_to_wind_ratio+tol_frac;
qa.pass_cost_identity=qa.cost_identity_abs <= 1e-4;
qa.pass_shape=qa.shape_coverage >= cfg.delivery.min_shape_coverage-tol_frac;
qa.pass_curtail=qa.curtailment_rate <= cfg.delivery.max_curtailment_frac+tol_frac;
qa.pass_residual=qa.max_eq_residual <= tol_solver && qa.max_ineq_residual <= tol_solver;
qa.site_energy_balance_max_abs = getfield_default(r,'site_energy_balance_max_abs',0);
qa.site_soc_residual_max_abs = getfield_default(r,'site_soc_residual_max_abs',0);
qa.grid_ramp_violation_max_MW = getfield_default(r,'grid_ramp_violation_max_MW',0);
qa.site_grid_capacity_violation_max_MW = getfield_default(r,'site_grid_capacity_violation_max_MW',0);
qa.site_curt_implicit_negative_violation_max_MW = getfield_default(r,'site_curt_implicit_negative_violation_max_MW',0);
qa.site_curtailment_bound_violation_max_MW = getfield_default(r,'site_curtailment_bound_violation_max_MW',0);
qa.pass_site_energy = qa.site_energy_balance_max_abs <= tol_MW;
qa.pass_site_soc = qa.site_soc_residual_max_abs <= tol_MW;
qa.pass_site_ramp = qa.grid_ramp_violation_max_MW <= tol_MW;
qa.pass_site_grid_capacity = qa.site_grid_capacity_violation_max_MW <= tol_MW;
qa.pass_site_curt_nonnegative = qa.site_curt_implicit_negative_violation_max_MW <= tol_MW;
qa.pass_site_curtailment_bound = qa.site_curtailment_bound_violation_max_MW <= tol_MW;
qa.pass=qa.pass_project_bess && qa.pass_system_storage_power && qa.pass_cost_identity && ...
    qa.pass_shape && qa.pass_curtail && qa.pass_residual && qa.pass_site_energy && ...
    qa.pass_site_soc && qa.pass_site_ramp && qa.pass_site_grid_capacity && ...
    qa.pass_site_curt_nonnegative && qa.pass_site_curtailment_bound;
end

function v = getfield_default(s, name, default)
v = default;
if isfield(s, name)
    v = s.(name);
end
end

function v = solver_tol(cfg, name, default)
v = default;
if isfield(cfg,'solver') && isfield(cfg.solver,name) && ~isempty(cfg.solver.(name))
    v = cfg.solver.(name);
end
end
