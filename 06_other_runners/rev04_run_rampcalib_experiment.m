function out = rev04_run_rampcalib_experiment(provinces, cases, years)
%REV04_RUN_RAMPCALIB_EXPERIMENT Limited technology-role calibration run.

if nargin < 1 || isempty(provinces), provinces = "Guangxi"; end
if nargin < 2 || isempty(cases), cases = ["S0","S2"]; end
if nargin < 3 || isempty(years), years = [2025 2030 2035 2040 2045 2050]; end

cfg = rev04_default_config();
cfg.run.verbose = true;
[cfg,~,I] = rev04_initialize(cfg);
provinces = string(provinces);
cases = string(cases);
years = double(years);

run_name = strjoin(cellstr(provinces), "_");
od = fullfile(cfg.output_root, run_name);
if ~isfolder(od), mkdir(od); end
figdir = fullfile(od, 'figures');
if ~isfolder(figdir), mkdir(figdir); end
hourdir = fullfile(od, 'hourly');
if ~isfolder(hourdir), mkdir(hourdir); end

rev04_audit_raw_wind_ramp(I, cfg, fullfile(od, 'qa_raw_wind_ramp_distribution.csv'));

summary = table();
qa_project = table();
qa_h2 = table();
qa_roles = table();
case_outputs = struct();

for ci = 1:numel(cases)
    sc = upper(string(cases(ci)));
    ccase = cfg;
    ccase.learning.case = sc;
    ccase.p2h.enabled = false;
    ccase.storage.h2.enabled = true;
    learn = rev04_init_learning_state(ccase);
    assets = cell(numel(provinces),1);
    for p = 1:numel(provinces)
        assets{p} = rev04_empty_asset_state(I);
    end
    cost_diags = cell(numel(years),1);
    learning_states_start = cell(numel(years),1);
    for yi = 1:numel(years)
        year = years(yi);
        learning_states_start{yi} = learn;
        [cost,cost_diags{yi}] = rev04_cost_snapshot(ccase, year, sc, learn);
        annual_add = zero_additions();
        for p = 1:numel(provinces)
            [assets{p},replace_add] = rev04_apply_replacements(assets{p}, cost, year, ccase);
            annual_add = sum_additions(annual_add, replace_add);
            r = rev04_solve_core_lp(I, ccase, provinces(p), year, cost, assets{p}, "fixed_target", NaN);
            assert(r.feasible, 'Ramp calibration path infeasible: %s %s %d.', sc, provinces(p), year);
            summary = [summary; rev04_result_row(r, sc)]; %#ok<AGROW>
            qa_project = [qa_project; project_qa_row(r, sc)]; %#ok<AGROW>
            qa_h2 = [qa_h2; h2_qa_row(r, sc, cost)]; %#ok<AGROW>
            qa_roles = [qa_roles; storage_role_row(r, sc, cfg)]; %#ok<AGROW>
            if sc == "S2" && year == max(years)
                write_hourly_and_plot(r, I, ccase, hourdir, figdir);
            end
            [assets{p},add] = rev04_advance_asset_state(assets{p}, r, cost, year);
            annual_add = sum_additions(annual_add, add);
        end
        learn = rev04_update_learning_state(learn, annual_add, year);
    end
    case_outputs.(char(sc)) = struct('learning_state',learn,'learning_states_start',{learning_states_start}, ...
        'years',years,'assets',{assets},'cost_diags',{cost_diags});
end

rdu_development = rev04_path_rdu_table(case_outputs, provinces);
writetable(summary, fullfile(od, 'path_summary.csv'));
writetable(rdu_development, fullfile(od, 'path_rdu_development.csv'));
writetable(qa_project, fullfile(od, 'qa_project_bess_ramp.csv'));
writetable(qa_h2, fullfile(od, 'qa_h2_role.csv'));
writetable(qa_roles, fullfile(od, 'qa_storage_roles.csv'));
save(fullfile(od, 'path_states.mat'), 'case_outputs', '-v7.3');

out = struct('summary',summary,'rdu_development',rdu_development, ...
    'qa_project_bess_ramp',qa_project,'qa_h2_role',qa_h2, ...
    'qa_storage_roles',qa_roles,'output_dir',od);
fprintf('Ramp calibration outputs written to:\n%s\n', od);
end

function row = project_qa_row(r, scenario)
take = find(r.x > 1e-7);
P = r.packages;
if isempty(take) || r.wind_cap_add_MW <= 1e-9
    ramp_limit = NaN; raw50 = NaN; raw85 = NaN; raw90 = NaN; raw95 = NaN;
    postmax = NaN; post95 = NaN; ratio = NaN;
