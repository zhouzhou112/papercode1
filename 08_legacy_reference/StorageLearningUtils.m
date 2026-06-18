classdef StorageLearningUtils
% StorageLearningUtils
% 三技术储能学习工具类：
%   1) init_learning_state
%   2) update_learning_cost
%   3) annualize_storage_cost_simple
%   4) update_learning_state
%   5) update_learning_state_three
%   6) get_static_cost
%
% 当前模型口径：
% - 技术/成本锚点：2025
% - 模型第一个规划节点：2025
% - 2025 年成本参数由 prep_inner_inputs_2016_v3 提供
% - 2025 -> 2050：由模型内生累计部署量驱动学习
% - 学习状态统一按能量容量 MWh 记录
% - BESS：按能量容量学习，固定 duration_h
% - VRB ：只按能量容量学习，功率侧成本暂不学习
% - H2 ：按完整氢储能系统能量容量学习，不拆电解槽/燃料电池

methods(Static)

% ========================================================================
function learning_state = init_learning_state(cost, anchor_year, model_start_year)
% init_learning_state
% -------------------------------------------------------------------------
% 2025 锚点版学习状态初始化。
%
% 当前逻辑：
%   - 成本锚点 = 2025；
%   - Q0 = 2025 年学习边界内累计部署量；
%   - 2025 年后成本由模型内生累计部署量驱动；
%   - 不再使用 2020 -> 2025 外生预热。
% -------------------------------------------------------------------------

    if nargin < 2 || isempty(anchor_year)
        if isfield(cost, 'anchor_year') && ~isempty(cost.anchor_year)
            anchor_year = cost.anchor_year;
        else
            anchor_year = 2025;
        end
    end

    if nargin < 3 || isempty(model_start_year)
        model_start_year = 2025;
    end

    assert(anchor_year == 2025, ...
        'Current learning module uses 2025 as anchor_year. Got %d.', anchor_year);
    assert(model_start_year >= 2025, ...
        'model_start_year should be no earlier than 2025. Got %d.', model_start_year);

    assert(isstruct(cost) && isfield(cost, 'storage'), ...
        'cost must be a struct with field "storage".');

    nS = numel(cost.storage);

    names = strings(nS, 1);
    Q0_MWh = zeros(nS, 1);
    Qcum_MWh = zeros(nS, 1);
    LR = zeros(nS, 1);
    beta = zeros(nS, 1);
    capex_2025_USD_per_MWh = zeros(nS, 1);

    for s = 1:nS
        st = cost.storage(s);

        assert(isfield(st, 'name'), ...
            'cost.storage(%d) missing name.', s);
        assert(isfield(st, 'learn'), ...
            'cost.storage(%d:%s) missing learn struct.', s, string(st.name));
        assert(isfield(st.learn, 'LR'), ...
            'cost.storage(%d:%s) missing learn.LR.', s, string(st.name));
        assert(isfield(st.learn, 'Q0'), ...
            'cost.storage(%d:%s) missing learn.Q0.', s, string(st.name));

        names(s) = string(st.name);

        capex_2025_USD_per_MWh(s) = StorageLearningUtils.read_capex_anchor_2025(st);
        Q0_MWh(s) = StorageLearningUtils.read_Q0_MWh(st);
        Qcum_MWh(s) = Q0_MWh(s);

        LR(s) = double(st.learn.LR);
        assert(LR(s) >= 0 && LR(s) < 1, ...
            '%s learning rate must be in [0,1).', names(s));

        beta(s) = StorageLearningUtils.lr_to_beta(LR(s));

        assert(capex_2025_USD_per_MWh(s) > 0 && isfinite(capex_2025_USD_per_MWh(s)), ...
            '%s capex_2025_USD_per_MWh invalid.', names(s));
        assert(Q0_MWh(s) > 0 && isfinite(Q0_MWh(s)), ...
            '%s learn.Q0 invalid.', names(s));
    end

    learning_state = struct();
    learning_state.names = names;
    learning_state.anchor_year = anchor_year;
    learning_state.model_start_year = model_start_year;

    learning_state.Q0_MWh = Q0_MWh;
    learning_state.Qcum_MWh = Qcum_MWh;
    learning_state.Qcum = StorageLearningUtils.vector_to_named_struct(names, Qcum_MWh);

    learning_state.LR = LR;
    learning_state.beta = beta;

    learning_state.capex_2025_USD_per_MWh = capex_2025_USD_per_MWh;
    learning_state.last_update_year = anchor_year;
    learning_state.current_year = model_start_year;

    learning_state.history = struct([]);
