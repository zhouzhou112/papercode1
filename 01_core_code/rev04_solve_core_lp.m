function result = rev04_solve_core_lp(I, cfg, prov_name, year, cost, state, mode, threshold)
% Shared Rev04 hourly LP for fixed-target paths and greenfield cost frontiers.
% Power variables are MW, energy/capacity variables are MWh, annual costs are USD/yr.

if nargin < 6 || isempty(state), state = rev04_empty_asset_state(I); end
if nargin < 7 || isempty(mode), mode = "fixed_target"; end
if nargin < 8, threshold = NaN; end
mode = string(mode);
clock0 = tic;
prov_idx = find(I.prov_names == string(prov_name),1);
iy = find(I.years == year,1);
assert(~isempty(prov_idx) && ~isempty(iy),'Unknown province or year.');
is_frontier = mode == "frontier";
delivery_mode = "coverage";
if isfield(cfg.delivery,'mode')
    delivery_mode = string(cfg.delivery.mode);
end
assert(any(delivery_mode == ["coverage","monthly_band","hourly_band","monthly_hourly_band","monthly_hourly_band_asymmetric"]), ...
    'Unsupported delivery mode: %s', delivery_mode);
h2_start_year = -inf;
if isfield(cfg,'h2_p2p') && isfield(cfg.h2_p2p,'start_year')
    h2_start_year = cfg.h2_p2p.start_year;
end
h2_available = cfg.storage.h2.enabled && year >= h2_start_year;

P = rev04_build_site_packages(I,cfg,prov_idx,year,cost,state.used_frac_by_site);
logstage("packages");
T = I.T;
D = squeeze(double(I.D_MW(prov_idx,iy,:)));
shape_unit = D / sum(D);
fixed_target = I.Etarget_MWh(prov_idx,iy);
fixed_profile = double(state.fixed_profile_MW(:));
max_package_raw_MWh = 0;
if ~isempty(P.raw_MWh)
    max_package_raw_MWh = max(P.raw_MWh(:));
end
delivery_scale = max([fixed_target; 1e6]);
curtailment_scale = max([fixed_target; max_package_raw_MWh; 1e6]);
annual_scale = delivery_scale;
cost_scale = 1e6;
hourly_band_delta_this_year = hourly_band_delta_for_year(year);
hourly_band_delta_up_this_year = hourly_band_delta_side_for_year(year, "up");
hourly_band_delta_low_this_year = hourly_band_delta_side_for_year(year, "low");
site_bess_duration_h = double(get_project_bess_opt('duration_h', 2));
site_bess_power_max_ratio = double(get_project_bess_opt('site_bess_power_max_ratio', 1.0));
site_bess_energy_max_ratio = double(get_project_bess_opt('site_bess_energy_max_ratio', site_bess_duration_h * site_bess_power_max_ratio));
site_bess_vom_USD_per_MWh = double(get_project_bess_opt('site_vom_USD_per_MWh', 0));
site_flow_penalty_USD_per_MWh = double(get_project_bess_opt('flow_penalty', 0));
allow_grid_output_above_wind_capacity = logical(get_project_bess_opt('allow_grid_output_above_wind_capacity', false));
scale_site_constraints = true;
if isfield(cfg,'solver') && isfield(cfg.solver,'scale_site_constraints')
    scale_site_constraints = logical(cfg.solver.scale_site_constraints);
end

dispatch_tiebreak_enable = false;
dispatch_tiebreak_cost_USD_per_MWh = 0;
dispatch_tiebreak_pdel_level_cost_USD_per_MWh = 0;
dispatch_tiebreak_pdel_delta_cost_USD_per_MW = 0;
dispatch_tiebreak_curt_delta_cost_USD_per_MW = 0;
dispatch_tiebreak_max_share = 0.005;
dispatch_tiebreak_lcoe_delta_warn_frac = 0.01;
if isfield(cfg,'dispatch_tiebreak')
    if isfield(cfg.dispatch_tiebreak,'enable')
        dispatch_tiebreak_enable = logical(cfg.dispatch_tiebreak.enable);
    end
    if isfield(cfg.dispatch_tiebreak,'system_curtailment_cost_USD_per_MWh')
        dispatch_tiebreak_cost_USD_per_MWh = double(cfg.dispatch_tiebreak.system_curtailment_cost_USD_per_MWh);
    end
    if isfield(cfg.dispatch_tiebreak,'pdel_level_cost_USD_per_MWh')
        dispatch_tiebreak_pdel_level_cost_USD_per_MWh = double(cfg.dispatch_tiebreak.pdel_level_cost_USD_per_MWh);
    end
    if isfield(cfg.dispatch_tiebreak,'pdel_delta_cost_USD_per_MW')
        dispatch_tiebreak_pdel_delta_cost_USD_per_MW = double(cfg.dispatch_tiebreak.pdel_delta_cost_USD_per_MW);
    end
    if isfield(cfg.dispatch_tiebreak,'system_curtailment_delta_cost_USD_per_MW')
        dispatch_tiebreak_curt_delta_cost_USD_per_MW = double(cfg.dispatch_tiebreak.system_curtailment_delta_cost_USD_per_MW);
    end
    if isfield(cfg.dispatch_tiebreak,'max_share_of_engineering_cost')
        dispatch_tiebreak_max_share = double(cfg.dispatch_tiebreak.max_share_of_engineering_cost);
    end
    if isfield(cfg.dispatch_tiebreak,'engineering_lcoe_delta_warning_frac')
        dispatch_tiebreak_lcoe_delta_warn_frac = double(cfg.dispatch_tiebreak.engineering_lcoe_delta_warning_frac);
    end
end

cursor = 0;
idx.x = alloc(P.n);
idx.pgrid = alloc(P.n*T);
idx.site_ch = alloc(P.n*T);
idx.site_dis = alloc(P.n*T);
idx.site_soc = alloc(P.n*T);
idx.site_curt = [];
idx.site_bess_P = alloc(P.n);
idx.site_bess_E = alloc(P.n);
idx.pdel = alloc(T); idx.credit = alloc(T); idx.curt = alloc(T);
idx.bch = alloc(T); idx.bdis = alloc(T); idx.bsoc = alloc(T); idx.bP = alloc(1); idx.bE = alloc(1);
idx.vch = alloc(T); idx.vdis = alloc(T); idx.vsoc = alloc(T); idx.vP = alloc(1); idx.vE = alloc(1);
idx.hel=[]; idx.hgen=[]; idx.hsoc=[]; idx.helP=[]; idx.hgenP=[]; idx.hE=[];
idx.p2h=[]; idx.p2hP=[]; idx.contract=[];
idx.slack_delivery=[]; idx.slack_credit=[]; idx.slack_excess=[]; idx.slack_curtail=[];
idx.slack_annual_low=[]; idx.slack_annual_high=[];
idx.slack_month_low=[]; idx.slack_month_high=[];
idx.slack_hour_low=[]; idx.slack_hour_high=[];
idx.tb_level=[]; idx.tb_delta=[]; idx.tb_curt_delta=[];
if h2_available
    idx.hel=alloc(T); idx.hgen=alloc(T); idx.hsoc=alloc(T);
    idx.helP=alloc(1); idx.hgenP=alloc(1); idx.hE=alloc(1);
end
if cfg.p2h.enabled
    idx.p2h=alloc(T); idx.p2hP=alloc(1);
end
if is_frontier
    idx.contract=alloc(1);
end
if dispatch_tiebreak_enable
    if dispatch_tiebreak_pdel_level_cost_USD_per_MWh > 0
        idx.tb_level=alloc(T);
    end
    if dispatch_tiebreak_pdel_delta_cost_USD_per_MW > 0
        idx.tb_delta=alloc(T-1);
    end
    if dispatch_tiebreak_curt_delta_cost_USD_per_MW > 0
        idx.tb_curt_delta=alloc(T-1);
    end
end
if cfg.delivery.diagnostic_slack
    idx.slack_delivery=alloc(1); idx.slack_credit=alloc(1);
    idx.slack_excess=alloc(1); idx.slack_curtail=alloc(1);
    if delivery_mode == "monthly_band" || delivery_mode == "hourly_band" || ...
            delivery_mode == "monthly_hourly_band" || delivery_mode == "monthly_hourly_band_asymmetric"
        idx.slack_annual_low=alloc(1); idx.slack_annual_high=alloc(1);
    end
    if delivery_mode == "monthly_band" || delivery_mode == "monthly_hourly_band" || delivery_mode == "monthly_hourly_band_asymmetric"
        idx.slack_month_low=alloc(12); idx.slack_month_high=alloc(12);
    end
    if delivery_mode == "hourly_band" || delivery_mode == "monthly_hourly_band" || delivery_mode == "monthly_hourly_band_asymmetric"
        idx.slack_hour_low=alloc(T); idx.slack_hour_high=alloc(T);
    end
end
nvar = cursor;
logstage("variables");

lb = zeros(nvar,1); ub = inf(nvar,1);
ub(idx.x) = 1;
if is_frontier
    ub(idx.contract) = state.fixed_raw_MWh + sum(P.raw_MWh);
end

f = zeros(nvar,1);
f(idx.x) = P.annual_cost_USDyr;
f(idx.site_bess_P) = cost.bess.power_annual_USD_per_MWyr;
f(idx.site_bess_E) = cost.bess.energy_annual_USD_per_MWhyr;
f(idx.site_ch) = f(idx.site_ch) + site_flow_penalty_USD_per_MWh;
f(idx.site_dis) = f(idx.site_dis) + site_flow_penalty_USD_per_MWh + site_bess_vom_USD_per_MWh;
f(idx.bP) = cost.bess.power_annual_USD_per_MWyr;
f(idx.bE) = cost.bess.energy_annual_USD_per_MWhyr;
f(idx.bdis) = cost.bess.VOM_USD_per_MWh;
f(idx.vP) = cost.vrb.power_annual_USD_per_MWyr;
f(idx.vE) = cost.vrb.energy_annual_USD_per_MWhyr;
f(idx.vdis) = cost.vrb.VOM_USD_per_MWh;
if h2_available
    f(idx.helP)=cost.h2.electrolyzer_annual_USD_per_MWyr;
    f(idx.hgenP)=cost.h2.generator_annual_USD_per_MWyr;
    f(idx.hE)=cost.h2.storage_annual_USD_per_MWhyr;
    f(idx.hgen)=cost.h2.VOM_USD_per_MWh_gen;
end
p2h_revenue_USD_per_MWh = 0;
if cfg.p2h.enabled
    f(idx.p2hP)=cost.h2.electrolyzer_annual_USD_per_MWyr;
    p2h_revenue_USD_per_MWh = (1000/cfg.p2h.electricity_kWh_per_kg) * ...
        (cfg.p2h.price_CNY_per_kg-cfg.p2h.logistics_CNY_per_kg) / cfg.p2h.FX_CNY_per_USD;
    f(idx.p2h)=-p2h_revenue_USD_per_MWh;
end
if cfg.delivery.diagnostic_slack
    f([idx.slack_delivery idx.slack_credit idx.slack_excess idx.slack_curtail])=cfg.delivery.slack_cost_USD_per_MWh;
    if delivery_mode == "monthly_band" || delivery_mode == "monthly_hourly_band" || delivery_mode == "monthly_hourly_band_asymmetric"
        slack_penalty = cfg.delivery.slack_penalty;
        if ~isfield(cfg.delivery,'slack_penalty'), slack_penalty = cfg.delivery.slack_cost_USD_per_MWh; end
        f([idx.slack_annual_low idx.slack_annual_high idx.slack_month_low idx.slack_month_high]) = slack_penalty;
    end
    if delivery_mode == "hourly_band" || delivery_mode == "monthly_hourly_band" || delivery_mode == "monthly_hourly_band_asymmetric"
        slack_penalty = cfg.delivery.slack_penalty;
        if ~isfield(cfg.delivery,'slack_penalty'), slack_penalty = cfg.delivery.slack_cost_USD_per_MWh; end
        f([idx.slack_hour_low idx.slack_hour_high]) = slack_penalty;
    end