else
    w = P.cap_MW(take) .* r.x(take);
    ramp_limit = max(P.ramp_limit_pu_per_h(take));
    raw50 = wavg(P.raw_ramp_p50(take), w);
    raw85 = wavg(P.raw_ramp_p85(take), w);
    raw90 = wavg(P.raw_ramp_p90(take), w);
    raw95 = wavg(P.raw_ramp_p95(take), w);
    postmax = max(P.post_ramp_max(take));
    post95 = wavg(P.post_ramp_p95(take), w);
    ratio = r.project_bess_P_add_MW / r.wind_cap_add_MW;
end
flag = "ok";
if isfinite(ratio) && ratio > 1.0
    flag = "critical";
elseif isfinite(ratio) && ratio > 0.5
    flag = "warning";
end
row = table(r.province,r.year,string(scenario),ramp_limit,raw50,raw85,raw90,raw95, ...
    postmax,post95,r.project_bess_P_add_MW,r.project_bess_E_add_MWh,ratio, ...
    r.project_curt_MWh/1000,string(flag), ...
    'VariableNames',{'province','year','scenario','ramp_limit_pu_per_h', ...
    'raw_ramp_p50','raw_ramp_p85','raw_ramp_p90','raw_ramp_p95', ...
    'post_ramp_max','post_ramp_p95','project_bess_P_MW','project_bess_E_MWh', ...
    'project_bess_P_over_W','project_curtailment_GWh','warning_level'});
end

function row = h2_qa_row(r, scenario, cost)
cap_el = r.h2.el_P_total_MW;
cap_gen = r.h2.gen_P_total_MW;
cap_h2 = r.h2.store_total_MWh;
h2in = sum(r.h2.el_MW);
h2out = sum(r.h2.gen_MW);
fill_h = NaN; dis_h = NaN; rte = NaN; elcf = NaN; gencf = NaN;
if cap_el > 1e-9
    fill_h = cap_h2 / (cost.h2.eta_el * cap_el);
    elcf = h2in / (8760 * cap_el);
end
if cap_gen > 1e-9
    dis_h = cap_h2 * cost.h2.eta_gen / cap_gen;
    gencf = h2out / (8760 * cap_gen);
end
if h2in > 1e-9
    rte = h2out / h2in;
end
row = table(r.province,r.year,string(scenario),cap_el,cap_gen,cap_h2,fill_h,dis_h, ...
    h2in,h2out,rte,elcf,gencf, ...
    'VariableNames',{'province','year','scenario','Cap_el_MW','Cap_gen_MW', ...
    'Cap_H2_MWh_LHV','H2_charge_fill_hours','H2_discharge_hours', ...
    'H2_input_MWh','H2_output_MWh','H2_roundtrip_eff_implied', ...
    'H2_el_capacity_factor','H2_gen_capacity_factor'});
end

function row = storage_role_row(r, scenario, cfg)
delivery_ratio = r.delivery_MWh / max(r.Econtract_MWh, eps);
row = table(r.province,r.year,string(scenario),r.wind_cap_add_MW/1000,r.wind_cap_total_MW/1000, ...
    r.project_bess_P_add_MW/1000,r.project_bess_E_add_MWh/1000, ...
    r.bess.P_total_MW/1000,r.bess.E_total_MWh/1000, ...
    r.vrb.P_total_MW/1000,r.vrb.E_total_MWh/1000, ...
    r.h2.el_P_total_MW/1000,r.h2.gen_P_total_MW/1000,r.h2.store_total_MWh/1000, ...
    r.shape_coverage,r.curtailment_rate,delivery_ratio, ...
    abs(r.shape_coverage-cfg.delivery.min_shape_coverage)<=1e-5, ...
    abs(r.curtailment_rate-cfg.delivery.max_curtailment_frac)<=1e-5, ...
    delivery_ratio >= 1+cfg.delivery.max_excess_frac-1e-5, ...
    r.engineering_LCOE_USD_per_MWh,r.max_eq_residual,r.max_ineq_residual,string(r.solver.status), ...
    r.cost_params.VRB_E_CAPEX_USD_per_MWh, ...
    'VariableNames',{'province','year','scenario','WindAdd_GW','WindTotal_GW', ...
    'ProjectBESSAdd_GW','ProjectBESSAdd_GWh','SystemBESS_GW','SystemBESS_GWh', ...
    'VRB_GW','VRB_GWh','H2_el_GW','H2_gen_GW','H2_storage_GWh', ...
    'ShapeCoverage','CurtailmentRate','DeliveryToContract', ...
    'ShapeBinding','CurtailmentBinding','DeliveryUpperBinding', ...
    'EngineeringLCOE_USD_per_MWh','MaxEqResidual','MaxIneqResidual','SolverStatus', ...
    'VRB_E_CAPEX_USD_per_MWh'});
end