end

% ========================================================================
function [cost_y, learning_state] = update_learning_cost(cost, learning_state, y, opts)
% update_learning_cost
% -------------------------------------------------------------------------
% 根据进入年份 y 之前的累计部署量 Qcum_MWh，计算该年份储能成本。
%
% Wright 学习曲线：
%   C_y = C_2025 * (Qcum_y / Q0)^(-beta)
%
% 如果 opts.no_learning = true，则所有年份成本固定在 2025 年锚点。
% -------------------------------------------------------------------------

    if nargin < 4 || isempty(opts)
        opts = struct();
    end
    
    if islogical(opts)
        no_learning = opts;
    else
        if isfield(opts,'no_learning')
            no_learning = logical(opts.no_learning);
        else
            no_learning = false;
        end
    end
    
    assert(isstruct(cost) && isfield(cost,'storage'), ...
        'cost must be a struct with field storage.');
    assert(isstruct(learning_state) && isfield(learning_state,'Qcum_MWh'), ...
        'learning_state invalid.');
    
    nS = numel(cost.storage);
    cost_y = cost;
    
    for s = 1:nS
        st = cost.storage(s);
        nm = string(st.name);
    
        idx = find(learning_state.names == nm, 1);
        assert(~isempty(idx), 'Technology %s not found in learning_state.names.', nm);
    
        C0 = double(learning_state.capex_2025_USD_per_MWh(idx));
        Q0 = double(learning_state.Q0_MWh(idx));
        Qc = double(learning_state.Qcum_MWh(idx));
        b  = double(learning_state.beta(idx));
    
        Qc = max(Qc, Q0);
    
        if no_learning
            Cy = C0;
        else
            Cy = C0 * (Qc / Q0)^(-b);
        end
    
        cost_y.storage(s).capex_y_USD_per_MWh = Cy;
    
        % 兼容字段
        cost_y.storage(s).capex_2025_USD_per_MWh = C0;
        cost_y.storage(s).capex0_USD_per_MWh = C0;
        cost_y.storage(s).capex_2025_exo_USD_per_MWh = C0;
    
        % 学习诊断字段
        cost_y.storage(s).learn.Qcum_MWh = Qc;
        cost_y.storage(s).learn.beta = b;
        cost_y.storage(s).learn.cost_reduction_ratio_from_2025 = Cy / C0;
    end
    
    learning_state.current_year = y;
end