end
f_engineering = f;
if cfg.delivery.diagnostic_slack
    f_engineering([idx.slack_delivery idx.slack_credit idx.slack_excess idx.slack_curtail ...
        idx.slack_annual_low idx.slack_annual_high idx.slack_month_low idx.slack_month_high ...
        idx.slack_hour_low idx.slack_hour_high]) = 0;
end
f_objective = f;
if dispatch_tiebreak_enable && dispatch_tiebreak_cost_USD_per_MWh > 0
    f_objective(idx.curt) = f_objective(idx.curt) + dispatch_tiebreak_cost_USD_per_MWh;
end
if ~isempty(idx.tb_level)
    f_objective(idx.tb_level) = dispatch_tiebreak_pdel_level_cost_USD_per_MWh;
end
if ~isempty(idx.tb_delta)
    f_objective(idx.tb_delta) = dispatch_tiebreak_pdel_delta_cost_USD_per_MW;
end
if ~isempty(idx.tb_curt_delta)
    f_objective(idx.tb_curt_delta) = dispatch_tiebreak_curt_delta_cost_USD_per_MW;
end
logstage("objective");

% Hourly electricity balance.
Aeq_block_defs = struct('label',{},'start_row',{},'end_row',{});
Aeq = sparse(T,nvar);
if P.n > 0
    rows = repmat((1:T)', P.n, 1);
    Aeq = Aeq + sparse(rows, idx.pgrid(:), -ones(P.n*T,1), T, nvar);
end
Aeq(:,idx.pdel)=speye(T); Aeq(:,idx.curt)=speye(T);
Aeq(:,idx.bch)=speye(T); Aeq(:,idx.bdis)=-speye(T);
Aeq(:,idx.vch)=speye(T); Aeq(:,idx.vdis)=-speye(T);
if h2_available
    Aeq(:,idx.hel)=speye(T); Aeq(:,idx.hgen)=-speye(T);
end
if cfg.p2h.enabled
    Aeq(:,idx.p2h)=speye(T);
end
beq = fixed_profile;
record_aeq_block("power_balance",1,T);
logstage("balance");

% Site-side BESS SOC and capacity definitions. Site curtailment is implicit:
% site_curt = RawProfile*x - pgrid - site_ch + site_dis.
if P.n > 0
    [Asoc,bsoc] = site_soc_balance();
    [Adur,bdur] = site_duration_equalities();
    row0 = size(Aeq,1);
    Aeq = [Aeq; Asoc; Adur];
    beq = [beq; bsoc; bdur];
    record_aeq_block("site_soc_balance",row0+1,row0+size(Asoc,1));
    record_aeq_block("site_duration_equalities",row0+size(Asoc,1)+1,row0+size(Asoc,1)+size(Adur,1));
end
logstage("site equalities");

% Annual cyclic storage inventories.
[Ab,bb] = block_soc(idx.bch,idx.bdis,idx.bsoc,cost.bess.eta_ch,cost.bess.eta_dis,cost.bess.closure_h);
[Av,bv] = block_soc(idx.vch,idx.vdis,idx.vsoc,cost.vrb.eta_ch,cost.vrb.eta_dis,cost.vrb.closure_h);
row0 = size(Aeq,1);
Aeq=[Aeq;Ab;Av]; beq=[beq;bb;bv];
record_aeq_block("system_bess_soc",row0+1,row0+size(Ab,1));
record_aeq_block("vrb_soc",row0+size(Ab,1)+1,row0+size(Ab,1)+size(Av,1));
if h2_available
    [Ah,bh] = block_soc(idx.hel,idx.hgen,idx.hsoc,cost.h2.eta_el,cost.h2.eta_gen,cost.h2.closure_h);
    row0 = size(Aeq,1);
    Aeq=[Aeq;Ah]; beq=[beq;bh];
    record_aeq_block("h2_soc",row0+1,row0+size(Ah,1));
end
logstage("equalities");

A_blocks = {}; b_blocks = {};
A_block_labels = strings(0,1);
% Credited delivery must be both physically delivered and under the shaped target.
R=sparse(T,nvar); R(:,idx.credit)=speye(T); R(:,idx.pdel)=-speye(T); append(R,zeros(T,1),"credit_le_pdel");
R=sparse(T,nvar); R(:,idx.credit)=speye(T);
if is_frontier
    R(:,idx.contract)=-shape_unit;
    append(R,zeros(T,1),"credit_le_shape");
else
    append(R,shape_unit*fixed_target,"credit_le_shape");
end

% Optional single-stage dispatch tie-breaks. These variables are excluded
% from engineering cost and LCOE; they only select a cleaner dispatch among
% otherwise near-equivalent LP optima.
if ~isempty(idx.tb_level)
    R=sparse(T,nvar); R(:,idx.pdel)=speye(T); R(:,idx.tb_level)=-speye(T);
    if is_frontier
        R(:,idx.contract)=-shape_unit;
        append(R,zeros(T,1),"tiebreak_pdel_level_pos");
    else
        append(R,shape_unit*fixed_target,"tiebreak_pdel_level_pos");
    end
    R=sparse(T,nvar); R(:,idx.pdel)=-speye(T); R(:,idx.tb_level)=-speye(T);
    if is_frontier
        R(:,idx.contract)=shape_unit;
        append(R,zeros(T,1),"tiebreak_pdel_level_neg");
    else
        append(R,-shape_unit*fixed_target,"tiebreak_pdel_level_neg");
    end
end
if ~isempty(idx.tb_delta)
    dshape_unit = diff(shape_unit);
    R=sparse(T-1,nvar);
    R(:,idx.pdel(2:end))=speye(T-1);
    R(:,idx.pdel(1:end-1))=R(:,idx.pdel(1:end-1))-speye(T-1);
    R(:,idx.tb_delta)=-speye(T-1);
    if is_frontier
        R(:,idx.contract)=-dshape_unit;
        append(R,zeros(T-1,1),"tiebreak_pdel_delta_pos");
    else
        append(R,dshape_unit*fixed_target,"tiebreak_pdel_delta_pos");
    end
    R=sparse(T-1,nvar);
    R(:,idx.pdel(2:end))=-speye(T-1);
    R(:,idx.pdel(1:end-1))=R(:,idx.pdel(1:end-1))+speye(T-1);
    R(:,idx.tb_delta)=-speye(T-1);
    if is_frontier
        R(:,idx.contract)=dshape_unit;
        append(R,zeros(T-1,1),"tiebreak_pdel_delta_neg");
    else
        append(R,-dshape_unit*fixed_target,"tiebreak_pdel_delta_neg");
    end
end
if ~isempty(idx.tb_curt_delta)
    R=sparse(T-1,nvar);
    R(:,idx.curt(2:end))=speye(T-1);
    R(:,idx.curt(1:end-1))=R(:,idx.curt(1:end-1))-speye(T-1);
    R(:,idx.tb_curt_delta)=-speye(T-1);
    append(R,zeros(T-1,1),"tiebreak_curt_delta_pos");
    R=sparse(T-1,nvar);
    R(:,idx.curt(2:end))=-speye(T-1);
    R(:,idx.curt(1:end-1))=R(:,idx.curt(1:end-1))+speye(T-1);
    R(:,idx.tb_curt_delta)=-speye(T-1);
    append(R,zeros(T-1,1),"tiebreak_curt_delta_neg");
end

% Storage charge/discharge power and energy bounds include existing assets.
storage_bounds("system_bess",idx.bch,idx.bdis,idx.bsoc,idx.bP,idx.bE,state.bess.P_MW,state.bess.E_MWh, ...
    cost.bess.duration_min_h,cost.bess.duration_max_h);
storage_bounds("vrb",idx.vch,idx.vdis,idx.vsoc,idx.vP,idx.vE,state.vrb.P_MW,state.vrb.E_MWh, ...
    cost.vrb.duration_min_h,cost.vrb.duration_max_h);
if h2_available
    simple_cap("h2_electrolyzer",idx.hel,idx.helP,state.h2.el_P_MW);
    simple_cap("h2_generator",idx.hgen,idx.hgenP,state.h2.gen_P_MW);
    simple_cap("h2_storage",idx.hsoc,idx.hE,state.h2.store_MWh);
    if isfield(cfg,'h2_p2p') && isfield(cfg.h2_p2p,'min_duration_h')
        mh = cfg.h2_p2p.min_duration_h;
        if isfield(cfg.h2_p2p,'enforce_min_charge_duration') && cfg.h2_p2p.enforce_min_charge_duration
            row = sparse_row([idx.helP idx.hE], [mh*cost.h2.eta_el -1]);
            append(row,state.h2.store_MWh-mh*cost.h2.eta_el*state.h2.el_P_MW,"h2_min_charge_duration");
        end
        if isfield(cfg.h2_p2p,'enforce_min_discharge_duration') && cfg.h2_p2p.enforce_min_discharge_duration
            row = sparse_row([idx.hgenP idx.hE], [mh -cost.h2.eta_gen]);
            append(row,cost.h2.eta_gen*state.h2.store_MWh-mh*state.h2.gen_P_MW,"h2_min_discharge_duration");
        end
    end
end
if cfg.p2h.enabled
    simple_cap("p2h",idx.p2h,idx.p2hP,0);
end
if P.n > 0
    site_bounds();
end
logstage("bounds");

% Mutually exclusive site/turbine/package development fractions.
for s = reshape(P.site_rows,1,[])
    site_cols = idx.x(P.site_idx==s);
    row = sparse_row(site_cols, ones(numel(site_cols),1));
    append(row,1-state.used_frac_by_site(s),"site_development_share");
end

% Delivery-quality constraints.
if delivery_mode == "coverage"
    [cols, vals] = row_terms(idx.pdel, -ones(numel(idx.pdel),1)/annual_scale);
    if cfg.delivery.diagnostic_slack, [cols, vals] = add_terms(cols, vals, idx.slack_delivery, -1/annual_scale); end
    if is_frontier
        [cols, vals] = add_terms(cols, vals, idx.contract, 1/annual_scale);
        append(sparse_row(cols, vals), 0,"coverage_delivery_min");
    else
        append(sparse_row(cols, vals), -fixed_target/annual_scale,"coverage_delivery_min");
    end

    [cols, vals] = row_terms(idx.pdel, ones(numel(idx.pdel),1)/annual_scale);
    if cfg.delivery.diagnostic_slack, [cols, vals] = add_terms(cols, vals, idx.slack_excess, -1/annual_scale); end
    if is_frontier
        [cols, vals] = add_terms(cols, vals, idx.contract, (-1-cfg.delivery.max_excess_frac)/annual_scale);
        append(sparse_row(cols, vals), 0,"coverage_delivery_max");
    else
        append(sparse_row(cols, vals), (1+cfg.delivery.max_excess_frac)*fixed_target/annual_scale,"coverage_delivery_max");
    end

    [cols, vals] = row_terms(idx.credit, -ones(numel(idx.credit),1)/annual_scale);
    if cfg.delivery.diagnostic_slack, [cols, vals] = add_terms(cols, vals, idx.slack_credit, -1/annual_scale); end
    if is_frontier
        [cols, vals] = add_terms(cols, vals, idx.contract, cfg.delivery.min_shape_coverage/annual_scale);
        append(sparse_row(cols, vals), 0,"coverage_credit_min");
    else
        append(sparse_row(cols, vals), -cfg.delivery.min_shape_coverage*fixed_target/annual_scale,"coverage_credit_min");
    end
elseif delivery_mode == "monthly_band" || delivery_mode == "monthly_hourly_band" || delivery_mode == "monthly_hourly_band_asymmetric"
    epsE = cfg.delivery.annual_energy_tolerance;
    deltaM = cfg.delivery.monthly_band_delta;
    month_id = month_index();

    % Annual energy close to the contract target.
    [cols, vals] = row_terms(idx.pdel, -ones(numel(idx.pdel),1)/annual_scale);
    if cfg.delivery.diagnostic_slack, [cols, vals] = add_terms(cols, vals, idx.slack_annual_low, -1/annual_scale); end
    if is_frontier
        [cols, vals] = add_terms(cols, vals, idx.contract, (1-epsE)/annual_scale);
        append(sparse_row(cols, vals), 0,"delivery_annual_low");
    else
        append(sparse_row(cols, vals), -(1-epsE)*fixed_target/annual_scale,"delivery_annual_low");
    end

    [cols, vals] = row_terms(idx.pdel, ones(numel(idx.pdel),1)/annual_scale);
    if cfg.delivery.diagnostic_slack, [cols, vals] = add_terms(cols, vals, idx.slack_annual_high, -1/annual_scale); end
    if is_frontier
        [cols, vals] = add_terms(cols, vals, idx.contract, -(1+epsE)/annual_scale);
        append(sparse_row(cols, vals), 0,"delivery_annual_high");
    else
        append(sparse_row(cols, vals), (1+epsE)*fixed_target/annual_scale,"delivery_annual_high");
    end

    % Monthly shaped-delivery energy band.
    for mm = 1:12
        ixm = find(month_id == mm);
        shape_share_m = sum(shape_unit(ixm));

        [cols, vals] = row_terms(idx.pdel(ixm), -ones(numel(ixm),1)/annual_scale);
        if cfg.delivery.diagnostic_slack, [cols, vals] = add_terms(cols, vals, idx.slack_month_low(mm), -1/annual_scale); end
        if is_frontier
            [cols, vals] = add_terms(cols, vals, idx.contract, (1-deltaM)*shape_share_m/annual_scale);
            append(sparse_row(cols, vals), 0,"delivery_month_low");
        else
            append(sparse_row(cols, vals), -(1-deltaM)*shape_share_m*fixed_target/annual_scale,"delivery_month_low");
        end

        [cols, vals] = row_terms(idx.pdel(ixm), ones(numel(ixm),1)/annual_scale);
        if cfg.delivery.diagnostic_slack, [cols, vals] = add_terms(cols, vals, idx.slack_month_high(mm), -1/annual_scale); end
        if is_frontier
            [cols, vals] = add_terms(cols, vals, idx.contract, -(1+deltaM)*shape_share_m/annual_scale);
            append(sparse_row(cols, vals), 0,"delivery_month_high");
        else
            append(sparse_row(cols, vals), (1+deltaM)*shape_share_m*fixed_target/annual_scale,"delivery_month_high");
        end
    end

    % Keep shape coverage as a diagnostic by default; enforce only when requested.
    if isfield(cfg.delivery,'enforce_shape_coverage_in_monthly_band') && cfg.delivery.enforce_shape_coverage_in_monthly_band
        [cols, vals] = row_terms(idx.credit, -ones(numel(idx.credit),1)/annual_scale);
        if cfg.delivery.diagnostic_slack, [cols, vals] = add_terms(cols, vals, idx.slack_credit, -1/annual_scale); end
        if is_frontier
            [cols, vals] = add_terms(cols, vals, idx.contract, cfg.delivery.min_shape_coverage/annual_scale);
            append(sparse_row(cols, vals), 0,"delivery_credit_min");
        else
            append(sparse_row(cols, vals), -cfg.delivery.min_shape_coverage*fixed_target/annual_scale,"delivery_credit_min");
        end
    end

    if delivery_mode == "monthly_hourly_band" || delivery_mode == "monthly_hourly_band_asymmetric"
        if delivery_mode == "monthly_hourly_band_asymmetric"
            deltaLow = hourly_band_delta_low_this_year;
            deltaUp = hourly_band_delta_up_this_year;
        else
            deltaLow = hourly_band_delta_this_year;
            deltaUp = hourly_band_delta_this_year;
        end
        hourly_scale = max(max(fixed_target*shape_unit),1);

        % Hourly shaped-delivery band stacked on the monthly energy band:
        % Pdel(t) must remain within asymmetric Pshape(t) bounds.
        R=sparse(T,nvar); R(:,idx.pdel)=-speye(T)/hourly_scale;
        if cfg.delivery.diagnostic_slack, R(:,idx.slack_hour_low)=-speye(T)/hourly_scale; end
        if is_frontier
            R(:,idx.contract)=(1-deltaLow)*shape_unit/hourly_scale;
            append(R,zeros(T,1),"delivery_hour_low");
        else
            append(R,-(1-deltaLow)*fixed_target*shape_unit/hourly_scale,"delivery_hour_low");
        end

        R=sparse(T,nvar); R(:,idx.pdel)=speye(T)/hourly_scale;
        if cfg.delivery.diagnostic_slack, R(:,idx.slack_hour_high)=-speye(T)/hourly_scale; end
        if is_frontier
            R(:,idx.contract)=-(1+deltaUp)*shape_unit/hourly_scale;
            append(R,zeros(T,1),"delivery_hour_high");
        else
            append(R,(1+deltaUp)*fixed_target*shape_unit/hourly_scale,"delivery_hour_high");
        end
    end
elseif delivery_mode == "hourly_band"
    epsE = cfg.delivery.annual_energy_tolerance;
    deltaH = hourly_band_delta_this_year;
    hourly_scale = max(max(fixed_target*shape_unit),1);

    % Annual energy remains close to the contract target.
    [cols, vals] = row_terms(idx.pdel, -ones(numel(idx.pdel),1)/annual_scale);
    if cfg.delivery.diagnostic_slack, [cols, vals] = add_terms(cols, vals, idx.slack_annual_low, -1/annual_scale); end
    if is_frontier
        [cols, vals] = add_terms(cols, vals, idx.contract, (1-epsE)/annual_scale);
        append(sparse_row(cols, vals), 0,"delivery_annual_low");
    else
        append(sparse_row(cols, vals), -(1-epsE)*fixed_target/annual_scale,"delivery_annual_low");
    end

    [cols, vals] = row_terms(idx.pdel, ones(numel(idx.pdel),1)/annual_scale);
    if cfg.delivery.diagnostic_slack, [cols, vals] = add_terms(cols, vals, idx.slack_annual_high, -1/annual_scale); end
    if is_frontier
        [cols, vals] = add_terms(cols, vals, idx.contract, -(1+epsE)/annual_scale);
        append(sparse_row(cols, vals), 0,"delivery_annual_high");
    else
        append(sparse_row(cols, vals), (1+epsE)*fixed_target/annual_scale,"delivery_annual_high");
    end

    % Hourly shaped-delivery band: Pdel(t) within Pshape(t)*(1 +/- deltaH).
    R=sparse(T,nvar); R(:,idx.pdel)=-speye(T)/hourly_scale;
    if cfg.delivery.diagnostic_slack, R(:,idx.slack_hour_low)=-speye(T)/hourly_scale; end
    if is_frontier
        R(:,idx.contract)=(1-deltaH)*shape_unit/hourly_scale;
        append(R,zeros(T,1),"delivery_hour_low");
    else
        append(R,-(1-deltaH)*fixed_target*shape_unit/hourly_scale,"delivery_hour_low");
    end
    R=sparse(T,nvar); R(:,idx.pdel)=speye(T)/hourly_scale;
    if cfg.delivery.diagnostic_slack, R(:,idx.slack_hour_high)=-speye(T)/hourly_scale; end
    if is_frontier
        R(:,idx.contract)=-(1+deltaH)*shape_unit/hourly_scale;
        append(R,zeros(T,1),"delivery_hour_high");
    else
        append(R,(1+deltaH)*fixed_target*shape_unit/hourly_scale,"delivery_hour_high");
    end
end

gamma_curt = cfg.delivery.max_curtailment_frac;
% Substitute implicit site_curt into the annual curtailment cap:
% system_curt + sum(raw*x - pgrid - site_ch + site_dis)
% - gamma*(fixed_raw + raw*x) <= -fixed_project_curt + diagnostic_slack.
curt_cols = [idx.curt(:); idx.x(:); idx.pgrid(:); idx.site_ch(:); idx.site_dis(:)];
curt_vals = [ones(numel(idx.curt),1); (1-gamma_curt) * P.raw_MWh(:); ...
    -ones(numel(idx.pgrid),1); -ones(numel(idx.site_ch),1); ones(numel(idx.site_dis),1)];
if cfg.delivery.diagnostic_slack
    curt_cols = [curt_cols; idx.slack_curtail];
    curt_vals = [curt_vals; -1];
end
row = sparse(ones(numel(curt_cols),1), curt_cols, curt_vals/curtailment_scale, 1, nvar);
append(row,(gamma_curt*state.fixed_raw_MWh-state.fixed_project_curt_MWh)/curtailment_scale,"annual_curtailment_cap");

if cfg.p2h.enabled
    [cols, vals] = row_terms(idx.p2h, ones(numel(idx.p2h),1)/annual_scale);
    if is_frontier
        [cols, vals] = add_terms(cols, vals, idx.contract, -cfg.p2h.market_cap_frac_of_target/annual_scale);
        append(sparse_row(cols, vals), 0,"p2h_market_cap");
    else
        append(sparse_row(cols, vals), cfg.p2h.market_cap_frac_of_target*fixed_target/annual_scale,"p2h_market_cap");
    end
end
logstage("annual constraints");

fixed_cost = state.fixed_wind_annual_cost_USDyr + state.fixed_project_bess_annual_cost_USDyr + ...
    state.bess.annual_cost_USDyr + state.vrb.annual_cost_USDyr + state.h2.annual_cost_USDyr;
if is_frontier
    assert(isfinite(threshold),'Frontier threshold is required.');
    nzf = find(f_engineering ~= 0);
    cols = nzf(:);
    vals = f_engineering(nzf)/cost_scale;
    [cols, vals] = add_terms(cols, vals, idx.contract, -threshold/cost_scale);
    row = sparse_row(cols, vals);
    append(row,-fixed_cost/cost_scale,"frontier_lcoe_threshold");
    % Economic-boundary objective is strictly maximum contract energy.
    % Engineering cost appears only in the threshold constraint.
    fsolve = zeros(nvar,1); fsolve(idx.contract)=-1;
else
    fsolve=f_objective/cost_scale;
end

A = vertcat(A_blocks{:});
b = vertcat(b_blocks{:});
lp_size = struct('nvar',nvar, ...
    'Aeq_rows',size(Aeq,1),'Aeq_cols',size(Aeq,2),'Aeq_nnz',nnz(Aeq), ...
    'A_rows',size(A,1),'A_cols',size(A,2),'A_nnz',nnz(A), ...
    'delivery_scale_MWh',delivery_scale,'curtailment_scale_MWh',curtailment_scale, ...
    'cost_scale_USD',cost_scale);
lp_scaling = lp_matrix_diagnostics(Aeq,A,fsolve,cfg,Aeq_block_defs,A_blocks,A_block_labels,idx);
lp_size.matrix_min_abs = lp_scaling.matrix_min_abs;
lp_size.matrix_max_abs = lp_scaling.matrix_max_abs;
lp_size.matrix_coeff_range = lp_scaling.matrix_coeff_range;
lp_size.matrix_tiny_coeff_count = lp_scaling.matrix_tiny_coeff_count;
lp_size.objective_coeff_range = lp_scaling.objective_coeff_range;
if cfg.run.verbose
    fprintf('[LPSize] %s %d nvar=%d Aeq=%dx%d nnzAeq=%d A=%dx%d nnzA=%d\n', ...
        char(prov_name), year, lp_size.nvar, lp_size.Aeq_rows, lp_size.Aeq_cols, lp_size.Aeq_nnz, ...
        lp_size.A_rows, lp_size.A_cols, lp_size.A_nnz);
    if lp_scaling.enabled
        fprintf('[LPScale] %s %d matrix_min=%.3g matrix_max=%.3g range=%.3g tiny<%.1g=%d obj_range=%.3g\n', ...
            char(prov_name), year, lp_scaling.matrix_min_abs, lp_scaling.matrix_max_abs, ...
            lp_scaling.matrix_coeff_range, lp_scaling.matrix_tiny_coeff_tol, ...
            lp_scaling.matrix_tiny_coeff_count, lp_scaling.objective_coeff_range);
        if lp_scaling.warn_large_range
            fprintf('[LPScaleWarning] %s %d coefficient range %.3g exceeds %.3g\n', ...
                char(prov_name), year, lp_scaling.matrix_coeff_range, lp_scaling.matrix_warn_range);
        end
        print_top_tiny_groups("A", lp_scaling.A_blocks, 8);
        print_top_tiny_groups("Aeq", lp_scaling.Aeq_blocks, 5);
        print_top_tiny_groups("objective", lp_scaling.objective_blocks, 8);
    end
end
logstage("assembled");
cfgsolve=cfg;
if is_frontier
    cfgsolve.solver.method=2;
    cfgsolve.solver.crossover=1;
end
cfgsolve.solver.current_log_file = make_solver_log_file("stage1");
[z,solver] = solve_lp(fsolve,A,b,Aeq,beq,lb,ub,cfgsolve);
if is_frontier && isempty(z)
    cfgsolve.solver.method=1;
    cfgsolve.solver.crossover=0;
    cfgsolve.solver.current_log_file = make_solver_log_file("frontier_fallback");
    [z,solver] = solve_lp(fsolve,A,b,Aeq,beq,lb,ub,cfgsolve);
end
stage1_z = z;
stage1_solver = solver;
stage1_cost_USD = NaN;
stage2_cost_USD = NaN;
stage2_cost_change_frac = NaN;
stage2_status = "not_run";
stage2_used = false;
stage1_cap_objective_USD = NaN;
if ~isempty(stage1_z)
    stage1_cost_USD = fixed_cost + f_engineering(:)'*stage1_z(:);
    stage1_cap_objective_USD = fixed_cost + f_objective(:)'*stage1_z(:);
end
if ~isempty(stage1_z) && ~is_frontier && isfield(cfg.delivery,'smooth_second_stage') && cfg.delivery.smooth_second_stage
    [z2,solver2] = solve_smooth_stage(stage1_z, stage1_cap_objective_USD);
    stage2_status = solver2.status;
    if ~isempty(z2)
        z2_main = z2(1:nvar);
        stage2_cost_USD = fixed_cost + f_engineering(:)'*z2_main(:);
        stage2_cost_change_frac = (stage2_cost_USD-stage1_cost_USD)/max(stage1_cost_USD,eps);
        if stage2_cost_change_frac <= cfg.delivery.smooth_cost_tolerance + 1e-7
            z = z2_main;
            solver = solver2;
            stage2_used = true;
        end
    end
end
logstage("solved");
result = package_result(z,solver);

    function r=alloc(n)
        r=(cursor+1):(cursor+n); cursor=cursor+n;
    end
    function logstage(label)
        if cfg.run.verbose
            fprintf('Rev04 %s %d: %s %.2fs\n',char(prov_name),year,label,toc(clock0));
        end
    end
    function append(R,rhs,label)
        if nargin < 3 || strlength(string(label)) == 0
            label = "unlabeled";
        end
        A_blocks{end+1,1}=R;
        b_blocks{end+1,1}=rhs;
        A_block_labels(end+1,1)=string(label);
    end
    function record_aeq_block(label,start_row,end_row)
        if end_row < start_row
            return
        end
        Aeq_block_defs(end+1).label = string(label);
        Aeq_block_defs(end).start_row = start_row;
        Aeq_block_defs(end).end_row = end_row;
    end
    function [cols, vals] = row_terms(cols0, vals0)
        cols = cols0(:);
        vals = vals0(:);
    end
    function [cols, vals] = add_terms(cols, vals, cols1, vals1)
        cols = [cols(:); cols1(:)];
        vals = [vals(:); vals1(:)];
    end
    function row = sparse_row(cols, vals)
        cols = cols(:);
        vals = vals(:);
        keep = vals ~= 0;
        row = sparse(ones(nnz(keep),1), cols(keep), vals(keep), 1, nvar);
    end
    function log_file = make_solver_log_file(stage)
        log_file = "";
        if ~isfield(cfg,'solver') || ~isfield(cfg.solver,'log_to_file') || ~cfg.solver.log_to_file
            return
        end
        log_dir = fullfile(cfg.output_root, 'gurobi_logs');
        if isfield(cfg.solver,'log_dir') && strlength(string(cfg.solver.log_dir)) > 0
            log_dir = char(cfg.solver.log_dir);
        end
        if ~isfolder(log_dir)
            mkdir(log_dir);
        end
        clean_mode = regexprep(char(mode), '[^\w\-]+', '_');
        clean_stage = regexprep(char(stage), '[^\w\-]+', '_');
        log_file = string(fullfile(log_dir, sprintf('gurobi_%s_%d_%s_%s.log', ...
            char(prov_name), year, clean_mode, clean_stage)));
    end
    function m = month_index()
        if isfield(I,'month_id')
            m = double(I.month_id(:));
        else
            m = month((datetime(2025,1,1,0,0,0) + hours(0:(T-1)))');
        end
    end
    function v = get_project_bess_opt(name, default)
        v = default;
        if isfield(cfg,'project_bess') && isfield(cfg.project_bess,name)
            v = cfg.project_bess.(name);
        end
    end
    function [R,rhs] = site_soc_balance()
        nt = P.n*T;
        rr = (1:nt)';
        soc = reshape(idx.site_soc, T, P.n);
        closure_h = max(1, min(T, round(double(get_project_bess_opt('daily_closure_h', T)))));
        prev = zeros(T,1);
        for bs = 1:closure_h:T
            be = min(T, bs+closure_h-1);
            prev(bs) = be;
            if be > bs
                prev((bs+1):be) = (bs:(be-1))';
            end
        end
        prev_soc = soc(prev,:);
        R = sparse([rr; rr; rr; rr], ...
            [idx.site_soc(:); prev_soc(:); idx.site_ch(:); idx.site_dis(:)], ...
            [ones(nt,1); -ones(nt,1); -cost.bess.eta_ch*ones(nt,1); (1/cost.bess.eta_dis)*ones(nt,1)], nt, nvar);
        rhs = zeros(nt,1);
    end
    function [R,rhs] = site_duration_equalities()
        rr = (1:P.n)';
        R = sparse([rr; rr], [idx.site_bess_E(:); idx.site_bess_P(:)], ...
            [ones(P.n,1); -site_bess_duration_h*ones(P.n,1)], P.n, nvar);
        rhs = zeros(P.n,1);
    end
    function site_bounds()
        nt = P.n*T;
        rr = (1:nt)';
        capP_cols = repelem(idx.site_bess_P(:), T); capP_cols = capP_cols(:);
        capE_cols = repelem(idx.site_bess_E(:), T); capE_cols = capE_cols(:);
        xcols = repelem(idx.x(:), T); xcols = xcols(:);
        cap_by_hour = repelem(P.cap_MW(:), T); cap_by_hour = cap_by_hour(:);
        raw_by_hour = double(P.raw_profile_MW(:));

        R = sparse([rr; rr], [idx.site_ch(:); capP_cols], [ones(nt,1); -ones(nt,1)], nt, nvar);
        append(R, zeros(nt,1),"site_charge_power_cap");
        R = sparse([rr; rr], [idx.site_dis(:); capP_cols], [ones(nt,1); -ones(nt,1)], nt, nvar);
        append(R, zeros(nt,1),"site_discharge_power_cap");
        R = sparse([rr; rr], [idx.site_soc(:); capE_cols], [ones(nt,1); -ones(nt,1)], nt, nvar);
        append(R, zeros(nt,1),"site_soc_energy_cap");

        % Implicit site_curt lower bound: pgrid + charge - discharge <= raw*x.
        % This preserves site_curt >= 0 from the explicit-curtailment model.
        raw_scale = ones(nt,1);
        if scale_site_constraints
            raw_scale = 1 ./ max(abs(cap_by_hour), 1);
        end
        R = sparse([rr; rr; rr; rr], [idx.pgrid(:); idx.site_ch(:); idx.site_dis(:); xcols], ...
            [raw_scale; raw_scale; -raw_scale; -raw_by_hour.*raw_scale], nt, nvar);
        append(R, zeros(nt,1),"site_implicit_curtailment_min");

        % Implicit site_curt upper bound: site_dis <= pgrid + site_ch.
        % This preserves site_curt <= raw*x from the explicit-curtailment model.
        R = sparse([rr; rr; rr], [idx.site_dis(:); idx.pgrid(:); idx.site_ch(:)], ...
            [raw_scale; -raw_scale; -raw_scale], nt, nvar);
        append(R, zeros(nt,1),"site_discharge_requires_grid_or_charge");

        rrn = (1:P.n)';
        power_scale = ones(P.n,1);
        energy_scale = ones(P.n,1);
        if scale_site_constraints
            power_scale = 1 ./ max(abs(P.cap_MW(:)), 1);
            energy_scale = 1 ./ max(abs(site_bess_energy_max_ratio * P.cap_MW(:)), 1);
        end
        R = sparse([rrn; rrn], [idx.site_bess_P(:); idx.x(:)], ...
            [power_scale; -site_bess_power_max_ratio*P.cap_MW(:).*power_scale], P.n, nvar);
        append(R, zeros(P.n,1),"site_bess_power_ratio");
        R = sparse([rrn; rrn], [idx.site_bess_E(:); idx.x(:)], ...
            [energy_scale; -site_bess_energy_max_ratio*P.cap_MW(:).*energy_scale], P.n, nvar);
        append(R, zeros(P.n,1),"site_bess_energy_ratio");

        if logical(get_project_bess_opt('enforce_max_cycles_per_day', false))
            [Rcyc,bcyc] = site_cycle_bounds();
            append(Rcyc, bcyc,"site_max_cycles_per_day");
        end

        pg = reshape(idx.pgrid, T, P.n);
        if T > 1
            nr = (T-1)*P.n;
            rrr = (1:nr)';
            pg_now = pg(2:end,:);
            pg_prev = pg(1:end-1,:);
            ramp_x = repelem(P.ramp_limit_pu_per_h(:).*P.cap_MW(:), T-1); ramp_x = ramp_x(:);
            ramp_xcols = repelem(idx.x(:), T-1); ramp_xcols = ramp_xcols(:);
            ramp_scale = ones(nr,1);
            if scale_site_constraints
                ramp_scale = 1 ./ max(abs(ramp_x), 1);
            end
            R = sparse([rrr; rrr; rrr], [pg_now(:); pg_prev(:); ramp_xcols], ...
                [ramp_scale; -ramp_scale; -ramp_x.*ramp_scale], nr, nvar);
            append(R, zeros(nr,1),"site_grid_ramp_up");
            R = sparse([rrr; rrr; rrr], [pg_prev(:); pg_now(:); ramp_xcols], ...
                [ramp_scale; -ramp_scale; -ramp_x.*ramp_scale], nr, nvar);
            append(R, zeros(nr,1),"site_grid_ramp_down");
        end

        cols = [idx.pgrid(:); xcols];
        cap_scale = ones(nt,1);
        if scale_site_constraints
            cap_scale = 1 ./ max(abs(cap_by_hour), 1);
        end
        vals = [cap_scale; -cap_by_hour.*cap_scale];
        rows = [rr; rr];
        if allow_grid_output_above_wind_capacity
            cols = [cols; capP_cols];
            vals = [vals; -cap_scale];
            rows = [rows; rr];
        end
        R = sparse(rows, cols, vals, nt, nvar);
        append(R, zeros(nt,1),"site_grid_capacity");
    end
    function [R,rhs] = site_cycle_bounds()
        closure_h = max(1, min(T, round(double(get_project_bess_opt('daily_closure_h', 24)))));
        max_cycles = double(get_project_bess_opt('max_cycles_per_day', inf));
        if ~isfinite(max_cycles)
            R = sparse(0,nvar);
            rhs = zeros(0,1);
            return
        end
        nblock = ceil(T/closure_h);
        nr = P.n*nblock;
        rows = zeros(2*P.n*T + nr,1);
        cols = zeros(2*P.n*T + nr,1);
        vals = zeros(2*P.n*T + nr,1);
        pos = 0;
        for jj = 1:P.n
            for bb = 1:nblock
                row_id = (jj-1)*nblock + bb;
                t1 = (bb-1)*closure_h + 1;
                t2 = min(T, bb*closure_h);
                h = t1:t2;
                nh = numel(h);
                ch_cols = idx.site_ch((jj-1)*T + h);
                dis_cols = idx.site_dis((jj-1)*T + h);
                rows(pos+(1:nh)) = row_id;
                cols(pos+(1:nh)) = ch_cols(:);
                vals(pos+(1:nh)) = 0.5;
                pos = pos + nh;
                rows(pos+(1:nh)) = row_id;
                cols(pos+(1:nh)) = dis_cols(:);
                vals(pos+(1:nh)) = 0.5;
                pos = pos + nh;
                rows(pos+1) = row_id;
                cols(pos+1) = idx.site_bess_E(jj);
                vals(pos+1) = -max_cycles;
                pos = pos + 1;
            end
        end
        rows = rows(1:pos);
        cols = cols(1:pos);
        vals = vals(1:pos);
        R = sparse(rows, cols, vals, nr, nvar);
        rhs = zeros(nr,1);
    end
    function prev_soc = site_soc_prev_matrix(soc)
        if isempty(soc)
            prev_soc = soc;
            return
        end
        closure_h = max(1, min(T, round(double(get_project_bess_opt('daily_closure_h', T)))));
        prev = zeros(T,1);
        for bs = 1:closure_h:T
            be = min(T, bs+closure_h-1);
            prev(bs) = be;
            if be > bs
                prev((bs+1):be) = (bs:(be-1))';
            end
        end
        prev_soc = soc(prev,:);
    end
    function [z2,sol2] = solve_smooth_stage(z1, cstar)
        z2 = [];
        sol2 = struct('name',"smooth_stage",'status',"not_run");
        if isempty(z1) || ~isfinite(cstar)
            sol2.status = "skipped_no_stage1";
            return
        end
        pshape = fixed_target * shape_unit;
        n_level = T;
        n_delta = T-1;
        n_curt_delta = T-1;
        off = nvar;
        id_level = (off+1):(off+n_level); off = off+n_level;
        id_delta = (off+1):(off+n_delta); off = off+n_delta;
        id_curt_delta = (off+1):(off+n_curt_delta); off = off+n_curt_delta;
        n2 = off;

        A2 = [A sparse(size(A,1), n2-nvar)];
        Aeq2 = [Aeq sparse(size(Aeq,1), n2-nvar)];
        b2 = b;
        beq2 = beq;
        lb2 = [lb; zeros(n2-nvar,1)];
        ub2 = [ub; inf(n2-nvar,1)];
        f2 = zeros(n2,1);
        f2(id_level) = cfg.delivery.smooth_weight_level;
        f2(id_delta) = cfg.delivery.smooth_weight_delta;
        f2(id_curt_delta) = cfg.delivery.smooth_weight_curtailment_delta;

        % First-stage objective cap. In formal runs this is the LP objective;
        % in diagnostic-slack/tie-break runs it preserves that selection quality.
        row = sparse(1,n2);
        row(1:nvar) = f_objective(:)'/cost_scale;
        rhs = ((1+cfg.delivery.smooth_cost_tolerance)*cstar - fixed_cost)/cost_scale;
        A2 = [A2; row]; b2 = [b2; rhs]; %#ok<AGROW>

        % Absolute hourly level mismatch.
        R = sparse(T,n2);
        R(:,idx.pdel) = speye(T);
        R(:,id_level) = -speye(T);
        A2 = [A2; R]; b2 = [b2; pshape]; %#ok<AGROW>
        R = sparse(T,n2);
        R(:,idx.pdel) = -speye(T);
        R(:,id_level) = -speye(T);
        A2 = [A2; R]; b2 = [b2; -pshape]; %#ok<AGROW>

        % Absolute difference between delivery ramp and shape ramp.
        dshape = diff(pshape);
        R = sparse(n_delta,n2);
        R(:,idx.pdel(2:end)) = speye(n_delta);
        R(:,idx.pdel(1:end-1)) = R(:,idx.pdel(1:end-1)) - speye(n_delta);
        R(:,id_delta) = -speye(n_delta);
        A2 = [A2; R]; b2 = [b2; dshape]; %#ok<AGROW>
        R = sparse(n_delta,n2);
        R(:,idx.pdel(2:end)) = -speye(n_delta);
        R(:,idx.pdel(1:end-1)) = R(:,idx.pdel(1:end-1)) + speye(n_delta);
        R(:,id_delta) = -speye(n_delta);
        A2 = [A2; R]; b2 = [b2; -dshape]; %#ok<AGROW>

        % Absolute system-curtailment variation.
        R = sparse(n_curt_delta,n2);
        R(:,idx.curt(2:end)) = speye(n_curt_delta);
        R(:,idx.curt(1:end-1)) = R(:,idx.curt(1:end-1)) - speye(n_curt_delta);
        R(:,id_curt_delta) = -speye(n_curt_delta);
        A2 = [A2; R]; b2 = [b2; zeros(n_curt_delta,1)]; %#ok<AGROW>
        R = sparse(n_curt_delta,n2);
        R(:,idx.curt(2:end)) = -speye(n_curt_delta);
        R(:,idx.curt(1:end-1)) = R(:,idx.curt(1:end-1)) + speye(n_curt_delta);
        R(:,id_curt_delta) = -speye(n_curt_delta);
        A2 = [A2; R]; b2 = [b2; zeros(n_curt_delta,1)]; %#ok<AGROW>

        cfg2 = cfgsolve;
        cfg2.solver.method = 2;
        cfg2.solver.crossover = 0;
        cfg2.solver.current_log_file = make_solver_log_file("smooth_second_stage");
        [z2,sol2] = solve_lp(f2,A2,b2,Aeq2,beq2,lb2,ub2,cfg2);
        sol2.stage = "smooth_second_stage";
    end
    function [R,rhs]=block_soc(ch,dis,soc,eta_ch,eta_dis,closure_h)
        R=sparse(T,nvar); rhs=zeros(T,1);
        R(:,soc)=speye(T); R(:,ch)=-eta_ch*speye(T); R(:,dis)=(1/eta_dis)*speye(T);
        prev=zeros(T,1);
        for bs=1:closure_h:T
            be=min(T,bs+closure_h-1);
            prev(bs)=be;
            if be>bs, prev(bs+1:be)=(bs:be-1)'; end
        end
        R(:,soc)=R(:,soc)-sparse(1:T,prev,ones(T,1),T,T);
    end
    function storage_bounds(label,ch,dis,soc,padd,eadd,p0,e0,dmin,dmax)
        label = string(label);
        R=sparse(T,nvar); R(:,ch)=speye(T); R(:,padd)=-ones(T,1); append(R,p0*ones(T,1),label+"_charge_power_cap");
        R=sparse(T,nvar); R(:,dis)=speye(T); R(:,padd)=-ones(T,1); append(R,p0*ones(T,1),label+"_discharge_power_cap");
        R=sparse(T,nvar); R(:,soc)=speye(T); R(:,eadd)=-ones(T,1); append(R,e0*ones(T,1),label+"_soc_energy_cap");
        append(sparse_row([padd eadd], [dmin -1]), e0-dmin*p0,label+"_duration_min");
        append(sparse_row([eadd padd], [1 -dmax]), dmax*p0-e0,label+"_duration_max");
    end
    function simple_cap(label,flow,capadd,cap0)
        label = string(label);
        R=sparse(T,nvar); R(:,flow)=speye(T); R(:,capadd)=-ones(T,1); append(R,cap0*ones(T,1),label+"_capacity");
    end
    function out=package_result(zv,sol)
        out=struct(); out.solver=sol; out.mode=mode; out.province=string(prov_name); out.year=year;
        out.lp_size = lp_size;
        out.lp_scaling = lp_scaling;
        out.solver_feasibility_tol = solver_field(cfg,'feasibility_tol',1e-6);
        out.solver_optimality_tol = solver_field(cfg,'optimality_tol',1e-6);
        out.solver_acceptance_tol_MW = solver_field(cfg,'acceptance_tol_MW',1e-2);
        out.solver_acceptance_tol_frac = solver_field(cfg,'acceptance_tol_frac',1e-5);
        out.solver_status = string(sol.status);
        out.solver_runtime_s = NaN;
        out.solver_params_used = struct();
        if isfield(sol,'runtime_s'), out.solver_runtime_s = sol.runtime_s; end
        if isfield(sol,'params'), out.solver_params_used = sol.params; end
        if isempty(zv), out.feasible=false; return; end
        out.feasible=true; out.x=zv(idx.x); out.packages=P; out.h2_available=h2_available;
        out.delivery_mode=delivery_mode;
        out.Pdel_MW=zv(idx.pdel); out.Pcredit_MW=zv(idx.credit); out.system_curt_MW=zv(idx.curt);
        out.bess=struct('charge_MW',zv(idx.bch),'discharge_MW',zv(idx.bdis),'soc_MWh',zv(idx.bsoc), ...
            'P_add_MW',zv(idx.bP),'E_add_MWh',zv(idx.bE),'P_total_MW',state.bess.P_MW+zv(idx.bP), ...
            'E_total_MWh',state.bess.E_MWh+zv(idx.bE));
        out.vrb=struct('charge_MW',zv(idx.vch),'discharge_MW',zv(idx.vdis),'soc_MWh',zv(idx.vsoc), ...
            'P_add_MW',zv(idx.vP),'E_add_MWh',zv(idx.vE),'P_total_MW',state.vrb.P_MW+zv(idx.vP), ...
            'E_total_MWh',state.vrb.E_MWh+zv(idx.vE));
        out.h2=struct('el_MW',zeros(T,1),'gen_MW',zeros(T,1),'soc_MWh',zeros(T,1), ...
            'el_P_add_MW',0,'gen_P_add_MW',0,'store_add_MWh',0, ...
            'el_P_total_MW',state.h2.el_P_MW,'gen_P_total_MW',state.h2.gen_P_MW,'store_total_MWh',state.h2.store_MWh);
        if h2_available
            out.h2=struct('el_MW',zv(idx.hel),'gen_MW',zv(idx.hgen),'soc_MWh',zv(idx.hsoc), ...
                'el_P_add_MW',zv(idx.helP),'gen_P_add_MW',zv(idx.hgenP),'store_add_MWh',zv(idx.hE), ...
                'el_P_total_MW',state.h2.el_P_MW+zv(idx.helP), ...
                'gen_P_total_MW',state.h2.gen_P_MW+zv(idx.hgenP), ...
                'store_total_MWh',state.h2.store_MWh+zv(idx.hE));
        end
        out.p2h=struct('input_MW',zeros(T,1),'P_add_MW',0,'revenue_USDyr',0);
        if cfg.p2h.enabled
            out.p2h=struct('input_MW',zv(idx.p2h),'P_add_MW',zv(idx.p2hP), ...
                'revenue_USDyr',sum(zv(idx.p2h))*p2h_revenue_USD_per_MWh);
        end
        if is_frontier, out.Econtract_MWh=zv(idx.contract); else, out.Econtract_MWh=fixed_target; end
        out.Pshape_MW=out.Econtract_MWh * shape_unit;
        pgrid_mat = reshape(zv(idx.pgrid), T, P.n);
        site_ch_mat = reshape(zv(idx.site_ch), T, P.n);
        site_dis_mat = reshape(zv(idx.site_dis), T, P.n);
        site_soc_mat = reshape(zv(idx.site_soc), T, P.n);
        raw_package_mat = double(P.raw_profile_MW);
        implicit_site_curt_mat = raw_package_mat .* out.x(:)' - pgrid_mat - site_ch_mat + site_dis_mat;
        site_curt_mat = max(implicit_site_curt_mat, 0);
        out.pgrid_MW = pgrid_mat;
        out.site_ch_MW = site_ch_mat;
        out.site_dis_MW = site_dis_mat;
        out.site_soc_MWh = site_soc_mat;
        out.site_curt_MW = site_curt_mat;
        out.site_curt_implicit_negative_violation_max_MW = max([0; -implicit_site_curt_mat(:)]);
        out.site_bess_P_add_MW = zv(idx.site_bess_P);
        out.site_bess_E_add_MWh = zv(idx.site_bess_E);
        out.grid_dispatch_profile_MW = sum(pgrid_mat, 2);
        out.grid_dispatch_MWh = sum(out.grid_dispatch_profile_MW);
        out.site_curt_MWh_by_pkg = sum(site_curt_mat, 1)';
        out.site_curt_MWh = sum(out.site_curt_MWh_by_pkg);
        out.site_bess_capacity_annual_cost_USDyr_by_pkg = ...
            out.site_bess_P_add_MW * cost.bess.power_annual_USD_per_MWyr + ...
            out.site_bess_E_add_MWh * cost.bess.energy_annual_USD_per_MWhyr;
        out.site_bess_vom_USDyr_by_pkg = sum(site_dis_mat, 1)' * site_bess_vom_USD_per_MWh;
        out.site_bess_flow_penalty_USDyr_by_pkg = ...
            sum(site_ch_mat + site_dis_mat, 1)' * site_flow_penalty_USD_per_MWh;
        out.site_bess_annual_cost_USDyr_by_pkg = ...
            out.site_bess_capacity_annual_cost_USDyr_by_pkg + out.site_bess_vom_USDyr_by_pkg + ...
            out.site_bess_flow_penalty_USDyr_by_pkg;
        out.site_bess_capacity_annual_cost_USDyr = sum(out.site_bess_capacity_annual_cost_USDyr_by_pkg);
        out.site_bess_vom_USDyr = sum(out.site_bess_vom_USDyr_by_pkg);
        out.site_bess_flow_penalty_USDyr = sum(out.site_bess_flow_penalty_USDyr_by_pkg);
        out.site_bess_annual_cost_USDyr = sum(out.site_bess_annual_cost_USDyr_by_pkg);
        out.stage1=struct('Pdel_MW',zeros(T,1),'SystemCurtailment_MW',zeros(T,1), ...
            'Cost_USD',stage1_cost_USD,'SolverStatus',"not_run");
        if ~isempty(stage1_z)
            out.stage1.Pdel_MW=stage1_z(idx.pdel);
            out.stage1.SystemCurtailment_MW=stage1_z(idx.curt);
            out.stage1.SolverStatus=stage1_solver.status;
        end
        out.wind_cap_add_MW=P.cap_MW'*out.x;
        out.wind_cap_total_MW=state.fixed_wind_cap_MW+out.wind_cap_add_MW;
        out.raw_wind_profile_MW=state.fixed_raw_profile_MW+double(P.raw_profile_MW)*out.x;
        out.project_output_profile_MW=fixed_profile+out.grid_dispatch_profile_MW;
        out.project_bess_P_add_MW=sum(out.site_bess_P_add_MW);
        out.project_bess_E_add_MWh=sum(out.site_bess_E_add_MWh);
        out.raw_wind_MWh=state.fixed_raw_MWh+P.raw_MWh'*out.x;
        out.project_curt_MWh=state.fixed_project_curt_MWh+out.site_curt_MWh;
        out.system_curt_MWh=sum(out.system_curt_MW);
        out.total_curt_MWh=out.project_curt_MWh+out.system_curt_MWh;
        out.delivery_MWh=sum(out.Pdel_MW); out.credit_MWh=sum(out.Pcredit_MW);
        out.shape_coverage=out.credit_MWh/max(out.Econtract_MWh,eps);
        out.curtailment_rate=out.total_curt_MWh/max(out.raw_wind_MWh,eps);
        C=struct();
        C.wind=state.fixed_wind_annual_cost_USDyr+P.wind_annual_cost_USDyr'*out.x;
        C.project_bess=state.fixed_project_bess_annual_cost_USDyr+out.site_bess_capacity_annual_cost_USDyr;
        C.system_bess=state.bess.annual_cost_USDyr+zv(idx.bP)*cost.bess.power_annual_USD_per_MWyr+zv(idx.bE)*cost.bess.energy_annual_USD_per_MWhyr;
        C.vrb=state.vrb.annual_cost_USDyr+zv(idx.vP)*cost.vrb.power_annual_USD_per_MWyr+zv(idx.vE)*cost.vrb.energy_annual_USD_per_MWhyr;
        C.h2=state.h2.annual_cost_USDyr;
        if h2_available
            C.h2=C.h2+zv(idx.helP)*cost.h2.electrolyzer_annual_USD_per_MWyr+zv(idx.hgenP)*cost.h2.generator_annual_USD_per_MWyr+zv(idx.hE)*cost.h2.storage_annual_USD_per_MWhyr;
        end
        if cfg.p2h.enabled, C.h2=C.h2+zv(idx.p2hP)*cost.h2.electrolyzer_annual_USD_per_MWyr; end
        C.operation=sum(zv(idx.site_ch)+zv(idx.site_dis))*site_flow_penalty_USD_per_MWh + ...
            sum(zv(idx.site_dis))*site_bess_vom_USD_per_MWh+ ...
            sum(zv(idx.bdis))*cost.bess.VOM_USD_per_MWh+sum(zv(idx.vdis))*cost.vrb.VOM_USD_per_MWh;
        if h2_available, C.operation=C.operation+sum(zv(idx.hgen))*cost.h2.VOM_USD_per_MWh_gen; end
        C.gross_total=C.wind+C.project_bess+C.system_bess+C.vrb+C.h2+C.operation;
        C.p2h_revenue=out.p2h.revenue_USDyr; C.net_total=C.gross_total-C.p2h_revenue;
        C.tiebreak_system_curtailment=0;
        C.tiebreak_pdel_level=0;
        C.tiebreak_pdel_delta=0;
        C.tiebreak_system_curtailment_delta=0;
        if dispatch_tiebreak_enable && dispatch_tiebreak_cost_USD_per_MWh > 0
            C.tiebreak_system_curtailment=out.system_curt_MWh*dispatch_tiebreak_cost_USD_per_MWh;
        end
        if ~isempty(idx.tb_level)
            C.tiebreak_pdel_level=sum(zv(idx.tb_level))*dispatch_tiebreak_pdel_level_cost_USD_per_MWh;
        end
        if ~isempty(idx.tb_delta)
            C.tiebreak_pdel_delta=sum(zv(idx.tb_delta))*dispatch_tiebreak_pdel_delta_cost_USD_per_MW;
        end
        if ~isempty(idx.tb_curt_delta)
            C.tiebreak_system_curtailment_delta=sum(zv(idx.tb_curt_delta))*dispatch_tiebreak_curt_delta_cost_USD_per_MW;
        end
        C.tiebreak=C.tiebreak_system_curtailment+C.tiebreak_pdel_level+ ...
            C.tiebreak_pdel_delta+C.tiebreak_system_curtailment_delta;
        C.identity_residual=C.gross_total-(C.wind+C.project_bess+C.system_bess+C.vrb+C.h2+C.operation);
        out.cost=C; out.engineering_LCOE_USD_per_MWh=C.net_total/max(out.Econtract_MWh,eps);
        tiebreak_share = C.tiebreak/max(abs(C.gross_total),eps);
        tiebreak_share_warning = dispatch_tiebreak_enable && tiebreak_share > dispatch_tiebreak_max_share;
        out.dispatch_tiebreak=struct('enabled',dispatch_tiebreak_enable, ...
            'system_curtailment_cost_USD_per_MWh',dispatch_tiebreak_cost_USD_per_MWh, ...
            'pdel_level_cost_USD_per_MWh',dispatch_tiebreak_pdel_level_cost_USD_per_MWh, ...
            'pdel_delta_cost_USD_per_MW',dispatch_tiebreak_pdel_delta_cost_USD_per_MW, ...
            'system_curtailment_delta_cost_USD_per_MW',dispatch_tiebreak_curt_delta_cost_USD_per_MW, ...
            'C_tiebreak_USD',C.tiebreak, ...
            'C_tiebreak_system_curtailment_USD',C.tiebreak_system_curtailment, ...
            'C_tiebreak_pdel_level_USD',C.tiebreak_pdel_level, ...
            'C_tiebreak_pdel_delta_USD',C.tiebreak_pdel_delta, ...
            'C_tiebreak_system_curtailment_delta_USD',C.tiebreak_system_curtailment_delta, ...
            'share_of_engineering_cost',tiebreak_share, ...
            'max_share_of_engineering_cost',dispatch_tiebreak_max_share, ...
            'share_warning',tiebreak_share_warning, ...
            'engineering_lcoe_no_tiebreak_USD_per_MWh',NaN, ...
            'engineering_lcoe_delta_vs_no_tiebreak_frac',NaN, ...
            'engineering_lcoe_delta_warning_frac',dispatch_tiebreak_lcoe_delta_warn_frac, ...
            'engineering_lcoe_delta_warning',false);
        if tiebreak_share_warning && cfg.run.verbose
            fprintf('[DispatchTiebreakWarning] %s %d C_tiebreak/C_engineering = %.4g > %.4g\n', ...
                char(prov_name),year,tiebreak_share,dispatch_tiebreak_max_share);
        end
        out.cost_params=struct('VRB_E_CAPEX_USD_per_MWh',cost.vrb.energy_capex_USD_per_MWh, ...
            'BESS_E_CAPEX_USD_per_MWh',cost.bess.energy_capex_USD_per_MWh, ...
            'H2_storage_CAPEX_USD_per_MWh',cost.h2.storage_capex_USD_per_MWh_H2, ...
            'ProjectRampMode',string(cfg.project_bess.ramp_mode), ...
            'ProjectRampQuantile',cfg.project_bess.ramp_quantile, ...
            'ProjectBESSDuration_h',cfg.project_bess.duration_h, ...
            'ProjectBESSSiteVOM_USD_per_MWh',site_bess_vom_USD_per_MWh, ...
            'ProjectBESSSiteFlowPenalty_USD_per_MWh',site_flow_penalty_USD_per_MWh, ...
            'ProjectBESSSitePowerMaxRatio',site_bess_power_max_ratio, ...
            'ProjectBESSSiteEnergyMaxRatio',site_bess_energy_max_ratio, ...
            'HourlyBandDelta',hourly_band_delta_this_year, ...
            'HourlyBandDeltaUp',hourly_band_delta_up_this_year, ...
            'HourlyBandDeltaLow',hourly_band_delta_low_this_year, ...
            'MonthlyBandDelta',cfg.delivery.monthly_band_delta, ...
            'H2P2PStartYear',h2_start_year);
        out.diagnostic_slack_MWh=struct('delivery',0,'credit',0,'excess',0,'curtailment',0, ...
            'annual_low',0,'annual_high',0,'month_low',zeros(12,1),'month_high',zeros(12,1), ...
            'hour_low',zeros(T,1),'hour_high',zeros(T,1));
        if cfg.delivery.diagnostic_slack
            out.diagnostic_slack_MWh.delivery=zv(idx.slack_delivery);
            out.diagnostic_slack_MWh.credit=zv(idx.slack_credit);
            out.diagnostic_slack_MWh.excess=zv(idx.slack_excess);
            out.diagnostic_slack_MWh.curtailment=zv(idx.slack_curtail);
            if delivery_mode == "monthly_band" || delivery_mode == "monthly_hourly_band" || delivery_mode == "monthly_hourly_band_asymmetric"
                out.diagnostic_slack_MWh.annual_low=zv(idx.slack_annual_low);
                out.diagnostic_slack_MWh.annual_high=zv(idx.slack_annual_high);
                out.diagnostic_slack_MWh.month_low=zv(idx.slack_month_low);
                out.diagnostic_slack_MWh.month_high=zv(idx.slack_month_high);
            end
            if delivery_mode == "hourly_band" || delivery_mode == "monthly_hourly_band" || delivery_mode == "monthly_hourly_band_asymmetric"
                out.diagnostic_slack_MWh.hour_low=zv(idx.slack_hour_low);
                out.diagnostic_slack_MWh.hour_high=zv(idx.slack_hour_high);
            end
        end
        out.monthly_delivery=monthly_delivery_table(out);
        out.hourly_delivery=hourly_delivery_table(out);
        sm=smooth_metrics(out.Pdel_MW,out.system_curt_MW,out.Pshape_MW);
        sm.smooth_second_stage_enabled=isfield(cfg.delivery,'smooth_second_stage') && cfg.delivery.smooth_second_stage;
        sm.stage1_cost_USD=stage1_cost_USD;
        sm.stage2_cost_USD=stage2_cost_USD;
        sm.stage2_cost_change_frac=stage2_cost_change_frac;
        sm.stage2_status=stage2_status;
        sm.stage2_used=stage2_used;
        out.smooth=sm;
        out.site_energy_balance_max_abs = 0;
        out.site_soc_residual_max_abs = 0;
        out.grid_ramp_max_MW_per_h = 0;
        out.grid_ramp_allowed_MW_per_h = zeros(0,1);
        out.grid_ramp_violation_max_MW = 0;
        out.site_grid_capacity_violation_max_MW = 0;
        out.site_curtailment_bound_violation_max_MW = 0;
        if P.n > 0
            raw_mat = double(P.raw_profile_MW);
            implicit_site_curt_mat = raw_mat .* out.x(:)' - out.pgrid_MW - ...
                out.site_ch_MW + out.site_dis_MW;
            out.site_curt_implicit_negative_violation_max_MW = max([0; -implicit_site_curt_mat(:)]);
            out.site_energy_balance_max_abs = max(abs(out.pgrid_MW + out.site_ch_MW + ...
                out.site_curt_MW - out.site_dis_MW - raw_mat .* out.x(:)'), [], 'all');
            soc_prev = site_soc_prev_matrix(out.site_soc_MWh);
            out.site_soc_residual_max_abs = max(abs(out.site_soc_MWh - soc_prev - ...
                cost.bess.eta_ch*out.site_ch_MW + out.site_dis_MW/cost.bess.eta_dis), [], 'all');
            ramp_abs = abs(diff(out.pgrid_MW,1,1));
            allowed = (P.ramp_limit_pu_per_h(:) .* P.cap_MW(:) .* out.x(:))';
            out.grid_ramp_allowed_MW_per_h = allowed(:);
            if ~isempty(ramp_abs)
                out.grid_ramp_max_MW_per_h = max(ramp_abs, [], 'all');
                allowed_mat = repmat(allowed, T-1, 1);
                out.grid_ramp_violation_max_MW = max([0; ramp_abs(:) - allowed_mat(:)]);
            end
            cap_allowed = (P.cap_MW(:) .* out.x(:))';
            if allow_grid_output_above_wind_capacity
                cap_allowed = cap_allowed + out.site_bess_P_add_MW(:)';
            end
            cap_allowed_mat = repmat(cap_allowed, T, 1);
            out.site_grid_capacity_violation_max_MW = max([0; out.pgrid_MW(:) - cap_allowed_mat(:)]);
            x_by_hour = repelem(out.x(:), T);
            x_by_hour = x_by_hour(:);
            out.site_curtailment_bound_violation_max_MW = max([0; implicit_site_curt_mat(:) - raw_mat(:) .* x_by_hour]);
        end
        out.max_eq_residual=max(abs(Aeq*zv-beq));
        out.max_ineq_residual=max([0;A*zv-b]);
    end
    function Tmon = monthly_delivery_table(out)
        mid = month_index();
        deltaM = cfg.delivery.monthly_band_delta;
        ml = zeros(12,1); mh = zeros(12,1);
        if isfield(out,'diagnostic_slack_MWh')
            ml = out.diagnostic_slack_MWh.month_low(:);
            mh = out.diagnostic_slack_MWh.month_high(:);
        end
        rows = struct([]);
        for mm = 1:12
            ixm = find(mid == mm);
            eshape = sum(out.Pshape_MW(ixm));
            edel = sum(out.Pdel_MW(ixm));
            lower = (1-deltaM)*eshape;
            upper = (1+deltaM)*eshape;
            tol = max(1e-5, 1e-6*max(1,eshape));
            rows(mm).province = out.province;
            rows(mm).scenario = "";
            rows(mm).year = out.year;
            rows(mm).month = mm;
            rows(mm).Eshape_month_MWh = eshape;
            rows(mm).Edel_month_MWh = edel;
            rows(mm).monthly_band_delta = deltaM;
            rows(mm).monthly_lower_MWh = lower;
            rows(mm).monthly_upper_MWh = upper;
            rows(mm).monthly_band_ratio = edel / max(eshape,eps);
            rows(mm).slack_low_MWh = ml(mm);
            rows(mm).slack_high_MWh = mh(mm);
            rows(mm).is_lower_binding = abs(edel + ml(mm) - lower) <= tol;
            rows(mm).is_upper_binding = abs(edel - mh(mm) - upper) <= tol;
        end
        Tmon = struct2table(rows);
    end
    function Th = hourly_delivery_table(out)
        mid = month_index();
        if delivery_mode == "monthly_hourly_band_asymmetric"
            deltaLow = hourly_band_delta_low_this_year;
            deltaUp = hourly_band_delta_up_this_year;
        else
            deltaLow = hourly_band_delta_this_year;
            deltaUp = hourly_band_delta_this_year;
        end
        pshape = out.Pshape_MW(:);
        pdel = out.Pdel_MW(:);
        low = (1-deltaLow) * pshape;
        high = (1+deltaUp) * pshape;
        slackLow = zeros(T,1);
        slackHigh = zeros(T,1);
        if isfield(out,'diagnostic_slack_MWh')
            slackLow = out.diagnostic_slack_MWh.hour_low(:);
            slackHigh = out.diagnostic_slack_MWh.hour_high(:);
        end
        violLow = max(0, low - pdel - slackLow);
        violHigh = max(0, pdel - high - slackHigh);
        Th = table((1:T)', mid(:), pshape, pdel, ...
            repmat(deltaLow,T,1), repmat(deltaUp,T,1), low, high, ...
            slackLow, slackHigh, violLow, violHigh, ...
            'VariableNames',{'hour','month','Pshape_MW','Pdel_MW', ...
            'hourly_delta_low','hourly_delta_up','hourly_lower_MW','hourly_upper_MW', ...
            'slack_low_MW','slack_high_MW','violation_low_MW','violation_high_MW'});
    end
    function sm = smooth_metrics(pdel,curt,pshape)
        dp = diff(pdel(:));
        ds = diff(pshape(:));
        dc = diff(curt(:));
        trend_eps = cfg.delivery.trend_eps_MW;
        valid = abs(ds) >= trend_eps;
        prod = ds(valid).*dp(valid);
        same = nnz(prod > 0);
        opp = nnz(prod < 0);
        nvalid = nnz(valid);
        corrv = NaN;
        if nvalid > 1 && std(dp(valid)) > 0 && std(ds(valid)) > 0
            Cc = corrcoef(dp(valid),ds(valid));
            corrv = Cc(1,2);
        end
        sm = struct();
        sm.sum_abs_Pdel_minus_Pshape_MWh = sum(abs(pdel(:)-pshape(:)));
        sm.sum_abs_delta_Pdel_minus_delta_Pshape_MW = sum(abs(dp-ds));
        sm.sum_abs_delta_curt_MW = sum(abs(dc));
        sm.TrendMatchRate = same / max(nvalid,1);
        sm.TrendMismatchRate = opp / max(nvalid,1);
        sm.Corr_dPdel_dPshape = corrv;
        sm.Pdel_total_variation = sum(abs(dp));
        sm.Curt_total_variation = sum(abs(dc));
    end
    function deltaH = hourly_band_delta_for_year(y)
        deltaH = cfg.delivery.hourly_band_delta;
        if isfield(cfg.delivery,'hourly_band_delta_years') && isfield(cfg.delivery,'hourly_band_delta_values') && ...
                ~isempty(cfg.delivery.hourly_band_delta_years) && ~isempty(cfg.delivery.hourly_band_delta_values)
            yrs = double(cfg.delivery.hourly_band_delta_years(:));
            vals = double(cfg.delivery.hourly_band_delta_values(:));
            assert(numel(yrs)==numel(vals),'hourly_band_delta_years and hourly_band_delta_values must have the same length.');
            deltaH = interp1(yrs, vals, double(y), 'linear', 'extrap');
        end
    end
    function deltaH = hourly_band_delta_side_for_year(y, side)
        side = string(side);
        if side == "up"
            deltaH = cfg.delivery.hourly_band_delta_up;
            years_field = 'hourly_band_delta_up_years';
            values_field = 'hourly_band_delta_up_values';
        else
            deltaH = cfg.delivery.hourly_band_delta_low;
            years_field = 'hourly_band_delta_low_years';
            values_field = 'hourly_band_delta_low_values';
        end
        if isfield(cfg.delivery,years_field) && isfield(cfg.delivery,values_field) && ...
                ~isempty(cfg.delivery.(years_field)) && ~isempty(cfg.delivery.(values_field))
            yrs = double(cfg.delivery.(years_field)(:));
            vals = double(cfg.delivery.(values_field)(:));
            assert(numel(yrs)==numel(vals),'hourly band side years and values must have the same length.');
            deltaH = interp1(yrs, vals, double(y), 'linear', 'extrap');
        end
    end
end

function [z,info]=solve_lp(f,A,b,Aeq,beq,lb,ub,cfg)
z=[];
if strcmpi(cfg.solver.name,'gurobi') && exist('gurobi','file')>0
    model.A=[A;Aeq]; model.obj=f; model.rhs=[b;beq];
    model.sense=[repmat('<',size(A,1),1);repmat('=',size(Aeq,1),1)];
    model.lb=lb; model.ub=ub; model.modelsense='min';
    if isfinite(cfg.solver.time_limit_s)
        methods=cfg.solver.method;
        crossovers=cfg.solver.crossover;
    else
        methods=unique([cfg.solver.method 1 2],'stable');
        crossovers=unique([cfg.solver.crossover 1 0],'stable');
    end
    info=struct('name',"gurobi",'status',"not_run");
    for mi=1:numel(methods)
        for ci=1:numel(crossovers)
            params=build_gurobi_params(cfg,methods(mi),crossovers(ci));
            tsolve = tic;
            try
                r=gurobi(model,params);
                runtime_s = toc(tsolve);
            catch ME
                runtime_s = toc(tsolve);
                info=struct('name',"gurobi",'status',"ERROR",'method',methods(mi), ...
                    'crossover',crossovers(ci),'runtime_s',runtime_s,'params',params, ...
                    'error_message',string(ME.message));
                if isfield(params,'LogFile'), info.log_file = string(params.LogFile); end
                continue
            end
            info=struct('name',"gurobi",'status',string(r.status),'method',methods(mi), ...
                'crossover',crossovers(ci),'runtime_s',runtime_s,'params',params);
            if isfield(r,'objval'), info.objective=r.objval; end
            if isfield(r,'runtime'), info.gurobi_runtime_s=r.runtime; end
            if isfield(params,'LogFile'), info.log_file = string(params.LogFile); end
            if isfield(r,'x') && string(r.status)=="OPTIMAL"
                z=r.x;
                return
            elseif isfield(r,'x') && string(r.status)=="SUBOPTIMAL"
                z=r.x;
            elseif isfield(r,'x') && isempty(z)
                z=r.x;
            end
        end
    end
    if ~isempty(z)
        info.status=info.status + "_with_x";
    end
else
    opts=optimoptions('linprog','Display','none','ConstraintTolerance',cfg.solver.feasibility_tol, ...
        'OptimalityTolerance',cfg.solver.optimality_tol);
    tsolve = tic;
    [z,obj,exitflag,output]=linprog(f,A,b,Aeq,beq,lb,ub,opts);
    info=struct('name',"linprog",'status',string(output.message),'exitflag',exitflag, ...
        'objective',obj,'runtime_s',toc(tsolve));
end
end

function params = build_gurobi_params(cfg, method, crossover)
params.OutputFlag = solver_field(cfg,'output_flag',0);
params.Threads = solver_field(cfg,'threads',0);
params.FeasibilityTol = solver_field(cfg,'feasibility_tol',1e-6);
params.OptimalityTol = solver_field(cfg,'optimality_tol',1e-6);
params.Method = method;
params.Crossover = crossover;
params.NumericFocus = solver_field(cfg,'numeric_focus',1);
if isfinite(solver_field(cfg,'time_limit_s',inf))
    params.TimeLimit = solver_field(cfg,'time_limit_s',inf);
end
params = set_nonnegative_param(params,cfg,'presolve','Presolve');
params = set_nonnegative_param(params,cfg,'predual','PreDual');
params = set_nonnegative_param(params,cfg,'presparsify','PreSparsify');
params = set_nonnegative_param(params,cfg,'aggregate','Aggregate');
params = set_nonnegative_param(params,cfg,'scaleflag','ScaleFlag');
params = set_positive_param(params,cfg,'barconvtol','BarConvTol');
params = set_nonnegative_param(params,cfg,'barhomogeneous','BarHomogeneous');
if method == 6
    params = set_positive_param(params,cfg,'pdhg_convtol','PDHGConvTol');
    params = set_positive_param(params,cfg,'pdhg_abstol','PDHGAbsTol');
    params = set_positive_param(params,cfg,'pdhg_reltol','PDHGRelTol');
    pdhg_iterlimit = solver_field(cfg,'pdhg_iterlimit',inf);
    if isfinite(pdhg_iterlimit)
        params.PDHGIterLimit = pdhg_iterlimit;
    end
    pdhg_gpu = solver_field(cfg,'pdhg_gpu',0);
    if ispc && pdhg_gpu ~= 0
        warning('Rev04:GurobiPDHGGPUWindows', ...
            'PDHGGPU was requested on Windows; local win64 Gurobi cannot use GPU PDHG, so PDHGGPU is set to 0.');
        pdhg_gpu = 0;
    end
    params.PDHGGPU = pdhg_gpu;
end
if isfield(cfg.solver,'current_log_file') && strlength(string(cfg.solver.current_log_file)) > 0
    params.LogFile = char(cfg.solver.current_log_file);
    if params.OutputFlag ~= 0
        params.LogToConsole = 0;
    end
end
end

function params = set_nonnegative_param(params,cfg,field_name,param_name)
v = solver_field(cfg,field_name,-1);
if isfinite(v) && v >= 0
    params.(param_name) = v;
end
end

function params = set_positive_param(params,cfg,field_name,param_name)
v = solver_field(cfg,field_name,NaN);
if isfinite(v) && v > 0
    params.(param_name) = v;
end
end

function v = solver_field(cfg,field_name,default_val)
v = default_val;
if isfield(cfg,'solver') && isfield(cfg.solver,field_name) && ~isempty(cfg.solver.(field_name))
    v = cfg.solver.(field_name);
end
end

function d = lp_matrix_diagnostics(Aeq,A,f,cfg,Aeq_block_defs,A_blocks,A_block_labels,idx)
enabled = logical(solver_field(cfg,'matrix_diagnostics',true));
tiny_tol = solver_field(cfg,'matrix_tiny_coeff_tol',1e-8);
warn_range = solver_field(cfg,'matrix_warn_range',1e10);
d = struct('enabled',enabled, ...
    'matrix_tiny_coeff_tol',tiny_tol, ...
    'matrix_warn_range',warn_range, ...
    'matrix_min_abs',NaN, ...
    'matrix_max_abs',NaN, ...
    'matrix_coeff_range',NaN, ...
    'matrix_tiny_coeff_count',NaN, ...
    'objective_min_abs',NaN, ...
    'objective_max_abs',NaN, ...
    'objective_coeff_range',NaN, ...
    'objective_tiny_coeff_count',NaN, ...
    'Aeq_blocks',empty_group_stats(), ...
    'A_blocks',empty_group_stats(), ...
    'objective_blocks',empty_group_stats(), ...
    'warn_large_range',false);
if ~enabled
    return
end
d.Aeq = sparse_coeff_stats(Aeq,tiny_tol);
d.A = sparse_coeff_stats(A,tiny_tol);
d.objective = vector_coeff_stats(f,tiny_tol);
if nargin >= 5 && ~isempty(Aeq_block_defs)
    d.Aeq_blocks = sparse_row_range_group_stats(Aeq,Aeq_block_defs,tiny_tol);
end
if nargin >= 7 && ~isempty(A_blocks)
    d.A_blocks = sparse_block_group_stats(A_blocks,A_block_labels,tiny_tol);
end
if nargin >= 8 && isstruct(idx)
    d.objective_blocks = vector_index_group_stats(f,idx,tiny_tol);
end
mins = [d.Aeq.min_abs; d.A.min_abs];
maxs = [d.Aeq.max_abs; d.A.max_abs];
mins = mins(isfinite(mins) & mins > 0);
maxs = maxs(isfinite(maxs) & maxs > 0);
if ~isempty(mins)
    d.matrix_min_abs = min(mins);
end
if ~isempty(maxs)
    d.matrix_max_abs = max(maxs);
end
if isfinite(d.matrix_min_abs) && d.matrix_min_abs > 0 && isfinite(d.matrix_max_abs)
    d.matrix_coeff_range = d.matrix_max_abs / d.matrix_min_abs;
end
d.matrix_tiny_coeff_count = d.Aeq.tiny_count + d.A.tiny_count;
d.objective_min_abs = d.objective.min_abs;
d.objective_max_abs = d.objective.max_abs;
d.objective_coeff_range = d.objective.range;
d.objective_tiny_coeff_count = d.objective.tiny_count;
d.warn_large_range = isfinite(d.matrix_coeff_range) && d.matrix_coeff_range > warn_range;
end

function groups = sparse_row_range_group_stats(S,defs,tiny_tol)
groups = empty_group_stats();
for i = 1:numel(defs)
    rows = defs(i).start_row:defs(i).end_row;
    rows = rows(rows >= 1 & rows <= size(S,1));
    if isempty(rows)
        continue
    end
    groups = add_group_stats(groups, string(defs(i).label), sparse_coeff_stats(S(rows,:),tiny_tol), numel(rows), 1);
end
groups = sort_group_stats(groups);
end

function groups = sparse_block_group_stats(blocks,labels,tiny_tol)
groups = empty_group_stats();
for i = 1:numel(blocks)
    label = "unlabeled";
    if numel(labels) >= i && strlength(string(labels(i))) > 0
        label = string(labels(i));
    end
    groups = add_group_stats(groups, label, sparse_coeff_stats(blocks{i},tiny_tol), size(blocks{i},1), 1);
end
groups = sort_group_stats(groups);
end

function groups = vector_index_group_stats(f,idx,tiny_tol)
groups = empty_group_stats();
names = fieldnames(idx);
for i = 1:numel(names)
    cols = idx.(names{i});
    if isempty(cols) || ~isnumeric(cols)
        continue
    end
    cols = cols(:);
    cols = cols(cols >= 1 & cols <= numel(f));
    if isempty(cols)
        continue
    end
    st = vector_coeff_stats(f(cols),tiny_tol);
    if st.nnz > 0
        groups = add_group_stats(groups, string(names{i}), st, numel(cols), 1);
    end
end
groups = sort_group_stats(groups);
end

function groups = empty_group_stats()
groups = struct('label',{},'blocks',{},'rows',{},'nnz',{},'tiny_count',{}, ...
    'min_abs',{},'max_abs',{},'range',{});
end

function groups = add_group_stats(groups,label,st,row_count,block_count)
if nargin < 5
    block_count = 1;
end
pos = find([string({groups.label})] == string(label), 1);
if isempty(pos)
    pos = numel(groups) + 1;
    groups(pos).label = string(label);
    groups(pos).blocks = 0;
    groups(pos).rows = 0;
    groups(pos).nnz = 0;
    groups(pos).tiny_count = 0;
    groups(pos).min_abs = NaN;
    groups(pos).max_abs = NaN;
    groups(pos).range = NaN;
end
groups(pos).blocks = groups(pos).blocks + block_count;
groups(pos).rows = groups(pos).rows + row_count;
groups(pos).nnz = groups(pos).nnz + st.nnz;
groups(pos).tiny_count = groups(pos).tiny_count + st.tiny_count;
if isfinite(st.min_abs) && st.min_abs > 0
    if ~isfinite(groups(pos).min_abs) || st.min_abs < groups(pos).min_abs
        groups(pos).min_abs = st.min_abs;
    end
end
if isfinite(st.max_abs) && st.max_abs > 0
    if ~isfinite(groups(pos).max_abs) || st.max_abs > groups(pos).max_abs
        groups(pos).max_abs = st.max_abs;
    end
end
if isfinite(groups(pos).min_abs) && groups(pos).min_abs > 0 && isfinite(groups(pos).max_abs)
    groups(pos).range = groups(pos).max_abs / groups(pos).min_abs;
end
end

function groups = sort_group_stats(groups)
if isempty(groups)
    return
end
[~,ord] = sortrows([-[groups.tiny_count].', [groups.min_abs].']);
groups = groups(ord);
end

function print_top_tiny_groups(kind,groups,n)
if isempty(groups)
    return
end
tiny = [groups.tiny_count];
if all(tiny == 0)
    return
end
n = min(n,numel(groups));
fprintf('[LPScaleTinyByBlock] %s top %d by tiny coefficients:\n', char(kind), n);
for i = 1:n
    if groups(i).tiny_count <= 0
        break
    end
    fprintf('  %s blocks=%d rows=%d nnz=%d tiny=%d min=%.3g max=%.3g range=%.3g\n', ...
        char(groups(i).label), groups(i).blocks, groups(i).rows, groups(i).nnz, ...
        groups(i).tiny_count, groups(i).min_abs, groups(i).max_abs, groups(i).range);
end
end

function s = sparse_coeff_stats(S,tiny_tol)
v = abs(nonzeros(S));
s = coeff_stats_from_abs(v,tiny_tol);
s.nnz = nnz(S);
end

function s = vector_coeff_stats(v,tiny_tol)
v = abs(v(:));
v = v(v > 0);
s = coeff_stats_from_abs(v,tiny_tol);
s.nnz = numel(v);
end

function s = coeff_stats_from_abs(v,tiny_tol)
s = struct('nnz',numel(v),'min_abs',NaN,'max_abs',NaN,'range',NaN,'tiny_count',0);
if isempty(v)
    return
end
s.min_abs = min(v);
s.max_abs = max(v);
if s.min_abs > 0
    s.range = s.max_abs / s.min_abs;
end
s.tiny_count = sum(v < tiny_tol);
end