function write_hourly_and_plot(r, I, cfg, hourdir, figdir)
iy = find(I.years == r.year, 1);
ip = find(I.prov_names == r.province, 1);
D = squeeze(double(I.D_MW(ip,iy,:)));
Pshape = D / sum(D) * r.Econtract_MWh;
system_storage_charge = r.bess.charge_MW + r.vrb.charge_MW;
system_storage_discharge = r.bess.discharge_MW + r.vrb.discharge_MW;
net_after_storage = r.project_output_profile_MW - system_storage_charge - r.h2.el_MW + ...
    system_storage_discharge + r.h2.gen_MW;
T = table((1:numel(D))', r.raw_wind_profile_MW, r.project_output_profile_MW, ...
    system_storage_charge, system_storage_discharge, r.h2.el_MW, r.h2.gen_MW, ...
    net_after_storage, r.Pdel_MW, r.Pcredit_MW, Pshape, r.system_curt_MW, ...
    'VariableNames',{'hour','raw_wind_MW','project_output_MW', ...
    'system_storage_charge_MW','system_storage_discharge_MW','h2_electrolyzer_MW', ...
    'h2_generation_MW','net_available_after_storage_MW','Pdel_MW','Pcredit_MW', ...
    'Pshape_MW','system_curtailment_MW'});
stem = sprintf('%s_S2_%d', char(r.province), r.year);
csv_path = fullfile(hourdir, sprintf('hourly_dispatch_%s.csv', stem));
writetable(T, csv_path);

ts = datetime(2025,1,1,0,0,0) + hours(0:(numel(D)-1));
starts = representative_week_starts(ts, r.raw_wind_profile_MW);
f = figure('Visible','off','Color','w','Position',[100 100 1500 1800]);
tl = tiledlayout(5,1,'TileSpacing','compact','Padding','compact');
names = ["Winter","Spring","Summer","Autumn"];
for k = 1:4
    nexttile;
    ix = starts(k):(starts(k)+167);
    plot(1:168, r.raw_wind_profile_MW(ix), 'Color',[0.75 0.75 0.75], 'LineWidth',1); hold on;
    plot(1:168, r.project_output_profile_MW(ix), 'Color',[0.2 0.45 0.9], 'LineWidth',1);
    plot(1:168, r.Pdel_MW(ix), 'Color',[0.1 0.55 0.2], 'LineWidth',1.2);
    plot(1:168, Pshape(ix), '--', 'Color',[0.85 0.2 0.2], 'LineWidth',1);
    grid on; ylabel('MW');
    title(sprintf('%s typical week - %s S2 %d', names(k), char(r.province), r.year));
    if k == 1
        legend({'Raw wind','After project BESS','Delivered Pdel','Pshape'},'Location','best');
    end
end
nexttile;
plot(sort(r.raw_wind_profile_MW,'descend'), 'Color',[0.75 0.75 0.75], 'LineWidth',1); hold on;
plot(sort(r.project_output_profile_MW,'descend'), 'Color',[0.2 0.45 0.9], 'LineWidth',1);
plot(sort(r.Pdel_MW,'descend'), 'Color',[0.1 0.55 0.2], 'LineWidth',1.2);
plot(sort(Pshape,'descend'), '--', 'Color',[0.85 0.2 0.2], 'LineWidth',1);
grid on; xlabel('Sorted hour'); ylabel('MW'); title('8760-hour duration comparison');
title(tl, sprintf('Raw wind, project-ramp output, delivered output, and shaped target: %s S2 %d', char(r.province), r.year));
exportgraphics(f, fullfile(figdir, sprintf('dispatch_comparison_%s.png', stem)), 'Resolution', 180);
savefig(f, fullfile(figdir, sprintf('dispatch_comparison_%s.fig', stem)));
close(f);
end

function starts = representative_week_starts(ts, raw)
season_months = {[12 1 2],[3 4 5],[6 7 8],[9 10 11]};
starts = zeros(4,1);
week_starts = 1:168:(numel(raw)-167);
for s = 1:4
    ok = false(size(week_starts));
    vals = zeros(size(week_starts));
    for i = 1:numel(week_starts)
        m = month(ts(week_starts(i)+84));
        ok(i) = any(m == season_months{s});
        vals(i) = mean(raw(week_starts(i):(week_starts(i)+167)));
    end
    cand = week_starts(ok);
    cval = vals(ok);
    med = median(cval);
    [~,j] = min(abs(cval-med));
    starts(s) = cand(j);
end
end

function y = wavg(x, w)
x = double(x(:)); w = double(w(:));
if isempty(x) || sum(w) <= 0
    y = NaN;
else
    y = sum(x.*w) / sum(w);
end
end

function a = zero_additions()
n = {'BESS_power_MW','BESS_energy_MWh','VRB_power_MW','VRB_energy_MWh','H2_el_MW','H2_storage_MWh','H2_gen_MW'};
for i = 1:numel(n), a.(n{i}) = 0; end
end

function a = sum_additions(a,b)
n = fieldnames(a);
for i = 1:numel(n)
    if isfield(b,n{i})
        a.(n{i}) = a.(n{i}) + b.(n{i});
    end
end
end