% ========================================================================
function [cost_y, diag_table] = update_learning_cost_by_case(cost, learning_state, y, learning_case)
% update_learning_cost_by_case
% -------------------------------------------------------------------------
% Combine external industrial learning and endogenous model learning.
%
% Cases:
%   S0_no_learning: all storage costs fixed at 2025.
%   S1_exogenous_only: BESS and H2 follow external factors, no model learning.
%   S2_exogenous_plus_endogenous: external factors plus endogenous model learning.
%   S3_exogenous_plus_high_endogenous: S2 with internal LR multiplied by 1.25,
%                                      capped at 0.35.
% -------------------------------------------------------------------------

    if nargin < 4 || isempty(learning_case)
        learning_case = "S2_exogenous_plus_endogenous";
    end

    learning_case = StorageLearningUtils.normalize_learning_case(learning_case);

    assert(isstruct(cost) && isfield(cost,'storage'), ...
        'cost must be a struct with field storage.');
    assert(isstruct(learning_state) && isfield(learning_state,'Qcum_MWh'), ...
        'learning_state invalid.');

    cost_y = cost;
    nS = numel(cost.storage);

    Tech = strings(nS,1);
    C_2025 = nan(nS,1);
    ExternalFactor = ones(nS,1);
    InternalMultiplier = ones(nS,1);
    FinalCost = nan(nS,1);
    QModelCum_MWh = nan(nS,1);
    LearningCase = repmat(learning_case, nS, 1);

    for s = 1:nS
        st = cost.storage(s);
        nm = string(st.name);
        idx = find(string(learning_state.names(:)) == nm, 1);
        assert(~isempty(idx), 'Technology %s not found in learning_state.names.', nm);

        C0 = StorageLearningUtils.read_capex_anchor_2025(st);
        Q0 = double(learning_state.Q0_MWh(idx));
        Qc = max(double(learning_state.Qcum_MWh(idx)), Q0);
        LR = double(learning_state.LR(idx));

        ext = StorageLearningUtils.external_cost_factor(nm, y, learning_case);
        imult = 1.0;

        switch learning_case
            case "S0_no_learning"
                ext = 1.0;
                imult = 1.0;

            case "S1_exogenous_only"
                imult = 1.0;

            case {"S2_exogenous_plus_endogenous","S3_exogenous_plus_high_endogenous"}
                if learning_case == "S3_exogenous_plus_high_endogenous"
                    LR_eff = min(0.35, max(0, LR * 1.25));
                else
                    LR_eff = LR;
                end
                beta_eff = StorageLearningUtils.lr_to_beta(LR_eff);
                imult = (Qc / Q0)^(-beta_eff);
                imult = min(1.0, max(0.0, imult));

            otherwise
                error('Unsupported learning_case: %s', learning_case);
        end

        Cy = C0 * ext * imult;

        cost_y.storage(s).capex_y_USD_per_MWh = Cy;
        cost_y.storage(s).capex_2025_USD_per_MWh = C0;
        cost_y.storage(s).capex0_USD_per_MWh = C0;
        cost_y.storage(s).capex_2025_exo_USD_per_MWh = C0;
        if isfield(st, 'power_capex_2025_USD_per_MW') && ~isempty(st.power_capex_2025_USD_per_MW)
            P0 = double(st.power_capex_2025_USD_per_MW);
            cost_y.storage(s).power_capex_y_USD_per_MW = P0 * ext;
            cost_y.storage(s).power_capex_2025_USD_per_MW = P0;
        elseif isfield(st, 'power_capex0_USD_per_MW') && ~isempty(st.power_capex0_USD_per_MW)
            P0 = double(st.power_capex0_USD_per_MW);
            cost_y.storage(s).power_capex_y_USD_per_MW = P0 * ext;
            cost_y.storage(s).power_capex0_USD_per_MW = P0;
        end
        cost_y.storage(s).learn.Qcum_MWh = Qc;
        cost_y.storage(s).learn.external_factor_y = ext;
        cost_y.storage(s).learn.internal_multiplier_y = imult;
        cost_y.storage(s).learn.final_cost_y_USD_per_MWh = Cy;
        cost_y.storage(s).learn.learning_case = learning_case;

        Tech(s) = nm;
        C_2025(s) = C0;
        ExternalFactor(s) = ext;
        InternalMultiplier(s) = imult;
        FinalCost(s) = Cy;
        QModelCum_MWh(s) = Qc;
    end

    diag_table = table(Tech, C_2025, ExternalFactor, InternalMultiplier, ...
        FinalCost, QModelCum_MWh, LearningCase);
end

% ========================================================================
function learning_case = normalize_learning_case(learning_case)
    learning_case = string(learning_case);
    switch upper(learning_case)
        case {"S0","S0_NO_LEARNING"}
            learning_case = "S0_no_learning";
        case {"S1","S1_EXOGENOUS_ONLY"}
            learning_case = "S1_exogenous_only";
        case {"S2","S2_EXOGENOUS_PLUS_ENDOGENOUS","S2_STORAGE_LEARNING"}
            learning_case = "S2_exogenous_plus_endogenous";
        case {"S3","S3_EXOGENOUS_PLUS_HIGH_ENDOGENOUS"}
            learning_case = "S3_exogenous_plus_high_endogenous";
        otherwise
            error('Unsupported learning_case: %s', learning_case);
    end
end

% ========================================================================
function f = external_cost_factor(name, y, learning_case)
    name = upper(string(name));
    learning_case = StorageLearningUtils.normalize_learning_case(learning_case);

    if learning_case == "S0_no_learning"
        f = 1.0;
        return;
    end

    switch name
        case "BESS"
            EV_years = [2025 2030 2035 2040 2045 2050];
            EV_Q_index = [1.00 2.50 3.75 4.60 5.30 6.00];
            theta_EV_to_BESS = 0.5;
            LR_BESS_ext = 0.18;
            b_BESS_ext = -log2(1 - LR_BESS_ext);
            Qeff_EV_index = 1 + theta_EV_to_BESS * (EV_Q_index - 1);
            fac = Qeff_EV_index .^ (-b_BESS_ext);
            f = interp1(EV_years, fac, double(y), 'linear', 'extrap');

        case {"H2","HYDROGEN"}
            H2_ext_years  = [2025 2030 2035 2040 2045 2050];
            H2_ext_factor = [1.00 0.80 0.68 0.58 0.50 0.45];
            f = interp1(H2_ext_years, H2_ext_factor, double(y), 'linear', 'extrap');

        case "VRB"
            VRB_ext_years  = [2025 2030 2035 2040 2045 2050];
            VRB_ext_factor = [1.00 0.97 0.94 0.90 0.87 0.85];
            f = interp1(VRB_ext_years, VRB_ext_factor, double(y), 'linear', 'extrap');

        otherwise
            f = 1.0;
    end

    f = min(1.0, max(0.05, double(f)));
end

% ========================================================================
function cost_y = get_static_cost(cost, model_start_year)
% get_static_cost
% -------------------------------------------------------------------------
% 无学习情景使用：所有年份成本固定为 2025 年锚点成本。
%
% 注意：
%   当前模型不再使用 2020 -> 2025 外生预热。
% -------------------------------------------------------------------------

    if nargin < 2 || isempty(model_start_year)
        model_start_year = 2025;
    end

    if isfield(cost, 'anchor_year') && ~isempty(cost.anchor_year)
        anchor_year = cost.anchor_year;
    else
        anchor_year = 2025;
    end

    assert(anchor_year == 2025, ...
        'Current static-cost scenario uses 2025 anchor. cost.anchor_year must be 2025.');

    dummy_state = StorageLearningUtils.init_learning_state(cost, anchor_year, model_start_year);

    opts = struct();
    opts.no_learning = true;

    [cost_y, ~] = StorageLearningUtils.update_learning_cost( ...
        cost, dummy_state, model_start_year, opts);
end

% ========================================================================
function cost_ann = annualize_storage_cost_simple(store_y, discount_rate)
% annualize_storage_cost_simple
% -------------------------------------------------------------------------
% 将某年储能成本转化为年化成本。
%
% 当前三技术口径：
% 1) BESS:
%    fixed_duration
%    每 MW 功率容量绑定 duration_h 小时能量容量。
%
% 2) VRB:
%    power_energy_split / power_energy_decoupled / energy_learning
%    功率容量成本和能量容量成本分开年化。
%    能量侧 CAPEX 参与学习；功率侧 CAPEX 暂不学习。
%
% 3) H2:
%    monthly_energy_layer / h2_energy_learning
%    完整氢储能系统成本按能量容量年化，不拆电解槽/燃料电池。
% -------------------------------------------------------------------------

assert(isstruct(store_y), 'store_y must be a struct.');
assert(isfield(store_y, 'name'), 'store_y missing name.');
assert(isfield(store_y, 'capex_y_USD_per_MWh'), ...
    'store_y missing capex_y_USD_per_MWh.');

assert(isfield(store_y, 'life_year'), 'store_y missing life_year.');
assert(isfield(store_y, 'FOM_USD_per_MWyr'), 'store_y missing FOM_USD_per_MWyr.');
assert(isfield(store_y, 'VOM_USD_per_MWh'), 'store_y missing VOM_USD_per_MWh.');
assert(isfield(store_y, 'RTE'), 'store_y missing RTE.');
assert(isfield(store_y, 'duration_h'), 'store_y missing duration_h.');

nm = string(store_y.name);
r  = double(discount_rate);
n  = double(store_y.life_year);
CRF = StorageLearningUtils.crf(r, n);

capex_E    = double(store_y.capex_y_USD_per_MWh);
duration_h = double(store_y.duration_h);
FOM_power  = double(store_y.FOM_USD_per_MWyr);
VOM        = double(store_y.VOM_USD_per_MWh);
RTE        = double(store_y.RTE);

energy_FOM = 0;
if isfield(store_y, 'energy_FOM_USD_per_MWhyr') && ~isempty(store_y.energy_FOM_USD_per_MWhyr)
    energy_FOM = double(store_y.energy_FOM_USD_per_MWhyr);
end

assert(capex_E > 0 && isfinite(capex_E), '%s capex_y invalid.', nm);
assert(duration_h > 0 && isfinite(duration_h), '%s duration_h invalid.', nm);
assert(FOM_power >= 0 && isfinite(FOM_power), '%s FOM invalid.', nm);
assert(energy_FOM >= 0 && isfinite(energy_FOM), '%s energy_FOM invalid.', nm);
assert(VOM >= 0 && isfinite(VOM), '%s VOM invalid.', nm);
assert(RTE > 0 && RTE <= 1, '%s RTE invalid.', nm);

mode = "fixed_duration";
if isfield(store_y, 'annuity_mode') && ~isempty(store_y.annuity_mode)
    mode = string(store_y.annuity_mode);
end
mode_l = lower(mode);

cost_ann = struct();
cost_ann.name = nm;
cost_ann.year = StorageLearningUtils.read_optional_field(store_y, 'year', NaN);
cost_ann.annuity_mode = mode;
cost_ann.CRF = CRF;

cost_ann.capex_y_USD_per_MWh = capex_E;
cost_ann.energy_FOM_USD_per_MWhyr = energy_FOM;
cost_ann.energy_annual_USD_per_MWhyr = capex_E * CRF + energy_FOM;

cost_ann.duration_h = duration_h;
cost_ann.FOM_USD_per_MWyr = FOM_power;
cost_ann.VOM_USD_per_MWh = VOM;
cost_ann.RTE = RTE;
cost_ann.life_year = n;

if isfield(store_y, 'eta_el') && ~isempty(store_y.eta_el) && ...
        isfield(store_y, 'eta_fc') && ~isempty(store_y.eta_fc)
    cost_ann.eta_ch  = double(store_y.eta_el);
    cost_ann.eta_dis = double(store_y.eta_fc);
else
    eta = sqrt(RTE);
    cost_ann.eta_ch  = eta;
    cost_ann.eta_dis = eta;
end

% 自放电，兼容 pct/day 和 frac/day 两种字段。
cost_ann.self_discharge_frac_per_hour = 0;

if isfield(store_y, 'self_discharge_frac_per_day') && ~isempty(store_y.self_discharge_frac_per_day)
    sd_day_frac = double(store_y.self_discharge_frac_per_day);
    assert(sd_day_frac >= 0 && sd_day_frac < 1 && isfinite(sd_day_frac), ...
        '%s self_discharge_frac_per_day invalid.', nm);
    cost_ann.self_discharge_frac_per_hour = 1 - (1 - sd_day_frac)^(1/24);

elseif isfield(store_y, 'self_discharge_pct_per_day') && ~isempty(store_y.self_discharge_pct_per_day)
    sd_day_pct = double(store_y.self_discharge_pct_per_day);
    assert(sd_day_pct >= 0 && sd_day_pct < 100 && isfinite(sd_day_pct), ...
        '%s self_discharge_pct_per_day invalid.', nm);
    sd_day_frac = sd_day_pct / 100;
    cost_ann.self_discharge_frac_per_hour = 1 - (1 - sd_day_frac)^(1/24);
end

% 默认字段，保证主循环不缺字段。
cost_ann.power_capex_y_USD_per_MW = 0;
cost_ann.power_annual_USD_per_MWyr = 0;

cost_ann.capex_USD_per_MW = capex_E * duration_h;
cost_ann.capex_annual_USD_per_MWyr = cost_ann.capex_USD_per_MW * CRF;
cost_ann.fixed_annual_USD_per_MWyr = cost_ann.capex_annual_USD_per_MWyr + FOM_power;

cost_ann.electrolyzer_capex_y_USD_per_MW = 0;
cost_ann.fuelcell_capex_y_USD_per_MW = 0;
cost_ann.electrolyzer_annual_USD_per_MWyr = 0;
cost_ann.fuelcell_annual_USD_per_MWyr = 0;

% ---------------------------------------------------------------------
% BESS：固定时长
% ---------------------------------------------------------------------
if mode_l == "fixed_duration"
    cost_ann.capex_USD_per_MW = capex_E * duration_h;
    cost_ann.capex_annual_USD_per_MWyr = cost_ann.capex_USD_per_MW * CRF;
    cost_ann.fixed_annual_USD_per_MWyr = cost_ann.capex_annual_USD_per_MWyr + FOM_power;
    return;
end

% ---------------------------------------------------------------------
% VRB：功率/能量解耦，当前只让能量容量学习
% ---------------------------------------------------------------------
if mode_l == "power_energy_split" || ...
        mode_l == "power_energy_decoupled" || ...
        mode_l == "energy_learning" || ...
        mode_l == "vrb_energy_learning"

    Pcapex = 0;

    if isfield(store_y, 'power_capex_y_USD_per_MW') && ~isempty(store_y.power_capex_y_USD_per_MW)
        Pcapex = double(store_y.power_capex_y_USD_per_MW);
    elseif isfield(store_y, 'power_capex_2025_USD_per_MW') && ~isempty(store_y.power_capex_2025_USD_per_MW)
        Pcapex = double(store_y.power_capex_2025_USD_per_MW);
    elseif isfield(store_y, 'power_capex_2025_exo_USD_per_MW') && ~isempty(store_y.power_capex_2025_exo_USD_per_MW)
        Pcapex = double(store_y.power_capex_2025_exo_USD_per_MW);
    elseif isfield(store_y, 'power_capex0_USD_per_MW') && ~isempty(store_y.power_capex0_USD_per_MW)
        Pcapex = double(store_y.power_capex0_USD_per_MW);
    end

    assert(Pcapex >= 0 && isfinite(Pcapex), ...
        '%s power capex invalid.', nm);

    cost_ann.power_capex_y_USD_per_MW = Pcapex;
    cost_ann.power_annual_USD_per_MWyr = Pcapex * CRF;

    % 解耦技术：功率成本和能量成本分开计。
    cost_ann.capex_USD_per_MW = Pcapex;
    cost_ann.capex_annual_USD_per_MWyr = cost_ann.power_annual_USD_per_MWyr;

    % 外层 LP 的 idx_Pv_add 使用 fixed_annual_USD_per_MWyr；
    % idx_Ev_add 使用 energy_annual_USD_per_MWhyr。
    cost_ann.fixed_annual_USD_per_MWyr = cost_ann.power_annual_USD_per_MWyr + FOM_power;

    return;
end

% ---------------------------------------------------------------------
% H2：完整系统能量容量成本，不拆电解槽/燃料电池
% ---------------------------------------------------------------------
if mode_l == "monthly_energy_layer" || ...
        mode_l == "h2_energy_learning" || ...
        mode_l == "h2_decoupled" || ...
        mode_l == "hydrogen_energy_learning"

    % H2 的核心成本在月度能量层用 E_H2_MWh × energy_annual 计入。
    cost_ann.capex_USD_per_MW = 0;
    cost_ann.capex_annual_USD_per_MWyr = 0;
    cost_ann.fixed_annual_USD_per_MWyr = FOM_power;

    cost_ann.power_capex_y_USD_per_MW = 0;
    cost_ann.power_annual_USD_per_MWyr = 0;

    cost_ann.electrolyzer_capex_y_USD_per_MW = 0;
    cost_ann.fuelcell_capex_y_USD_per_MW = 0;
    cost_ann.electrolyzer_annual_USD_per_MWyr = 0;
    cost_ann.fuelcell_annual_USD_per_MWyr = 0;

    return;
end

error('Unsupported annuity_mode for %s: %s', nm, mode);
end

% ========================================================================
function learning_state = update_learning_state(learning_state, year_add, year)
% update_learning_state
% 将当年新增储能能量容量累加进入学习状态。
%
% 支持：
%   year_add.BESS_MWh
%   year_add.VRB_MWh
%   year_add.H2_MWh
% 也兼容数值向量 [nS x 1]。

    if nargin < 3
        year = [];
    end

    assert(isstruct(learning_state), 'learning_state must be struct.');
    assert(isfield(learning_state,'names'), 'learning_state missing names.');
    assert(isfield(learning_state,'Qcum_MWh'), 'learning_state missing Qcum_MWh.');

    names = string(learning_state.names(:));
    nS = numel(names);
    add_MWh = zeros(nS,1);

    if isnumeric(year_add)
        assert(numel(year_add) == nS, ...
            'Numeric year_add must have length equal to number of storage technologies.');
        add_MWh = double(year_add(:));

    elseif isstruct(year_add)
        for s = 1:nS
            nm = string(names(s));

            candidates = strings(0,1);
            candidates(end+1) = matlab.lang.makeValidName(char(nm + "_MWh"));
            candidates(end+1) = matlab.lang.makeValidName(char(nm));
            candidates(end+1) = matlab.lang.makeValidName(char(upper(nm) + "_MWh"));

            if nm == "H2"
                candidates(end+1) = "H2_storage_MWh";
                candidates(end+1) = "Hydrogen_MWh";
            end

            val = 0;
            found = false;
            for c = 1:numel(candidates)
                fld = char(candidates(c));
                if isfield(year_add, fld)
                    val = double(year_add.(fld));
                    found = true;
                    break;
                end
            end

            if ~found
                val = 0;
            end
            if nm == "BESS" && isfield(year_add, 'BESS_project_MWh') && isfield(year_add, 'BESS_sys_MWh')
                val = double(year_add.BESS_project_MWh) + double(year_add.BESS_sys_MWh);
            end
            add_MWh(s) = val;
        end
    else
        error('year_add must be either numeric vector or struct.');
    end

    assert(all(isfinite(add_MWh)) && all(add_MWh >= 0), ...
        'All added capacities must be finite and nonnegative.');

    learning_state.Qcum_MWh = double(learning_state.Qcum_MWh(:)) + add_MWh;
    learning_state.Qcum = StorageLearningUtils.vector_to_named_struct(names, learning_state.Qcum_MWh);

    if ~isempty(year)
        rec = struct();
        rec.year = year;
        rec.add_MWh = add_MWh;
        rec.Qcum_MWh = learning_state.Qcum_MWh;
        rec.Qcum = learning_state.Qcum;

        if ~isfield(learning_state,'history') || isempty(learning_state.history)
            learning_state.history = rec;
        else
            learning_state.history(end+1,1) = rec;
        end
    end
end


% ========================================================================
function learning_state = update_learning_state_three(learning_state, year_add, year)
% update_learning_state_three
% 三技术接口别名。主循环后续可以直接调用这个函数。
    learning_state = StorageLearningUtils.update_learning_state(learning_state, year_add, year);
end


% ========================================================================
function beta = lr_to_beta(LR)
% Wright learning exponent.
    LR = double(LR);
    assert(LR >= 0 && LR < 1, 'LR must be in [0,1).');
    if LR == 0
        beta = 0;
    else
        beta = -log2(1 - LR);
    end
end


% ========================================================================
function Q0 = read_Q0_MWh(store)
    assert(isfield(store,'learn'), 'storage %s missing learn.', string(store.name));
    assert(isfield(store.learn,'Q0'), 'storage %s missing learn.Q0.', string(store.name));
    Q0 = double(store.learn.Q0);

    if isfield(store.learn,'Qunit')
        unit = string(store.learn.Qunit);
    else
        unit = "MWh";
    end

    switch upper(unit)
        case "MWH"
            % no conversion
        case "GWH"
            Q0 = Q0 * 1e3;
        case "TWH"
            Q0 = Q0 * 1e6;
        otherwise
            error('Unsupported learn.Qunit for %s: %s. Use MWh/GWh/TWh.', string(store.name), unit);
    end

    assert(Q0 > 0 && isfinite(Q0), '%s Q0 invalid.', string(store.name));
end


% ========================================================================
function Cstart = read_capex_start_exo(store)
% read_capex_start_exo
% -------------------------------------------------------------------------
% 旧接口兼容函数。
% 当前模型已不再使用 2020->2025 外生预热。
% 这里实际返回 2025 anchor CAPEX。
% -------------------------------------------------------------------------
    Cstart = StorageLearningUtils.read_capex_anchor_2025(store);
end

% ========================================================================
function assert_storage_fields(store, idx)
% assert_storage_fields
% -------------------------------------------------------------------------
% 2025 锚点版储能字段检查。
% -------------------------------------------------------------------------

    assert(isfield(store, 'name'), ...
        'cost.storage(%d) missing name.', idx);

    nm = string(store.name);

    req = ["capex_2025_USD_per_MWh", ...
           "FOM_USD_per_MWyr", ...
           "VOM_USD_per_MWh", ...
           "RTE", ...
           "duration_h", ...
           "life_year", ...
           "learn"];

    for f = req
        assert(isfield(store, f), ...
            'cost.storage(%d:%s) missing %s.', idx, nm, f);
    end

    assert(store.capex_2025_USD_per_MWh > 0 && isfinite(store.capex_2025_USD_per_MWh), ...
        '%s capex_2025_USD_per_MWh invalid.', nm);

    assert(isfield(store.learn, 'LR') && store.learn.LR >= 0 && store.learn.LR < 1, ...
        '%s learn.LR invalid.', nm);

    assert(isfield(store.learn, 'Q0') && store.learn.Q0 > 0 && isfinite(store.learn.Q0), ...
        '%s learn.Q0 invalid.', nm);
end

% ========================================================================
function s = vector_to_named_struct(names, vec)
    names = string(names(:));
    vec = double(vec(:));
    s = struct();
    for i = 1:numel(names)
        fld = matlab.lang.makeValidName(char(names(i) + "_MWh"));
        s.(fld) = vec(i);
    end
end


% ========================================================================
function CRF = crf(r, n)
    r = double(r);
    n = double(n);
    assert(r >= 0 && isfinite(r), 'discount_rate invalid.');
    assert(n > 0 && isfinite(n), 'life_year invalid.');

    if r == 0
        CRF = 1 / n;
    else
        CRF = r * (1 + r)^n / ((1 + r)^n - 1);
    end
end


% ========================================================================
function val = read_optional_field(s, fieldname, defaultVal)
% read_optional_field
% -------------------------------------------------------------------------
% 安全读取可选字段。
% 若字段不存在或为空，则返回默认值。
% -------------------------------------------------------------------------

    if isfield(s, fieldname) && ~isempty(s.(fieldname))
        val = s.(fieldname);
    else
        val = defaultVal;
    end
end


% ========================================================================
function Cstart = read_capex_anchor_2025(store)
% read_capex_anchor_2025
% -------------------------------------------------------------------------
% 读取 2025 锚点 CAPEX。
%
% 当前正式字段：
%   capex_2025_USD_per_MWh
%
% 为兼容旧版本，也允许：
%   capex_2025_exo_USD_per_MWh
%   capex0_USD_per_MWh
%
% 注意：
% 这个函数必须位于 classdef StorageLearningUtils 的 methods(Static) 内部，
% 否则不能通过 StorageLearningUtils.read_capex_anchor_2025(...) 调用。
% -------------------------------------------------------------------------

    assert(isstruct(store), 'store must be a struct.');
    assert(isfield(store, 'name'), 'storage missing name.');

    nm = string(store.name);

    if isfield(store, 'capex_2025_USD_per_MWh') && ...
            ~isempty(store.capex_2025_USD_per_MWh)

        Cstart = double(store.capex_2025_USD_per_MWh);

    elseif isfield(store, 'capex_2025_exo_USD_per_MWh') && ...
            ~isempty(store.capex_2025_exo_USD_per_MWh)

        Cstart = double(store.capex_2025_exo_USD_per_MWh);

    elseif isfield(store, 'capex0_USD_per_MWh') && ...
            ~isempty(store.capex0_USD_per_MWh)

        Cstart = double(store.capex0_USD_per_MWh);

    else
        error('%s missing 2025 anchor CAPEX field. Expected capex_2025_USD_per_MWh.', nm);
    end

    assert(isfinite(Cstart) && Cstart > 0, ...
        '%s 2025 anchor CAPEX invalid: %.6g.', nm, Cstart);
end


end  % methods(Static)
end  % classdef StorageLearningUtils
