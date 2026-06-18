function result = run_coastal_2025_2050_ramp_learning_lp_v2_0512(cfg)
% run_coastal_2025_2050_ramp_learning_lp
%
% 新主模型骨架：
% - 2020 为技术/成本锚点
% - 2025 为模型第一个规划节点
% - 2020->2025：外生预热
% - 2025->2050：模型内生学习
% - BESS：厂址级短时平滑，月闭合
% - CAES：系统级长时平滑，年闭合
% - 不做项目侧海缆容量、不做系统吸纳边界、不做省际输电
% - x 为连续开发比例
% - 储能采用单一 CapEx（USD/MWh）+ 固定时长（h）
%
% 依赖：
% - inner_inputs_2016.mat
% - StorageLearningUtils.m
%
% 输出：
% - result.year(iy).prov(ip) 保存每年每省结果
% - result.learning_history 保存年度学习状态

if nargin < 1 || isempty(cfg)
    cfg = struct();
end

%% ===================== 0) 默认配置 =====================
cfg = apply_default_cfg_local(cfg);

% 二次兜底：防止 apply_default_cfg_local 遗漏字段，
% 或 main_run 传入的 cfg 覆盖/清空部分结构。
cfg = ensure_runtime_cfg_local(cfg);

assert(isfield(cfg,'screen') && isstruct(cfg.screen), ...
    'cfg.screen was not initialized correctly.');

assert(isfield(cfg.screen,'minEwind_MWh') && isfield(cfg.screen,'keepN_eachMetric'), ...
    'cfg.screen is missing minEwind_MWh or keepN_eachMetric.');

assert(isfield(cfg,'tiny_x') && isfinite(cfg.tiny_x), ...
    'cfg.tiny_x was not initialized correctly.');

if cfg.verbose
    fprintf('[CFG] tiny_x = %.3g\n', cfg.tiny_x);
    fprintf('[CFG] screen.minEwind_MWh = %.3g MWh\n', cfg.screen.minEwind_MWh);
    fprintf('[CFG] screen.keepN_eachMetric = %d\n', round(cfg.screen.keepN_eachMetric));
    fprintf('[CFG] h2.target_alloc = %s\n', string(cfg.h2.target_alloc));
end

%% ===================== 1) 读取输入 =====================
S = load(cfg.IN_MAT);
assert(isfield(S,'inner'), 'IN_MAT must contain variable "inner".');
IN = S.inner;

IN = strip_function_handles_local(IN);

% 兼容旧版 inner：如果没有 wind_cost_factor_by_year，则自动补为 1。
% 这样旧 inner 也能跑，但会明确提示没有风电外生降本。
IN = ensure_wind_exog_cost_fields_local(IN);

validate_input_local(IN, cfg);

YEARS_ALL = IN.CFG.YEARS(:);

iy_list = find(YEARS_ALL >= cfg.year_start & YEARS_ALL <= cfg.year_end);
assert(~isempty(iy_list), 'No years selected after year_start/year_end filter.');
YEARS = YEARS_ALL(iy_list);

if cfg.verbose
    fprintf('\n[WIND_EXOG_COST] cost factor stored in IN.wind:\n');
    disp(table(double(YEARS_ALL(:)), double(IN.wind.wind_cost_factor_by_year(:)), ...
        'VariableNames', {'Year','WindCostFactor'}));

    bess_ext = arrayfun(@(yy) StorageLearningUtils.external_cost_factor("BESS", yy, cfg.learning_case), YEARS_ALL(:));
    h2_ext = arrayfun(@(yy) StorageLearningUtils.external_cost_factor("H2", yy, cfg.learning_case), YEARS_ALL(:));
    vrb_ext = arrayfun(@(yy) StorageLearningUtils.external_cost_factor("VRB", yy, cfg.learning_case), YEARS_ALL(:));
    fprintf('\n[EXOG_LEARNING] storage external factor by year, case=%s\n', string(cfg.learning_case));
    disp(table(double(YEARS_ALL(:)), bess_ext(:), vrb_ext(:), h2_ext(:), ...
        'VariableNames', {'Year','BESS_ext_factor','VRB_ext_factor','H2_ext_factor'}));
end

nY = numel(iy_list);

prov_names_all = string(IN.demand.prov_names(:));
prov_ids = resolve_prov_list_local(IN, cfg);
nProvRun = numel(prov_ids);

maxCid = max(double(IN.sites.cell_id(:)));

%% ===================== 2) 初始化学习状态与已建库 =====================
% learning_state_2025：固定 2025 成本状态，用于 no_storage_learning 情景；
% learning_state：正常情景下逐年更新的内生学习状态。
learning_state_2025 = StorageLearningUtils.init_learning_state(IN.cost, 2025, 2025);
learning_state = learning_state_2025;

built = init_built_state_local(numel(prov_names_all), maxCid);

%% ===================== 3) 初始化结果结构 =====================
result = struct();
result.cfg = cfg;
result.prov_ids = prov_ids;
result.prov_names = prov_names_all(prov_ids);
result.years = YEARS;
result.learning_history = repmat(struct(), nY, 1);
result.year = repmat(struct(), nY, 1);

if cfg.verbose
    fprintf('\n[RUN] years = %s\n', strjoin(string(YEARS'), ', '));
    fprintf('[RUN] provinces = %s\n', strjoin(prov_names_all(prov_ids)', ', '));
end

%% ===================== 4) 年循环（全沿海整体学习） =====================
for ii = 1:nY
    iy_all = iy_list(ii);
    y = YEARS_ALL(iy_all);

    fprintf('\n========== YEAR %d ==========\n', y);

% ---- 4.1 更新当年三类储能成本（同一年所有省共享一套成本）----
% 重要：
% cfg.no_storage_learning = true 时，只冻结"储能内生学习"；
% 风电外生降本已经写入 IN.wind.C_wind_annual_year_USDyr，仍然保留。
    [cost_y, learning_diag_table] = StorageLearningUtils.update_learning_cost_by_case( ...
        IN.cost, learning_state, y, cfg.learning_case);
    
    if cfg.verbose
        fprintf('[LEARNING] case=%s year=%d\n', string(cfg.learning_case), y);
        disp(learning_diag_table);
    end
    qa_learning_diag_local(learning_diag_table, cfg.learning_case);
    
    idxB = get_storage_idx_local(cost_y, "BESS");
    idxV = get_storage_idx_local(cost_y, "VRB");
    idxH = get_storage_idx_local(cost_y, "H2");
    
    cost_b = StorageLearningUtils.annualize_storage_cost_simple( ...
        cost_y.storage(idxB), IN.cost.discount_rate);
    
    cost_v = StorageLearningUtils.annualize_storage_cost_simple( ...
        cost_y.storage(idxV), IN.cost.discount_rate);
    
    cost_h = StorageLearningUtils.annualize_storage_cost_simple( ...
        cost_y.storage(idxH), IN.cost.discount_rate);
    
    % ===================== QA: VRB power-energy split cost check =====================
    % 目的：
    % 1) 确认 VRB 功率侧 CAPEX 已经进入年化功率成本；
    % 2) 确认 VRB 能量侧 CAPEX 已经进入年化能量成本；
    % 3) 防止 annuity_mode / 字段名不匹配导致 VRB 功率侧成本退化为 0 或仅 FOM。
    if strcmpi(string(cost_v.name), "VRB")
    
        assert(isfield(cost_v, 'power_capex_y_USD_per_MW'), ...
            '[VRB COST QA] cost_v missing power_capex_y_USD_per_MW.');
        assert(isfield(cost_v, 'fixed_annual_USD_per_MWyr'), ...
            '[VRB COST QA] cost_v missing fixed_annual_USD_per_MWyr.');
        assert(isfield(cost_v, 'energy_annual_USD_per_MWhyr'), ...
            '[VRB COST QA] cost_v missing energy_annual_USD_per_MWhyr.');
    
        if ~(isfinite(cost_v.power_capex_y_USD_per_MW) && cost_v.power_capex_y_USD_per_MW > 0)
            error('[VRB COST QA] VRB power CAPEX is not positive. Check prep cost.storage(2).power_capex_2025_USD_per_MW.');
        end
    
        if ~(isfinite(cost_v.fixed_annual_USD_per_MWyr) && cost_v.fixed_annual_USD_per_MWyr > 0)
            error('[VRB COST QA] VRB fixed annual power cost is invalid.');
        end
    
        if ~(isfinite(cost_v.energy_annual_USD_per_MWhyr) && cost_v.energy_annual_USD_per_MWhyr > 0)
            error('[VRB COST QA] VRB energy annual cost is invalid.');
        end
    
        % 软提醒：如果功率年化成本仍接近 6000，说明功率 CAPEX 没接上。
        if cost_v.fixed_annual_USD_per_MWyr < 15000
            warning(['[VRB COST QA] VRB fixed_annual_USD_per_MWyr = %.2f is very low. ', ...
                     'Power CAPEX may not have entered annualization.'], ...
                     cost_v.fixed_annual_USD_per_MWyr);
        end
    
        if isfield(cfg,'verbose') && cfg.verbose
            fprintf(['[VRB COST QA] Year %d: Pcapex=%.0f USD/MW, ', ...
                     'P_ann=%.0f USD/MWyr, E_ann=%.0f USD/MWhyr, dur=[%.1f, %.1f] h\n'], ...
                y, ...
                cost_v.power_capex_y_USD_per_MW, ...
                cost_v.fixed_annual_USD_per_MWyr, ...
                cost_v.energy_annual_USD_per_MWhyr, ...
                cfg.vrb.duration_min_h, cfg.vrb.duration_max_h);
        end
    end

    cfg.current_w_hours = double(IN.profiles.w_hours_y(iy_all,:));
    cfg.current_month   = double(IN.timeslice.month(:));
    cfg.current_dow     = double(IN.timeslice.dow(:));
    
    % 供 outer LP 判断 H2 是否已经进入商业化可用年份
    cfg.current_year   = y;
    cfg.current_iy_all = iy_all;

    % 本年全沿海新增部署量：年末统一回写学习状态
    year_add = struct();
    year_add.BESS_MWh = 0.0;
    year_add.VRB_MWh  = 0.0;
    year_add.H2_MWh   = 0.0;

    result.year(ii).y = y;
    result.year(ii).iy_all = iy_all;
    result.year(ii).prov = repmat(struct(), nProvRun, 1);

    for pp = 1:nProvRun
        pid = prov_ids(pp);
        prov_name = prov_names_all(pid);

        % ---- LP/debug 元信息：必须放在 pid 和 prov_name 定义之后 ----
        cfg.current_year = y;
        cfg.current_iy_all = iy_all;
        cfg.current_pid = pid;
        cfg.current_prov_name = string(prov_name);

        if cfg.verbose
            fprintf('\n----- [%s] Year %d -----\n', prov_name, y);
        end

        % ---- 4.2 读取该省当年目标 ----
        Etarget_y = get_policy_target_local(IN.policy, cfg.scenario, pid, iy_all);

        % ---- 4.3 取既有已建项目 ----
        fixedPkgs = built.prov(pid).pkgs;

        % ---- 4.4 候选筛选（不再依赖 Gprov）----
        cand = build_candidates_screened_local(IN, pid, iy_all, built.used_frac_by_cell, cfg);

        % ---- 4.5 厂址级 LP：为候选生成 site package ----
        candPkgs = struct([]);
        if ~isempty(cand)
            tmpl = [];
            for ic = 1:numel(cand)
                pkg = get_or_build_site_pkg_local(IN, cand(ic), iy_all, cost_b, cfg);
                if isempty(tmpl)
                    tmpl = pkg;
                    candPkgs = tmpl([]);
                else
                    pkg = struct_align_fields_local(pkg, tmpl);
                end
                candPkgs(end+1,1) = pkg; 
            end
        end

       % ---- 4.6 构造该省该年的消纳窗口 P_absorb(t) = alpha * D(t) ----
        [Pabsorb_legacy_MW, absorb_info] = get_absorb_window_profile_local(IN, pid, iy_all, cfg);
        D_shape_MW = squeeze(IN.demand.D_MW(pid, iy_all, :));
        Pdelivery_target_MW = build_delivery_shape_profile_local( ...
            D_shape_MW, IN.profiles.w_hours_y(iy_all,:)', Etarget_y, cfg);
        Pshape_MW = Pdelivery_target_MW; % legacy alias
        absorb_info.enabled = logical(cfg.absorb.enable);
        absorb_info.rev02_note = "Pabsorb_MW is legacy diagnostic only; it is not the delivery target or a hard limit.";
        absorb_info.Pabsorb_legacy_MW = Pabsorb_legacy_MW(:).';
        
        % ---- 4.7 读取该省既有系统侧 VRB / H2 容量与历史成本 ----
        prev = struct();
        
        prev.vrb_P_MW   = built.vrb_P_MW_by_prov(pid);
        prev.vrb_E_MWh  = built.vrb_E_MWh_by_prov(pid);
        prev.vrb_C_USDyr = built.vrb_C_annual_USDyr_by_prov(pid);

        prev.sys_bess_P_MW    = built.sys_bess_P_MW_by_prov(pid);
        prev.sys_bess_E_MWh   = built.sys_bess_E_MWh_by_prov(pid);
        prev.sys_bess_C_USDyr = built.sys_bess_C_annual_USDyr_by_prov(pid);
        
        prev.h2_P_MW    = built.h2_P_MW_by_prov(pid);
        prev.h2_E_MWh   = built.h2_E_MWh_by_prov(pid);
        prev.h2_C_USDyr  = built.h2_C_annual_USDyr_by_prov(pid);
        
        % ---- 4.7b 跨期已建储能状态 QA：不改变结果，只提前提示潜在约束冲突 ----
        qa_previous_storage_state_local(prev, cfg, prov_name, y);
        
       % ---- 4.8 构造 H2 月度交付目标：用于外层 LP 内生优化 ----
        % 说明：
        % H2 不再作为外层 LP 之后的后处理模块；
        % 而是把月度目标直接传入 outer LP，使 H2 影响 xSel、风电多选、VRB/H2配置和系统成本。
        % 当前省份、年份信息：用于 outer LP 内部诊断和失败文件命名

        % 当前省份、当前年份的海风目标渗透率，用于 H2 月度责任爬坡
        cfg.current_h2_rho = get_policy_rho_local(IN.policy, cfg.scenario, pid, iy_all);

        h2_target = build_h2_monthly_target_local(IN, pid, iy_all, Etarget_y, cfg);
        h2_target.Etarget_month_MWh = accumarray( ...
            IN.timeslice.month(:), Pshape_MW(:) .* IN.profiles.w_hours_y(iy_all,:)', [12,1], @sum, 0);
        
        % ---- H2 月度责任强度：推荐按省-年海风渗透率 rho 驱动 ----
        h2_shape = build_h2_monthly_shape_info_local( ...
            IN, pid, iy_all, y, Etarget_y, h2_target, cfg);
        
        h2_target.monthly_shape_weight = h2_shape.weight;
        h2_target.monthly_shape_driver = h2_shape.driver;
        h2_target.rho_py = h2_shape.rho_py;
        h2_target.rho_source = h2_shape.rho_source;
        h2_target.rho_shape_start = h2_shape.rho_start;
        h2_target.rho_shape_full = h2_shape.rho_full;

        % ============================================================
        % SUPPLY DEBUG: fixed + candidate upper-bound energy
        % ============================================================
        if isfield(cfg,'debug_supply') && cfg.debug_supply
        
            do_supply_debug = true;
        
            if isfield(cfg,'debug_supply_prov') && ~isempty(cfg.debug_supply_prov)
                do_supply_debug = any(strcmpi(string(prov_name), string(cfg.debug_supply_prov)));
            end
        
            if do_supply_debug && isfield(cfg,'debug_supply_years') && ~isempty(cfg.debug_supply_years)
                do_supply_debug = any(double(y) == double(cfg.debug_supply_years(:)));
            end
        
            if do_supply_debug
        
                E_fixed_TWh = 0;
                W_fixed_GW = 0;
        
                if ~isempty(fixedPkgs)
                    E_fixed_TWh = sum([fixedPkgs.E_del_MWh], 'omitnan') / 1e6;
                    W_fixed_GW = sum([fixedPkgs.W_MW], 'omitnan') / 1e3;
                end
        
                % E_cand_ub_TWh = 0;
                % W_cand_ub_GW = 0;
                % 
                % if ~isempty(candPkgs)
                %     E_cand_ub_TWh = sum([candPkgs.E_del_MWh], 'omitnan') / 1e6;
                %     W_cand_ub_GW = sum([candPkgs.W_MW], 'omitnan') / 1e3;
                % end

                E_cand_pkg_sum_TWh = 0;
                W_cand_pkg_sum_GW  = 0;
                
                E_cand_cellmax_TWh = 0;
                W_cand_cellmax_GW  = 0;
                
                Tcand_dbg = table();
                
                if ~isempty(candPkgs)
                
                    cand_cell = [candPkgs.cell_id]';
                    cand_E_TWh = [candPkgs.E_del_MWh]' / 1e6;
                    cand_W_GW  = [candPkgs.W_MW]' / 1e3;
                
                    E_cand_pkg_sum_TWh = sum(cand_E_TWh, 'omitnan');
                    W_cand_pkg_sum_GW  = sum(cand_W_GW, 'omitnan');
                
                    % 同一 cell 只能选一种机型/一个组合口径时，真实粗略上界应按 cell 取最大。
                    [Gcell, cellList] = findgroups(cand_cell);
                
                    E_cellmax_TWh = splitapply(@(x) max(x, [], 'omitnan'), cand_E_TWh, Gcell);
                    W_cellmax_GW  = splitapply(@(x) max(x, [], 'omitnan'), cand_W_GW, Gcell);
                
                    E_cand_cellmax_TWh = sum(E_cellmax_TWh, 'omitnan');
                    W_cand_cellmax_GW  = sum(W_cellmax_GW, 'omitnan');
                
                    Tcand_dbg = table( ...
                        (1:numel(candPkgs))', ...
                        [candPkgs.sIdx]', ...
                        [candPkgs.cell_id]', ...
                        [candPkgs.kIdx]', ...
                        cand_W_GW, ...
                        cand_E_TWh, ...
                        'VariableNames', {'j','sIdx','cell_id','kIdx','W_GW','Edel_TWh'} ...
                    );
                
                    Tcell_dbg = table( ...
                        cellList, E_cellmax_TWh, W_cellmax_GW, ...
                        'VariableNames', {'cell_id','E_cellmax_TWh','W_cellmax_GW'} ...
                    );
                else
                    Tcell_dbg = table();
                end
        
                E_delivery_target_TWh = sum(Pdelivery_target_MW(:) .* IN.profiles.w_hours_y(iy_all,:)', 'omitnan') / 1e6;
        
                fprintf('\n[SUPPLY DEBUG] %s %d\n', string(prov_name), y);
                fprintf('Etarget        = %.3f TWh\n', Etarget_y / 1e6);
                fprintf('Edelivery target = %.3f TWh\n', E_delivery_target_TWh);
                fprintf('fixed_E        = %.3f TWh, fixed_W = %.3f GW\n', E_fixed_TWh, W_fixed_GW);
                % fprintf('cand_E_ub      = %.3f TWh, cand_W_ub = %.3f GW, nCand = %d\n', ...
                %     E_cand_ub_TWh, W_cand_ub_GW, numel(candPkgs));
                % fprintf('fixed + cand_E = %.3f TWh, gap_to_target = %.3f TWh\n', ...
                %     E_fixed_TWh + E_cand_ub_TWh, Etarget_y/1e6 - E_fixed_TWh - E_cand_ub_TWh);

                fprintf('cand_E_pkg_sum = %.3f TWh, cand_W_pkg_sum = %.3f GW, nCand = %d\n', ...
                    E_cand_pkg_sum_TWh, W_cand_pkg_sum_GW, numel(candPkgs));
                
                fprintf('cand_E_cellmax = %.3f TWh, cand_W_cellmax = %.3f GW\n', ...
                    E_cand_cellmax_TWh, W_cand_cellmax_GW);
                
                fprintf('fixed + cand_cellmax_E = %.3f TWh, gap_to_target = %.3f TWh\n', ...
                    E_fixed_TWh + E_cand_cellmax_TWh, ...
                    Etarget_y/1e6 - E_fixed_TWh - E_cand_cellmax_TWh);
                
                if ~isempty(Tcand_dbg)
                    disp(Tcand_dbg);
                end
                
                if ~isempty(Tcell_dbg)
                    disp('Cell-level candidate upper bound, one best package per cell:');
                    disp(Tcell_dbg);
                end
        
                if ~isempty(candPkgs)
                    Tcand_dbg = table( ...
                        (1:numel(candPkgs))', ...
                        [candPkgs.sIdx]', ...
                        [candPkgs.cell_id]', ...
                        [candPkgs.kIdx]', ...
                        [candPkgs.W_MW]' / 1e3, ...
                        [candPkgs.E_del_MWh]' / 1e6, ...
                        'VariableNames', {'j','sIdx','cell_id','kIdx','W_GW','Edel_TWh'} ...
                    );
                    disp(Tcand_dbg);
                end
            end
        end

        % ---- 4.9 省级外层 LP：portfolio + VRB 消纳窗口 + H2 月度能量转移 ----
        [xSel, sys] = outer_lp_portfolio_vrb_h2_absorb_local( ...
            candPkgs, fixedPkgs, Etarget_y, h2_target, cost_b, cost_v, cost_h, ...
            built.used_frac_by_cell, Pdelivery_target_MW, Pabsorb_legacy_MW, prev, cfg);
        
        sys.absorb_info = absorb_info;

        % 记录当年风电外生成本系数，便于诊断表输出。
        sys.wind_cost_factor = get_wind_cost_factor_local(IN, iy_all);
        if isfield(IN.wind, 'wind_exog_cost') && isfield(IN.wind.wind_exog_cost, 'profile_used')
            sys.wind_cost_profile = string(IN.wind.wind_exog_cost.profile_used);
        elseif isfield(IN.wind, 'wind_exog_cost') && isfield(IN.wind.wind_exog_cost, 'profile')
            sys.wind_cost_profile = string(IN.wind.wind_exog_cost.profile);
        else
            sys.wind_cost_profile = "unknown_or_legacy";
        end

        % ---- 4.9 将连续开发比例映射为当年新增项目 ----
        chosen = apply_selection_to_packages_local(candPkgs, xSel);
        
        % ---- 4.10 更新 offshore wind + BESS built 状态 ----
        built = update_built_state_local(built, chosen, pid, maxCid);
        
        % ---- 4.11 更新 VRB / H2 built 状态 ----
        built.vrb_P_MW_by_prov(pid)           = sys.VRB.P_MW;
        built.vrb_E_MWh_by_prov(pid)          = sys.VRB.E_MWh;
        built.vrb_C_annual_USDyr_by_prov(pid) = sys.VRB.C_total_annual_USDyr;

        built.sys_bess_P_MW_by_prov(pid)           = sys.BESS_sys.P_MW;
        built.sys_bess_E_MWh_by_prov(pid)          = sys.BESS_sys.E_MWh;
        built.sys_bess_C_annual_USDyr_by_prov(pid) = sys.BESS_sys.C_total_annual_USDyr;
        
        built.h2_P_MW_by_prov(pid)            = sys.H2.P_MW;
        built.h2_E_MWh_by_prov(pid)           = sys.H2.E_MWh;
        built.h2_C_annual_USDyr_by_prov(pid)  = sys.H2.C_total_annual_USDyr;
        
        % ---- 4.12 汇总本年新增储能量（用于年末统一更新学习）----
        if ~isempty(chosen)
            year_add.BESS_MWh = year_add.BESS_MWh + sum([chosen.Eb_MWh], 'omitnan');
        end
        year_add.BESS_MWh = year_add.BESS_MWh + sys.BESS_sys.E_add_MWh;
        
        year_add.VRB_MWh = year_add.VRB_MWh + sys.VRB.E_add_MWh;
        year_add.H2_MWh  = year_add.H2_MWh  + sys.H2.E_add_MWh;

        % ---- 4.10 记录该省结果 ----
        result.year(ii).prov(pp).pid = pid;
        result.year(ii).prov(pp).prov_name = prov_name;
        result.year(ii).prov(pp).Etarget_MWh = Etarget_y;
        result.year(ii).prov(pp).cand = cand;
        result.year(ii).prov(pp).candPkgs = candPkgs;
        result.year(ii).prov(pp).xSel = xSel;
        result.year(ii).prov(pp).chosen = chosen;
        result.year(ii).prov(pp).sys = sys;
        result.year(ii).prov(pp).summary = summarize_system_year_local(fixedPkgs, chosen, sys);

        if cfg.verbose
            fprintf('[%s] nCand=%d, nChosen=%d, slack=%.3f TWh, E_del=%.3f TWh\n', ...
                prov_name, numel(candPkgs), numel(chosen), sys.slack_MWh/1e6, sys.E_del_MWh/1e6);
        end
    end

    % ---- 4.11 同一年所有省跑完后，再统一更新学习状态 ----
    % no_storage_learning 只冻结储能学习，不冻结风电外生降本。
for fadd = ["BESS_MWh","VRB_MWh","H2_MWh"]
    fd = char(fadd);
    val_add = NaN;
    if isfield(year_add, fd) && ~isempty(year_add.(fd))
        val_add = double(year_add.(fd));
    end
    if ~isfinite(val_add) || val_add < 0
        warning('[LEARNING QA] year=%d field %s invalid (value=%g). Reset to zero before learning update.', ...
            y, fd, val_add);
        year_add.(fd) = 0.0;
    end
end
if any(cfg.learning_case == ["S2_exogenous_plus_endogenous", "S3_exogenous_plus_high_endogenous"])
    learning_state = StorageLearningUtils.update_learning_state(learning_state, year_add, y);
end
    % learning_state = StorageLearningUtils.update_learning_state(learning_state, year_add, y);

    % ---- 4.12 记录学习历史 ----
    result.learning_history(ii).year = y;
    result.learning_history(ii).Qcum_MWh = learning_state.Qcum_MWh;
    
    result.learning_history(ii).BESS_capex_y_USD_per_MWh = ...
        cost_y.storage(idxB).capex_y_USD_per_MWh;
    
    result.learning_history(ii).VRB_capex_y_USD_per_MWh = ...
        cost_y.storage(idxV).capex_y_USD_per_MWh;
    
    result.learning_history(ii).H2_capex_y_USD_per_MWh = ...
        cost_y.storage(idxH).capex_y_USD_per_MWh;
    
    result.learning_history(ii).year_add = year_add;

    result.learning_history(ii).no_storage_learning = logical(cfg.no_storage_learning);
    result.learning_history(ii).learning_case = string(cfg.learning_case);
    result.learning_history(ii).cost_diag = learning_diag_table;
    result.learning_history(ii).wind_cost_factor = get_wind_cost_factor_local(IN, iy_all);

    % % ---- physical QA: storage power cannot be positive with zero energy capacity ----
    % if sys.VRB.P_MW > 1e-6
    %     assert(sys.VRB.E_MWh >= cfg.vrb.duration_min_h * sys.VRB.P_MW - 1e-4, ...
    %         '[QA] VRB violates duration constraint: E=%.4f MWh, P=%.4f MW.', ...
    %         sys.VRB.E_MWh, sys.VRB.P_MW);
    % end
    % 
    % if isfield(cfg,'h2') && isfield(cfg.h2,'duration_min_h') && sys.H2.P_MW > 1e-6
    %     assert(sys.H2.E_MWh >= cfg.h2.duration_min_h * sys.H2.P_MW - 1e-4, ...
    %         '[QA] H2 violates duration constraint: E=%.4f MWh, P=%.4f MW.', ...
    %         sys.H2.E_MWh, sys.H2.P_MW);
    % end

end

%% ===================== 5) 全期汇总 =====================
result.summary = summarize_horizon_local(result);

end

%% ========================================================================
%% 局部函数 1：默认配置
function cfg = apply_default_cfg_local(cfg)

if nargin < 1 || isempty(cfg), cfg = struct(); end

if ~isfield(cfg,'IN_MAT'), cfg.IN_MAT = 'inner_inputs_2016_v3.mat'; end
if ~isfield(cfg,'scenario'), cfg.scenario = "mid"; end
if ~isfield(cfg,'year_start'), cfg.year_start = 2025; end
if ~isfield(cfg,'year_end'), cfg.year_end = 2050; end
if ~isfield(cfg,'verbose'), cfg.verbose = true; end
if ~isfield(cfg,'learning_case'), cfg.learning_case = "S2_exogenous_plus_endogenous"; end

% 省份：默认跑 inner.demand.prov_names 全部
if ~isfield(cfg,'prov_list'), cfg.prov_list = []; end

% ramp 与惩罚参数
% ===================== 项目侧 BESS ramp 参数 =====================
if ~isfield(cfg,'ramp_rate_site')
    cfg.ramp_rate_site = 0.05;
end

% 项目侧弃风惩罚：用于逼迫 BESS 尽量减少项目侧弃风
if ~isfield(cfg,'lambda_curt_site_USD_per_MWh')
    cfg.lambda_curt_site_USD_per_MWh = 1e6;
end

% ===================== 系统侧消纳窗口参数 =====================
if ~isfield(cfg,'absorb')
    cfg.absorb = struct();
end
if ~isfield(cfg.absorb,'enable') || isempty(cfg.absorb.enable)
    cfg.absorb.enable = false;
end

% 若为空，则优先读取 IN.absorb_window.alpha_default；
% 若 IN 也没有，则使用 0.20 作为默认海风消纳窗口比例。
if ~isfield(cfg.absorb,'alpha')
    cfg.absorb.alpha = [];
end
if ~isfield(cfg.absorb,'enable') || isempty(cfg.absorb.enable)
    cfg.absorb.enable = false;
end
cfg.absorb.enable = logical(cfg.absorb.enable);

% 系统侧最终弃风惩罚：用于 VRB/H2 消纳窗口优化
if ~isfield(cfg,'lambda_curt_absorb_USD_per_MWh')
    cfg.lambda_curt_absorb_USD_per_MWh = 500;
end

% 年度目标 slack 惩罚
if ~isfield(cfg,'M_slack_USD_per_MWh')
    cfg.M_slack_USD_per_MWh = 1e5;
end

% ===================== VRB 参数 =====================
if ~isfield(cfg,'vrb')
    cfg.vrb = struct();
end

% VRB 是 P/E 解耦技术，给一个合理的持续时长上限防止异常解。
% VRB 用于日内/跨日消纳窗口调节，不能允许"只有功率、没有能量"
if ~isfield(cfg,'vrb') || ~isstruct(cfg.vrb)
    cfg.vrb = struct();
end

% VRB 是日内/跨日调节技术，不应承担季节性转移。
% 主模型建议 4–12 小时；H2 才承担月度/季节能量平衡。
if ~isfield(cfg.vrb,'duration_min_h') || isempty(cfg.vrb.duration_min_h)
    cfg.vrb.duration_min_h = 6;
end
if ~isfield(cfg.vrb,'duration_max_h') || isempty(cfg.vrb.duration_max_h)
    cfg.vrb.duration_max_h = 12;
end

% ===================== VRB 角色边界参数 =====================
% VRB 是系统侧日内/跨日储能，不应无限扩张为"所有超窗电量的唯一吸收器"。
% power_cap_frac_of_wind 表示 VRB 功率容量不超过累计海风装机的一定比例。
% 主情景建议 0.25；敏感性可做 0.15、0.25、0.35。
if ~isfield(cfg.vrb,'enable_power_cap') || isempty(cfg.vrb.enable_power_cap)
    cfg.vrb.enable_power_cap = false;
end
cfg.vrb.enable_power_cap = logical(cfg.vrb.enable_power_cap);

if ~isfield(cfg.vrb,'power_cap_frac_of_wind') || isempty(cfg.vrb.power_cap_frac_of_wind)
    cfg.vrb.power_cap_frac_of_wind = 0.30;
end
cfg.vrb.power_cap_frac_of_wind = double(cfg.vrb.power_cap_frac_of_wind);

assert(isfinite(cfg.vrb.power_cap_frac_of_wind) && ...
    cfg.vrb.power_cap_frac_of_wind >= 0 && cfg.vrb.power_cap_frac_of_wind <= 2, ...
    'cfg.vrb.power_cap_frac_of_wind must be finite and within [0,2].');

if ~isfield(cfg.vrb,'cap_basis') || isempty(cfg.vrb.cap_basis)
    cfg.vrb.cap_basis = "peak_shape";
end
cfg.vrb.cap_basis = string(cfg.vrb.cap_basis);

if ~isfield(cfg.vrb,'power_cap_frac_of_peak_absorb') || isempty(cfg.vrb.power_cap_frac_of_peak_absorb)
    cfg.vrb.power_cap_frac_of_peak_absorb = 0.6;
end
cfg.vrb.power_cap_frac_of_peak_absorb = double(cfg.vrb.power_cap_frac_of_peak_absorb);

if ~isfield(cfg.vrb,'enable_72h_soc_closure') || isempty(cfg.vrb.enable_72h_soc_closure)
    cfg.vrb.enable_72h_soc_closure = true;
end
cfg.vrb.enable_72h_soc_closure = logical(cfg.vrb.enable_72h_soc_closure);

if ~isfield(cfg.vrb,'soc_closure_hours') || isempty(cfg.vrb.soc_closure_hours)
    cfg.vrb.soc_closure_hours = 72;
end
cfg.vrb.soc_closure_hours = double(cfg.vrb.soc_closure_hours);

% VRB 年循环次数上限：防止代表周中被无限高频使用。
% 1 表示平均每天最多 1 次等效满充循环。
if ~isfield(cfg.vrb,'enable_throughput_cap') || isempty(cfg.vrb.enable_throughput_cap)
    cfg.vrb.enable_throughput_cap = true;
end
cfg.vrb.enable_throughput_cap = logical(cfg.vrb.enable_throughput_cap);

if ~isfield(cfg.vrb,'max_cycles_per_day') || isempty(cfg.vrb.max_cycles_per_day)
    cfg.vrb.max_cycles_per_day = 1.0;
end
cfg.vrb.max_cycles_per_day = double(cfg.vrb.max_cycles_per_day);

assert(isfinite(cfg.vrb.max_cycles_per_day) && cfg.vrb.max_cycles_per_day >= 0, ...
    'cfg.vrb.max_cycles_per_day must be a nonnegative finite scalar.');

% ===================== H2 月度层参数 =====================
if ~isfield(cfg,'h2')
    cfg.h2 = struct();
end

if ~isfield(cfg.h2,'enable') || isempty(cfg.h2.enable)
    cfg.h2.enable = true;
end

% H2 月度层不进入 2016h 外层 dispatch。
% 它在 VRB 小时层之后，基于"月度交付电量 - 月度目标电量"的错配信号，
% 做跨月/季节能量转移。
if ~isfield(cfg.h2,'separate_monthly_lp') || isempty(cfg.h2.separate_monthly_lp)
    cfg.h2.separate_monthly_lp = false;
end
if ~isfield(cfg.h2,'enable_monthly_credit_target') || isempty(cfg.h2.enable_monthly_credit_target)
    cfg.h2.enable_monthly_credit_target = false;
end

% 月度目标分配方式：
% "load_share"：按该省该年各月负荷电量占比分配年度海风目标，推荐；
% "hour_share"：按各月小时数占比分配，作为敏感性或无负荷数据时的 fallback。
if ~isfield(cfg.h2,'target_alloc') || isempty(cfg.h2.target_alloc)
    cfg.h2.target_alloc = "load_share";
else
    cfg.h2.target_alloc = lower(string(cfg.h2.target_alloc));
end

% H2 作为跨月/季节储能，不允许"只有功率、没有能量容量"
if ~isfield(cfg.h2,'duration_min_h') || isempty(cfg.h2.duration_min_h)
    cfg.h2.duration_min_h = 720;
end

if ~isfield(cfg.h2,'cyclic_soc') || isempty(cfg.h2.cyclic_soc)
    cfg.h2.cyclic_soc = true;
end

% 月度缺口未被 H2 覆盖时的惩罚。它不是年度 slack，而是"月度目标错配"的软约束。
% 建议先与年度 slack 同量级，后续做敏感性分析。
if ~isfield(cfg.delivery,'lambda_monthly_deficit_USD_per_MWh') || isempty(cfg.delivery.lambda_monthly_deficit_USD_per_MWh)
    if isfield(cfg.h2,'lambda_monthly_deficit_USD_per_MWh') && ~isempty(cfg.h2.lambda_monthly_deficit_USD_per_MWh)
        cfg.delivery.lambda_monthly_deficit_USD_per_MWh = cfg.h2.lambda_monthly_deficit_USD_per_MWh; % legacy fallback
    else
        cfg.delivery.lambda_monthly_deficit_USD_per_MWh = cfg.M_slack_USD_per_MWh;
    end
end
if ~isfield(cfg.h2,'enable_monthly_direction_gate') || isempty(cfg.h2.enable_monthly_direction_gate)
    cfg.h2.enable_monthly_direction_gate = true;
end
if ~isfield(cfg.h2,'monthly_direction_gate_deadband_share') || isempty(cfg.h2.monthly_direction_gate_deadband_share)
    cfg.h2.monthly_direction_gate_deadband_share = 0.01;
end
if ~isfield(cfg.h2,'monthly_direction_gate_neutral_mode') || isempty(cfg.h2.monthly_direction_gate_neutral_mode)
    cfg.h2.monthly_direction_gate_neutral_mode = "zero";
end
if ~isfield(cfg.h2,'monthly_direction_gate_ref_method') || isempty(cfg.h2.monthly_direction_gate_ref_method)
    cfg.h2.monthly_direction_gate_ref_method = "fixed_plus_unique_screened_candidates";
end

% ===================== H2 可用年份 =====================
if ~isfield(cfg.h2,'start_year') || isempty(cfg.h2.start_year)
    cfg.h2.start_year = 2030;
end

% ===================== H2 月度责任爬坡设置 =====================
% monthly_shape_driver:
%   "rho"  : 按海风渗透率爬坡，推荐主模型使用；
%   "year" : 按年份爬坡，作为兜底或敏感性。
if ~isfield(cfg.delivery,'monthly_shape_driver') || isempty(cfg.delivery.monthly_shape_driver)
    if isfield(cfg.h2,'monthly_shape_driver') && ~isempty(cfg.h2.monthly_shape_driver)
        cfg.delivery.monthly_shape_driver = cfg.h2.monthly_shape_driver; % legacy fallback
    else
        cfg.delivery.monthly_shape_driver = "rho";
    end
end

% 渗透率爬坡阈值
if ~isfield(cfg.delivery,'rho_shape_start') || isempty(cfg.delivery.rho_shape_start)
    if isfield(cfg.h2,'rho_shape_start') && ~isempty(cfg.h2.rho_shape_start)
        cfg.delivery.rho_shape_start = cfg.h2.rho_shape_start; % legacy fallback
    else
        cfg.delivery.rho_shape_start = 0.05;
    end
end

if ~isfield(cfg.delivery,'rho_shape_full') || isempty(cfg.delivery.rho_shape_full)
    if isfield(cfg.h2,'rho_shape_full') && ~isempty(cfg.h2.rho_shape_full)
        cfg.delivery.rho_shape_full = cfg.h2.rho_shape_full; % legacy fallback
    else
        cfg.delivery.rho_shape_full = 0.20;
    end
end

% 年份爬坡兜底
if ~isfield(cfg.h2,'monthly_shape_years') || isempty(cfg.h2.monthly_shape_years)
    cfg.h2.monthly_shape_years = [2025 2030 2035 2040 2045 2050];
end

if ~isfield(cfg.h2,'monthly_shape_weight') || isempty(cfg.h2.monthly_shape_weight)
    cfg.h2.monthly_shape_weight = [0.25 0.45 0.60 0.75 0.90 1.00];
end

% ===================== 年度超额软上限参数 =====================
% Etarget 仍表示最低贡献目标；
% 但为了避免 H2 月度目标驱动下过度超配，设置年度最终交付软上限：
% E_final <= (1 + cap_frac) * Etarget + excess_overcap
% excess_overcap >= 0，并在目标函数中付惩罚成本。
if ~isfield(cfg,'excess') || isempty(cfg.excess) || ~isstruct(cfg.excess)
    cfg.excess = struct();
end

if ~isfield(cfg.excess,'cap_frac') || isempty(cfg.excess.cap_frac)
    cfg.excess.cap_frac = 0.10;
end

if ~isfield(cfg.excess,'penalty_USD_per_MWh') || isempty(cfg.excess.penalty_USD_per_MWh)
    cfg.excess.penalty_USD_per_MWh = 1000;
end

% ===================== 候选筛选参数 =====================
% screen 用于 build_candidates_screened_local：
%   1) minEwind_MWh：过滤掉年发电量过小的候选包；
%   2) keepN_eachMetric：分别按 LCOE、Ewind、CF 保留前 N 个候选。
%
% 注意：
%   必须允许 cfg.screen 不存在、为空、或被 main_run 意外设成非 struct。
if ~isfield(cfg,'screen') || isempty(cfg.screen) || ~isstruct(cfg.screen)
    cfg.screen = struct();
end

if ~isfield(cfg.screen,'keepN_eachMetric') || isempty(cfg.screen.keepN_eachMetric)
    cfg.screen.keepN_eachMetric = 150;
end

if ~isfield(cfg.screen,'minEwind_MWh') || isempty(cfg.screen.minEwind_MWh)
    cfg.screen.minEwind_MWh = 1e5;
end

cfg.screen.keepN_eachMetric = double(cfg.screen.keepN_eachMetric);
cfg.screen.minEwind_MWh     = double(cfg.screen.minEwind_MWh);

assert(isfinite(cfg.screen.keepN_eachMetric) && cfg.screen.keepN_eachMetric >= 1, ...
    'cfg.screen.keepN_eachMetric must be a positive finite scalar.');

assert(isfinite(cfg.screen.minEwind_MWh) && cfg.screen.minEwind_MWh >= 0, ...
    'cfg.screen.minEwind_MWh must be a nonnegative finite scalar.');

% 统一兜底一次，补齐 tiny_x、screen、vrb、h2 等运行时字段
cfg = ensure_runtime_cfg_local(cfg);

end

%% ========================================================================
%% 局部函数 2：输入校验
function validate_input_local(IN, cfg)

assert(isstruct(IN), 'IN must be a struct.');
assert(isfield(IN,'profiles') && isfield(IN.profiles,'g_pu'), 'IN.profiles.g_pu missing.');
assert(isfield(IN,'profiles') && isfield(IN.profiles,'w_hours_y'), 'IN.profiles.w_hours_y missing.');
assert(isfield(IN,'timeslice') && isfield(IN.timeslice,'month'), 'IN.timeslice.month missing.');
assert(isfield(IN,'sites') && isfield(IN.sites,'prov_id') && isfield(IN.sites,'cell_id'), 'IN.sites prov_id/cell_id missing.');
assert(isfield(IN,'wind') && isfield(IN.wind,'capMax_MW_year'), 'IN.wind.capMax_MW_year missing.');
assert(isfield(IN,'wind') && isfield(IN.wind,'C_wind_annual_year_USDyr'), 'IN.wind.C_wind_annual_year_USDyr missing.');
assert(isfield(IN,'W') && isfield(IN.W,'buildableMask_year'), 'IN.W.buildableMask_year missing.');
assert(isfield(IN,'policy'), 'IN.policy missing.');
assert(isfield(IN,'cost') && isfield(IN.cost,'storage'), 'IN.cost.storage missing.');

% Province IDs are row indices for every province-level model array. Refuse
% to run if site IDs, demand names, or potential names use different orders.
prov_names_check = string(IN.demand.prov_names(:));
nProv_check = numel(prov_names_check);
site_pid_check = double(IN.sites.prov_id(:));
site_pname_check = string(IN.sites.prov_name(:));
assert(isequal(unique(site_pid_check,'sorted'), (1:nProv_check)'), ...
    'Province mapping mismatch: IN.sites.prov_id must be continuous 1..nProv.');
for ip_check = 1:nProv_check
    names_check = unique(site_pname_check(site_pid_check == ip_check));
    assert(numel(names_check) == 1 && names_check == prov_names_check(ip_check), ...
        'Province mapping mismatch at model prov_id=%d.', ip_check);
end
if isfield(IN,'potential') && isfield(IN.potential,'prov_names')
    assert(isequal(string(IN.potential.prov_names(:)), prov_names_check), ...
        'Province mapping mismatch: potential.prov_names differs from demand.prov_names.');
end

years = IN.CFG.YEARS(:);
assert(any(years == 2025), 'IN.CFG.YEARS must include 2025.');
assert(cfg.year_start >= min(years) && cfg.year_end <= max(years), ...
    'cfg year range outside IN.CFG.YEARS.');

% 这里明确边界：不再依赖 grid/Gprov
if isfield(IN,'grid')
    warning(['IN.grid exists but this main loop will ignore it by design. ', ...
             'Current model boundary does NOT use system absorbability/Gprov.']);
end
end

%% ========================================================================
%% 局部函数 3：去掉函数句柄
function IN = strip_function_handles_local(IN)
if isfield(IN,'CFG')
    fn = fieldnames(IN.CFG);
    for i = 1:numel(fn)
        if isa(IN.CFG.(fn{i}), 'function_handle')
            IN.CFG.(fn{i}) = [];
        end
    end
end
end

%% ========================================================================
%% 局部函数 4：解析省份列表
function prov_ids = resolve_prov_list_local(IN, cfg)

prov_names = string(IN.demand.prov_names(:));

if isempty(cfg.prov_list)
    prov_ids = (1:numel(prov_names))';
    return;
end

if isnumeric(cfg.prov_list)
    prov_ids = cfg.prov_list(:);
    return;
end

plist = string(cfg.prov_list(:));
prov_ids = zeros(numel(plist),1);
for i = 1:numel(plist)
    pid = find(prov_names == plist(i), 1, 'first');
    assert(~isempty(pid), 'Province "%s" not found in IN.demand.prov_names.', plist(i));
    prov_ids(i) = pid;
end
end

%% ========================================================================
%% 局部函数 5：初始化已建库
function built = init_built_state_local(nProvAll, maxCid)

built = struct();

% 全局 cell 预算占用：同一个海域网格不能被重复开发超过 1
built.used_frac_by_cell = zeros(maxCid,1);

% 各省已建 offshore wind + BESS 项目包
built.prov = repmat(struct(), nProvAll, 1);
for p = 1:nProvAll
    built.prov(p).pkgs = struct([]);
end

% 系统侧 VRB 跨期状态
built.vrb_P_MW_by_prov          = zeros(nProvAll,1);
built.vrb_E_MWh_by_prov         = zeros(nProvAll,1);
built.vrb_C_annual_USDyr_by_prov = zeros(nProvAll,1);

% Rev02 system-side BESS state. This is separate from site/project BESS
% operating variables but contributes to the same BESS learning stock.
built.sys_bess_P_MW_by_prov           = zeros(nProvAll,1);
built.sys_bess_E_MWh_by_prov          = zeros(nProvAll,1);
built.sys_bess_C_annual_USDyr_by_prov = zeros(nProvAll,1);

% 月度层 H2 跨期状态
built.h2_P_MW_by_prov           = zeros(nProvAll,1);
built.h2_E_MWh_by_prov          = zeros(nProvAll,1);
built.h2_C_annual_USDyr_by_prov  = zeros(nProvAll,1);

end

%% ========================================================================
%% 局部函数 6：读取年度目标
function Etarget_y = get_policy_target_local(policy, scenario_name, pid, iy_all)

scenario_name = lower(string(scenario_name));

switch scenario_name
    case "low"
        Etarget_y = double(policy.Etarget_low_MWh(pid, iy_all));
    case "high"
        Etarget_y = double(policy.Etarget_high_MWh(pid, iy_all));
    otherwise
        Etarget_y = double(policy.Etarget_mid_MWh(pid, iy_all));
end

assert(isfinite(Etarget_y) && Etarget_y >= 0, 'Etarget_y must be finite and >= 0.');
end

%% ========================================================================
%% 局部函数 7：候选筛选（新版本，不再依赖 Gprov）
function cand = build_candidates_screened_local(IN, pid, iy_all, used_frac_by_cell, cfg)

cfg = ensure_runtime_cfg_local(cfg);

years = IN.CFG.YEARS(:);
y = years(iy_all);
w = double(IN.profiles.w_hours_y(iy_all,:));  % [1 x T]

siteMask = (double(IN.sites.prov_id(:)) == pid);
sList = find(siteMask);
if isempty(sList)
    cand = struct([]);
    return;
end

nK = numel(IN.turbines.first_year(:));
rows = [];  % [sIdx, kIdx, cell_id, remFrac, Wfull, Cwind, Ewind, CFmean, LCOEwind]
for ii = 1:numel(sList)
    sIdx = sList(ii);
    cid = double(IN.sites.cell_id(sIdx));
    remFrac = max(0, 1 - used_frac_by_cell(cid));
    if remFrac <= 1e-9
        continue;
    end

    for k = 1:nK
        % 年份可用性 + 可建性
        if y < double(IN.turbines.first_year(k)), continue; end
        if isfield(IN.W,'buildableMask_year')
            if ~IN.W.buildableMask_year(sIdx,k,iy_all), continue; end
        end

        Wfull = double(IN.wind.capMax_MW_year(sIdx,k,iy_all));
        if ~isfinite(Wfull) || Wfull <= 0, continue; end

        g = double(squeeze(IN.profiles.g_pu(sIdx,k,:)))';    % [1 x T]
        Ewind = sum((Wfull .* g) .* w);                      % MWh/yr
        if Ewind < cfg.screen.minEwind_MWh, continue; end

        Cwind = double(IN.wind.C_wind_annual_year_USDyr(sIdx,k,iy_all));
        CFmean = mean(g, 'omitnan');
        LCOEwind = Cwind / max(Ewind, 1e-9);

        rows = [rows; sIdx, k, cid, remFrac, Wfull, Cwind, Ewind, CFmean, LCOEwind]; %#ok<AGROW>
    end
end

if isempty(rows)
    cand = struct([]);
    return;
end

% 三个指标筛选：低 LCOEwind、高 Ewind、高 CF
N = cfg.screen.keepN_eachMetric;
[~,i1] = sort(rows(:,9), 'ascend'); i1 = i1(1:min(N,numel(i1))); % LCOEwind
[~,i2] = sort(rows(:,7), 'descend'); i2 = i2(1:min(N,numel(i2))); % Ewind
[~,i3] = sort(rows(:,8), 'descend'); i3 = i3(1:min(N,numel(i3))); % CFmean

keep = unique([i1; i2; i3]);
rowsK = rows(keep,:);

cand = repmat(struct(), size(rowsK,1), 1);
for r = 1:size(rowsK,1)
    cand(r).sIdx = rowsK(r,1);
    cand(r).kIdx = rowsK(r,2);
    cand(r).cell_id = rowsK(r,3);
    cand(r).remFrac = rowsK(r,4);             % 该 cell 当前剩余可开发比例
    cand(r).Wfull_MW = rowsK(r,5);            % 满开发规模
    cand(r).C_wind_annual_USDyr = rowsK(r,6);
    cand(r).E_wind0_MWh = rowsK(r,7);
    cand(r).CFmean = rowsK(r,8);
    cand(r).LCOEwind0_USD_per_MWh = rowsK(r,9);
    cand(r).site_key = string(cand(r).cell_id);
    cand(r).prov_id = pid;
    cand(r).year = y;
    cand(r).use_frac = 1.0;                   % 新结构：候选包是满开发包，由 outer 的 x 缩放
end

end

%% ========================================================================
%% 局部函数 8：候选包生成包装器（当前不做 cache，保留接口）
function pkg = get_or_build_site_pkg_local(IN, cand, iy_all, cost_b, cfg)
pkg = inner_lp_site_sizing_local(IN, cand, iy_all, cost_b, cfg);
end

%% ========================================================================
%% 局部函数 9：厂址级 LP（BESS，月闭合）
function pkg = inner_lp_site_sizing_local(IN, cand, iy_all, cost_b, cfg)

T = IN.timeslice.T;
w = double(IN.profiles.w_hours_y(iy_all,:)).';  % [T x 1]
month = double(IN.timeslice.month(:));          % [T x 1]
dow = double(IN.timeslice.dow(:));

sIdx = cand.sIdx;
kIdx = cand.kIdx;
W = double(cand.Wfull_MW);

g = double(squeeze(IN.profiles.g_pu(sIdx,kIdx,:)));  % [T x 1]
Pwind = W * g;                                       % [T x 1]

ramp_rate = double(cfg.ramp_rate_site);
lambda_curt = double(cfg.lambda_curt_site_USD_per_MWh);

eta_ch = double(cost_b.eta_ch);
eta_dis = double(cost_b.eta_dis);
hB = double(cost_b.duration_h);
retain_b = 1 - double(cost_b.self_discharge_frac_per_hour);

% 决策变量：
% x = [p_out(1:T); ch(1:T); dis(1:T); soc(1:T); curt(1:T); Pb]
idx_p = 1:T;
idx_ch = T+1:2*T;
idx_dis = 2*T+1:3*T;
idx_soc = 3*T+1:4*T;
idx_curt = 4*T+1:5*T;
idx_Pb = 5*T + 1;
N = 5*T + 1;

% 目标：min BESS年化固定成本 + VOM*dis + 弃电惩罚
f = zeros(N,1);
f(idx_dis) = cost_b.VOM_USD_per_MWh .* w;
f(idx_curt) = lambda_curt .* w;
f(idx_Pb) = cost_b.fixed_annual_USD_per_MWyr;

% bounds
lb = zeros(N,1);
ub = inf(N,1);
ub(idx_p) = W;   % 平滑后出力不超过装机规模（MW）

% ---------- 等式约束 ----------
Aeq = [];
beq = [];

% 1) Hourly power balance: p + ch - dis + curt = Pwind
I = repmat((1:T)',4,1);
J = [idx_p(:); idx_ch(:); idx_dis(:); idx_curt(:)];
V = [ones(T,1); ones(T,1); -ones(T,1); ones(T,1)];
Aeq1 = sparse(I,J,V,T,N);
beq1 = Pwind;

% 2) Full-year hourly SOC recursion with cyclic year-end closure.
t = (1:T)';
t2 = [2:T, 1]';
I = repmat(t,4,1);
J = [idx_soc(t2(:))'; idx_soc(t(:))'; idx_ch(t(:))'; idx_dis(t(:))'];
J = reshape(J.',[],1);
V = [ones(T,1); -retain_b*ones(T,1); -eta_ch*ones(T,1); (1/eta_dis)*ones(T,1)];
Aeq2 = sparse(I,J,V,T,N);
beq2 = zeros(T,1);

% Project-side BESS is a short-duration smoothing device. Prevent it from
% carrying energy across long periods while preserving the full hourly path.
site_soc_blocks = build_soc_boundary_pairs_local(T, cfg.site_bess_soc_closure_hours);
if ~isempty(site_soc_blocks)
    nr = size(site_soc_blocks,1);
    Ic = repelem((1:nr)',2);
    Jc = reshape([idx_soc(site_soc_blocks(:,2))' idx_soc(site_soc_blocks(:,1))'].',[],1);
    Vc = repmat([1;-1],nr,1);
    Aeq2 = [Aeq2; sparse(Ic,Jc,Vc,nr,N)];
    beq2 = [beq2; zeros(nr,1)];
end

Aeq = [Aeq1; Aeq2];
beq = [beq1; beq2];

% ---------- 不等式约束 ----------
A = [];
b = [];

% Vectorized limits and consecutive-hour ramp constraints.
r_ch = (1:T)';
r_dis = T + (1:T)';
r_soc = 2*T + (1:T)';
r_up = 3*T + (1:T-1)';
r_dn = 3*T + (T-1) + (1:T-1)';
rows = 5*T - 2;

I = [r_ch; r_ch; r_dis; r_dis; r_soc; r_soc; r_up; r_up; r_dn; r_dn];
J = [idx_ch(:); repmat(idx_Pb,T,1); idx_dis(:); repmat(idx_Pb,T,1); ...
    idx_soc(:); repmat(idx_Pb,T,1); idx_p(2:T)'; idx_p(1:T-1)'; ...
    idx_p(1:T-1)'; idx_p(2:T)'];
V = [ones(T,1); -ones(T,1); ones(T,1); -ones(T,1); ...
    ones(T,1); -hB*ones(T,1); ones(T-1,1); -ones(T-1,1); ...
    ones(T-1,1); -ones(T-1,1)];
A = sparse(I,J,V,rows,N);
b = [zeros(3*T,1); ramp_rate*W*ones(2*(T-1),1)];

% ---------- 求解 ----------
if cfg.lp.solver == "gurobi"
    [x, fval, exitflag] = solve_lp_gurobi_local(f, A, b, Aeq, beq, lb, ub, cfg);
else
    if T >= 8000
        opt = optimoptions('linprog', 'Display', 'none', 'Algorithm', 'interior-point');
    else
        opt = optimoptions('linprog', 'Display', 'none', 'Algorithm', 'dual-simplex');
    end
    [x, fval, exitflag] = linprog(f, A, b, Aeq, beq, lb, ub, opt);
end

if exitflag <= 0
    % 返回惩罚包，避免主循环炸掉
    pkg = build_failed_pkg_local(cand, W, Pwind, w);
    pkg.inner_exitflag = exitflag;
    return;
end

p_out = x(idx_p);
ch = x(idx_ch);
dis = x(idx_dis);
soc = x(idx_soc);
curt = x(idx_curt);
Pb = x(idx_Pb);
Eb = hB * Pb;

E_wind = sum(Pwind .* w);
E_del = sum(p_out .* w);
E_curt = sum(curt .* w);

ramp_raw_1h = abs(diff(Pwind(:)));
ramp_smooth_1h = abs(diff(p_out(:)));
vol_raw_3h = movstd(Pwind(:), [2 0], 0, 'omitnan');
vol_smooth_3h = movstd(p_out(:), [2 0], 0, 'omitnan');

C_wind = double(cand.C_wind_annual_USDyr);
C_bess = double(cost_b.fixed_annual_USD_per_MWyr) * Pb + double(cost_b.VOM_USD_per_MWh) * sum(dis .* w);
C_site = C_wind + C_bess;

pkg = struct();
pkg.sIdx = sIdx;
pkg.kIdx = kIdx;
pkg.cell_id = cand.cell_id;
pkg.site_key = cand.site_key;
pkg.prov_id = cand.prov_id;
pkg.year = cand.year;

pkg.use_frac = 1.0;
pkg.W_MW = W;
pkg.Pb_MW = Pb;
pkg.Eb_MWh = Eb;

pkg.p_out_MW = p_out(:).';
pkg.p_out_pu = (p_out(:).' / max(W,1e-9));
pkg.Pwind_MW = Pwind(:).';
pkg.curt_site_MW = curt(:).';

pkg.E_wind_MWh = E_wind;
pkg.E_del_MWh = E_del;
pkg.E_curt_MWh = E_curt;
pkg.curt_rate = E_curt / max(E_wind, 1e-9);

pkg.C_wind_annual_USDyr = C_wind;
pkg.C_BESS_annual_USDyr = C_bess;
pkg.C_site_annual_USDyr = C_site;
pkg.LCOE_site_USD_per_MWh = C_site / max(E_del,1e-9);

pkg.inner_exitflag = exitflag;
pkg.inner_lp_obj = fval;
pkg.soc_profile_MWh = soc(:).';
pkg.BESS_ramp1h_raw_max_MW = max(ramp_raw_1h, [], 'omitnan');
pkg.BESS_ramp1h_after_max_MW = max(ramp_smooth_1h, [], 'omitnan');
pkg.BESS_ramp1h_reduction_MW = pkg.BESS_ramp1h_raw_max_MW - pkg.BESS_ramp1h_after_max_MW;
pkg.BESS_vol3h_raw_max_MW = max(vol_raw_3h, [], 'omitnan');
pkg.BESS_vol3h_after_max_MW = max(vol_smooth_3h, [], 'omitnan');
pkg.BESS_vol3h_reduction_MW = pkg.BESS_vol3h_raw_max_MW - pkg.BESS_vol3h_after_max_MW;
end

%% ========================================================================
%% 局部函数 10：系统级 LP（CAES，年闭合）
function [xSel, sys] = outer_lp_portfolio_vrb_h2_absorb_local( ...
    candPkgs, fixedPkgs, Etarget_MWh, h2_target, cost_b, cost_v, cost_h, ...
    used_frac_by_cell, Pdelivery_target_MW, Pabsorb_legacy_MW, prev, cfg)
% outer_lp_portfolio_vrb_h2_absorb_local
% -------------------------------------------------------------------------
% 新外层省级 LP：
%   1) 选择 offshore wind + BESS site packages；
%   2) 配置 VRB，用于 2016h 消纳窗口内的小时-跨日能量转移；
%   3) 通过月度变量配置 H2，用于月度 surplus/headroom 的跨月转移；
%   4) 不再使用系统级 ramp 触发 VRB/H2。
%
% 功率平衡：
%   Puse(t) + chV(t) - disV(t) + curt(t)
%       = Pfixed(t) + sum_j Pj(t) * x_j
%
% 消纳窗口：
% Deliverable-product mainline: no Puse <= Pabsorb constraint.
%
% H2 月度层：
%   h2_ch(m)  <= monthly_curt_before_H2(m)
%   h2_dis(m) <= monthly_headroom_before_H2(m)
%   SOC_H2 跨月循环闭合
%
% 年度目标：
%   sum_t Puse(t)*w(t) + sum_m h2_dis(m) + slack >= Etarget
% -------------------------------------------------------------------------

cfg = ensure_runtime_cfg_local(cfg);

assert(isfield(cfg,'current_w_hours'), 'cfg.current_w_hours missing.');
assert(isfield(cfg,'current_month'),   'cfg.current_month missing.');

w = double(cfg.current_w_hours(:));
month = double(cfg.current_month(:));

if ~isempty(candPkgs)
    T = numel(candPkgs(1).p_out_MW);
elseif ~isempty(fixedPkgs)
    T = numel(fixedPkgs(1).p_out_MW);
else
    xSel = zeros(0,1);
    sys = empty_sys_struct_local(numel(w));
    sys.slack_MWh = Etarget_MWh;
    return;
end

assert(numel(w)==T, 'w length mismatch.');
assert(numel(month)==T, 'month length mismatch.');
assert(numel(Pdelivery_target_MW)==T, 'Pdelivery_target_MW length mismatch.');

Pdelivery_target_MW = double(Pdelivery_target_MW(:));
Pdelivery_target_MW(~isfinite(Pdelivery_target_MW)) = 0;
Pdelivery_target_MW = max(Pdelivery_target_MW, 0);
Pshape_MW = Pdelivery_target_MW; % legacy alias
Pabsorb_legacy_MW = double(Pabsorb_legacy_MW(:));
assert(numel(Pabsorb_legacy_MW) == T, 'Pabsorb_legacy_MW length must equal T.');
% Legacy shape fields are retained only for backward-compatible diagnostics.
% Mainline uses soft hourly tracking; exact monthly load shape is sensitivity only.
Pqual_MW = zeros(T,1);

M = 12;
month_hours = accumarray(month, w, [M,1], @sum, 0);
Pdelivery_target_month_MWh = accumarray(month, Pdelivery_target_MW .* w, [M,1], @sum, 0);
assert(abs(sum(Pdelivery_target_MW .* w, 'omitnan') - double(Etarget_MWh)) <= ...
    max(1e-5, 1e-8 * max(1,double(Etarget_MWh))), ...
    'Pdelivery_target_MW weighted energy must equal Etarget_MWh.');
if cfg.absorb.enable
    Pabsorb_month_MWh = accumarray(month, Pabsorb_legacy_MW .* w, [M,1], @sum, 0);
else
    Pabsorb_month_MWh = nan(M,1); % legacy diagnostic is disabled in the deliverable-product mainline
end
peak_absorb_MW = max(Pdelivery_target_MW(:), [], 'omitnan');
assert(isfinite(peak_absorb_MW) && peak_absorb_MW > 0, ...
    '[VRB role cap] peak_absorb_MW must be positive and finite.');

% ---------- H2 monthly target: full target vs effective monthly responsibility ----------
% 说明：
% H2_target_full_MWh 是"完整月度目标"，其加总应等于年度 Etarget_MWh；
% H2_target_MWh 是"当前情景下真正启用的月度责任量"，其加总应等于
% shape_weight * Etarget_MWh，而不是 Etarget_MWh。

assert(isstruct(h2_target) && isfield(h2_target,'Etarget_month_MWh'), ...
    'h2_target.Etarget_month_MWh missing. Build h2_target before calling outer LP.');

H2_target_full_MWh = double(h2_target.Etarget_month_MWh(:));
assert(numel(H2_target_full_MWh) == M, 'H2 monthly full target must be 12x1.');

H2_target_full_MWh(~isfinite(H2_target_full_MWh)) = 0;
H2_target_full_MWh = max(H2_target_full_MWh, 0);

% --- QA 1：完整月度目标应加总回年度目标；若只有微小数值误差，则自动归一化 ---
sum_full = sum(H2_target_full_MWh, 'omitnan');
tol_full = max(1e-6, 1e-8 * max(1, double(Etarget_MWh)));

if abs(sum_full - double(Etarget_MWh)) > tol_full

    if sum_full > tol_full
        warning('[H2 target] Full monthly target sum %.6g differs from annual Etarget %.6g. Renormalizing.', ...
            sum_full, double(Etarget_MWh));

        H2_target_full_MWh = H2_target_full_MWh ./ sum_full .* double(Etarget_MWh);

    else
        warning('[H2 target] Full monthly target is zero or invalid. Falling back to month-hour allocation.');

        month_hours_safe = double(month_hours(:));
        month_hours_safe(~isfinite(month_hours_safe)) = 0;
        month_hours_safe = max(month_hours_safe, 0);

        den_hours = sum(month_hours_safe, 'omitnan');
        assert(den_hours > 0, 'month_hours has zero total; cannot rebuild H2 monthly target.');

        H2_target_full_MWh = double(Etarget_MWh) .* month_hours_safe ./ den_hours;
    end
end

sum_full = sum(H2_target_full_MWh, 'omitnan');
assert(abs(sum_full - double(Etarget_MWh)) <= max(1e-5, 1e-8 * max(1,double(Etarget_MWh))), ...
    'Full H2 monthly targets must sum to annual Etarget_MWh after normalization.');

% --- 月度责任量爬坡 ---
% shape_weight 表示"年度目标中有多少比例需要承担月度形状责任"。
% 例如 shape_weight=0.25 表示只要求 25% 的年度目标按月度形状承担责任；
% 剩余 75% 仍只受年度交付约束控制。

shape_weight = compute_h2_shape_weight_local(cfg);
shape_weight = double(shape_weight);

if ~isfinite(shape_weight)
    shape_weight = 0;
end

shape_weight = min(1, max(0, shape_weight));
beta_shape_min = 0.25;
beta_shape_max = 1.00;
if isfield(cfg,'delivery') && isfield(cfg.delivery,'beta_shape_min') && ~isempty(cfg.delivery.beta_shape_min)
    beta_shape_min = double(cfg.delivery.beta_shape_min);
elseif isfield(cfg,'h2') && isfield(cfg.h2,'beta_shape_min') && ~isempty(cfg.h2.beta_shape_min)
    beta_shape_min = double(cfg.h2.beta_shape_min); % legacy fallback
end
if isfield(cfg,'delivery') && isfield(cfg.delivery,'beta_shape_max') && ~isempty(cfg.delivery.beta_shape_max)
    beta_shape_max = double(cfg.delivery.beta_shape_max);
elseif isfield(cfg,'h2') && isfield(cfg.h2,'beta_shape_max') && ~isempty(cfg.h2.beta_shape_max)
    beta_shape_max = double(cfg.h2.beta_shape_max); % legacy fallback
end
shape_weight = min(beta_shape_max, max(beta_shape_min, shape_weight));

% --- 与 H2 start_year / enable / separate_monthly_lp 保持一致 ---
% 若 H2 未到可用年份，或外层 LP 中禁用 H2，则月度责任量也应为 0。
current_year_for_h2_target = NaN;
if isfield(cfg, 'current_year') && ~isempty(cfg.current_year)
    current_year_for_h2_target = double(cfg.current_year);
end

% beta_shape is a delivery-product responsibility and remains active even
% before H2 becomes available. H2 availability only controls H2 variables.

% 统一变量名，后面 sys 输出和诊断都用这个
h2_monthly_shape_weight = shape_weight;

% 关键：有效月度责任目标 = 完整月度目标 × 责任强度
monthly_delivery_req_MWh = h2_monthly_shape_weight .* H2_target_full_MWh;
H2_target_MWh = monthly_delivery_req_MWh; % legacy name: monthly delivery responsibility, not a hydrogen target

monthly_delivery_req_MWh(~isfinite(monthly_delivery_req_MWh)) = 0;
monthly_delivery_req_MWh = max(monthly_delivery_req_MWh, 0);
H2_target_MWh = monthly_delivery_req_MWh;

% --- QA 2：有效月度责任目标不应再加总到 Etarget，而应加总到 shape_weight * Etarget ---
sum_eff = sum(H2_target_MWh, 'omitnan');
target_eff_sum = h2_monthly_shape_weight * double(Etarget_MWh);

tol_eff = max(1e-5, 1e-8 * max(1, double(Etarget_MWh)));

assert(abs(sum_eff - target_eff_sum) <= tol_eff, ...
    'Effective H2 monthly responsibility target must sum to shape_weight * annual Etarget_MWh.');

load_share_month = H2_target_full_MWh ./ max(double(Etarget_MWh), 1e-12);
theta_load_energy = zeros(T,1);
theta_load_power = zeros(T,1);
for m = 1:M
    idx_m = find(month == m);
    shape_energy_m = Pshape_MW(idx_m) .* w(idx_m);
    den_m = sum(shape_energy_m, 'omitnan');
    if den_m <= 0
        shape_energy_m = w(idx_m);
        den_m = sum(shape_energy_m, 'omitnan');
    end
    theta_load_energy(idx_m) = shape_energy_m ./ max(den_m, 1e-12);
    theta_load_power(idx_m) = theta_load_energy(idx_m) ./ max(w(idx_m), 1e-12);
end

n = numel(candPkgs);

% ---------- fixed offshore wind + BESS packages ----------
Pf = zeros(T,1);
Cfixed_site = 0;
Cfixed_wind = 0;
Cfixed_site_bess = 0;

for i = 1:numel(fixedPkgs)
    Pf = Pf + double(fixedPkgs(i).p_out_MW(:));
    Cfixed_site = Cfixed_site + double(fixedPkgs(i).C_site_annual_USDyr);
    Cfixed_wind = Cfixed_wind + double(fixedPkgs(i).C_wind_annual_USDyr);
    Cfixed_site_bess = Cfixed_site_bess + double(fixedPkgs(i).C_BESS_annual_USDyr);
end

% ---------- candidate arrays ----------
Pmat = zeros(T,n);
Csite = zeros(n,1);
Cwind_site = zeros(n,1);
Cbess_site = zeros(n,1);
cell_id = zeros(n,1);
candidate_key = strings(n,1);

for j = 1:n
    Pmat(:,j) = double(candPkgs(j).p_out_MW(:));
    Csite(j) = double(candPkgs(j).C_site_annual_USDyr);
    Cwind_site(j) = double(candPkgs(j).C_wind_annual_USDyr);
    Cbess_site(j) = double(candPkgs(j).C_BESS_annual_USDyr);
    cell_id(j) = double(candPkgs(j).cell_id);
    candidate_key(j) = string(candPkgs(j).sIdx) + "|" + string(candPkgs(j).kIdx);
end

candidate_unique_count = numel(unique(candidate_key, 'stable'));
candidate_duplicate_count = n - candidate_unique_count;
assert(candidate_duplicate_count == 0, ...
    '[H2 gate reference] Duplicate candidate package columns found for (sIdx,kIdx).');

Pwind_gate_ref_MW = Pf + sum(Pmat, 2);
monthly_wind_gate_ref_MWh = accumarray(month, Pwind_gate_ref_MW .* w, [M,1], @sum, 0);
if sum(monthly_wind_gate_ref_MWh, 'omitnan') > 0
    wind_month_share_ref = monthly_wind_gate_ref_MWh ./ sum(monthly_wind_gate_ref_MWh, 'omitnan');
else
    wind_month_share_ref = zeros(M,1);
end
gate_net_share = wind_month_share_ref - load_share_month;
gate_deadband = double(cfg.h2.monthly_direction_gate_deadband_share);
monthly_H2_gate_type = repmat("neutral", M, 1);
monthly_H2_gate_type(gate_net_share >= gate_deadband) = "surplus";
monthly_H2_gate_type(gate_net_share <= -gate_deadband) = "deficit";

% ---------- wind capacity arrays for VRB role constraints ----------
% 目的：
% 1) VRB 功率上限需要和"累计海风装机容量"挂钩；
% 2) 累计海风装机 = fixedPkgs 中已建容量 + 本期候选包按 x 选择后的新增容量；
% 3) 这里不改变原有能量/成本计算，只为后续增加 VRB 角色约束提供 Wfixed_MW 和 Wcand_MW。

Wfixed_MW = 0.0;

if ~isempty(fixedPkgs)
    for ii_fix = 1:numel(fixedPkgs)
        Wfixed_MW = Wfixed_MW + get_pkg_w_mw_for_vrb_cap_local(fixedPkgs(ii_fix), ...
            sprintf('fixedPkgs(%d)', ii_fix));
    end
end

Wcand_MW = zeros(n,1);

if n > 0
    for jj = 1:n
        Wcand_MW(jj) = get_pkg_w_mw_for_vrb_cap_local(candPkgs(jj), ...
            sprintf('candPkgs(%d)', jj));
    end
end

assert(isfinite(Wfixed_MW) && Wfixed_MW >= 0, ...
    '[VRB role cap] Wfixed_MW is invalid.');

if n > 0
    assert(all(isfinite(Wcand_MW)) && all(Wcand_MW >= 0), ...
        '[VRB role cap] Wcand_MW contains invalid values.');
end

% ---------- previous VRB / H2 capacities ----------
Pv_prev = double(prev.vrb_P_MW);
Ev_prev = double(prev.vrb_E_MWh);
Cv_prev = double(prev.vrb_C_USDyr);

Pbs_prev = double(prev.sys_bess_P_MW);
Ebs_prev = double(prev.sys_bess_E_MWh);
Cbs_prev = double(prev.sys_bess_C_USDyr);

Ph_prev = double(prev.h2_P_MW);
Eh_prev = double(prev.h2_E_MWh);
Ch_prev = double(prev.h2_C_USDyr);

% ---------- H2 availability by year ----------
current_year = NaN;
if isfield(cfg,'current_year') && ~isempty(cfg.current_year)
    current_year = double(cfg.current_year);
end

if isfinite(current_year)
    h2_available_by_year = current_year >= double(cfg.h2.start_year);
else
    % 兼容旧调用：如果没有传 current_year，则不按年份禁用
    h2_available_by_year = true;
end

% 只有同时满足 enable=true、到达 start_year、且不是 separate_monthly_lp 模式，
% H2 才真正进入外层 LP。
h2_active_in_outer = logical(cfg.h2.enable) && ...
                     h2_available_by_year && ...
                     ~logical(cfg.h2.separate_monthly_lp);

% ---------- decision variables ----------
% z = [
%   x(1:n);
%   Puse/Pdel(1:T);
%   chBS(1:T);
%   disBS(1:T);
%   socBS(1:T);
%   chV(1:T);
%   disV(1:T);
%   socV(1:T);
%   curt(1:T);
%   Pbs_add;
%   Ebs_add;
%   Pv_add;
%   Ev_add;
%   dev_pos(1:T);
%   dev_neg(1:T);
%   P_final(1:T);              % reuses legacy Pcredit slot
%   h2_ch(1:12);
%   h2_dis(1:12);
%   h2_soc(1:12);
%   Ph_add;
%   Eh_add;
%   E_month(1:12);
%   mdef_soft(1:12);
%   slack
% ]

idx_x = 1:n;

base = n;
idx_puse = base + (1:T);
idx_chbs  = base + T + (1:T);
idx_disbs = base + 2*T + (1:T);
idx_socbs = base + 3*T + (1:T);
idx_chv   = base + 4*T + (1:T);
idx_disv  = base + 5*T + (1:T);
idx_socv  = base + 6*T + (1:T);
idx_curt  = base + 7*T + (1:T);

idx_Pbs_add = base + 8*T + 1;
idx_Ebs_add = base + 8*T + 2;
idx_Pv_add  = base + 8*T + 3;
idx_Ev_add  = base + 8*T + 4;

base2 = base + 8*T + 4;
idx_dev_pos = base2 + (1:T);
idx_dev_neg = base2 + T + (1:T);
idx_shape_over = idx_dev_pos;   % legacy slot reused: P_final above delivery target
idx_shape_short = idx_dev_neg;  % legacy slot reused: P_final below delivery target

base3 = base2 + 2*T;
idx_pcredit = base3 + (1:T);
idx_credit_gap = base3 + T + (1:T);
idx_pfinal = idx_pcredit;

base4 = base3 + 2*T;
idx_hch  = base4 + (1:M);
idx_hdis = base4 + M + (1:M);
idx_hsoc = base4 + 2*M + (1:M);

% 月度目标软缺口：
% Puse_m - H2_charge_m + H2_discharge_m + mdef_m >= H2_target_m

idx_emonth = base4 + 3*M + (1:M);
idx_mdef_soft = base4 + 4*M + (1:M);
idx_mdef = idx_mdef_soft; % legacy index alias

idx_Ph_add = base4 + 5*M + 1;
idx_Eh_add = base4 + 5*M + 2;
idx_slack  = base4 + 5*M + 3;

% 年度最终交付超过软上限的部分：
% excess_overcap >= max(E_final - (1+cap_frac)*Etarget, 0)
idx_excess = base4 + 5*M + 4;
idx_shape_quality_slack = base4 + 5*M + 5;

N = idx_shape_quality_slack;

% ---------- objective ----------
f = zeros(N,1);

if n > 0
    f(idx_x) = Csite;
end

lambda_curt   = double(cfg.delivery.lambda_curtail_USD_per_MWh);
lambda_credit_gap = double(cfg.delivery.lambda_credit_gap_USD_per_MWh);
M_slack       = double(cfg.M_slack_USD_per_MWh);
lambda_excess = double(cfg.delivery.lambda_excess_overcap_USD_per_MWh);

% System BESS and VRB variable operation cost
f(idx_disbs) = double(cost_b.VOM_USD_per_MWh) .* w;
f(idx_disv) = double(cost_v.VOM_USD_per_MWh) .* w;

% 系统小时弃风惩罚：
% 注意：H2_charge 不再被视为"减少小时弃风"，因为 H2 充电来自月度交付富余；
% 它会从最终交付中扣除，不能同时减少弃风惩罚。
f(idx_curt) = lambda_curt .* w;
f(idx_credit_gap) = 0;
f(idx_hch)  = 0;

% H2 variable operation cost
f(idx_hdis) = f(idx_hdis) + double(cost_h.VOM_USD_per_MWh);

% VRB incremental capacity cost
f(idx_Pbs_add) = double(cost_b.fixed_annual_USD_per_MWyr);
f(idx_Ebs_add) = double(cost_b.energy_annual_USD_per_MWhyr);
f(idx_Pv_add) = double(cost_v.fixed_annual_USD_per_MWyr);
f(idx_Ev_add) = double(cost_v.energy_annual_USD_per_MWhyr);

shape_penalty_scale = 1;
if cfg.delivery.scale_shape_penalty_by_beta
    shape_penalty_scale = h2_monthly_shape_weight;
end
if cfg.delivery.enforce_hourly_shape_exact
    f(idx_shape_short) = 0;
    f(idx_shape_over) = 0;
else
    f(idx_shape_short) = shape_penalty_scale .* ...
        double(cfg.delivery.lambda_shape_short_USD_per_MWh) .* w;
    f(idx_shape_over) = shape_penalty_scale .* ...
        double(cfg.delivery.lambda_shape_over_USD_per_MWh) .* w;
end

% QA：VRB 功率/能量成本必须同时进入目标函数
assert(isfinite(f(idx_Pv_add)) && f(idx_Pv_add) > 0, ...
    '[VRB OBJ QA] f(idx_Pv_add) invalid. VRB power annual cost not in objective.');

assert(isfinite(f(idx_Ev_add)) && f(idx_Ev_add) > 0, ...
    '[VRB OBJ QA] f(idx_Ev_add) invalid. VRB energy annual cost not in objective.');

if f(idx_Pv_add) < 15000
    warning(['[VRB OBJ QA] VRB power annual cost in objective is only %.2f USD/MWyr. ', ...
             'Check power_capex_2025_USD_per_MW and annualize_storage_cost_simple.'], ...
             f(idx_Pv_add));
end

% H2 incremental capacity cost
f(idx_Ph_add) = double(cost_h.fixed_annual_USD_per_MWyr);
f(idx_Eh_add) = double(cost_h.energy_annual_USD_per_MWhyr);

% 月度目标软缺口惩罚：
% 有效惩罚 = 基准惩罚 × 月度责任强度。
% 月度责任强度优先来自 h2_target.monthly_shape_weight，
% 该权重推荐由省-年海风渗透率 rho 驱动。
lambda_mdef_base = double(cfg.delivery.lambda_monthly_deficit_USD_per_MWh);

% h2_monthly_shape_weight already stores the binding beta_shape used in
% H2_target_MWh; do not overwrite it with an unclamped diagnostic value.

% % 如果 H2 尚未开放，则月度责任不应强迫风电按月度形状超配
% if ~h2_active_in_outer
%     h2_monthly_shape_weight = 0;
% end
% 
% lambda_mdef_eff = lambda_mdef_base * h2_monthly_shape_weight;

% 注意：
% 这里不再用 shape_weight 缩放惩罚价格。
% shape_weight 已经体现在 H2_target_MWh = shape_weight * H2_target_full_MWh 中。
% 否则会出现"目标量变小 + 惩罚也变小"的双重削弱。
if shape_weight > 1e-9
    lambda_mdef_eff = lambda_mdef_base;
else
    lambda_mdef_eff = 0;
end

f(idx_mdef_soft) = lambda_mdef_eff;

% 年度不足目标 slack：高惩罚
f(idx_slack) = M_slack;

% 年度超过软上限的超额量：中等惩罚
% 注意这里是正成本，不是负收益。
f(idx_excess) = lambda_excess;
f(idx_shape_quality_slack) = 0;

% ---------- bounds ----------
lb = zeros(N,1);
ub = inf(N,1);

if n > 0
    ub(idx_x) = 1.0;
end

% Puse is the pre-H2 usable-wind profile. The delivery target is not a hard upper bound.
ub(idx_puse) = inf;
ub(idx_pcredit) = inf;
ub(idx_credit_gap) = 0;
if cfg.delivery.enforce_hourly_shape_exact
    ub(idx_shape_short) = 0;
    ub(idx_shape_over) = 0;
end
ub(idx_shape_quality_slack) = 0;

if ~cfg.sys_bess.enabled
    ub(idx_chbs) = 0;
    ub(idx_disbs) = 0;
    ub(idx_socbs) = 0;
    ub(idx_Pbs_add) = 0;
    ub(idx_Ebs_add) = 0;
end

if cfg.vrb.enable_power_cap && any(cfg.vrb.cap_basis == ["peak_absorb","peak_shape"])
    phi_vrb = double(cfg.vrb.power_cap_frac_of_peak_absorb);
    ub_Pv_add_role = max(0, phi_vrb * peak_absorb_MW - Pv_prev);
    ub(idx_Pv_add) = min(ub(idx_Pv_add), ub_Pv_add_role);
end

% mdef 是月度目标软缺口，最大不需要超过该月目标。
% 这样即使 H2 未开放、mdef 无惩罚，LP 也不会出现无界可行方向。
ub(idx_mdef_soft) = monthly_delivery_req_MWh;

% H2 是否真正进入外层 LP：
% 若未到 start_year，或 enable=false，或 separate_monthly_lp=true，
% 则禁用 H2 充放电、SOC 和新增容量。
if ~h2_active_in_outer
    ub(idx_hch)    = 0;
    ub(idx_hdis)   = 0;
    ub(idx_hsoc)   = 0;
    ub(idx_Ph_add) = 0;
    ub(idx_Eh_add) = 0;
end

if h2_active_in_outer && cfg.h2.enable_monthly_direction_gate
    for m = 1:M
        if monthly_H2_gate_type(m) == "surplus"
            ub(idx_hdis(m)) = 0;
        elseif monthly_H2_gate_type(m) == "deficit"
            ub(idx_hch(m)) = 0;
        else
            ub(idx_hch(m)) = 0;
            ub(idx_hdis(m)) = 0;
        end
    end
end

all_idx = [idx_x(:); idx_puse(:); idx_chbs(:); idx_disbs(:); idx_socbs(:); ...
    idx_chv(:); idx_disv(:); idx_socv(:); idx_curt(:); idx_Pbs_add; idx_Ebs_add; ...
    idx_Pv_add; idx_Ev_add; idx_dev_pos(:); idx_dev_neg(:); idx_pcredit(:); ...
    idx_credit_gap(:); idx_hch(:); idx_hdis(:); idx_hsoc(:); idx_emonth(:); ...
    idx_mdef_soft(:); idx_Ph_add; idx_Eh_add; idx_slack; idx_excess; idx_shape_quality_slack];
assert(numel(unique(all_idx)) == numel(all_idx) && max(all_idx) == N, ...
    'Outer LP variable indices overlap or do not cover 1:N.');

% % H2 是否启用：
% % enable=false 时，只禁用 H2 充放电与容量；
% % 月度缺口 mdef 仍保留，保证模型不会因为月度目标不可达而 infeasible。
% if ~isfield(cfg,'h2') || ~isfield(cfg.h2,'enable') || ~cfg.h2.enable
%     ub(idx_hch) = 0;
%     ub(idx_hdis) = 0;
%     ub(idx_hsoc) = 0;
%     ub(idx_Ph_add) = 0;
%     ub(idx_Eh_add) = 0;
% end

% ---------- equality constraints ----------
Aeq = [];
beq = [];

% 1) hourly balance:
% Pdel + chBS + chV + curt - disBS - disV - Pmat*x = Pf
Aeq_balance = sparse(T,N);
Aeq_balance(:,idx_puse) = speye(T);
Aeq_balance(:,idx_chbs) = speye(T);
Aeq_balance(:,idx_disbs) = -speye(T);
Aeq_balance(:,idx_chv) = speye(T);
Aeq_balance(:,idx_disv) = -speye(T);
Aeq_balance(:,idx_curt) = speye(T);
Aeq_balance(:,idx_x) = -sparse(Pmat);
beq_balance = Pf;

% 2) System BESS SOC recursion, fixed incremental duration, and daily closure
eta_bs_ch = sqrt(double(cfg.sys_bess.RTE));
eta_bs_dis = sqrt(double(cfg.sys_bess.RTE));
retain_bs = 1 - double(cost_b.self_discharge_frac_per_hour);

rows = T;
t1 = (1:T)';
t2 = [2:T,1]';
I = repmat(t1,4,1);
J = [idx_socbs(t2)'; idx_socbs(t1)'; idx_chbs(t1)'; idx_disbs(t1)'];
J = reshape(J.',[],1);
V = [ones(T,1); -retain_bs*ones(T,1); -eta_bs_ch*ones(T,1); (1/eta_bs_dis)*ones(T,1)];
beq_bs = zeros(T,1);

rows = rows + 1;
I = [I; rows; rows]; %#ok<AGROW>
J = [J; idx_Ebs_add; idx_Pbs_add]; %#ok<AGROW>
V = [V; 1; -double(cfg.sys_bess.duration_h)]; %#ok<AGROW>
beq_bs(rows,1) = 0;

bess_soc_closure_blocks = zeros(0,2);
if cfg.sys_bess.enable_daily_soc_closure
    bess_soc_closure_blocks = build_soc_boundary_pairs_local(T, cfg.sys_bess.soc_closure_hours);
    for iblk = 1:size(bess_soc_closure_blocks,1)
        t_start = bess_soc_closure_blocks(iblk,1);
        t_end   = bess_soc_closure_blocks(iblk,2);
        rows = rows + 1;
        I = [I; rows; rows]; %#ok<AGROW>
        J = [J; idx_socbs(t_end); idx_socbs(t_start)]; %#ok<AGROW>
        V = [V; 1; -1]; %#ok<AGROW>
        beq_bs(rows,1) = 0;
    end
end

Aeq_bess = sparse(I,J,V,rows,N);

% 3) VRB monthly SOC recursion and monthly closure
eta_v_ch  = double(cost_v.eta_ch);
eta_v_dis = double(cost_v.eta_dis);
retain_v = 1 - double(cost_v.self_discharge_frac_per_hour);

rows = T;
t1 = (1:T)';
t2 = [2:T,1]';
I = repmat(t1,4,1);
J = [idx_socv(t2)'; idx_socv(t1)'; idx_chv(t1)'; idx_disv(t1)'];
J = reshape(J.',[],1);
V = [ones(T,1); -retain_v*ones(T,1); -eta_v_ch*ones(T,1); (1/eta_v_dis)*ones(T,1)];
beq_v = zeros(T,1);

vrb_soc_closure_blocks = zeros(0,2);
if isfield(cfg,'vrb') && isfield(cfg.vrb,'enable_72h_soc_closure') && cfg.vrb.enable_72h_soc_closure
    vrb_soc_closure_blocks = build_soc_boundary_pairs_local(T, cfg.vrb.soc_closure_hours);
    for iblk = 1:size(vrb_soc_closure_blocks,1)
        t_start = vrb_soc_closure_blocks(iblk,1);
        t_end   = vrb_soc_closure_blocks(iblk,2);
        rows = rows + 1;
        I = [I; rows; rows]; %#ok<AGROW>
        J = [J; idx_socv(t_end); idx_socv(t_start)]; %#ok<AGROW>
        V = [V; 1; -1]; %#ok<AGROW>
        beq_v(rows,1) = 0;
    end
end

Aeq_vrb = sparse(I,J,V,rows,N);

% 3) H2 monthly SOC cyclic recursion
eta_h_ch  = double(cost_h.eta_ch);
eta_h_dis = double(cost_h.eta_dis);

sd_h = 0;
if isfield(cost_h, 'self_discharge_frac_per_hour')
    sd_h = double(cost_h.self_discharge_frac_per_hour);
end

rows = 0;
I = [];
J = [];
V = [];
beq_h = [];

for m = 1:M
    m2 = m + 1;
    if m == M
        m2 = 1;
    end

    loss_m = 1 - (1 - sd_h)^max(month_hours(m), 0);

    % soc(m2) - (1-loss)*soc(m) - eta_ch*hch + hdis/eta_dis = 0
    rows = rows + 1;

    I = [I, rows, rows, rows, rows]; %#ok<AGROW>
    J = [J, idx_hsoc(m2), idx_hsoc(m), idx_hch(m), idx_hdis(m)]; %#ok<AGROW>
    V = [V, 1, -(1-loss_m), -eta_h_ch, 1/eta_h_dis]; %#ok<AGROW>
    beq_h(rows,1) = 0;
end

Aeq_h2 = sparse(I,J,V,rows,N);

% Deliverable-product curve and monthly energy accounting.
rows = 0;
I = [];
J = [];
V = [];
beq_product = [];
for m = 1:M
    idx_m = find(month == m);
    if cfg.delivery.enforce_hourly_shape_exact
        anchor_t = idx_m(end);
        idx_shape = idx_m(idx_m ~= anchor_t);

        % Legacy sensitivity: exact monthly load-shaped product.
        for q = 1:numel(idx_shape)
            t = idx_shape(q);
            rows = rows + 1;
            I = [I, rows, rows]; %#ok<AGROW>
            J = [J, idx_pfinal(t), idx_emonth(m)]; %#ok<AGROW>
            V = [V, 1, -theta_load_power(t)]; %#ok<AGROW>
            beq_product(rows,1) = 0;
        end
    else
        % Mainline: softly track the annual load-shaped delivery target.
        for q = 1:numel(idx_m)
            t = idx_m(q);
            rows = rows + 1;
            I = [I, rows, rows, rows]; %#ok<AGROW>
            J = [J, idx_pfinal(t), idx_shape_short(t), idx_shape_over(t)]; %#ok<AGROW>
            V = [V, 1, 1, -1]; %#ok<AGROW>
            beq_product(rows,1) = Pdelivery_target_MW(t);
        end
    end

    % E_month(m) == sum(P_final(t in month m) * w(t)).
    rows = rows + 1;
    I = [I, rows]; J = [J, idx_emonth(m)]; V = [V, 1]; %#ok<AGROW>
    for q = 1:numel(idx_m)
        t = idx_m(q);
        I = [I, rows]; J = [J, idx_pfinal(t)]; V = [V, -w(t)]; %#ok<AGROW>
    end
    beq_product(rows,1) = 0;

    % E_month(m) == monthly Puse - H2 charge + H2 discharge.
    rows = rows + 1;
    I = [I, rows, rows, rows]; %#ok<AGROW>
    J = [J, idx_emonth(m), idx_hch(m), idx_hdis(m)]; %#ok<AGROW>
    V = [V, 1, 1, -1]; %#ok<AGROW>
    for q = 1:numel(idx_m)
        t = idx_m(q);
        I = [I, rows]; J = [J, idx_puse(t)]; V = [V, -w(t)]; %#ok<AGROW>
    end
    beq_product(rows,1) = 0;
end
Aeq_product = sparse(I,J,V,rows,N);

Aeq = [Aeq_balance; Aeq_bess; Aeq_vrb; Aeq_h2; Aeq_product];
beq = [beq_balance; beq_bs; beq_v; beq_h; beq_product];
assert(numel(f) == N && numel(lb) == N && numel(ub) == N, ...
    'Outer LP f/lb/ub length mismatch.');
assert(size(Aeq,2) == N, 'Outer LP Aeq column count mismatch.');

% ---------- inequality constraints ----------
I = [];
J = [];
V = [];
bb = [];
rows = 0;

% 0) System BESS power / energy limits:
% chBS <= Pbs_prev + Pbs_add
% disBS <= Pbs_prev + Pbs_add
% socBS <= Ebs_prev + Ebs_add
for t = 1:T
    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_chbs(t), idx_Pbs_add]; V = [V, 1, -1]; %#ok<AGROW>
    bb(rows,1) = Pbs_prev;

    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_disbs(t), idx_Pbs_add]; V = [V, 1, -1]; %#ok<AGROW>
    bb(rows,1) = Pbs_prev;

    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_socbs(t), idx_Ebs_add]; V = [V, 1, -1]; %#ok<AGROW>
    bb(rows,1) = Ebs_prev;
end

if cfg.sys_bess.enable_throughput_cap
    Ncycle_year_bs = double(cfg.sys_bess.max_cycles_per_day) * 365;
    if Ncycle_year_bs > 0
        rows = rows + 1;
        I = [I, repmat(rows,1,T), rows]; %#ok<AGROW>
        J = [J, reshape(idx_chbs,1,[]), idx_Ebs_add]; %#ok<AGROW>
        V = [V, reshape(w,1,[]), -Ncycle_year_bs]; %#ok<AGROW>
        bb(rows,1) = Ncycle_year_bs * Ebs_prev;

        rows = rows + 1;
        I = [I, repmat(rows,1,T), rows]; %#ok<AGROW>
        J = [J, reshape(idx_disbs,1,[]), idx_Ebs_add]; %#ok<AGROW>
        V = [V, reshape(w,1,[]), -Ncycle_year_bs]; %#ok<AGROW>
        bb(rows,1) = Ncycle_year_bs * Ebs_prev;
    end
end

% 1) VRB power / energy limits:
% chV <= Pv_prev + Pv_add
% disV <= Pv_prev + Pv_add
% socV <= Ev_prev + Ev_add
for t = 1:T
    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_chv(t), idx_Pv_add]; V = [V, 1, -1]; %#ok<AGROW>
    bb(rows,1) = Pv_prev;

    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_disv(t), idx_Pv_add]; V = [V, 1, -1]; %#ok<AGROW>
    bb(rows,1) = Pv_prev;

    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_socv(t), idx_Ev_add]; V = [V, 1, -1]; %#ok<AGROW>
    bb(rows,1) = Ev_prev;
end

% 2) VRB duration bounds
dur_min = double(cfg.vrb.duration_min_h);
dur_max = double(cfg.vrb.duration_max_h);

% 防止 VRB 被优化成"只有功率、没有能量容量"
if ~isfinite(dur_min) || dur_min <= 0
    if isfield(cost_v,'duration_h') && isfinite(cost_v.duration_h) && cost_v.duration_h > 0
        dur_min = double(cost_v.duration_h);
    else
        dur_min = 8;
    end
end

if isfinite(dur_max) && dur_max > 0
    % Ev_total <= dur_max * Pv_total
    % Ev_add - dur_max*Pv_add <= dur_max*Pv_prev - Ev_prev
    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_Ev_add, idx_Pv_add]; V = [V, 1, -dur_max]; 
    bb(rows,1) = dur_max * Pv_prev - Ev_prev;
end

if isfinite(dur_min) && dur_min > 0
    % Ev_total >= dur_min * Pv_total
    % -Ev_add + dur_min*Pv_add <= Ev_prev - dur_min*Pv_prev
    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_Ev_add, idx_Pv_add]; V = [V, -1, dur_min]; 
    bb(rows,1) = Ev_prev - dur_min * Pv_prev;
end

% 2b) VRB role power cap: Pv_total <= phi_vrb * Wwind_total
% -------------------------------------------------------------------------
% 物理含义：
% VRB 是系统侧日内/跨日消纳窗口调节资源，不能无限扩张成"所有超窗电量"的唯一吸收器。
%
% 约束形式：
% Pv_prev + Pv_add <= phi * (Wfixed_MW + sum_j Wcand_MW(j) * x_j)
%
% 整理为 linprog 的 A*x <= b：
% Pv_add - phi * sum_j Wcand_MW(j)*x_j <= phi*Wfixed_MW - Pv_prev
%
% 为避免历史已有 VRB 已经超过角色上限导致模型不可行，采用"增量安全写法"：
% RHS = max(0, phi*Wfixed_MW - Pv_prev)
% 即：若历史 VRB 已偏大，不强制退役，但限制新增 VRB 只能随新增风电按比例增长。
% -------------------------------------------------------------------------

if isfield(cfg,'vrb') && isfield(cfg.vrb,'enable_power_cap') && cfg.vrb.enable_power_cap && ...
        isfield(cfg.vrb,'cap_basis') && cfg.vrb.cap_basis == "wind_capacity"

    % 先统一 I/J/V 为行向量，避免 MATLAB horzcat 方向错误
    I = reshape(I, 1, []);
    J = reshape(J, 1, []);
    V = reshape(V, 1, []);
    bb = bb(:);

    phi_vrb = double(cfg.vrb.power_cap_frac_of_wind);

    assert(isfinite(phi_vrb) && phi_vrb >= 0, ...
        'cfg.vrb.power_cap_frac_of_wind must be a nonnegative finite scalar.');

    rhs_vrb_role = max(0, phi_vrb * Wfixed_MW - Pv_prev);

    rows = rows + 1;

    % + Pv_add
    I = [I, rows];
    J = [J, idx_Pv_add];
    V = [V, 1];

    % - phi * sum(Wcand_j * x_j)
    if n > 0
        jj_use = find(Wcand_MW(:) > 0);

        if ~isempty(jj_use)
            I_add = repmat(rows, 1, numel(jj_use));
            J_add = reshape(idx_x(jj_use), 1, []);
            V_add = reshape(-phi_vrb .* Wcand_MW(jj_use), 1, []);

            assert(numel(I_add) == numel(J_add) && numel(J_add) == numel(V_add), ...
                '[VRB role cap] I/J/V added vectors have inconsistent lengths.');

            I = [I, I_add];
            J = [J, J_add];
            V = [V, V_add];
        end
    end

    bb(rows,1) = rhs_vrb_role;
end

% 2c) VRB annual throughput cap
% -------------------------------------------------------------------------
% 物理含义：
% VRB 可以高频循环，但不能在代表周权重放大后被模型当作"无限循环设备"使用。
%
% 约束形式：
% sum_t chV(t) * w(t) <= Ncycle_year * Ev_total
% sum_t disV(t) * w(t) <= Ncycle_year * Ev_total
%
% Ev_total = Ev_prev + Ev_add
% Ncycle_year = max_cycles_per_day * 365
%
% 整理为：
% sum_t chV(t)*w(t) - Ncycle_year*Ev_add <= Ncycle_year*Ev_prev
% sum_t disV(t)*w(t) - Ncycle_year*Ev_add <= Ncycle_year*Ev_prev
% -------------------------------------------------------------------------

if isfield(cfg,'vrb') && isfield(cfg.vrb,'enable_throughput_cap') && cfg.vrb.enable_throughput_cap

    % 先统一 I/J/V 为行向量，避免 horzcat 方向错误
    I = reshape(I, 1, []);
    J = reshape(J, 1, []);
    V = reshape(V, 1, []);
    bb = bb(:);

    max_cycles_per_day = double(cfg.vrb.max_cycles_per_day);
    assert(isfinite(max_cycles_per_day) && max_cycles_per_day >= 0, ...
        'cfg.vrb.max_cycles_per_day must be a nonnegative finite scalar.');

    Ncycle_year = max_cycles_per_day * 365;

    if Ncycle_year > 0

        w_row = reshape(double(w), 1, []);
        idx_chv_row  = reshape(idx_chv, 1, []);
        idx_disv_row = reshape(idx_disv, 1, []);

        assert(numel(w_row) == T, ...
            '[VRB throughput cap] length(w) must equal T.');
        assert(numel(idx_chv_row) == T && numel(idx_disv_row) == T, ...
            '[VRB throughput cap] idx_chv / idx_disv length must equal T.');

        % ---- annual charge throughput cap ----
        rows = rows + 1;

        I_add = [repmat(rows, 1, T), rows];
        J_add = [idx_chv_row, idx_Ev_add];
        V_add = [w_row, -Ncycle_year];

        assert(numel(I_add) == numel(J_add) && numel(J_add) == numel(V_add), ...
            '[VRB throughput cap: charge] I/J/V added vectors have inconsistent lengths.');

        I = [I, I_add];
        J = [J, J_add];
        V = [V, V_add];

        bb(rows,1) = Ncycle_year * Ev_prev;

        % ---- annual discharge throughput cap ----
        rows = rows + 1;

        I_add = [repmat(rows, 1, T), rows];
        J_add = [idx_disv_row, idx_Ev_add];
        V_add = [w_row, -Ncycle_year];

        assert(numel(I_add) == numel(J_add) && numel(J_add) == numel(V_add), ...
            '[VRB throughput cap: discharge] I/J/V added vectors have inconsistent lengths.');

        I = [I, I_add];
        J = [J, J_add];
        V = [V, V_add];

        bb(rows,1) = Ncycle_year * Ev_prev;
    end
end

% 2d) Hourly product support; H2 discharge follows the product shape.
for t = 1:T
    m = month(t);
    rows = rows + 1;
    I = [I, rows, rows, rows]; %#ok<AGROW>
    J = [J, idx_pfinal(t), idx_puse(t), idx_hdis(m)]; %#ok<AGROW>
    V = [V, 1, -1, -theta_load_power(t)]; %#ok<AGROW>
    bb(rows,1) = 0;
end

% 2e) Annual curtailment-rate cap:
% sum(curt*w) <= epsilon * sum((Pfixed + Pmat*x)*w).
if cfg.delivery.enable_curtailment_cap
    eps_curt = double(cfg.delivery.curtailment_cap_frac);
    rows = rows + 1;
    for t = 1:T
        I = [I, rows]; J = [J, idx_curt(t)]; V = [V, w(t)]; %#ok<AGROW>
    end
    if n > 0 && eps_curt > 0
        Ecand_j_MWh = (w(:).' * Pmat).';
        jj_use = find(Ecand_j_MWh ~= 0);
        for q = 1:numel(jj_use)
            j = jj_use(q);
            I = [I, rows]; J = [J, idx_x(j)]; V = [V, -eps_curt * Ecand_j_MWh(j)]; %#ok<AGROW>
        end
    end
    bb(rows,1) = eps_curt * sum(Pf(:) .* w(:), 'omitnan');
end

% 3) H2 monthly deviation source/sink constraints:
% H2_charge_m 不能超过该月已经进入消纳窗口的 Puse_m。
% 注意：这里不强行写 hch <= max(Puse_m - target_m,0)，因为 max 会引入非线性/互补条件。
% 但在目标函数中，H2_charge 会减少最终交付且有容量成本，因此模型只会在需要跨月转移时充电。
for m = 1:M
    idx_m = find(month == m);

    % H2 charge cannot exceed real wind energy after hourly storage.
    rows = rows + 1;
    I = [I, rows]; J = [J, idx_hch(m)]; V = [V, 1]; 
    for q = 1:numel(idx_m)
        t = idx_m(q);
        I = [I, rows]; J = [J, idx_puse(t)]; V = [V, -w(t)]; 
    end
    bb(rows,1) = 0;

    % H2 discharge can only contribute to the final monthly product.
    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_hdis(m), idx_emonth(m)]; V = [V, 1, -1]; 
    bb(rows,1) = 0;
end

% 4) Monthly credited delivery target after H2:
% credited_m = sum_t (Pdel(t) - dev_pos(t))*w(t) + hdis(m)
% credited_m + mdef(m) >= H2_target(m)
%
% 等价写成：
% -sum_t Puse(t)*w(t) + sum_t dev_pos(t)*w(t) - hdis(m) - mdef(m) <= -H2_target(m)
for m = 1:M
    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_emonth(m), idx_mdef_soft(m)]; V = [V, -1, -1];
    bb(rows,1) = -monthly_delivery_req_MWh(m);
end

% 5) H2 power and energy limits
for m = 1:M
    mh = max(month_hours(m), 1e-9);

    % hch(m) <= Ph_total * month_hours
    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_hch(m), idx_Ph_add]; V = [V, 1, -mh];
    bb(rows,1) = mh * Ph_prev;

    % hdis(m) <= Ph_total * month_hours
    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_hdis(m), idx_Ph_add]; V = [V, 1, -mh]; 
    bb(rows,1) = mh * Ph_prev;

    % hsoc(m) <= Eh_total
    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_hsoc(m), idx_Eh_add]; V = [V, 1, -1]; 
    bb(rows,1) = Eh_prev;
end

% The monthly H2 discharge is distributed to hourly final-product power
% using theta_load_power [1/hour], so theta_load_power*hdis has units MW.
if cfg.h2.enforce_implied_hourly_dis_power_cap
    for t = 1:T
        m = month(t);
        rows = rows + 1;
        I = [I, rows, rows]; J = [J, idx_hdis(m), idx_Ph_add]; %#ok<AGROW>
        V = [V, theta_load_power(t), -1]; %#ok<AGROW>
        bb(rows,1) = Ph_prev;
    end
end

% 6) H2 duration lower bound:
% Eh_total >= duration_min_h * Ph_total
duration_min_h = double(cfg.h2.duration_min_h);
if isfinite(duration_min_h) && duration_min_h > 0
    rows = rows + 1;
    I = [I, rows, rows]; J = [J, idx_Eh_add, idx_Ph_add]; V = [V, -1, duration_min_h]; 
    bb(rows,1) = Eh_prev - duration_min_h * Ph_prev;
end

% 7a) Annual final delivery lower target after H2:
% Credited shaped delivery excludes positive deviation above Pshape.
% H2 discharge can fill shaped-delivery deficits.
% H2 charge is not subtracted here because its source is dev_pos, already excluded.
% sum_t (Pdel-dev_pos)*w + sum_m hdis + slack >= Etarget
% 写成 <= 形式：
% -sum_t Puse*w + sum_t dev_pos*w - sum_m hdis - slack <= -Etarget
rows = rows + 1;
for m = 1:M
    I = [I, rows]; J = [J, idx_emonth(m)]; V = [V, -1]; 
end
I = [I, rows]; J = [J, idx_slack]; V = [V, -1]; 
bb(rows,1) = -Etarget_MWh;

% 7c) Annual physical final delivery soft upper bound after H2:
% E_final <= (1 + cap_frac) * Etarget + excess_overcap
% 即：
% sum_t Puse*w - sum_m hch + sum_m hdis - excess_overcap <= E_upper
excess_cap_frac = double(cfg.delivery.excess_cap_frac);
E_upper_soft_MWh = (1 + excess_cap_frac) * double(Etarget_MWh);

if cfg.delivery.enable_excess_cap
    rows = rows + 1;
    for m = 1:M
        I = [I, rows]; J = [J, idx_emonth(m)]; V = [V, 1]; 
    end
    I = [I, rows]; J = [J, idx_excess]; V = [V, -1]; 
    bb(rows,1) = E_upper_soft_MWh;
else
    ub(idx_excess) = 0;
end

% 8) cell budget
if n > 0
    [ucell,~,gid] = unique(cell_id, 'stable');

    for rr = 1:numel(ucell)
        rows = rows + 1;
        cid = ucell(rr);
        rem = max(0, 1 - used_frac_by_cell(cid));

        idx_this = find(gid == rr);
        for jj = idx_this(:).'
            I = [I, rows]; J = [J, idx_x(jj)]; V = [V, 1]; %#ok<AGROW>
        end

        bb(rows,1) = rem;
    end
end

A = sparse(I,J,V,rows,N);
b = bb;
assert(size(A,2) == N, 'Outer LP A column count mismatch.');

% ---------- solve ----------
% opt = optimoptions('linprog', ...
%     'Display', 'none', ...
%     'Algorithm', 'dual-simplex');
% 
% [z, fval, exitflag] = linprog(f, A, b, Aeq, beq, lb, ub, opt);
% 
% if exitflag <= 0
%     warning('outer_lp_portfolio_vrb_h2_absorb_local failed. exitflag=%d', exitflag);
% 
%     xSel = zeros(n,1);
%     sys = empty_sys_struct_local(T);
%     sys.exitflag = exitflag;
%     return;
% end

% ---------- solve ----------
% 将索引集中保存，便于失败时诊断约束残差
IDX = struct();
IDX.idx_x       = idx_x;
IDX.idx_puse    = idx_puse;
IDX.idx_chbs    = idx_chbs;
IDX.idx_disbs   = idx_disbs;
IDX.idx_socbs   = idx_socbs;
IDX.idx_chv     = idx_chv;
IDX.idx_disv    = idx_disv;
IDX.idx_socv    = idx_socv;
IDX.idx_curt    = idx_curt;
IDX.idx_Pbs_add = idx_Pbs_add;
IDX.idx_Ebs_add = idx_Ebs_add;
IDX.idx_Pv_add  = idx_Pv_add;
IDX.idx_Ev_add  = idx_Ev_add;
IDX.idx_dev_pos = idx_dev_pos;
IDX.idx_dev_neg = idx_dev_neg;
IDX.idx_shape_over = idx_shape_over;
IDX.idx_shape_short = idx_shape_short;
IDX.idx_pcredit = idx_pcredit;
IDX.idx_pfinal  = idx_pfinal;
IDX.idx_credit_gap = idx_credit_gap;
IDX.idx_hch     = idx_hch;
IDX.idx_hdis    = idx_hdis;
IDX.idx_hsoc    = idx_hsoc;
IDX.idx_mdef    = idx_mdef;
IDX.idx_mdef_soft = idx_mdef_soft;
IDX.idx_emonth  = idx_emonth;
IDX.idx_Ph_add  = idx_Ph_add;
IDX.idx_Eh_add  = idx_Eh_add;
IDX.idx_slack   = idx_slack;
IDX.idx_excess  = idx_excess;
IDX.idx_shape_quality_slack = idx_shape_quality_slack;
IDX.T = T;
IDX.M = M;
IDX.N = N;

% ---------- LP debug meta ----------
% 注意：
% current_year/current_iy_all 是主函数年循环里的变量，
% 在 local function outer_lp_portfolio_vrb_h2_absorb_local 内部不可直接访问。
% 因此这里统一从 cfg.current_* 字段读取。

lpmeta = struct();

if isfield(cfg, 'current_year') && ~isempty(cfg.current_year)
    lpmeta.current_year = double(cfg.current_year);
else
    lpmeta.current_year = NaN;
end

if isfield(cfg, 'current_iy_all') && ~isempty(cfg.current_iy_all)
    lpmeta.current_iy_all = double(cfg.current_iy_all);
else
    lpmeta.current_iy_all = NaN;
end

if isfield(cfg, 'current_pid') && ~isempty(cfg.current_pid)
    lpmeta.pid = double(cfg.current_pid);
else
    lpmeta.pid = NaN;
end

if isfield(cfg, 'current_prov_name') && ~isempty(cfg.current_prov_name)
    lpmeta.prov_name = string(cfg.current_prov_name);
else
    lpmeta.prov_name = "unknown";
end

lpmeta.nCand = n;
lpmeta.Etarget_MWh = double(Etarget_MWh);
lpmeta.Edelivery_target_MWh = sum(Pdelivery_target_MW(:) .* w(:), 'omitnan');
lpmeta.Pf_energy_MWh = sum(Pf(:) .* w(:), 'omitnan');
lpmeta.Pf_peak_MW = max(Pf(:), [], 'omitnan');
lpmeta.Pdelivery_target_peak_MW = max(Pdelivery_target_MW(:), [], 'omitnan');

[z, fval, exitflag, lpout, solve_diag] = solve_outer_lp_robust_local( ...
    f, A, b, Aeq, beq, lb, ub, cfg, lpmeta);

if exitflag <= 0

    msg = "";
    if isstruct(lpout) && isfield(lpout,'message') && ~isempty(lpout.message)
        msg = string(lpout.message);
    end

    warning('outer_lp_portfolio_vrb_h2_absorb_local failed. exitflag=%d. message=%s', ...
        exitflag, msg);

    fail_diag = struct();

    if isfield(cfg,'lp') && isfield(cfg.lp,'debug_on_fail') && cfg.lp.debug_on_fail
        fail_diag = diagnose_outer_lp_failure_local( ...
            f, A, b, Aeq, beq, lb, ub, IDX, ...
            w, month, Pf, Pmat, Pdelivery_target_MW, ...
            H2_target_MWh, Etarget_MWh, E_upper_soft_MWh, ...
            prev, cfg, lpmeta, z, solve_diag);
    end

    xSel = zeros(n,1);
    sys = empty_sys_struct_local(T);

    % ---------- solver metadata: failed case ----------
    sys.solver_failed = true;
    sys.exitflag = double(exitflag);
    sys.outer_exitflag = double(exitflag);
    sys.outer_solver_tag = "failed";
    sys.outer_solver_used_fallback = false;
    sys.outer_solver_tried_fallback = false;
    sys.outer_solver_n_trials = NaN;

    if isstruct(solve_diag)
        if isfield(solve_diag,'trials') && istable(solve_diag.trials)
            sys.outer_solver_n_trials = height(solve_diag.trials);
            if height(solve_diag.trials) >= 2
                sys.outer_solver_tried_fallback = true;
            end
        elseif isfield(solve_diag,'n_trials')
            sys.outer_solver_n_trials = double(solve_diag.n_trials);
            sys.outer_solver_tried_fallback = double(solve_diag.n_trials) >= 2;
        end

        if isfield(solve_diag,'used_fallback')
            sys.outer_solver_used_fallback = logical(solve_diag.used_fallback);
        end
    end

    sys.lp_output = lpout;
    sys.lp_solve_diag = solve_diag;
    sys.lp_failure_diag = fail_diag;

    % 失败时给一个保守缺口估计，避免后续 summary 报错。
    sys.slack_MWh = max(0, double(Etarget_MWh) - sum(max(Pf,0).*w));

    return;
end

% ---------- parse solution ----------
xSel = zeros(n,1);
if n > 0
    xSel = z(idx_x);
    xSel(xSel < cfg.tiny_x) = 0;
    % ============================================================
    % DEBUG: annual slack diagnosis
    % ============================================================
    if isfield(cfg,'debug_slack') && cfg.debug_slack
    
        do_slack_debug = true;
    
        if isfield(cfg,'debug_supply_prov') && ~isempty(cfg.debug_supply_prov) && ...
                isfield(cfg,'current_prov_name')
            do_slack_debug = any(strcmpi(string(cfg.current_prov_name), string(cfg.debug_supply_prov)));
        end
    
        if do_slack_debug && isfield(cfg,'debug_supply_years') && ~isempty(cfg.debug_supply_years)
            do_slack_debug = any(double(current_year) == double(cfg.debug_supply_years(:)));
        end
    
        if do_slack_debug
    
            Puse_dbg = z(idx_puse);
            hch_dbg  = z(idx_hch);
            hdis_dbg = z(idx_hdis);
    
            E_puse_dbg_MWh = sum(Puse_dbg(:) .* w(:), 'omitnan');
            E_hch_dbg_MWh  = sum(hch_dbg(:), 'omitnan');
            E_hdis_dbg_MWh = sum(hdis_dbg(:), 'omitnan');
    
            E_final_dbg_MWh = E_puse_dbg_MWh - E_hch_dbg_MWh + E_hdis_dbg_MWh;
    
            slack_lp_MWh = z(idx_slack);
            excess_lp_MWh = z(idx_excess);
    
            annual_balance_gap_MWh = E_final_dbg_MWh + slack_lp_MWh - double(Etarget_MWh);
    
            x_dbg = z(idx_x);
            ubx_dbg = ub(idx_x);
    
            n_x_pos = sum(x_dbg > cfg.tiny_x);
            n_x_at_ub = sum(abs(x_dbg - ubx_dbg) <= 1e-7 .* max(1, abs(ubx_dbg)));
            n_x_has_room = sum(x_dbg < ubx_dbg - 1e-7 .* max(1, abs(ubx_dbg)));
    
            fprintf('\n[SLACK DEBUG] %s %d\n', string(cfg.current_prov_name), current_year);
            fprintf('solver exitflag = %g\n', exitflag);
            if exist('solve_diag','var') && isstruct(solve_diag)
                if isfield(solve_diag,'success_algorithm')
                    fprintf('solver algorithm = %s, used_fallback = %d, n_trials = %.0f\n', ...
                        string(solve_diag.success_algorithm), ...
                        logical(solve_diag.used_fallback), ...
                        double(solve_diag.n_trials));
                end
            end
    
            fprintf('Etarget          = %.6f TWh\n', double(Etarget_MWh)/1e6);
            fprintf('E_puse           = %.6f TWh\n', E_puse_dbg_MWh/1e6);
            fprintf('E_h2_charge      = %.6f TWh\n', E_hch_dbg_MWh/1e6);
            fprintf('E_h2_discharge   = %.6f TWh\n', E_hdis_dbg_MWh/1e6);
            fprintf('E_final          = %.6f TWh\n', E_final_dbg_MWh/1e6);
            fprintf('slack_lp         = %.6f TWh\n', slack_lp_MWh/1e6);
            fprintf('excess_lp        = %.6f TWh\n', excess_lp_MWh/1e6);
            fprintf('annual gap E_final + slack - Etarget = %.6e MWh\n', annual_balance_gap_MWh);
    
            fprintf('f(idx_slack)     = %.6g USD/MWh\n', f(idx_slack));
            fprintf('f(idx_excess)    = %.6g USD/MWh\n', f(idx_excess));
    
            fprintf('x count: positive=%d, at_ub=%d, has_room=%d, n=%d\n', ...
                n_x_pos, n_x_at_ub, n_x_has_room, numel(x_dbg));
    
            if numel(x_dbg) > 0
                T_xdbg = table( ...
                    (1:numel(x_dbg))', ...
                    x_dbg(:), ...
                    ubx_dbg(:), ...
                    f(idx_x(:)), ...
                    'VariableNames', {'j','x','ub_x','f_x_USDyr'} ...
                );
                disp(T_xdbg);
            end
    
            % 关键 QA：如果 slack 很大但 slack 惩罚很小，说明目标函数索引或默认参数有问题。
            if slack_lp_MWh > 1e-3 && f(idx_slack) < 1e4
                warning('[SLACK DEBUG] slack is positive but f(idx_slack)=%.6g is too low. Check slack penalty assignment.', ...
                    f(idx_slack));
            end
        end
    end
end

Puse = z(idx_puse);
chBS  = z(idx_chbs);
disBS = z(idx_disbs);
socBS = z(idx_socbs);
chV  = z(idx_chv);
disV = z(idx_disv);
socV = z(idx_socv);
curt = z(idx_curt);

Pbs_add = z(idx_Pbs_add);
Ebs_add = z(idx_Ebs_add);
Pv_add = z(idx_Pv_add);
Ev_add = z(idx_Ev_add);
P_final = z(idx_pfinal);
Pcredit = P_final; % legacy alias; no separate credit mechanism remains.
credit_gap = z(idx_credit_gap);
shape_short = z(idx_shape_short);
shape_over = z(idx_shape_over);
dev_pos = shape_over;   % legacy alias
dev_neg = shape_short;  % legacy alias

hch  = z(idx_hch);
hdis = z(idx_hdis);
hsoc = z(idx_hsoc);
E_month = z(idx_emonth);
mdef = z(idx_mdef_soft);

Ph_add = z(idx_Ph_add);
Eh_add = z(idx_Eh_add);
slack  = z(idx_slack);

excess_overcap = z(idx_excess);
shape_quality_slack = z(idx_shape_quality_slack);

Pbs = Pbs_prev + Pbs_add;
Ebs = Ebs_prev + Ebs_add;
Pv = Pv_prev + Pv_add;
Ev = Ev_prev + Ev_add;
Ph = Ph_prev + Ph_add;
Eh = Eh_prev + Eh_add;
H2_dis_implied_MW = theta_load_power(:) .* hdis(month(:));
H2_dis_implied_peak_MW = max(H2_dis_implied_MW, [], 'omitnan');
H2_dis_power_violation_MW = max(0, H2_dis_implied_peak_MW - Ph);

monthly_curt_before_H2 = accumarray(month, curt .* w, [M,1], @sum, 0);
monthly_puse_MWh       = accumarray(month, Puse .* w, [M,1], @sum, 0);
monthly_pcredit_MWh    = E_month; % legacy alias for final product energy
monthly_dev_pos_MWh    = accumarray(month, dev_pos .* w, [M,1], @sum, 0);
monthly_dev_neg_MWh    = accumarray(month, dev_neg .* w, [M,1], @sum, 0);
monthly_credit_direct_MWh = max(E_month - hdis, 0);
monthly_uncredited_MWh = hch;
monthly_pqual_MWh = accumarray(month, Pqual_MW .* w, [M,1], @sum, 0);
monthly_credit_gap_MWh = mdef;
monthly_headroom_before_H2 = max(0, Pdelivery_target_month_MWh - monthly_puse_MWh);

% H2 现在不是"消耗弃风"的后处理，而是把部分月度 Puse 转为跨月交付。
% 因此最终交付必须扣除 H2_charge，避免同一度电既算直接交付又算制氢。
monthly_direct_after_H2_MWh = monthly_puse_MWh - hch;
monthly_physical_final_after_H2_MWh = E_month;
monthly_credit_final_after_H2_MWh = E_month;

monthly_curt_after_H2 = monthly_curt_before_H2;
monthly_headroom_after_H2 = max(0, Pdelivery_target_month_MWh - monthly_credit_final_after_H2_MWh);
monthly_surplus_before_H2_MWh = max(monthly_puse_MWh - monthly_delivery_req_MWh, 0);
monthly_deficit_before_H2_MWh = max(monthly_delivery_req_MWh - monthly_puse_MWh, 0);
monthly_net_H2_MWh = hdis - hch;

E_physical_direct_MWh = sum(Puse .* w);
E_credit_direct_MWh   = sum(monthly_direct_after_H2_MWh);
E_qual_MWh            = 0;
CreditGap_MWh         = sum(mdef);
E_h2_charge_MWh    = sum(hch);
E_h2_dis_MWh       = sum(hdis);
E_physical_final_MWh = sum(E_month);
E_credit_final_MWh   = sum(E_month);
E_del_vrb_MWh      = E_physical_direct_MWh;
E_del_total_MWh    = sum(E_month);

ShapeShort_MWh = sum(shape_short(:) .* w(:), 'omitnan');
ShapeOver_MWh = sum(shape_over(:) .* w(:), 'omitnan');
ShapeAbsDev_MWh = ShapeShort_MWh + ShapeOver_MWh;
ShapeShortRate = ShapeShort_MWh / max(double(Etarget_MWh), 1e-9);
ShapeOverRate = ShapeOver_MWh / max(double(Etarget_MWh), 1e-9);
ShapeAbsDevRate = ShapeAbsDev_MWh / max(double(Etarget_MWh), 1e-9);
HourlyCoverageScoreRaw = sum(min(P_final(:), Pdelivery_target_MW(:)) .* w(:), 'omitnan') / ...
    max(double(Etarget_MWh), 1e-9);
HourlyCoverageScore = min(HourlyCoverageScoreRaw, 1);
HourlyMatchingScore = 1 - ShapeShortRate;

E_curt_before_H2_MWh = sum(monthly_curt_before_H2);
E_curt_after_H2_MWh  = sum(monthly_curt_after_H2);

% monthly_curt_after_H2 = max(0, monthly_curt_before_H2 - hch);
% monthly_headroom_after_H2 = max(0, monthly_headroom_before_H2 - hdis);
% 
% E_del_vrb_MWh = sum(Puse .* w);
% E_h2_dis_MWh  = sum(hdis);
% E_del_total_MWh = E_del_vrb_MWh + E_h2_dis_MWh;
% 
% E_curt_before_H2_MWh = sum(monthly_curt_before_H2);
% E_curt_after_H2_MWh  = sum(monthly_curt_after_H2);

% ---------- cost ----------
Cnew_site = sum(Csite .* xSel);
Cnew_wind = sum(Cwind_site .* xSel);
Cnew_site_bess = sum(Cbess_site .* xSel);

C_bess_sys_add = ...
    double(cost_b.fixed_annual_USD_per_MWyr) * Pbs_add + ...
    double(cost_b.energy_annual_USD_per_MWhyr) * Ebs_add + ...
    double(cost_b.VOM_USD_per_MWh) * sum(disBS .* w);

C_bess_sys_total = Cbs_prev + C_bess_sys_add;

C_vrb_add = ...
    double(cost_v.fixed_annual_USD_per_MWyr) * Pv_add + ...
    double(cost_v.energy_annual_USD_per_MWhyr) * Ev_add + ...
    double(cost_v.VOM_USD_per_MWh) * sum(disV .* w);

C_vrb_total = Cv_prev + C_vrb_add;

C_h2_add = ...
    double(cost_h.fixed_annual_USD_per_MWyr) * Ph_add + ...
    double(cost_h.energy_annual_USD_per_MWhyr) * Eh_add + ...
    double(cost_h.VOM_USD_per_MWh) * sum(hdis, 'omitnan');

C_h2_total = Ch_prev + C_h2_add;

Ctotal = Cfixed_site + Cnew_site + C_bess_sys_total + C_vrb_total + C_h2_total;
C_invest_oper_annual_USDyr = Ctotal;
C_wind_annual_USDyr = Cfixed_wind + Cnew_wind;
C_site_BESS_annual_USDyr = Cfixed_site_bess + Cnew_site_bess;
C_sys_BESS_annual_USDyr = C_bess_sys_total;
C_VRB_annual_USDyr = C_vrb_total;
C_H2_annual_USDyr = C_h2_total;
C_BESS_total_annual_USDyr = C_site_BESS_annual_USDyr + C_sys_BESS_annual_USDyr;
BESS_project_P_MW = 0;
BESS_project_E_MWh = 0;
for ibess = 1:numel(fixedPkgs)
    if isfield(fixedPkgs(ibess),'Pb_MW'), BESS_project_P_MW = BESS_project_P_MW + double(fixedPkgs(ibess).Pb_MW); end
    if isfield(fixedPkgs(ibess),'Eb_MWh'), BESS_project_E_MWh = BESS_project_E_MWh + double(fixedPkgs(ibess).Eb_MWh); end
end
for ibess = 1:numel(candPkgs)
    if isfield(candPkgs(ibess),'Pb_MW'), BESS_project_P_MW = BESS_project_P_MW + double(candPkgs(ibess).Pb_MW) * xSel(ibess); end
    if isfield(candPkgs(ibess),'Eb_MWh'), BESS_project_E_MWh = BESS_project_E_MWh + double(candPkgs(ibess).Eb_MWh) * xSel(ibess); end
end
C_curtail_annual_USDyr = lambda_curt * E_curt_before_H2_MWh;
C_credit_gap_annual_USDyr = lambda_credit_gap * CreditGap_MWh;
C_monthly_deficit_annual_USDyr = lambda_mdef_eff * sum(mdef, 'omitnan');
C_slack_energy_annual_USDyr = M_slack * slack;
C_shape_quality_slack_annual_USDyr = 0;
C_excess_overcap_annual_USDyr = lambda_excess * excess_overcap;
C_shape_dev_legacy_annual_USDyr = 0;
Penalty_shape_short_unscaled_USDyr = double(cfg.delivery.lambda_shape_short_USD_per_MWh) * ShapeShort_MWh;
Penalty_shape_over_unscaled_USDyr = double(cfg.delivery.lambda_shape_over_USD_per_MWh) * ShapeOver_MWh;
Penalty_shape_total_unscaled_USDyr = Penalty_shape_short_unscaled_USDyr + Penalty_shape_over_unscaled_USDyr;
Penalty_shape_short_USDyr = shape_penalty_scale * Penalty_shape_short_unscaled_USDyr;
Penalty_shape_over_USDyr = shape_penalty_scale * Penalty_shape_over_unscaled_USDyr;
Penalty_shape_total_USDyr = Penalty_shape_short_USDyr + Penalty_shape_over_USDyr;
Penalty_shape_total_scaled_USDyr = Penalty_shape_total_USDyr;
Penalty_curtail_USDyr = C_curtail_annual_USDyr;
Penalty_monthly_deficit_USDyr = C_monthly_deficit_annual_USDyr;
Penalty_slack_USDyr = C_slack_energy_annual_USDyr;
Penalty_excess_USDyr = C_excess_overcap_annual_USDyr;
Penalty_anti_cycling_USDyr = 0;
Penalty_total_USDyr = Penalty_curtail_USDyr + Penalty_monthly_deficit_USDyr + ...
    Penalty_slack_USDyr + Penalty_excess_USDyr + Penalty_anti_cycling_USDyr + ...
    Penalty_shape_total_USDyr;
C_penalty_total_annual_USDyr = Penalty_total_USDyr;
C_objective_annual_USDyr = C_invest_oper_annual_USDyr + C_penalty_total_annual_USDyr;

% ---------- output ----------
sys = struct();

% ---------- solver metadata ----------
sys.solver_failed = false;
sys.outer_exitflag = double(exitflag);
sys.outer_solver_tag = "";
sys.outer_solver_used_fallback = false;
sys.outer_solver_tried_fallback = false;
sys.outer_solver_n_trials = NaN;
sys.lp_solve_diag = solve_diag;

if isstruct(solve_diag)

    if isfield(solve_diag,'success_algorithm') && ~isempty(solve_diag.success_algorithm)
        sys.outer_solver_tag = string(solve_diag.success_algorithm);
    end

    if isfield(solve_diag,'used_fallback')
        sys.outer_solver_used_fallback = logical(solve_diag.used_fallback);
    end

    if isfield(solve_diag,'n_trials')
        sys.outer_solver_n_trials = double(solve_diag.n_trials);
    end

    if isfield(solve_diag,'trials') && istable(solve_diag.trials)
        sys.outer_solver_n_trials = height(solve_diag.trials);
        sys.outer_solver_tried_fallback = height(solve_diag.trials) >= 2;
    else
        sys.outer_solver_tried_fallback = sys.outer_solver_n_trials >= 2;
    end
end

sys.exitflag = exitflag;
sys.obj = fval;

sys.P_preH2_MW = Puse(:).';
sys.Puse_MW = Puse(:).';       % legacy alias
sys.Pdel_preH2_MW = Puse(:).';
sys.P_final_MW = P_final(:).';
sys.Pdel_MW = P_final(:).';    % final deliverable product
sys.Pdel_final_MW = P_final(:).';
sys.Pcredit_MW = P_final(:).'; % legacy alias only
sys.Pqual_MW = zeros(1,T);     % disabled legacy mechanism
sys.credit_gap_MW = credit_gap(:).';
sys.Pshape_MW = Pshape_MW(:).';
sys.Pdelivery_target_MW = Pdelivery_target_MW(:).';
if cfg.absorb.enable
    sys.Pabsorb_MW = Pabsorb_legacy_MW(:).';
else
    sys.Pabsorb_MW = nan(1,T); % legacy diagnostic disabled in the deliverable-product mainline
end
sys.absorb = struct('enabled',logical(cfg.absorb.enable));
sys.curt_sys_MW = curt(:).';

sys.E_del_vrb_MWh = E_del_vrb_MWh;
sys.E_del_direct_MWh = E_credit_direct_MWh;
sys.E_h2_charge_MWh = E_h2_charge_MWh;
sys.E_del_h2_MWh = E_h2_dis_MWh;
sys.E_del_MWh = E_del_total_MWh;
sys.E_del_final_MWh = E_del_total_MWh;
sys.E_preH2_MWh = E_physical_direct_MWh;
sys.E_final_MWh = E_del_total_MWh;
sys.E_del_direct_after_H2_MWh = sum(monthly_credit_direct_MWh, 'omitnan');

sys.E_physical_direct_MWh = E_physical_direct_MWh;
sys.E_physical_final_MWh = E_physical_final_MWh;
sys.E_credit_direct_MWh = E_credit_direct_MWh;
sys.E_credit_final_MWh = E_credit_final_MWh;
sys.E_physical_final_over_Etarget = E_physical_final_MWh / max(double(Etarget_MWh), 1e-9);
sys.E_credit_final_over_Etarget = E_credit_final_MWh / max(double(Etarget_MWh), 1e-9);
sys.Equal_MWh = E_qual_MWh;
sys.Equal_over_Etarget = E_qual_MWh / max(double(Etarget_MWh), 1e-9);
sys.E_credit_final_over_Equal = E_credit_final_MWh / max(E_qual_MWh, 1e-9);
sys.Uncredited_MWh = E_h2_charge_MWh;
sys.UncreditedRatio = sys.Uncredited_MWh / max(double(Etarget_MWh), 1e-9);
sys.CreditGap_MWh = CreditGap_MWh;
sys.CreditGapRatio_to_Etarget = CreditGap_MWh / max(double(Etarget_MWh), 1e-9);
sys.CreditGapRatio_to_Equal = CreditGap_MWh / max(E_qual_MWh, 1e-9);
sys.ShapeQualitySlack_MWh = shape_quality_slack;
sys.ExcessPhysical_MWh = max(0, E_physical_final_MWh - double(Etarget_MWh));
sys.ExcessCredit_MWh = max(0, E_credit_final_MWh - double(Etarget_MWh));

sys.E_curt_before_H2_MWh = E_curt_before_H2_MWh;
sys.E_curt_MWh = E_curt_after_H2_MWh;
sys.slack_MWh = slack;
sys.AnnualTargetSlack_MWh = slack;
sys.AnnualTargetViolation_MWh = max(0, double(Etarget_MWh) - E_del_total_MWh - slack);
sys.MonthlyDeficit_MWh = sum(mdef, 'omitnan');
sys.MonthlyDeficitRate = sys.MonthlyDeficit_MWh / max(double(Etarget_MWh), eps);
sys.slack_energy_MWh = slack;
sys.shape_quality_slack_MWh = shape_quality_slack;

EwindAvail_MWh = sum((Pf(:) + Pmat * xSel(:)) .* w(:), 'omitnan');
CurtailmentRate = E_curt_before_H2_MWh / max(EwindAvail_MWh, 1e-9);

sys.delivery = struct();
sys.delivery.mode = string(cfg.delivery.mode);
sys.delivery.shape_type = string(cfg.delivery.shape_type);
sys.delivery.Pshape_MW = Pshape_MW(:).';
sys.delivery.P_final_MW = P_final(:).';
sys.delivery.shape_short_MW = shape_short(:).';
sys.delivery.shape_over_MW = shape_over(:).';
sys.delivery.theta_load_month_hour = theta_load_energy(:).';
sys.delivery.theta_load_power_per_MWh = theta_load_power(:).';
sys.delivery.load_share_month = load_share_month(:).';
sys.delivery.beta_shape = h2_monthly_shape_weight;
sys.delivery.monthly_shape_weight = h2_monthly_shape_weight;
sys.delivery.monthly_delivery_req_MWh = monthly_delivery_req_MWh(:).';
sys.delivery.monthly_shape_driver = string(cfg.delivery.monthly_shape_driver);
sys.delivery.beta_shape_min = beta_shape_min;
sys.delivery.beta_shape_max = beta_shape_max;
sys.delivery.lambda_monthly_deficit_USD_per_MWh = lambda_mdef_base;
sys.delivery.Pqual_MW = zeros(1,T);
sys.delivery.Pcredit_MW = P_final(:).'; % legacy alias only
sys.delivery.credit_gap_MW = credit_gap(:).';
sys.delivery.Eshape_MWh = sum(Pshape_MW(:) .* w(:), 'omitnan');
sys.delivery.Equal_MWh = E_qual_MWh;
sys.delivery.dev_pos_MW = dev_pos(:).';
sys.delivery.dev_neg_MW = dev_neg(:).';
sys.delivery.E_dev_pos_MWh = sum(dev_pos(:) .* w(:), 'omitnan');
sys.delivery.E_dev_neg_MWh = sum(dev_neg(:) .* w(:), 'omitnan');
sys.delivery.ShapeDevPos_MWh = sys.delivery.E_dev_pos_MWh;
sys.delivery.ShapeDevNeg_MWh = sys.delivery.E_dev_neg_MWh;
sys.delivery.ShapeDevAbs_MWh = sys.delivery.E_dev_pos_MWh + sys.delivery.E_dev_neg_MWh;
sys.delivery.ShapeDevNet_MWh = sys.delivery.E_dev_pos_MWh - sys.delivery.E_dev_neg_MWh;
sys.delivery.ShapeDevPos_TWh = sys.delivery.E_dev_pos_MWh / 1e6;
sys.delivery.ShapeDevNeg_TWh = sys.delivery.E_dev_neg_MWh / 1e6;
sys.delivery.ShapeDevAbs_TWh = sys.delivery.ShapeDevAbs_MWh / 1e6;
sys.delivery.ShapeDevNet_TWh = sys.delivery.ShapeDevNet_MWh / 1e6;
sys.delivery.ShapeDevPosRatio = sys.delivery.ShapeDevPos_MWh / max(double(Etarget_MWh), 1e-9);
sys.delivery.ShapeDevNegRatio = sys.delivery.ShapeDevNeg_MWh / max(double(Etarget_MWh), 1e-9);
sys.delivery.ShapeDevAbsRatio = sys.delivery.ShapeDevAbs_MWh / max(double(Etarget_MWh), 1e-9);
sys.delivery.ShapeDevNetRatio = sys.delivery.ShapeDevNet_MWh / max(double(Etarget_MWh), 1e-9);
sys.delivery.ShapeDevPosRatio_Post = sys.delivery.ShapeDevPosRatio;
sys.delivery.ShapeDevNegRatio_Post = sys.delivery.ShapeDevNegRatio;
sys.delivery.ShapeDevAbsRatio_Post = sys.delivery.ShapeDevAbsRatio;
sys.delivery.ShapeDevNetRatio_Post = sys.delivery.ShapeDevNetRatio;
sys.delivery.ShapeShort_MWh = ShapeShort_MWh;
sys.delivery.ShapeOver_MWh = ShapeOver_MWh;
sys.delivery.ShapeAbsDev_MWh = ShapeAbsDev_MWh;
sys.delivery.ShapeShortRate = ShapeShortRate;
sys.delivery.ShapeOverRate = ShapeOverRate;
sys.delivery.ShapeAbsDevRate = ShapeAbsDevRate;
sys.delivery.HourlyCoverageScoreRaw = HourlyCoverageScoreRaw;
sys.delivery.HourlyCoverageScore = HourlyCoverageScore;
sys.delivery.HourlyMatchingScore = HourlyMatchingScore;
sys.delivery.Penalty_shape_short_USDyr = Penalty_shape_short_USDyr;
sys.delivery.Penalty_shape_over_USDyr = Penalty_shape_over_USDyr;
sys.delivery.Penalty_shape_total_USDyr = Penalty_shape_total_USDyr;
sys.delivery.Penalty_shape_total_scaled_USDyr = Penalty_shape_total_scaled_USDyr;
sys.delivery.Penalty_shape_total_unscaled_USDyr = Penalty_shape_total_unscaled_USDyr;
sys.delivery.Penalty_shape_USD_per_MWh_target = Penalty_shape_total_USDyr / max(double(Etarget_MWh), 1e-9);
sys.delivery.ShapeCreditMinFrac = double(cfg.delivery.shape_credit_min_frac);
sys.delivery.ShapeQualitySlack_MWh = shape_quality_slack;
sys.delivery.ShapeQualitySlackRatio = shape_quality_slack / max(double(Etarget_MWh), 1e-9);
sys.delivery.EwindAvail_MWh = EwindAvail_MWh;
sys.delivery.Ecurt_MWh = E_curt_before_H2_MWh;
sys.delivery.CurtailmentRate = CurtailmentRate;
sys.delivery.CurtailmentCapFrac = double(cfg.delivery.curtailment_cap_frac);
sys.delivery.LambdaCurtail_USD_MWh = double(cfg.delivery.lambda_curtail_USD_per_MWh);
sys.delivery.dev_pos_cap_frac = double(cfg.delivery.dev_pos_cap_frac);
sys.delivery.enable_dev_pos_cap = logical(cfg.delivery.enable_dev_pos_cap);
sys.delivery.max_dev_pos_over_pshape = max(dev_pos(:) ./ max(Pshape_MW(:), 1e-9), [], 'omitnan');
sys.ShapeDevPos_MWh = sys.delivery.ShapeDevPos_MWh;
sys.ShapeDevNeg_MWh = sys.delivery.ShapeDevNeg_MWh;
sys.ShapeDevAbs_MWh = sys.delivery.ShapeDevAbs_MWh;
sys.ShapeDevNet_MWh = sys.delivery.ShapeDevNet_MWh;
sys.ShapeDevPos_TWh = sys.delivery.ShapeDevPos_TWh;
sys.ShapeDevNeg_TWh = sys.delivery.ShapeDevNeg_TWh;
sys.ShapeDevAbs_TWh = sys.delivery.ShapeDevAbs_TWh;
sys.ShapeDevNet_TWh = sys.delivery.ShapeDevNet_TWh;
sys.ShapeDevPosRatio = sys.delivery.ShapeDevPosRatio;
sys.ShapeDevNegRatio = sys.delivery.ShapeDevNegRatio;
sys.ShapeDevAbsRatio = sys.delivery.ShapeDevAbsRatio;
sys.ShapeDevNetRatio = sys.delivery.ShapeDevNetRatio;
sys.ShapeShort_MWh = ShapeShort_MWh;
sys.ShapeOver_MWh = ShapeOver_MWh;
sys.ShapeAbsDev_MWh = ShapeAbsDev_MWh;
sys.ShapeShortRate = ShapeShortRate;
sys.ShapeOverRate = ShapeOverRate;
sys.ShapeAbsDevRate = ShapeAbsDevRate;
sys.HourlyCoverageScoreRaw = HourlyCoverageScoreRaw;
sys.HourlyCoverageScore = HourlyCoverageScore;
sys.HourlyMatchingScore = HourlyMatchingScore;

% 年度目标与超额统计
sys.Etarget_MWh = double(Etarget_MWh);

sys.E_final_MWh = E_del_total_MWh;
sys.Excess_MWh = max(0, E_del_total_MWh - double(Etarget_MWh));
sys.ExcessRatio = sys.Excess_MWh / max(double(Etarget_MWh), 1e-9);
sys.excess_cap_frac = double(cfg.delivery.excess_cap_frac);
sys.ExcessCapFrac = sys.excess_cap_frac;
sys.excess_cap_MWh  = double(cfg.delivery.excess_cap_frac) * double(Etarget_MWh);

% 所有年度超额电量：E_final - Etarget
sys.excess_MWh = sys.Excess_MWh;
sys.excess_ratio = sys.ExcessRatio;

% 超过软上限的部分，由 LP 内生变量给出
sys.excess_overcap_MWh = max(0, excess_overcap);
sys.ExcessOverCap_MWh = sys.excess_overcap_MWh;
sys.excess_overcap_ratio = sys.excess_overcap_MWh / max(double(Etarget_MWh), 1e-9);

% 记录 H2 是否真正进入外层 LP
sys.H2_start_year = double(cfg.h2.start_year);
sys.H2_active_in_outer = logical(h2_active_in_outer);
sys.H2_available_by_year = logical(h2_available_by_year);
sys.lambda_mdef_effective_USD_per_MWh = double(lambda_mdef_eff);
sys.lambda_excess_USD_per_MWh = double(lambda_excess);
sys.LambdaExcessOverCap_USD_MWh = double(lambda_excess);

sys.H2_monthly_shape_weight = double(h2_monthly_shape_weight);
sys.lambda_mdef_base_USD_per_MWh = double(lambda_mdef_base);

sys.H2_shape_weight = shape_weight;
sys.H2_target_full_annual_MWh = sum(H2_target_full_MWh);
sys.H2_target_effective_annual_MWh = sum(H2_target_MWh);

if isstruct(h2_target)
    if isfield(h2_target, 'monthly_shape_driver')
        sys.H2_monthly_shape_driver = string(h2_target.monthly_shape_driver);
    else
        sys.H2_monthly_shape_driver = "";
    end

    if isfield(h2_target, 'rho_py')
        sys.H2_rho_py = double(h2_target.rho_py);
    else
        sys.H2_rho_py = NaN;
    end

    if isfield(h2_target, 'rho_source')
        sys.H2_rho_source = string(h2_target.rho_source);
    else
        sys.H2_rho_source = "";
    end

    if isfield(h2_target, 'rho_shape_start')
        sys.H2_rho_shape_start = double(h2_target.rho_shape_start);
    else
        sys.H2_rho_shape_start = NaN;
    end

    if isfield(h2_target, 'rho_shape_full')
        sys.H2_rho_shape_full = double(h2_target.rho_shape_full);
    else
        sys.H2_rho_shape_full = NaN;
    end
else
    sys.H2_monthly_shape_driver = "";
    sys.H2_rho_py = NaN;
    sys.H2_rho_source = "";
    sys.H2_rho_shape_start = NaN;
    sys.H2_rho_shape_full = NaN;
end


sys.monthly = struct();
sys.monthly.month = (1:M).';
sys.monthly.month_hours = month_hours;
sys.monthly.Pabsorb_MWh = Pabsorb_month_MWh;
sys.monthly.Puse_MWh = monthly_puse_MWh;
sys.monthly.monthly_Puse_MWh = monthly_puse_MWh;
sys.monthly.Pdel_MWh = E_month;
sys.monthly.E_month_MWh = E_month;
sys.monthly.monthly_delivery_req_MWh = monthly_delivery_req_MWh;
sys.monthly.monthly_deficit_MWh = mdef;
sys.monthly.monthly_deficit_rate = sum(mdef, 'omitnan') / max(double(Etarget_MWh), eps);
sys.monthly.load_share_month = load_share_month;
sys.monthly.beta_shape = h2_monthly_shape_weight;
sys.monthly.Pshape_MWh = Pdelivery_target_month_MWh; % legacy alias for delivery target
sys.monthly.Pqual_MWh = monthly_pqual_MWh;
sys.monthly.Pcredit_MWh = monthly_pcredit_MWh;
sys.monthly.uncredited_MWh = monthly_uncredited_MWh;
sys.monthly.credit_gap_MWh = monthly_credit_gap_MWh;
sys.monthly.dev_pos_MWh = monthly_dev_pos_MWh;
sys.monthly.dev_neg_MWh = monthly_dev_neg_MWh;
sys.monthly.credit_direct_MWh = monthly_credit_direct_MWh;

% H2 月度目标与最终交付
sys.H2_monthly_shape_weight = double(h2_monthly_shape_weight);

sys.monthly.H2_target_full_MWh = H2_target_full_MWh;
sys.monthly.H2_target_MWh = H2_target_MWh;  % 有效月度责任目标，供原有诊断兼容使用

sys.monthly.H2_target_full_sum_MWh = sum(H2_target_full_MWh, 'omitnan');
sys.monthly.H2_target_effective_sum_MWh = sum(H2_target_MWh, 'omitnan');

sys.monthly.H2_target_frac = h2_target.target_frac(:);
sys.monthly.H2_target_basis = h2_target.basis_MWh(:);
sys.monthly.H2_target_source = h2_target.source;

sys.monthly.H2_charge_MWh = hch;
sys.monthly.H2_discharge_MWh = hdis;
sys.monthly.H2_soc_MWh = hsoc;
sys.monthly.monthly_H2_charge_MWh = hch;
sys.monthly.monthly_H2_discharge_MWh = hdis;
sys.monthly.monthly_H2_SOC_MWh = hsoc;
sys.monthly.H2_monthly_deficit_MWh = mdef;
sys.monthly.monthly_direct_delivery_MWh = monthly_direct_after_H2_MWh;
sys.monthly.monthly_surplus_before_H2_MWh = monthly_surplus_before_H2_MWh;
sys.monthly.monthly_deficit_before_H2_MWh = monthly_deficit_before_H2_MWh;
sys.monthly.monthly_net_H2_MWh = monthly_net_H2_MWh;
sys.monthly.monthly_H2_gate_type = monthly_H2_gate_type;
sys.monthly.monthly_H2_gate_net_share = gate_net_share;
sys.monthly.monthly_H2_gate_wind_share_ref = wind_month_share_ref;
sys.monthly.monthly_H2_gate_load_share = load_share_month;
sys.monthly.simultaneous_H2_charge_discharge_MWh = min(hch,hdis);
sys.monthly.H2_charge_when_month_deficit_MWh = hch .* double(monthly_H2_gate_type == "deficit");
sys.monthly.H2_discharge_when_month_surplus_MWh = hdis .* double(monthly_H2_gate_type == "surplus");

sys.monthly.direct_after_H2_MWh = monthly_direct_after_H2_MWh;
sys.monthly.physical_final_after_H2_MWh = monthly_physical_final_after_H2_MWh;
sys.monthly.credit_final_after_H2_MWh = monthly_credit_final_after_H2_MWh;
sys.monthly.final_delivery_after_H2_MWh = monthly_credit_final_after_H2_MWh;

% 弃风口径：H2 不再直接消耗 hourly curt，因此 curt_after_H2 不再扣 hch
sys.monthly.curt_before_H2_MWh = monthly_curt_before_H2;
sys.monthly.curt_after_H2_MWh = monthly_curt_after_H2;

sys.monthly.headroom_before_H2_MWh = monthly_headroom_before_H2;
sys.monthly.headroom_after_H2_MWh = monthly_headroom_after_H2;

theta_month_sum = accumarray(month, theta_load_energy, [M,1], @sum, 0);
h2_soc_balance_resid = zeros(M,1);
for m = 1:M
    m2 = mod(m, M) + 1;
    loss_m = 1 - (1 - sd_h)^max(month_hours(m), 0);
    h2_soc_balance_resid(m) = hsoc(m2) - (1-loss_m)*hsoc(m) - ...
        eta_h_ch*hch(m) + hdis(m)/eta_h_dis;
end
sys.QA = struct();
sys.QA.annual_final_delivery_gap_MWh = E_del_total_MWh + slack - double(Etarget_MWh);
sys.QA.E_month_vs_P_final_gap_MWh = sum(E_month) - sum(P_final(:).*w(:), 'omitnan');
sys.QA.load_share_sum_error = sum(load_share_month) - 1;
sys.QA.theta_month_sum_max_error = max(abs(theta_month_sum - 1), [], 'omitnan');
sys.QA.H2_soc_balance_max_error_MWh = max(abs(h2_soc_balance_resid), [], 'omitnan');
sys.QA.delivery_H2_double_count_max_error_MWh = max(abs( ...
    monthly_direct_after_H2_MWh + hdis - E_month), [], 'omitnan');
monthly_product_balance_err = accumarray(month, P_final(:).*w(:), [M,1], @sum, 0) - E_month;
sys.QA.AnnualTargetSlack_MWh = slack;
sys.QA.AnnualTargetViolation_MWh = max(0, double(Etarget_MWh) - E_del_total_MWh - slack);
sys.QA.MonthlyDeficit_MWh = sum(mdef, 'omitnan');
sys.QA.MonthlyDeficitRate = sys.QA.MonthlyDeficit_MWh / max(double(Etarget_MWh), eps);
sys.QA.MonthlyReqMinViolation_MWh = max(0, ...
    max(monthly_delivery_req_MWh - E_month - mdef, [], 'omitnan'));
sys.QA.MonthlyProductBalanceMaxErr_MWh = max(abs(monthly_product_balance_err), [], 'omitnan');
sys.QA.ThetaMonthSumMaxErr = sys.QA.theta_month_sum_max_error;
sys.QA.LoadShareSumErr = sys.QA.load_share_sum_error;
sys.QA.H2SOCBalanceMaxErr_MWh = sys.QA.H2_soc_balance_max_error_MWh;
sys.QA.H2NoDoubleCountMaxViolation_MWh = sys.QA.delivery_H2_double_count_max_error_MWh;
sys.QA.SimultaneousH2ChargeDischarge_MWh = sum(min(hch,hdis), 'omitnan');
sys.QA.H2ChargeWhenMonthDeficit_MWh = sum(hch(monthly_H2_gate_type == "deficit"), 'omitnan');
sys.QA.H2DischargeWhenMonthSurplus_MWh = sum(hdis(monthly_H2_gate_type == "surplus"), 'omitnan');
sys.QA.H2GateChargeInNeutral_MWh = sum(hch(monthly_H2_gate_type == "neutral"), 'omitnan');
sys.QA.H2GateDischargeInNeutral_MWh = sum(hdis(monthly_H2_gate_type == "neutral"), 'omitnan');
sys.QA.H2ImpliedDisPeak_MW = H2_dis_implied_peak_MW;
sys.QA.H2PowerCap_MW = Ph;
sys.QA.H2DisPowerCapViolation_MW = H2_dis_power_violation_MW;
sys.QA.ShapeShort_MWh = ShapeShort_MWh;
sys.QA.ShapeOver_MWh = ShapeOver_MWh;
sys.QA.ShapeAbsDev_MWh = ShapeAbsDev_MWh;
sys.QA.ShapeShortRate = ShapeShortRate;
sys.QA.ShapeOverRate = ShapeOverRate;
sys.QA.ShapeAbsDevRate = ShapeAbsDevRate;
sys.QA.HourlyCoverageScoreRaw = HourlyCoverageScoreRaw;
sys.QA.HourlyCoverageScore = HourlyCoverageScore;
sys.QA.HourlyMatchingScore = HourlyMatchingScore;
sys.QA.DeliveryTargetEnergyErr_MWh = sum(Pdelivery_target_MW(:).*w(:), 'omitnan') - double(Etarget_MWh);
sys.QA.Penalty_shape_short_USDyr = Penalty_shape_short_USDyr;
sys.QA.Penalty_shape_over_USDyr = Penalty_shape_over_USDyr;
sys.QA.Penalty_shape_total_USDyr = Penalty_shape_total_USDyr;
sys.QA.Penalty_shape_USD_per_MWh_target = Penalty_shape_total_USDyr / max(double(Etarget_MWh), 1e-9);
sys.QA.Penalty_total_USD_per_MWh_target = Penalty_total_USDyr / max(double(Etarget_MWh), 1e-9);
sys.QA.CostEngineeringBreakdownErr_USDyr = (C_wind_annual_USDyr + C_site_BESS_annual_USDyr + ...
    C_sys_BESS_annual_USDyr + C_VRB_annual_USDyr + C_H2_annual_USDyr) - C_invest_oper_annual_USDyr;
sys.QA.CandidateCount = n;
sys.QA.CandidateUniqueCount = candidate_unique_count;
sys.QA.CandidateDuplicateCount = candidate_duplicate_count;
sys.QA.learning_uses_incremental_additions_only = true;

fast_test_flag = false;
if isfield(cfg,'debug') && isstruct(cfg.debug) && isfield(cfg.debug,'fast_test')
    fast_test_flag = logical(cfg.debug.fast_test);
end
sys.config_snapshot = struct( ...
    'T',T, ...
    'AbsorbEnable',logical(cfg.absorb.enable), ...
    'H2GateEnable',logical(cfg.h2.enable_monthly_direction_gate), ...
    'H2ImpliedHourlyDisCapEnable',logical(cfg.h2.enforce_implied_hourly_dis_power_cap), ...
    'H2GateRefMethod',string(cfg.h2.monthly_direction_gate_ref_method), ...
    'HourlyShapeExact',logical(cfg.delivery.enforce_hourly_shape_exact), ...
    'SolverBackend',string(cfg.lp.solver), ...
    'Solver',string(cfg.lp.solver), ...
    'UseGurobiIfAvailable',logical(cfg.lp.use_gurobi_if_available), ...
    'FastTest',fast_test_flag, ...
    'CandidateCount',n, ...
    'CandidateUniqueCount',candidate_unique_count, ...
    'CandidateDuplicateCount',candidate_duplicate_count, ...
    'ScreenKeepNEachMetric',double(cfg.screen.keepN_eachMetric));

E_bs_charge_MWh = sum(chBS(:) .* w(:), 'omitnan');
E_bs_discharge_MWh = sum(disBS(:) .* w(:), 'omitnan');
if Ebs > 1e-9
    BESS_sys_annual_charge_cycles = E_bs_charge_MWh / Ebs;
    BESS_sys_annual_discharge_cycles = E_bs_discharge_MWh / Ebs;
else
    BESS_sys_annual_charge_cycles = NaN;
    BESS_sys_annual_discharge_cycles = NaN;
end

BESS_sys_soc_closure_error_MWh = 0;
if exist('bess_soc_closure_blocks','var') && ~isempty(bess_soc_closure_blocks)
    err_bs = zeros(size(bess_soc_closure_blocks,1),1);
    for iblk = 1:size(bess_soc_closure_blocks,1)
        err_bs(iblk) = socBS(bess_soc_closure_blocks(iblk,2)) - socBS(bess_soc_closure_blocks(iblk,1));
    end
    BESS_sys_soc_closure_error_MWh = max(abs(err_bs), [], 'omitnan');
end

sys.BESS_sys = struct();
sys.BESS_sys.P_MW = Pbs;
sys.BESS_sys.E_MWh = Ebs;
sys.BESS_sys.P_add_MW = Pbs_add;
sys.BESS_sys.E_add_MWh = Ebs_add;
sys.BESS_sys.P_prev_MW = Pbs_prev;
sys.BESS_sys.E_prev_MWh = Ebs_prev;
sys.BESS_sys.ch_MW = chBS(:).';
sys.BESS_sys.dis_MW = disBS(:).';
sys.BESS_sys.soc_MWh = socBS(:).';
sys.BESS_sys.C_add_annual_USDyr = C_bess_sys_add;
sys.BESS_sys.C_prev_annual_USDyr = Cbs_prev;
sys.BESS_sys.C_total_annual_USDyr = C_bess_sys_total;
sys.BESS_sys.E_charge_MWh = E_bs_charge_MWh;
sys.BESS_sys.E_discharge_MWh = E_bs_discharge_MWh;
sys.BESS_sys.annual_charge_cycles = BESS_sys_annual_charge_cycles;
sys.BESS_sys.annual_discharge_cycles = BESS_sys_annual_discharge_cycles;
sys.BESS_sys.max_cycles_per_day = double(cfg.sys_bess.max_cycles_per_day);
sys.BESS_sys.enable_daily_soc_closure = logical(cfg.sys_bess.enable_daily_soc_closure);
sys.BESS_sys.soc_closure_hours = double(cfg.sys_bess.soc_closure_hours);
sys.BESS_sys.soc_closure_blocks = bess_soc_closure_blocks;
sys.BESS_sys.max_abs_soc_closure_error_MWh = BESS_sys_soc_closure_error_MWh;
sys.BESS_project = struct( ...
    'P_MW',BESS_project_P_MW, ...
    'E_MWh',BESS_project_E_MWh, ...
    'C_total_annual_USDyr',C_site_BESS_annual_USDyr);
sys.BESS_total_P_MW = sys.BESS_project.P_MW + sys.BESS_sys.P_MW;
sys.BESS_total_E_MWh = sys.BESS_project.E_MWh + sys.BESS_sys.E_MWh;
sys.C_BESS_total_annual_USDyr = sys.BESS_project.C_total_annual_USDyr + sys.BESS_sys.C_total_annual_USDyr;

sys.VRB = struct();
sys.VRB.P_MW = Pv;
sys.VRB.E_MWh = Ev;
sys.VRB.P_add_MW = Pv_add;
sys.VRB.E_add_MWh = Ev_add;
sys.VRB.P_prev_MW = Pv_prev;
sys.VRB.E_prev_MWh = Ev_prev;
sys.VRB.ch_MW = chV(:).';
sys.VRB.dis_MW = disV(:).';
sys.VRB.soc_MWh = socV(:).';
sys.VRB.C_add_annual_USDyr = C_vrb_add;
sys.VRB.C_prev_annual_USDyr = Cv_prev;
sys.VRB.C_total_annual_USDyr = C_vrb_total;

% ---------- VRB role-cap diagnostics ----------
% 这段诊断不要假定 Pv_total / Ev_total / chV / disV / xSel 已经存在，
% 而是直接从 LP 解 z 和变量索引中稳健读取，避免变量名/代码位置不一致导致报错。

% ---------- 1) wind capacity selected by LP ----------
if exist('xSel','var') && ~isempty(xSel)
    x_diag = reshape(double(xSel), [], 1);
elseif exist('z','var') && exist('idx_x','var') && ~isempty(idx_x)
    x_diag = reshape(double(z(idx_x)), [], 1);
else
    x_diag = zeros(n,1);
end

if numel(x_diag) ~= n
    error('[VRB role diag] x_diag length mismatch: numel(x_diag)=%d, n=%d.', ...
        numel(x_diag), n);
end

if ~exist('Wcand_MW','var') || isempty(Wcand_MW)
    error('[VRB role diag] Wcand_MW is missing. Please add wind capacity arrays before inequality constraints.');
end

Wcand_diag = reshape(double(Wcand_MW), [], 1);

if numel(Wcand_diag) ~= n
    error('[VRB role diag] Wcand_MW length mismatch: numel(Wcand_MW)=%d, n=%d.', ...
        numel(Wcand_diag), n);
end

if ~exist('Wfixed_MW','var') || isempty(Wfixed_MW)
    Wfixed_MW = 0;
end

Wnew_MW = sum(Wcand_diag .* x_diag, 'omitnan');
Wtotal_MW = double(Wfixed_MW) + Wnew_MW;

% ---------- 2) VRB capacity from LP solution ----------
if ~exist('Pv_prev','var') || isempty(Pv_prev)
    Pv_prev = 0;
end
if ~exist('Ev_prev','var') || isempty(Ev_prev)
    Ev_prev = 0;
end

if exist('Pv_add','var') && ~isempty(Pv_add)
    Pv_add_diag = double(Pv_add);
elseif exist('z','var') && exist('idx_Pv_add','var') && ~isempty(idx_Pv_add)
    Pv_add_diag = double(z(idx_Pv_add));
else
    Pv_add_diag = 0;
end

if exist('Ev_add','var') && ~isempty(Ev_add)
    Ev_add_diag = double(Ev_add);
elseif exist('z','var') && exist('idx_Ev_add','var') && ~isempty(idx_Ev_add)
    Ev_add_diag = double(z(idx_Ev_add));
else
    Ev_add_diag = 0;
end

Pv_total_diag = double(Pv_prev) + Pv_add_diag;
Ev_total_diag = double(Ev_prev) + Ev_add_diag;

% ---------- 3) VRB operation from LP solution ----------
if exist('chV','var') && ~isempty(chV)
    chV_diag = reshape(double(chV), [], 1);
elseif exist('z','var') && exist('idx_chv','var') && ~isempty(idx_chv)
    chV_diag = reshape(double(z(idx_chv)), [], 1);
else
    chV_diag = zeros(T,1);
end

if exist('disV','var') && ~isempty(disV)
    disV_diag = reshape(double(disV), [], 1);
elseif exist('z','var') && exist('idx_disv','var') && ~isempty(idx_disv)
    disV_diag = reshape(double(z(idx_disv)), [], 1);
else
    disV_diag = zeros(T,1);
end

if exist('socV','var') && ~isempty(socV)
    socV_diag = reshape(double(socV), [], 1);
elseif exist('z','var') && exist('idx_socv','var') && ~isempty(idx_socv)
    socV_diag = reshape(double(z(idx_socv)), [], 1);
else
    socV_diag = zeros(T,1);
end

if numel(chV_diag) ~= T || numel(disV_diag) ~= T || numel(socV_diag) ~= T
    error('[VRB role diag] chV/disV/socV length mismatch with T.');
end

w_diag = reshape(double(w), [], 1);

if numel(w_diag) ~= T
    error('[VRB role diag] w length mismatch with T.');
end

E_vrb_charge_MWh    = sum(chV_diag  .* w_diag, 'omitnan');
E_vrb_discharge_MWh = sum(disV_diag .* w_diag, 'omitnan');

% ---------- 4) role cap diagnostics ----------
role_cap_basis = "none";
if isfield(cfg,'vrb') && isfield(cfg.vrb,'cap_basis')
    role_cap_basis = string(cfg.vrb.cap_basis);
end

if any(role_cap_basis == ["peak_absorb","peak_shape"])
    phi_vrb_diag = double(cfg.vrb.power_cap_frac_of_peak_absorb);
    VRB_role_cap_MW = phi_vrb_diag * peak_absorb_MW;
elseif role_cap_basis == "wind_capacity"
    phi_vrb_diag = double(cfg.vrb.power_cap_frac_of_wind);
    VRB_role_cap_MW = phi_vrb_diag * Wtotal_MW;
else
    phi_vrb_diag = NaN;
    VRB_role_cap_MW = NaN;
end

VRB_role_cap_gap_MW = VRB_role_cap_MW - Pv_total_diag;

if Ev_total_diag > 1e-9
    VRB_annual_charge_cycles    = E_vrb_charge_MWh    / Ev_total_diag;
    VRB_annual_discharge_cycles = E_vrb_discharge_MWh / Ev_total_diag;
else
    VRB_annual_charge_cycles    = NaN;
    VRB_annual_discharge_cycles = NaN;
end

max_abs_soc_closure_error_MWh = 0;
if exist('vrb_soc_closure_blocks','var') && ~isempty(vrb_soc_closure_blocks)
    err = zeros(size(vrb_soc_closure_blocks,1),1);
    for iblk = 1:size(vrb_soc_closure_blocks,1)
        err(iblk) = socV_diag(vrb_soc_closure_blocks(iblk,2)) - ...
            socV_diag(vrb_soc_closure_blocks(iblk,1));
    end
    max_abs_soc_closure_error_MWh = max(abs(err), [], 'omitnan');
end

% ---------- 5) write diagnostics into sys ----------
if ~exist('sys','var') || isempty(sys) || ~isstruct(sys)
    sys = struct();
end

if ~isfield(sys,'wind') || isempty(sys.wind) || ~isstruct(sys.wind)
    sys.wind = struct();
end

sys.wind.Wfixed_MW = Wfixed_MW;
sys.wind.Wnew_MW   = Wnew_MW;
sys.wind.Wtotal_MW = Wtotal_MW;

if ~isfield(sys,'VRB') || isempty(sys.VRB) || ~isstruct(sys.VRB)
    sys.VRB = struct();
end

sys.VRB.role_cap_basis = role_cap_basis;
sys.VRB.role_power_cap_frac = phi_vrb_diag;
sys.VRB.role_power_cap_frac_of_wind = double(cfg.vrb.power_cap_frac_of_wind);
sys.VRB.role_power_cap_frac_of_peak_absorb = double(cfg.vrb.power_cap_frac_of_peak_absorb);
sys.VRB.role_power_cap_MW           = VRB_role_cap_MW;
sys.VRB.role_power_cap_gap_MW       = VRB_role_cap_gap_MW;

sys.VRB.role_power_cap_binding = ...
    isfinite(VRB_role_cap_gap_MW) && ...
    abs(VRB_role_cap_gap_MW) <= max(1e-6, 1e-4 * max(1, abs(VRB_role_cap_MW)));

sys.VRB.E_charge_MWh    = E_vrb_charge_MWh;
sys.VRB.E_discharge_MWh = E_vrb_discharge_MWh;

sys.VRB.annual_charge_cycles    = VRB_annual_charge_cycles;
sys.VRB.annual_discharge_cycles = VRB_annual_discharge_cycles;
sys.VRB.enable_72h_soc_closure = logical(cfg.vrb.enable_72h_soc_closure);
sys.VRB.soc_closure_hours = double(cfg.vrb.soc_closure_hours);
sys.VRB.max_abs_soc_closure_error_MWh = max_abs_soc_closure_error_MWh;
sys.VRB.soc_closure_blocks = vrb_soc_closure_blocks;

if isfield(cfg,'vrb') && isfield(cfg.vrb,'max_cycles_per_day')
    sys.VRB.max_cycles_per_day = cfg.vrb.max_cycles_per_day;
else
    sys.VRB.max_cycles_per_day = NaN;
end

tol_vrb_cap = max(1e-5, 1e-7 * max(1, abs(sys.VRB.role_power_cap_MW)));
if cfg.vrb.enable_power_cap && any(sys.VRB.role_cap_basis == ["peak_absorb","peak_shape"]) && isfinite(sys.VRB.role_power_cap_MW)
    if Pv_prev <= sys.VRB.role_power_cap_MW + tol_vrb_cap
        assert(sys.VRB.P_MW <= sys.VRB.role_power_cap_MW + tol_vrb_cap, ...
            'VRB exceeds peak_absorb role cap.');
    elseif sys.VRB.P_add_MW > tol_vrb_cap
        warning('[VRB role cap] Existing VRB exceeds peak_absorb cap; new add should be zero, got %.6g MW.', ...
            sys.VRB.P_add_MW);
    end
end

if cfg.vrb.enable_72h_soc_closure
    assert(sys.VRB.max_abs_soc_closure_error_MWh < 1e-5, ...
        'VRB 72h SOC closure violation: max error %.6g MWh.', ...
        sys.VRB.max_abs_soc_closure_error_MWh);
end

sys.H2 = struct();
sys.H2.P_MW = Ph;
sys.H2.E_MWh = Eh;
sys.H2.P_add_MW = Ph_add;
sys.H2.E_add_MWh = Eh_add;
sys.H2.P_prev_MW = Ph_prev;
sys.H2.E_prev_MWh = Eh_prev;
sys.H2.C_add_annual_USDyr = C_h2_add;
sys.H2.C_prev_annual_USDyr = Ch_prev;
sys.H2.C_total_annual_USDyr = C_h2_total;
sys.H2.implied_dis_MW = H2_dis_implied_MW(:).';
sys.H2.implied_dis_peak_MW = H2_dis_implied_peak_MW;
sys.H2.power_cap_MW = Ph;
sys.H2.implied_dis_power_violation_MW = H2_dis_power_violation_MW;

sys.H2.charge_MWh = hch(:).';
sys.H2.discharge_MWh = hdis(:).';
sys.H2.soc_MWh = hsoc(:).';
sys.H2.monthly_deficit_MWh = mdef(:).';

sys.H2.E_charge_MWh = E_h2_charge_MWh;
sys.H2.E_discharge_MWh = E_h2_dis_MWh;

sys.C_fixed_site_annual_USDyr = Cfixed_site;
sys.C_new_site_annual_USDyr = Cnew_site;
sys.C_BESS_sys_annual_USDyr = C_bess_sys_total;
sys.C_VRB_annual_USDyr = C_vrb_total;
sys.C_H2_annual_USDyr = C_h2_total;
sys.C_total_annual_USDyr = Ctotal;
sys.C_marginal_annual_USDyr = Cnew_site + C_bess_sys_add + C_vrb_add + C_h2_add;
sys.C_invest_oper_annual_USDyr = C_invest_oper_annual_USDyr;
sys.C_penalty_total_annual_USDyr = C_penalty_total_annual_USDyr;
sys.C_wind_annual_USDyr = C_wind_annual_USDyr;
sys.C_site_BESS_annual_USDyr = C_site_BESS_annual_USDyr;
sys.C_sys_BESS_annual_USDyr = C_sys_BESS_annual_USDyr;
sys.C_BESS_total_annual_USDyr = C_BESS_total_annual_USDyr;
sys.C_curtail_annual_USDyr = C_curtail_annual_USDyr;
sys.C_credit_gap_annual_USDyr = C_credit_gap_annual_USDyr;
sys.C_monthly_deficit_annual_USDyr = C_monthly_deficit_annual_USDyr;
sys.C_slack_energy_annual_USDyr = C_slack_energy_annual_USDyr;
sys.C_shape_quality_slack_annual_USDyr = C_shape_quality_slack_annual_USDyr;
sys.C_excess_overcap_annual_USDyr = C_excess_overcap_annual_USDyr;
sys.C_shape_dev_legacy_annual_USDyr = C_shape_dev_legacy_annual_USDyr;
sys.C_objective_annual_USDyr = C_objective_annual_USDyr;
sys.Penalty_curtail_USDyr = Penalty_curtail_USDyr;
sys.Penalty_monthly_deficit_USDyr = Penalty_monthly_deficit_USDyr;
sys.Penalty_slack_USDyr = Penalty_slack_USDyr;
sys.Penalty_excess_USDyr = Penalty_excess_USDyr;
sys.Penalty_anti_cycling_USDyr = Penalty_anti_cycling_USDyr;
sys.Penalty_shape_short_USDyr = Penalty_shape_short_USDyr;
sys.Penalty_shape_over_USDyr = Penalty_shape_over_USDyr;
sys.Penalty_shape_total_USDyr = Penalty_shape_total_USDyr;
sys.Penalty_shape_total_scaled_USDyr = Penalty_shape_total_scaled_USDyr;
sys.Penalty_shape_total_unscaled_USDyr = Penalty_shape_total_unscaled_USDyr;
sys.Penalty_total_USDyr = Penalty_total_USDyr;

% sys.LCOE_sys_USD_per_MWh = Ctotal / max(E_del_total_MWh, 1e-9);

% 两个 LCOE 口径：
% 1) on_final：以最终实际交付电量为分母，反映系统平均交付成本；
% 2) on_target：以 min(E_final, Etarget) 为分母，避免超额交付把 LCOE 人为压低。
sys.LCOE_main_USD_per_MWh = C_invest_oper_annual_USDyr / max(double(Etarget_MWh), 1e-9);
sys.LCOE_objective_USD_per_MWh = C_objective_annual_USDyr / max(double(Etarget_MWh), 1e-9);
sys.LCOE_actual_delivery_USD_per_MWh = C_invest_oper_annual_USDyr / max(E_del_total_MWh, 1e-9);
sys.Penalty_total_USD_per_MWh_target = C_penalty_total_annual_USDyr / max(double(Etarget_MWh), 1e-9);
sys.Penalty_curtail_USD_per_MWh_target = Penalty_curtail_USDyr / max(double(Etarget_MWh), 1e-9);
sys.Penalty_monthly_deficit_USD_per_MWh_target = Penalty_monthly_deficit_USDyr / max(double(Etarget_MWh), 1e-9);
sys.Penalty_slack_USD_per_MWh_target = Penalty_slack_USDyr / max(double(Etarget_MWh), 1e-9);
sys.Penalty_excess_USD_per_MWh_target = Penalty_excess_USDyr / max(double(Etarget_MWh), 1e-9);
sys.Penalty_shape_USD_per_MWh_target = Penalty_shape_total_USDyr / max(double(Etarget_MWh), 1e-9);

% legacy alias only
% LCOE_Target_USD_MWh points to objective LCOE for backward compatibility.
% New outputs must use LCOE_main_USD_per_MWh.
sys.LCOE_on_final_USD_per_MWh = sys.LCOE_actual_delivery_USD_per_MWh;
sys.LCOE_on_target_USD_per_MWh = sys.LCOE_objective_USD_per_MWh;
sys.LCOE_Target_USD_MWh = sys.LCOE_objective_USD_per_MWh;
sys.LCOE_Target_InvestOnly_USD_MWh = sys.LCOE_main_USD_per_MWh;
sys.LCOE_Final_USD_MWh = sys.LCOE_actual_delivery_USD_per_MWh;
sys.LCOE_PhysicalFinal_USD_MWh = sys.LCOE_actual_delivery_USD_per_MWh;
sys.LCOE_CreditFinal_USD_MWh = sys.LCOE_actual_delivery_USD_per_MWh;

% 为兼容旧诊断，旧字段暂时仍保留为 on_final 口径。
% 后续论文主表建议用 LCOE_on_target_USD_per_MWh。
sys.LCOE_sys_USD_per_MWh = sys.LCOE_main_USD_per_MWh;
sys.QA.LCOE_main_USD_per_MWh = sys.LCOE_main_USD_per_MWh;
sys.QA.LCOE_objective_USD_per_MWh = sys.LCOE_objective_USD_per_MWh;
sys.QA.LCOE_actual_delivery_USD_per_MWh = sys.LCOE_actual_delivery_USD_per_MWh;
sys.QA.Penalty_total_USD_per_MWh_target = sys.Penalty_total_USD_per_MWh_target;
sys.QA.Penalty_monthly_deficit_USD_per_MWh_target = sys.Penalty_monthly_deficit_USD_per_MWh_target;
sys.QA.Penalty_shape_USD_per_MWh_target = sys.Penalty_shape_USD_per_MWh_target;

sys.cost_breakdown = struct( ...
    'C_invest_oper_annual_USDyr',C_invest_oper_annual_USDyr, ...
    'C_objective_annual_USDyr',C_objective_annual_USDyr, ...
    'C_penalty_total_annual_USDyr',C_penalty_total_annual_USDyr, ...
    'C_wind_annual_USDyr',C_wind_annual_USDyr, ...
    'C_site_BESS_annual_USDyr',C_site_BESS_annual_USDyr, ...
    'C_sys_BESS_annual_USDyr',C_sys_BESS_annual_USDyr, ...
    'C_BESS_total_annual_USDyr',C_BESS_total_annual_USDyr, ...
    'C_VRB_annual_USDyr',C_VRB_annual_USDyr, ...
    'C_H2_annual_USDyr',C_H2_annual_USDyr, ...
    'Penalty_curtail_USDyr',Penalty_curtail_USDyr, ...
    'Penalty_monthly_deficit_USDyr',Penalty_monthly_deficit_USDyr, ...
    'Penalty_slack_USDyr',Penalty_slack_USDyr, ...
    'Penalty_excess_USDyr',Penalty_excess_USDyr, ...
    'Penalty_anti_cycling_USDyr',Penalty_anti_cycling_USDyr, ...
    'Penalty_shape_total_USDyr',Penalty_shape_total_USDyr);
cb_names = fieldnames(sys.cost_breakdown);
sys.cost_breakdown_USD_per_MWh_target = struct();
for icb = 1:numel(cb_names)
    sys.cost_breakdown_USD_per_MWh_target.(cb_names{icb}) = ...
        double(sys.cost_breakdown.(cb_names{icb})) / max(double(Etarget_MWh), 1e-9);
end
assert(abs(sys.QA.CostEngineeringBreakdownErr_USDyr) <= ...
    max(1e-3, 1e-9 * max(1,C_invest_oper_annual_USDyr)), ...
    'Engineering cost breakdown does not reconcile with C_invest_oper_annual_USDyr.');
if sys.Penalty_total_USD_per_MWh_target > max(10, 0.25 * max(sys.LCOE_main_USD_per_MWh, 1))
    warning(['Penalty terms are significant; the scenario should not be interpreted as a normal ', ...
        'feasible engineering solution without checking constraint pressure.']);
end

tol_delivery = 1e-5;

balance_resid = Pf(:) + Pmat * xSel(:) + disBS(:) + disV(:) - ...
    Puse(:) - chBS(:) - chV(:) - curt(:);
assert(max(abs(balance_resid), [], 'omitnan') <= 1e-5, ...
    'Rev02 hourly balance violation: max residual %.6g MW.', max(abs(balance_resid), [], 'omitnan'));

tol_annual = max(1e-4, 1e-8 * max(1,double(Etarget_MWh)));
assert(E_physical_final_MWh + slack >= double(Etarget_MWh) - tol_annual, ...
    'Rev02 annual physical delivery target violation.');
assert(abs(sum(E_month) - sum(P_final(:) .* w(:), 'omitnan')) <= tol_annual, ...
    'Rev02 E_month and hourly P_final energy mismatch.');
assert(abs(sum(load_share_month) - 1) <= 1e-8, ...
    'Rev02 monthly load shares do not sum to one.');
for m = 1:M
    assert(abs(sum(theta_load_energy(month == m)) - 1) <= 1e-8, ...
        'Rev02 theta_load does not sum to one within month %d.', m);
end

if cfg.delivery.enable_curtailment_cap
    assert(CurtailmentRate <= double(cfg.delivery.curtailment_cap_frac) + 1e-6, ...
        'Rev02 curtailment-rate cap violation: %.6g > %.6g.', ...
        CurtailmentRate, double(cfg.delivery.curtailment_cap_frac));
end

if cfg.delivery.enable_dev_pos_cap
    max_dev_pos_over_pshape = max(dev_pos(:) ./ max(Pshape_MW(:), 1e-9), [], 'omitnan');
    assert(max_dev_pos_over_pshape <= double(cfg.delivery.dev_pos_cap_frac) + 1e-6, ...
        'Rev02 dev_pos cap violation: %.6g > %.6g.', ...
        max_dev_pos_over_pshape, double(cfg.delivery.dev_pos_cap_frac));
end

assert(all(hch(:) <= monthly_puse_MWh(:) + tol_annual), ...
    'Rev02 H2 charge exceeds real monthly wind availability.');
assert(max(abs(E_month(:) - monthly_puse_MWh(:) + hch(:) - hdis(:)), [], 'omitnan') <= tol_annual, ...
    'Rev02 monthly final-product/H2 accounting failed QA.');
assert(max(abs(monthly_direct_after_H2_MWh(:) + hdis(:) - E_month(:)), [], 'omitnan') <= tol_annual, ...
    'Rev02 direct delivery and H2 discharge double-count QA failed.');
assert(max(monthly_delivery_req_MWh - E_month - mdef, [], 'omitnan') <= tol_annual, ...
    'Monthly delivery responsibility soft-constraint violation.');
if cfg.h2.enforce_implied_hourly_dis_power_cap
    assert(sys.QA.H2DisPowerCapViolation_MW <= cfg.h2.implied_hourly_dis_power_cap_tol_MW + tol_annual, ...
        'H2 implied hourly discharge exceeds total H2 power capacity.');
end
assert(max(abs(accumarray(month, P_final(:).*w(:), [M,1], @sum, 0) - E_month), [], 'omitnan') <= tol_annual, ...
    'Explicit monthly E_month/P_final Aeq failed QA.');
if cfg.h2.enable_monthly_direction_gate
    assert(sys.QA.SimultaneousH2ChargeDischarge_MWh <= 1e-4, ...
        'H2 monthly direction gate permits simultaneous charge/discharge.');
    assert(sys.QA.H2ChargeWhenMonthDeficit_MWh <= 1e-4 && ...
        sys.QA.H2DischargeWhenMonthSurplus_MWh <= 1e-4 && ...
        sys.QA.H2GateChargeInNeutral_MWh <= 1e-4 && ...
        sys.QA.H2GateDischargeInNeutral_MWh <= 1e-4, ...
        'H2 monthly direction gate violation.');
end

if cfg.delivery.enable_excess_cap
    assert(sys.ExcessOverCap_MWh >= -tol_delivery, ...
        'Rev02 excess-overcap variable is negative.');
    assert(sys.E_physical_final_MWh <= (1 + cfg.delivery.excess_cap_frac) * sys.Etarget_MWh + ...
        sys.ExcessOverCap_MWh + max(1e-4, 1e-8 * max(1, sys.Etarget_MWh)), ...
        'Rev02 annual excess soft cap violation.');
end

if cfg.sys_bess.enable_daily_soc_closure
    assert(sys.BESS_sys.max_abs_soc_closure_error_MWh <= 1e-5, ...
        'System BESS SOC closure violation: max error %.6g MWh.', ...
        sys.BESS_sys.max_abs_soc_closure_error_MWh);
end

if isfield(cfg,'verbose') && cfg.verbose
    fprintf('\n[DELIVERABLE PRODUCT QA]\n');
    fprintf('Scenario=%s\n', string(cfg.learning_case));
    fprintf('Prov=%s\n', string(cfg.current_prov_name));
    fprintf('Year=%d\n', double(current_year));
    fprintf('Etarget_TWh=%.6f\n', double(Etarget_MWh)/1e6);
    fprintf('E_preH2_TWh=%.6f\n', sys.E_preH2_MWh/1e6);
    fprintf('E_final_TWh=%.6f\n', sys.E_final_MWh/1e6);
    fprintf('AnnualTargetSlack_TWh=%.6f\n', sys.AnnualTargetSlack_MWh/1e6);
    fprintf('MonthlyDeficit_TWh=%.6f\n', sys.MonthlyDeficit_MWh/1e6);
    fprintf('MonthlyDeficitRate=%.6f\n', sys.MonthlyDeficitRate);
    fprintf('ShapeDevPosRatio=%.6f\n', sys.ShapeDevPosRatio);
    fprintf('ShapeDevNegRatio=%.6f\n', sys.ShapeDevNegRatio);
    fprintf('ShapeDevAbsRatio=%.6f\n', sys.ShapeDevAbsRatio);
    fprintf('CurtailmentRate=%.6f\n', CurtailmentRate);
    fprintf('CurtailmentCapFrac=%.6f\n', double(cfg.delivery.curtailment_cap_frac));
    fprintf('H2Charge_GWh=%.6f\n', E_h2_charge_MWh/1e3);
    fprintf('H2Dis_GWh=%.6f\n', E_h2_dis_MWh/1e3);
    fprintf('H2Loss_GWh=%.6f\n', max(E_h2_charge_MWh - E_h2_dis_MWh, 0)/1e3);
    fprintf('SimultaneousH2ChargeDischarge_GWh=%.6f\n', sys.QA.SimultaneousH2ChargeDischarge_MWh/1e3);
    fprintf('LCOE_main=%.6f\n', sys.LCOE_main_USD_per_MWh);
    fprintf('LCOE_objective=%.6f\n', sys.LCOE_objective_USD_per_MWh);
    fprintf('PenaltyIntensity=%.6f\n', sys.Penalty_total_USD_per_MWh_target);
    fprintf('ShapeShortRate=%.6f\n', sys.ShapeShortRate);
    fprintf('HourlyCoverageScore=%.6f\n', sys.HourlyCoverageScore);
    fprintf('SolverTag=%s\n', sys.outer_solver_tag);
    fprintf('UsedFallbackSolver=%d\n', logical(sys.outer_solver_used_fallback));
    fprintf('max_abs_balance_error_MW=%.6e\n', max(abs(balance_resid), [], 'omitnan'));
end

end

%% ========================================================================
%% 局部函数 11：将 xSel 作用到候选包
function chosen = apply_selection_to_packages_local(candPkgs, xSel)

if isempty(candPkgs)
    chosen = struct([]);
    return;
end

tmpl = [];
chosen = struct([]);
for j = 1:numel(candPkgs)
    x = double(xSel(j));
    if x <= 1e-9
        continue;
    end

    p = candPkgs(j);

    % 绝对量按 x 缩放
    p.use_frac = x;
    p.W_MW = p.W_MW * x;
    p.Pb_MW = p.Pb_MW * x;
    p.Eb_MWh = p.Eb_MWh * x;

    p.p_out_MW = p.p_out_MW * x;
    p.Pwind_MW = p.Pwind_MW * x;
    p.curt_site_MW = p.curt_site_MW * x;

    % 归一化轮廓在缩放后应保持不变，这里显式重算以避免后续误改
    p.p_out_pu = p.p_out_MW / max(p.W_MW, 1e-9);

    p.E_wind_MWh = p.E_wind_MWh * x;
    p.E_del_MWh = p.E_del_MWh * x;
    p.E_curt_MWh = p.E_curt_MWh * x;

    for fdiag = ["BESS_ramp1h_raw_max_MW","BESS_ramp1h_after_max_MW","BESS_ramp1h_reduction_MW", ...
            "BESS_vol3h_raw_max_MW","BESS_vol3h_after_max_MW","BESS_vol3h_reduction_MW"]
        fd = char(fdiag);
        if isfield(p, fd) && isfinite(double(p.(fd)))
            p.(fd) = p.(fd) * x;
        end
    end

    p.C_wind_annual_USDyr = p.C_wind_annual_USDyr * x;
    p.C_BESS_annual_USDyr = p.C_BESS_annual_USDyr * x;
    p.C_site_annual_USDyr = p.C_site_annual_USDyr * x;

    p.dev_ratio = x;  % 记录本年开发比例

    if isempty(tmpl)
        tmpl = p;
        chosen = tmpl([]);
    else
        p = struct_align_fields_local(p, tmpl);
    end
    chosen(end+1,1) = p; %#ok<AGROW>
end
end

%% ========================================================================
%% 局部函数 12：更新 built
function built = update_built_state_local(built, chosen, pid, maxCid)

if isempty(chosen), return; end

tmpl = [];
if ~isempty(built.prov(pid).pkgs)
    tmpl = built.prov(pid).pkgs(1);
end

for i = 1:numel(chosen)
    p = chosen(i);

    if isempty(tmpl)
        tmpl = p;
        built.prov(pid).pkgs = tmpl([]);
    else
        p = struct_align_fields_local(p, tmpl);
    end

    built.prov(pid).pkgs(end+1,1) = p; 

    cid = double(p.cell_id);
    if isfinite(cid) && cid >= 1 && cid <= maxCid
        built.used_frac_by_cell(cid) = built.used_frac_by_cell(cid) + double(p.use_frac);
    end
end
end

%% ========================================================================
%% 局部函数 13：厂址级失败包
function pkg = build_failed_pkg_local(cand, W, Pwind, w)

pkg = struct();
pkg.sIdx = cand.sIdx;
pkg.kIdx = cand.kIdx;
pkg.cell_id = cand.cell_id;
pkg.site_key = cand.site_key;
pkg.prov_id = cand.prov_id;
pkg.year = cand.year;

pkg.use_frac = 1.0;
pkg.W_MW = W;
pkg.Pb_MW = 0;
pkg.Eb_MWh = 0;

pkg.p_out_MW = zeros(1,numel(Pwind));
pkg.p_out_pu = zeros(1,numel(Pwind));
pkg.Pwind_MW = Pwind(:).';
pkg.curt_site_MW = Pwind(:).';

pkg.E_wind_MWh = sum(Pwind .* w);
pkg.E_del_MWh = 0;
pkg.E_curt_MWh = pkg.E_wind_MWh;
pkg.curt_rate = 1.0;

pkg.C_wind_annual_USDyr = double(cand.C_wind_annual_USDyr);
pkg.C_BESS_annual_USDyr = 0;
pkg.C_site_annual_USDyr = pkg.C_wind_annual_USDyr;
pkg.LCOE_site_USD_per_MWh = inf;

pkg.inner_exitflag = -999;
pkg.inner_lp_obj = inf;
pkg.soc_profile_MWh = zeros(1,numel(Pwind));
pkg.BESS_ramp1h_raw_max_MW = max(abs(diff(Pwind(:))), [], 'omitnan');
pkg.BESS_ramp1h_after_max_MW = NaN;
pkg.BESS_ramp1h_reduction_MW = NaN;
pkg.BESS_vol3h_raw_max_MW = max(movstd(Pwind(:), [2 0], 0, 'omitnan'), [], 'omitnan');
pkg.BESS_vol3h_after_max_MW = NaN;
pkg.BESS_vol3h_reduction_MW = NaN;
end

%% ========================================================================
%% 局部函数 14：单年省级汇总
function sumry = summarize_system_year_local(fixedPkgs, chosen, sys)

    sumry = struct();
    
    Cfixed = 0;
    EwindF = 0;
    EdelF = 0;
    EcurtF = 0;
    BESS_raw_profile_MW = [];
    BESS_after_profile_MW = [];
    
    for i = 1:numel(fixedPkgs)
        Cfixed = Cfixed + double(fixedPkgs(i).C_site_annual_USDyr);
        EwindF = EwindF + double(fixedPkgs(i).E_wind_MWh);
        EdelF  = EdelF  + double(fixedPkgs(i).E_del_MWh);
        EcurtF = EcurtF + double(fixedPkgs(i).E_curt_MWh);
        if isfield(fixedPkgs(i),'Pwind_MW') && isfield(fixedPkgs(i),'p_out_MW')
            if isempty(BESS_raw_profile_MW)
                BESS_raw_profile_MW = zeros(size(double(fixedPkgs(i).Pwind_MW(:))));
                BESS_after_profile_MW = zeros(size(double(fixedPkgs(i).p_out_MW(:))));
            end
            BESS_raw_profile_MW = BESS_raw_profile_MW + double(fixedPkgs(i).Pwind_MW(:));
            BESS_after_profile_MW = BESS_after_profile_MW + double(fixedPkgs(i).p_out_MW(:));
        end
    end
    
    EwindN = 0;
    EdelN  = 0;
    EcurtN = 0;
    Cnew   = 0;
    BESS_E = 0;
    BESS_P = 0;
    BESS_ramp_raw = 0;
    BESS_ramp_after = 0;
    BESS_vol_raw = 0;
    BESS_vol_after = 0;
    
    for i = 1:numel(chosen)
        Cnew   = Cnew   + double(chosen(i).C_site_annual_USDyr);
        EwindN = EwindN + double(chosen(i).E_wind_MWh);
        EdelN  = EdelN  + double(chosen(i).E_del_MWh);
        EcurtN = EcurtN + double(chosen(i).E_curt_MWh);
    
        BESS_E = BESS_E + double(chosen(i).Eb_MWh);
        BESS_P = BESS_P + double(chosen(i).Pb_MW);
        if isfield(chosen(i),'Pwind_MW') && isfield(chosen(i),'p_out_MW')
            if isempty(BESS_raw_profile_MW)
                BESS_raw_profile_MW = zeros(size(double(chosen(i).Pwind_MW(:))));
                BESS_after_profile_MW = zeros(size(double(chosen(i).p_out_MW(:))));
            end
            BESS_raw_profile_MW = BESS_raw_profile_MW + double(chosen(i).Pwind_MW(:));
            BESS_after_profile_MW = BESS_after_profile_MW + double(chosen(i).p_out_MW(:));
        end
        if isfield(chosen(i),'BESS_ramp1h_raw_max_MW')
            BESS_ramp_raw = BESS_ramp_raw + double(chosen(i).BESS_ramp1h_raw_max_MW);
        end
        if isfield(chosen(i),'BESS_ramp1h_after_max_MW')
            BESS_ramp_after = BESS_ramp_after + double(chosen(i).BESS_ramp1h_after_max_MW);
        end
        if isfield(chosen(i),'BESS_vol3h_raw_max_MW')
            BESS_vol_raw = BESS_vol_raw + double(chosen(i).BESS_vol3h_raw_max_MW);
        end
        if isfield(chosen(i),'BESS_vol3h_after_max_MW')
            BESS_vol_after = BESS_vol_after + double(chosen(i).BESS_vol3h_after_max_MW);
        end
    end
    
    sumry.C_fixed_site_annual_USDyr = Cfixed;
    sumry.C_new_site_annual_USDyr   = Cnew;
    sumry.C_total_annual_USDyr      = double(sys.C_total_annual_USDyr);

    if isfield(sys,'wind_cost_factor')
        sumry.wind_cost_factor = double(sys.wind_cost_factor);
    else
        sumry.wind_cost_factor = NaN;
    end
    
    if isfield(sys,'wind_cost_profile')
        sumry.wind_cost_profile = string(sys.wind_cost_profile);
    else
        sumry.wind_cost_profile = "";
    end


    sumry.E_wind_fixed_MWh = EwindF;
    sumry.E_wind_new_MWh   = EwindN;
    sumry.E_wind_total_MWh = EwindF + EwindN;
    
    sumry.E_del_site_fixed_MWh = EdelF;
    sumry.E_del_site_new_MWh   = EdelN;
    sumry.E_del_site_total_MWh = EdelF + EdelN;
    
    sumry.E_curt_site_fixed_MWh = EcurtF;
    sumry.E_curt_site_new_MWh   = EcurtN;
    sumry.E_curt_site_total_MWh = EcurtF + EcurtN;
    
    sumry.BESS_project_P_MW  = double(sys.BESS_project.P_MW);
    sumry.BESS_project_E_MWh = double(sys.BESS_project.E_MWh);
    if isfield(sys,'BESS_sys') && isstruct(sys.BESS_sys)
        sumry.BESS_sys_P_MW  = double(sys.BESS_sys.P_MW);
        sumry.BESS_sys_E_MWh = double(sys.BESS_sys.E_MWh);
    else
        sumry.BESS_sys_P_MW  = 0;
        sumry.BESS_sys_E_MWh = 0;
    end
    sumry.BESS_total_P_MW = sumry.BESS_project_P_MW + sumry.BESS_sys_P_MW;
    sumry.BESS_total_E_MWh = sumry.BESS_project_E_MWh + sumry.BESS_sys_E_MWh;
    sumry.C_site_BESS_annual_USDyr = double(sys.BESS_project.C_total_annual_USDyr);
    sumry.C_sys_BESS_annual_USDyr = double(sys.BESS_sys.C_total_annual_USDyr);
    sumry.C_BESS_total_annual_USDyr = double(sys.C_BESS_total_annual_USDyr);
    sumry.BESS_P_MW  = sumry.BESS_total_P_MW;
    sumry.BESS_E_MWh = sumry.BESS_total_E_MWh;
    sumry.BESS_ramp1h_raw_max_MW = BESS_ramp_raw;
    sumry.BESS_ramp1h_after_max_MW = BESS_ramp_after;
    sumry.BESS_ramp1h_reduction_MW = BESS_ramp_raw - BESS_ramp_after;
    sumry.BESS_vol3h_raw_max_MW = BESS_vol_raw;
    sumry.BESS_vol3h_after_max_MW = BESS_vol_after;
    sumry.BESS_vol3h_reduction_MW = BESS_vol_raw - BESS_vol_after;
    sumry.BESS_raw_profile_MW = BESS_raw_profile_MW(:).';
    sumry.BESS_after_profile_MW = BESS_after_profile_MW(:).';
    
    sumry.VRB_P_MW      = double(sys.VRB.P_MW);
    sumry.VRB_E_MWh     = double(sys.VRB.E_MWh);
    sumry.VRB_P_add_MW  = double(sys.VRB.P_add_MW);
    sumry.VRB_E_add_MWh = double(sys.VRB.E_add_MWh);
    
    sumry.H2_P_MW      = double(sys.H2.P_MW);
    sumry.H2_E_MWh     = double(sys.H2.E_MWh);
    sumry.H2_P_add_MW  = double(sys.H2.P_add_MW);
    sumry.H2_E_add_MWh = double(sys.H2.E_add_MWh);
    
    sumry.E_del_vrb_MWh = double(sys.E_del_vrb_MWh);
    sumry.E_del_h2_MWh  = double(sys.E_del_h2_MWh);
    sumry.E_del_sys_MWh = double(sys.E_del_MWh);
    if isfield(sys,'E_del_direct_MWh')
        sumry.E_del_direct_MWh = double(sys.E_del_direct_MWh);
    else
        sumry.E_del_direct_MWh = double(sys.E_del_vrb_MWh);
    end
    if isfield(sys,'E_del_final_MWh')
        sumry.E_del_final_MWh = double(sys.E_del_final_MWh);
    else
        sumry.E_del_final_MWh = double(sys.E_del_MWh);
    end

    if isfield(sys,'E_h2_charge_MWh')
        sumry.E_h2_charge_MWh = double(sys.E_h2_charge_MWh);
    else
        sumry.E_h2_charge_MWh = 0;
    end
    sumry.H2Charge_GWh = sumry.E_h2_charge_MWh / 1e3;
    sumry.H2Dis_GWh = double(sys.E_del_h2_MWh) / 1e3;
    sumry.H2Loss_GWh = max(sumry.H2Charge_GWh - sumry.H2Dis_GWh, 0);

    copyFields = {'E_physical_direct_MWh','E_physical_final_MWh', ...
        'E_credit_direct_MWh','E_credit_final_MWh', ...
        'E_physical_final_over_Etarget','E_credit_final_over_Etarget','E_credit_final_over_Equal', ...
        'Equal_MWh','Equal_over_Etarget','CreditGapRatio_to_Etarget','CreditGapRatio_to_Equal', ...
        'ExcessPhysical_MWh','ExcessCredit_MWh','LCOE_PhysicalFinal_USD_MWh'};
    for icopy = 1:numel(copyFields)
        fname = copyFields{icopy};
        if isfield(sys, fname)
            sumry.(fname) = double(sys.(fname));
        else
            sumry.(fname) = NaN;
        end
    end
    
    if isfield(sys,'E_del_direct_after_H2_MWh')
        sumry.E_del_direct_after_H2_MWh = double(sys.E_del_direct_after_H2_MWh);
    else
        sumry.E_del_direct_after_H2_MWh = double(sys.E_del_vrb_MWh);
    end
    
    if isfield(sys,'E_h2_conversion_loss_MWh')
        sumry.E_h2_conversion_loss_MWh = double(sys.E_h2_conversion_loss_MWh);
    else
        sumry.E_h2_conversion_loss_MWh = 0;
    end
    
    if isfield(sys,'E_monthly_unmet_after_H2_MWh')
        sumry.E_monthly_unmet_after_H2_MWh = double(sys.E_monthly_unmet_after_H2_MWh);
    else
        sumry.E_monthly_unmet_after_H2_MWh = 0;
    end
    
    if isfield(sys,'slack_before_H2_MWh')
        sumry.slack_before_H2_MWh = double(sys.slack_before_H2_MWh);
    else
        sumry.slack_before_H2_MWh = double(sys.slack_MWh);
    end
    
    sumry.E_curt_before_H2_MWh = double(sys.E_curt_before_H2_MWh);
    sumry.E_curt_sys_MWh       = double(sys.E_curt_MWh);
    deliveryFields = {'mode','shape_type','ShapeDevPos_MWh','ShapeDevNeg_MWh', ...
        'ShapeDevAbs_MWh','ShapeDevNet_MWh','ShapeDevPos_TWh','ShapeDevNeg_TWh', ...
        'ShapeDevAbs_TWh','ShapeDevNet_TWh','ShapeDevPosRatio','ShapeDevNegRatio', ...
        'ShapeDevAbsRatio','ShapeDevNetRatio','CurtailmentRate','CurtailmentCapFrac', ...
        'LambdaCurtail_USD_MWh','dev_pos_cap_frac','max_dev_pos_over_pshape'};
    if isfield(sys,'delivery') && isstruct(sys.delivery) && all(isfield(sys.delivery, deliveryFields))
        sumry.DeliveryMode = string(sys.delivery.mode);
        sumry.ShapeType = string(sys.delivery.shape_type);
        sumry.ShapeDevPos_MWh = double(sys.delivery.ShapeDevPos_MWh);
        sumry.ShapeDevNeg_MWh = double(sys.delivery.ShapeDevNeg_MWh);
        sumry.ShapeDevAbs_MWh = double(sys.delivery.ShapeDevAbs_MWh);
        sumry.ShapeDevNet_MWh = double(sys.delivery.ShapeDevNet_MWh);
        sumry.ShapeDevPos_TWh = double(sys.delivery.ShapeDevPos_TWh);
        sumry.ShapeDevNeg_TWh = double(sys.delivery.ShapeDevNeg_TWh);
        sumry.ShapeDevAbs_TWh = double(sys.delivery.ShapeDevAbs_TWh);
        sumry.ShapeDevNet_TWh = double(sys.delivery.ShapeDevNet_TWh);
        sumry.ShapeDevPosRatio = double(sys.delivery.ShapeDevPosRatio);
        sumry.ShapeDevNegRatio = double(sys.delivery.ShapeDevNegRatio);
        sumry.ShapeDevAbsRatio = double(sys.delivery.ShapeDevAbsRatio);
        sumry.ShapeDevNetRatio = double(sys.delivery.ShapeDevNetRatio);
        sumry.CurtailmentRate = double(sys.delivery.CurtailmentRate);
        sumry.CurtailmentCapFrac = double(sys.delivery.CurtailmentCapFrac);
        sumry.LambdaCurtail_USD_MWh = double(sys.delivery.LambdaCurtail_USD_MWh);
        sumry.DevPosCapFrac = double(sys.delivery.dev_pos_cap_frac);
        sumry.MaxDevPosOverPshape = double(sys.delivery.max_dev_pos_over_pshape);
    else
        sumry.DeliveryMode = "";
        sumry.ShapeType = "";
        sumry.ShapeDevPos_MWh = NaN;
        sumry.ShapeDevNeg_MWh = NaN;
        sumry.ShapeDevAbs_MWh = NaN;
        sumry.ShapeDevNet_MWh = NaN;
        sumry.ShapeDevPos_TWh = NaN;
        sumry.ShapeDevNeg_TWh = NaN;
        sumry.ShapeDevAbs_TWh = NaN;
        sumry.ShapeDevNet_TWh = NaN;
        sumry.ShapeDevPosRatio = NaN;
        sumry.ShapeDevNegRatio = NaN;
        sumry.ShapeDevAbsRatio = NaN;
        sumry.ShapeDevNetRatio = NaN;
        sumry.CurtailmentRate = NaN;
        sumry.CurtailmentCapFrac = NaN;
        sumry.LambdaCurtail_USD_MWh = NaN;
        sumry.DevPosCapFrac = NaN;
        sumry.MaxDevPosOverPshape = NaN;
    end
    
    sumry.slack_MWh = double(sys.slack_MWh);
    sumry.LCOE_sys_USD_per_MWh = double(sys.LCOE_sys_USD_per_MWh);

    if isfield(sys,'Etarget_MWh')
    sumry.Etarget_MWh = sys.Etarget_MWh;
    else
        sumry.Etarget_MWh = NaN;
    end

    if isfield(sys,'E_final_MWh')
        sumry.E_final_MWh = sys.E_final_MWh;
    else
        sumry.E_final_MWh = sumry.E_del_sys_MWh;
    end
    
    if isfield(sys,'excess_MWh')
        sumry.excess_MWh = sys.excess_MWh;
        sumry.Excess_MWh = sys.excess_MWh;
        sumry.excess_TWh = sys.excess_MWh / 1e6;
    else
        sumry.excess_MWh = NaN;
        sumry.Excess_MWh = NaN;
        sumry.excess_TWh = NaN;
    end
    
    if isfield(sys,'excess_ratio')
        sumry.excess_ratio = sys.excess_ratio;
        sumry.ExcessRatio = sys.excess_ratio;
    else
        sumry.excess_ratio = NaN;
        sumry.ExcessRatio = NaN;
    end
    
    if isfield(sys,'excess_overcap_MWh')
        sumry.excess_overcap_MWh = sys.excess_overcap_MWh;
        sumry.ExcessOverCap_MWh = sys.excess_overcap_MWh;
        sumry.excess_overcap_GWh = sys.excess_overcap_MWh / 1e3;
    else
        sumry.excess_overcap_MWh = NaN;
        sumry.ExcessOverCap_MWh = NaN;
        sumry.excess_overcap_GWh = NaN;
    end

    if isfield(sys,'ExcessCapFrac')
        sumry.ExcessCapFrac = sys.ExcessCapFrac;
    else
        sumry.ExcessCapFrac = NaN;
    end
    if isfield(sys,'LambdaExcessOverCap_USD_MWh')
        sumry.LambdaExcessOverCap_USD_MWh = sys.LambdaExcessOverCap_USD_MWh;
    else
        sumry.LambdaExcessOverCap_USD_MWh = NaN;
    end
    
    if isfield(sys,'H2_active_in_outer')
        sumry.H2_active_in_outer = sys.H2_active_in_outer;
    else
        sumry.H2_active_in_outer = false;
    end
    
    if isfield(sys,'H2_start_year')
        sumry.H2_start_year = sys.H2_start_year;
    else
        sumry.H2_start_year = NaN;
    end
    
    if isfield(sys,'LCOE_on_final_USD_per_MWh')
        sumry.LCOE_on_final_USD_per_MWh = sys.LCOE_on_final_USD_per_MWh;
    else
        sumry.LCOE_on_final_USD_per_MWh = NaN;
    end
    
    if isfield(sys,'LCOE_on_target_USD_per_MWh')
        sumry.LCOE_on_target_USD_per_MWh = sys.LCOE_on_target_USD_per_MWh;
    else
        sumry.LCOE_on_target_USD_per_MWh = NaN;
    end
    % Legacy aliases only; new summary consumers use the explicit LCOE fields.
    sumry.LCOE_Final_USD_MWh = sumry.LCOE_on_final_USD_per_MWh;
    sumry.LCOE_Target_USD_MWh = sumry.LCOE_on_target_USD_per_MWh;
    lcoeFields = {'LCOE_main_USD_per_MWh','LCOE_objective_USD_per_MWh', ...
        'LCOE_actual_delivery_USD_per_MWh','Penalty_total_USD_per_MWh_target', ...
        'Penalty_curtail_USD_per_MWh_target','Penalty_monthly_deficit_USD_per_MWh_target', ...
        'Penalty_slack_USD_per_MWh_target','Penalty_excess_USD_per_MWh_target', ...
        'Penalty_shape_USD_per_MWh_target'};
    for ifield = 1:numel(lcoeFields)
        fname = lcoeFields{ifield};
        if isfield(sys,fname), sumry.(fname) = double(sys.(fname)); else, sumry.(fname) = NaN; end
    end

    if isfield(sys,'outer_solver_tag')
        sumry.SolverTag = string(sys.outer_solver_tag);
    else
        sumry.SolverTag = "";
    end
    if isfield(sys,'outer_solver_used_fallback')
        sumry.UsedFallbackSolver = logical(sys.outer_solver_used_fallback);
    else
        sumry.UsedFallbackSolver = false;
    end

    if isfield(sys,'H2_monthly_shape_weight')
        sumry.H2_monthly_shape_weight = sys.H2_monthly_shape_weight;
    else
        sumry.H2_monthly_shape_weight = NaN;
    end
    
    if isfield(sys,'lambda_mdef_base_USD_per_MWh')
        sumry.lambda_mdef_base_USD_per_MWh = sys.lambda_mdef_base_USD_per_MWh;
    else
        sumry.lambda_mdef_base_USD_per_MWh = NaN;
    end
    
    if isfield(sys,'lambda_mdef_effective_USD_per_MWh')
        sumry.lambda_mdef_effective_USD_per_MWh = sys.lambda_mdef_effective_USD_per_MWh;
    else
        sumry.lambda_mdef_effective_USD_per_MWh = NaN;
    end
    
    if isfield(sys,'H2_rho_py')
        sumry.H2_rho_py = sys.H2_rho_py;
    else
        sumry.H2_rho_py = NaN;
    end
    
    if isfield(sys,'H2_monthly_shape_driver')
        sumry.H2_monthly_shape_driver = sys.H2_monthly_shape_driver;
    else
        sumry.H2_monthly_shape_driver = "";
    end
    sumry.monthly_shape_weight = double(sys.delivery.monthly_shape_weight);
    sumry.monthly_shape_driver = string(sys.delivery.monthly_shape_driver);
    sumry.beta_shape_min = double(sys.delivery.beta_shape_min);
    sumry.beta_shape_max = double(sys.delivery.beta_shape_max);
    sumry.lambda_monthly_deficit_USD_per_MWh = double(sys.delivery.lambda_monthly_deficit_USD_per_MWh);

    pcreditFields = {'C_invest_oper_annual_USDyr','C_penalty_total_annual_USDyr', ...
        'C_wind_annual_USDyr','C_site_BESS_annual_USDyr','C_sys_BESS_annual_USDyr','C_BESS_total_annual_USDyr', ...
        'C_VRB_annual_USDyr','C_H2_annual_USDyr', ...
        'Penalty_curtail_USDyr','Penalty_monthly_deficit_USDyr','Penalty_slack_USDyr', ...
        'Penalty_excess_USDyr','Penalty_anti_cycling_USDyr','Penalty_shape_short_USDyr', ...
        'Penalty_shape_over_USDyr','Penalty_shape_total_USDyr','Penalty_total_USDyr', ...
        'C_curtail_annual_USDyr','C_credit_gap_annual_USDyr', ...
        'C_slack_energy_annual_USDyr','C_shape_quality_slack_annual_USDyr', ...
        'C_excess_overcap_annual_USDyr','C_objective_annual_USDyr', ...
        'C_shape_dev_legacy_annual_USDyr','LCOE_Target_InvestOnly_USD_MWh', ...
        'LCOE_PhysicalFinal_USD_MWh','LCOE_CreditFinal_USD_MWh', ...
        'Uncredited_MWh','CreditGap_MWh','ShapeQualitySlack_MWh'};
    for ifield = 1:numel(pcreditFields)
        fname = pcreditFields{ifield};
        if isfield(sys, fname)
            sumry.(fname) = double(sys.(fname));
        else
            sumry.(fname) = NaN;
        end
    end
    sumry.Eshape_MWh = double(sys.delivery.Eshape_MWh);
    sumry.Eshape_over_Etarget = sumry.Eshape_MWh / max(sumry.Etarget_MWh, 1e-9);
    sumry.ShapeCreditMinFrac = double(sys.delivery.ShapeCreditMinFrac);
    sumry.ShapeQualitySlack_TWh = sumry.ShapeQualitySlack_MWh / 1e6;
    sumry.ShapeQualitySlackRatio = sumry.ShapeQualitySlack_MWh / max(sumry.Etarget_MWh, 1e-9);
    deliveryQualityFields = {'ShapeShort_MWh','ShapeOver_MWh','ShapeAbsDev_MWh', ...
        'ShapeShortRate','ShapeOverRate','ShapeAbsDevRate', ...
        'HourlyCoverageScoreRaw','HourlyCoverageScore','HourlyMatchingScore'};
    for ifield = 1:numel(deliveryQualityFields)
        fname = deliveryQualityFields{ifield};
        if isfield(sys,fname), sumry.(fname) = double(sys.(fname)); else, sumry.(fname) = NaN; end
    end
    sumry.Pcredit_mean_MW = mean(sys.Pcredit_MW, 'omitnan');
    sumry.Pcredit_max_MW = max(sys.Pcredit_MW, [], 'omitnan');
    sumry.Pqual_mean_MW = mean(sys.Pqual_MW, 'omitnan');
    sumry.Pqual_max_MW = max(sys.Pqual_MW, [], 'omitnan');
    sumry.Pdel_mean_MW = mean(sys.Pdel_MW, 'omitnan');
    sumry.Pdel_max_MW = max(sys.Pdel_MW, [], 'omitnan');
    sumry.Pshape_mean_MW = mean(sys.Pshape_MW, 'omitnan');
    sumry.Pshape_max_MW = max(sys.Pshape_MW, [], 'omitnan');
    sumry.Uncredited_TWh = sumry.Uncredited_MWh / 1e6;
    sumry.CreditGap_TWh = sumry.CreditGap_MWh / 1e6;
    sumry.UncreditedRatio = sumry.Uncredited_MWh / max(sumry.Etarget_MWh, 1e-9);
    sumry.CreditGapRatio = sumry.CreditGap_MWh / max(sumry.Etarget_MWh, 1e-9);
    sumry.CreditGapRatio_to_Etarget = sumry.CreditGap_MWh / max(sumry.Etarget_MWh, 1e-9);
    sumry.CreditGapRatio_to_Equal = sumry.CreditGap_MWh / max(sumry.Equal_MWh, 1e-9);
    sumry.ExcessPhysicalRatio = sumry.ExcessPhysical_MWh / max(sumry.Etarget_MWh, 1e-9);
    sumry.ShapeDevPosRatio_Post = double(sys.delivery.ShapeDevPosRatio_Post);
    sumry.ShapeDevNegRatio_Post = double(sys.delivery.ShapeDevNegRatio_Post);
    sumry.ShapeDevAbsRatio_Post = double(sys.delivery.ShapeDevAbsRatio_Post);
    sumry.ShapeDevNetRatio_Post = double(sys.delivery.ShapeDevNetRatio_Post);

    qaFields = {'AnnualTargetSlack_MWh','AnnualTargetViolation_MWh', ...
        'MonthlyDeficit_MWh','MonthlyDeficitRate','MonthlyReqMinViolation_MWh', ...
        'MonthlyProductBalanceMaxErr_MWh','ThetaMonthSumMaxErr','LoadShareSumErr', ...
        'H2SOCBalanceMaxErr_MWh','H2NoDoubleCountMaxViolation_MWh', ...
        'SimultaneousH2ChargeDischarge_MWh','H2ChargeWhenMonthDeficit_MWh', ...
        'H2DischargeWhenMonthSurplus_MWh','H2GateChargeInNeutral_MWh', ...
        'H2GateDischargeInNeutral_MWh','H2ImpliedDisPeak_MW','H2PowerCap_MW', ...
        'H2DisPowerCapViolation_MW','CostEngineeringBreakdownErr_USDyr', ...
        'CandidateCount','CandidateUniqueCount','CandidateDuplicateCount'};
    for iq = 1:numel(qaFields)
        fname = qaFields{iq};
        if isfield(sys,'QA') && isfield(sys.QA,fname)
            sumry.(fname) = sys.QA.(fname);
        else
            sumry.(fname) = NaN;
        end
    end
    if isfield(sys,'C_monthly_deficit_annual_USDyr')
        sumry.C_monthly_deficit_annual_USDyr = sys.C_monthly_deficit_annual_USDyr;
    else
        sumry.C_monthly_deficit_annual_USDyr = NaN;
    end
    if isfield(sys,'config_snapshot')
        snapFields = fieldnames(sys.config_snapshot);
        for isnap = 1:numel(snapFields)
            sumry.(snapFields{isnap}) = sys.config_snapshot.(snapFields{isnap});
        end
    end

end

%% ========================================================================
%% 局部函数 15：全期汇总
function sumry = summarize_horizon_local(result)

sumry = struct();
sumry.note = sprintf('Only covers %d provinces: %s', ...
    numel(result.prov_ids), strjoin(string(result.prov_names), ', '));
sumry.C_total_USD = 0;
sumry.Edel_total_MWh = 0;
sumry.Ecurt_sys_total_MWh = 0;
sumry.Ecurt_site_total_MWh = 0;

for iy = 1:numel(result.year)
    provs = result.year(iy).prov;
    for ip = 1:numel(provs)
        if ~isfield(provs(ip),'summary') || isempty(provs(ip).summary), continue; end
        s = provs(ip).summary;
        sumry.C_total_USD = sumry.C_total_USD + double(s.C_total_annual_USDyr) * 5;
        sumry.Edel_total_MWh = sumry.Edel_total_MWh + double(s.E_del_sys_MWh) * 5;
        sumry.Ecurt_sys_total_MWh = sumry.Ecurt_sys_total_MWh + double(s.E_curt_sys_MWh) * 5;
        sumry.Ecurt_site_total_MWh = sumry.Ecurt_site_total_MWh + double(s.E_curt_site_total_MWh) * 5;
    end
end

sumry.LCOE_horizon_USD_per_MWh = sumry.C_total_USD / max(sumry.Edel_total_MWh, 1e-9);
end

%% ========================================================================
%% 局部函数 16：空系统结构
function sys = empty_sys_struct_local(T)

    if nargin < 1
        T = 0;
    end
    
    sys = struct();
    sys.exitflag = -1;
    sys.obj = inf;
    
    sys.P_preH2_MW = zeros(1,T);
    sys.Puse_MW = zeros(1,T);       % legacy alias
    sys.Pdel_preH2_MW = zeros(1,T);
    sys.P_final_MW = zeros(1,T);
    sys.Pdel_MW = zeros(1,T);
    sys.Pdel_final_MW = zeros(1,T);
    sys.Pdelivery_target_MW = zeros(1,T);
    sys.Pshape_MW = zeros(1,T);
    sys.Pabsorb_MW = nan(1,T);      % legacy diagnostic only when absorb is enabled
    sys.absorb = struct('enabled',false);
    sys.curt_sys_MW = zeros(1,T);
    
    sys.E_del_vrb_MWh = 0;
    sys.E_del_h2_MWh = 0;
    sys.E_del_MWh = 0;
    sys.E_curt_before_H2_MWh = 0;
    sys.E_curt_MWh = 0;
    sys.slack_MWh = 0;
    
    sys.VRB = struct( ...
        'P_MW',0,'E_MWh',0, ...
        'P_add_MW',0,'E_add_MWh',0, ...
        'P_prev_MW',0,'E_prev_MWh',0, ...
        'C_add_annual_USDyr',0, ...
        'C_prev_annual_USDyr',0, ...
        'C_total_annual_USDyr',0);

    sys.BESS_sys = struct( ...
        'P_MW',0,'E_MWh',0, ...
        'P_add_MW',0,'E_add_MWh',0, ...
        'P_prev_MW',0,'E_prev_MWh',0, ...
        'ch_MW',zeros(1,T),'dis_MW',zeros(1,T),'soc_MWh',zeros(1,T), ...
        'C_add_annual_USDyr',0, ...
        'C_prev_annual_USDyr',0, ...
        'C_total_annual_USDyr',0, ...
        'max_abs_soc_closure_error_MWh',0);
    sys.BESS_project = struct('P_MW',0,'E_MWh',0,'C_total_annual_USDyr',0);
    sys.BESS_total_P_MW = 0;
    sys.BESS_total_E_MWh = 0;
    sys.C_BESS_total_annual_USDyr = 0;
    
    sys.H2 = struct( ...
        'P_MW',0,'E_MWh',0, ...
        'P_add_MW',0,'E_add_MWh',0, ...
        'P_prev_MW',0,'E_prev_MWh',0, ...
        'C_add_annual_USDyr',0, ...
        'C_prev_annual_USDyr',0, ...
        'C_total_annual_USDyr',0, ...
        'implied_dis_MW',zeros(1,T),'implied_dis_peak_MW',0, ...
        'power_cap_MW',0,'implied_dis_power_violation_MW',0);
    
    sys.monthly = struct();
    sys.QA = struct();
    sys.config_snapshot = struct( ...
        'T',T, ...
        'AbsorbEnable',false, ...
        'H2GateEnable',false, ...
        'H2ImpliedHourlyDisCapEnable',false, ...
        'H2GateRefMethod',"", ...
        'HourlyShapeExact',false, ...
        'SolverBackend',"", ...
        'Solver',"", ...
        'UseGurobiIfAvailable',false, ...
        'FastTest',false, ...
        'CandidateCount',0, ...
        'CandidateUniqueCount',0, ...
        'CandidateDuplicateCount',0, ...
        'ScreenKeepNEachMetric',NaN);
    sys.delivery = struct( ...
        'mode',"infeasible",'shape_type',"infeasible", ...
        'Eshape_MWh',0,'ShapeCreditMinFrac',NaN, ...
        'ShapeDevPos_MWh',NaN,'ShapeDevNeg_MWh',NaN, ...
        'ShapeDevAbs_MWh',NaN,'ShapeDevNet_MWh',NaN, ...
        'ShapeDevPos_TWh',NaN,'ShapeDevNeg_TWh',NaN, ...
        'ShapeDevAbs_TWh',NaN,'ShapeDevNet_TWh',NaN, ...
        'ShapeDevPosRatio',NaN,'ShapeDevNegRatio',NaN, ...
        'ShapeDevAbsRatio',NaN,'ShapeDevNetRatio',NaN, ...
        'ShapeDevPosRatio_Post',NaN,'ShapeDevNegRatio_Post',NaN, ...
        'ShapeDevAbsRatio_Post',NaN,'ShapeDevNetRatio_Post',NaN, ...
        'ShapeShort_MWh',NaN,'ShapeOver_MWh',NaN,'ShapeAbsDev_MWh',NaN, ...
        'ShapeShortRate',NaN,'ShapeOverRate',NaN,'ShapeAbsDevRate',NaN, ...
        'HourlyCoverageScoreRaw',NaN,'HourlyCoverageScore',NaN,'HourlyMatchingScore',NaN, ...
        'CurtailmentRate',NaN,'CurtailmentCapFrac',NaN, ...
        'LambdaCurtail_USD_MWh',NaN,'dev_pos_cap_frac',NaN, ...
        'max_dev_pos_over_pshape',NaN);
    sys.Pcredit_MW = zeros(1,T);
    sys.Pqual_MW = zeros(1,T);
    
    sys.C_fixed_site_annual_USDyr = 0;
    sys.C_new_site_annual_USDyr = 0;
    sys.C_VRB_annual_USDyr = 0;
    sys.C_H2_annual_USDyr = 0;
    sys.C_total_annual_USDyr = 0;
    sys.C_marginal_annual_USDyr = 0;
    sys.C_invest_oper_annual_USDyr = 0;
    sys.C_penalty_total_annual_USDyr = 0;
    sys.C_objective_annual_USDyr = 0;
    sys.Penalty_total_USDyr = 0;
    sys.Penalty_shape_total_USDyr = 0;
    sys.cost_breakdown = struct();
    sys.cost_breakdown_USD_per_MWh_target = struct();
    
    sys.LCOE_sys_USD_per_MWh = inf;
    sys.LCOE_main_USD_per_MWh = inf;
    sys.LCOE_objective_USD_per_MWh = inf;
    sys.LCOE_actual_delivery_USD_per_MWh = inf;
    sys.Penalty_total_USD_per_MWh_target = inf;

end

%% ========================================================================
%% 局部函数 17：对齐字段
function s = struct_align_fields_local(s, tmpl)
fn = fieldnames(tmpl);
for i = 1:numel(fn)
    f = fn{i};
    if ~isfield(s, f)
        s.(f) = tmpl.(f);
    end
end
sf = fieldnames(s);
extra = setdiff(sf, fn);
for i = 1:numel(extra)
    s = rmfield(s, extra{i});
end
s = orderfields(s, tmpl);
end

%% ========================================================================
%% 局部函数 18：消纳窗口读取函数
function Pshape_MW = build_delivery_shape_profile_local(D_MW, w, Etarget_MWh, cfg)

cfg = ensure_runtime_cfg_local(cfg);
D_MW = double(D_MW(:));
w = double(w(:));
T = numel(w);

assert(numel(D_MW) == T, 'D_MW and w must have the same length.');
assert(all(isfinite(w)) && all(w >= 0) && sum(w) > 0, ...
    'Representative-hour weights must be finite and nonnegative.');

D_MW(~isfinite(D_MW)) = 0;
D_MW = max(D_MW, 0);
Etarget_MWh = double(Etarget_MWh);
assert(isfinite(Etarget_MWh) && Etarget_MWh >= 0, ...
    'Etarget_MWh must be nonnegative and finite.');

shape_type = string(cfg.delivery.shape_type);
switch shape_type
    case {"load_following","relaxed_load_following"}
        shape_energy_weight = D_MW(:) .* w(:);
        den = sum(shape_energy_weight, 'omitnan');
        if den <= 0
            shape_energy_weight = w(:);
            den = sum(shape_energy_weight, 'omitnan');
        end
        shape_energy_weight = shape_energy_weight ./ den;
        Pshape_MW = Etarget_MWh .* shape_energy_weight ./ max(w(:), 1e-12);

    case "flat"
        Pshape_MW = Etarget_MWh / sum(w(:), 'omitnan') * ones(T,1);

    otherwise
        error('Unsupported cfg.delivery.shape_type: %s', shape_type);
end

Pshape_MW(~isfinite(Pshape_MW)) = 0;
Pshape_MW = max(Pshape_MW, 0);

Eshape = sum(Pshape_MW(:) .* w(:), 'omitnan');
tol = max(1e-5, 1e-8 * max(1, Etarget_MWh));
if abs(Eshape - Etarget_MWh) > tol && Eshape > 0
    Pshape_MW = Pshape_MW .* (Etarget_MWh / Eshape);
    Eshape = sum(Pshape_MW(:) .* w(:), 'omitnan');
end

assert(abs(Eshape - Etarget_MWh) <= max(1e-4, 1e-8 * max(1, Etarget_MWh)), ...
    'Pshape energy must match Etarget_MWh.');
assert(all(Pshape_MW >= 0), 'Pshape_MW must be nonnegative.');
assert(numel(Pshape_MW) == T, 'Pshape_MW length mismatch.');

end

function [Pabsorb_MW, info] = get_absorb_window_profile_local(IN, pid, iy_all, cfg)
% get_absorb_window_profile_local
% -------------------------------------------------------------------------
% 构造系统侧海风消纳窗口：
%       P_absorb(t) = alpha(p,y,scenario) * D(p,y,t)
%
% 读取优先级：
% 1) cfg.absorb.alpha 非空：用于敏感性分析，强制覆盖；
% 2) IN.absorb_window.alpha_by_prov_year.(scenario)(pid,iy)：推荐主路径；
% 3) IN.absorb_window.alpha_by_prov(pid)：兼容旧版本；
% 4) IN.absorb_window.alpha_default；
% 5) fallback = 0.20。
%
% 注意：
% - 负荷曲线只用于定义海风可消纳空间的形状；
% - 不表示海风需要独立满足全部负荷。
% -------------------------------------------------------------------------

    assert(isfield(IN,'demand') && isfield(IN.demand,'D_MW'), ...
        'IN.demand.D_MW is required to construct absorb window.');

    % ---------- 0) 年份索引兼容 ----------
    % iy_all 通常是年份索引 1..nYear；
    % 为了稳健，也兼容传入真实年份 2025/2030/...
    nYear = size(IN.demand.D_MW, 2);
    iy = iy_all;

    years = [];
    if isfield(IN, 'CFG') && isfield(IN.CFG, 'YEARS')
        years = double(IN.CFG.YEARS(:));
    elseif isfield(IN.demand, 'years')
        years = double(IN.demand.years(:));
    end

    if isscalar(iy_all) && ~isempty(years)
        if iy_all >= 1900
            tmp = find(years == iy_all, 1, 'first');
            assert(~isempty(tmp), 'Year %g not found in IN.CFG.YEARS / IN.demand.years.', iy_all);
            iy = tmp;
        else
            assert(iy_all >= 1 && iy_all <= nYear, ...
                'iy_all=%g is out of year-index range 1..%d.', iy_all, nYear);
            iy = iy_all;
        end
    end

    % ---------- 1) 读取负荷 ----------
    D = squeeze(IN.demand.D_MW(pid, iy, :));
    D = double(D(:));

    T = numel(IN.timeslice.month(:));
    assert(numel(D) == T, 'IN.demand.D_MW length mismatch with timeslice T.');

    % ---------- 2) 读取 alpha ----------
    alpha_vec = [];
    alpha_scalar = [];
    alpha_source = "fallback_0p20";

    % 当前情景
    if isfield(cfg, 'scenario') && ~isempty(cfg.scenario)
        scen = lower(string(cfg.scenario));
    else
        scen = "mid";
    end

    % 2.1 cfg 强制覆盖：只用于敏感性分析
    if isfield(cfg, 'absorb') && isfield(cfg.absorb, 'alpha') && ~isempty(cfg.absorb.alpha)
        A = double(cfg.absorb.alpha);

        if isscalar(A)
            alpha_scalar = A;
            alpha_source = "cfg.absorb.alpha_scalar";
        elseif numel(A) == T
            alpha_vec = A(:);
            alpha_source = "cfg.absorb.alpha_timeseries";
        elseif ismatrix(A) && size(A,1) >= pid && size(A,2) >= iy
            alpha_scalar = A(pid, iy);
            alpha_source = "cfg.absorb.alpha_matrix";
        else
            error('cfg.absorb.alpha must be scalar, T-length vector, or [nProv x nYear] matrix.');
        end

    % 2.2 推荐路径：读取 prep 保存的动态 alpha_by_prov_year
    elseif isfield(IN, 'absorb_window') && isfield(IN.absorb_window, 'alpha_by_prov_year')

        Astore = IN.absorb_window.alpha_by_prov_year;

        if isstruct(Astore)
            if isfield(Astore, scen)
                A = double(Astore.(scen));
                alpha_source = "IN.absorb_window.alpha_by_prov_year." + scen;
            elseif isfield(Astore, 'mid')
                A = double(Astore.mid);
                alpha_source = "IN.absorb_window.alpha_by_prov_year.mid_fallback";
            else
                error('alpha_by_prov_year exists but scenario field "%s" and "mid" are both missing.', scen);
            end
        else
            A = double(Astore);
            alpha_source = "IN.absorb_window.alpha_by_prov_year_numeric";
        end

        % 兼容误转置
        if size(A,1) == nYear && size(A,2) >= pid
            A = A.';
        end

        assert(size(A,1) >= pid && size(A,2) >= iy, ...
            'alpha_by_prov_year size insufficient. Need pid=%d, iy=%d, got [%d x %d].', ...
            pid, iy, size(A,1), size(A,2));

        alpha_scalar = A(pid, iy);

    % 2.3 兼容旧版本：分省固定 alpha
    elseif isfield(IN, 'absorb_window') && isfield(IN.absorb_window, 'alpha_by_prov')

        A = double(IN.absorb_window.alpha_by_prov(:));
        assert(numel(A) >= pid, 'IN.absorb_window.alpha_by_prov length < pid.');
        alpha_scalar = A(pid);
        alpha_source = "IN.absorb_window.alpha_by_prov";

    % 2.4 兼容旧版本：全局固定 alpha_default
    elseif isfield(IN, 'absorb_window') && isfield(IN.absorb_window, 'alpha_default')

        alpha_scalar = double(IN.absorb_window.alpha_default);
        alpha_source = "IN.absorb_window.alpha_default";

    else
        alpha_scalar = 0.20;
        alpha_source = "fallback_0p20";
    end

    % ---------- 3) 构造 alpha 时间序列 ----------
    if isempty(alpha_vec)
        alpha_scalar = double(alpha_scalar);
        assert(isscalar(alpha_scalar) && isfinite(alpha_scalar), ...
            'alpha_scalar must be finite scalar.');
        alpha_vec = alpha_scalar * ones(T, 1);
    else
        alpha_vec = double(alpha_vec(:));
    end

    assert(numel(alpha_vec) == T, 'alpha_vec length mismatch with T.');
    assert(all(isfinite(alpha_vec)) && all(alpha_vec > 0 & alpha_vec < 1), ...
        'absorb alpha must be finite and within (0,1).');

    % ---------- 4) 生成消纳窗口 ----------
    Pabsorb_MW = alpha_vec .* D;
    Pabsorb_MW(~isfinite(Pabsorb_MW)) = 0;
    Pabsorb_MW = max(Pabsorb_MW, 0);

    % ---------- 5) 输出信息 ----------
    info = struct();
    info.alpha = alpha_vec;
    info.alpha_mean = mean(alpha_vec, 'omitnan');
    info.alpha_min = min(alpha_vec);
    info.alpha_max = max(alpha_vec);
    info.alpha_source = alpha_source;
    info.scenario = scen;
    info.year_index = iy;

    if ~isempty(years) && iy <= numel(years)
        info.year = years(iy);
    else
        info.year = NaN;
    end

    info.Pabsorb_mean_MW = mean(Pabsorb_MW, 'omitnan');
    info.Pabsorb_max_MW = max(Pabsorb_MW);
    info.note = "P_absorb(t)=alpha(p,y,scenario)*provincial load; load only defines offshore-wind absorption window.";
end

%% ========================================================================
%% 局部函数 19：储能索引函数
function idx = get_storage_idx_local(cost_or_cost_y, name)
% get_storage_idx_local
% -------------------------------------------------------------------------
% 根据储能名称读取 storage index，避免硬编码 1/2/3。
% -------------------------------------------------------------------------

assert(isfield(cost_or_cost_y,'storage'), 'cost.storage missing.');

names = strings(numel(cost_or_cost_y.storage),1);
for i = 1:numel(cost_or_cost_y.storage)
    names(i) = upper(string(cost_or_cost_y.storage(i).name));
end

key = upper(string(name));

idx = find(names == key, 1, 'first');

% 兼容别名
if isempty(idx)
    if key == "BESS"
        idx = find(names == "BAT" | contains(names,"LI"), 1, 'first');
    elseif key == "VRB"
        idx = find(names == "FLOW" | names == "VFB" | contains(names,"VANADIUM"), 1, 'first');
    elseif key == "H2"
        idx = find(names == "HYDROGEN" | names == "H₂" | contains(names,"H2"), 1, 'first');
    end
end

assert(~isempty(idx), 'Storage technology "%s" not found. Existing names: %s', ...
    key, strjoin(names, ', '));

end

function h2_target = build_h2_monthly_target_local(IN, pid, iy_all, Etarget_y, cfg)
% build_h2_monthly_target_local
% -------------------------------------------------------------------------
% 将年度海风交付目标 Etarget_y 分配为 12 个月目标。
%
% 推荐口径：
%   load_share：按该省该年的月度负荷电量占比分配。
%
% 备用口径：
%   hour_share：按各月代表权重小时数占比分配。
% -------------------------------------------------------------------------

assert(isfield(cfg,'current_w_hours'), 'cfg.current_w_hours missing.');
assert(isfield(cfg,'current_month'),   'cfg.current_month missing.');

w     = double(cfg.current_w_hours(:));
month = double(cfg.current_month(:));

M = 12;
assert(numel(w)==numel(month), 'w and month length mismatch.');

mode = "load_share";
if isfield(cfg,'h2') && isfield(cfg.h2,'target_alloc') && ~isempty(cfg.h2.target_alloc)
    mode = lower(string(cfg.h2.target_alloc));
end

basis_MWh = zeros(M,1);
source = "";

switch mode

    case "load_share"
        if isfield(IN,'demand') && isfield(IN.demand,'D_MW') && ...
                size(IN.demand.D_MW,1) >= pid && size(IN.demand.D_MW,2) >= iy_all

            D = squeeze(IN.demand.D_MW(pid, iy_all, :));
            D = double(D(:));
            D(~isfinite(D)) = 0;
            D = max(D, 0);

            assert(numel(D)==numel(w), ...
                'IN.demand.D_MW length mismatch when building H2 monthly target.');

            basis_MWh = accumarray(month, D .* w, [M,1], @sum, 0);
            source = "load_share";

            % 若负荷数据异常，则稳健回退到小时数占比
            if sum(basis_MWh, 'omitnan') <= 0
                basis_MWh = accumarray(month, w, [M,1], @sum, 0);
                source = "hour_share_fallback_due_to_zero_load";
            end

        else
            basis_MWh = accumarray(month, w, [M,1], @sum, 0);
            source = "hour_share_fallback_no_demand";
        end

    case "hour_share"
        basis_MWh = accumarray(month, w, [M,1], @sum, 0);
        source = "hour_share";

    otherwise
        error('Unsupported cfg.h2.target_alloc="%s". Use "load_share" or "hour_share".', mode);
end

basis_MWh(~isfinite(basis_MWh)) = 0;
basis_MWh = max(basis_MWh, 0);

den = sum(basis_MWh, 'omitnan');
assert(den > 0, 'H2 monthly target basis has zero total.');

target_frac = basis_MWh ./ den;
Etarget_month_MWh = double(Etarget_y) .* target_frac;

h2_target = struct();
h2_target.Etarget_month_MWh = Etarget_month_MWh(:);
h2_target.target_frac       = target_frac(:);
h2_target.basis_MWh         = basis_MWh(:);
h2_target.source            = source;
h2_target.Etarget_year_MWh  = double(Etarget_y);

% QA：月度目标加总必须回到年度目标
assert(abs(sum(Etarget_month_MWh,'omitnan') - double(Etarget_y)) <= max(1e-6, 1e-8*max(1,double(Etarget_y))), ...
    'H2 monthly target does not sum to annual Etarget_y.');

end

function sysH2 = monthly_h2_lp_local(monthly_Puse_MWh, monthly_target_MWh, month_hours, cost_h, prev, cfg)
% monthly_h2_lp_local
% -------------------------------------------------------------------------
% H2 月度能量平衡层：由"月度交付目标错配"触发，而不是由小时弃风触发。
%
% 输入：
%   monthly_Puse_MWh   : VRB 小时层后，每月被消纳窗口接收的海风电量 [12x1]
%   monthly_target_MWh : 年度海风目标分配到每月后的目标电量 [12x1]
%   month_hours        : 每月代表权重小时数 [12x1]
%
% 定义：
%   charge_source(m)    = max(Puse(m) - target(m), 0)
%   discharge_target(m) = max(target(m) - Puse(m), 0)
%
% 能量口径：
%   direct_after_H2(m) = Puse(m) - hch(m)
%   final_delivery(m) = direct_after_H2(m) + hdis(m)
%
% 这避免了把同一度电同时算作"直接交付"和"制氢充电"的双计数。
% -------------------------------------------------------------------------

cfg = ensure_runtime_cfg_local(cfg);

monthly_Puse_MWh   = double(monthly_Puse_MWh(:));
monthly_target_MWh = double(monthly_target_MWh(:));
month_hours        = double(month_hours(:));

M = 12;
assert(numel(monthly_Puse_MWh)==M,   'monthly_Puse_MWh must be 12x1.');
assert(numel(monthly_target_MWh)==M, 'monthly_target_MWh must be 12x1.');
assert(numel(month_hours)==M,        'month_hours must be 12x1.');

monthly_Puse_MWh(~isfinite(monthly_Puse_MWh)) = 0;
monthly_target_MWh(~isfinite(monthly_target_MWh)) = 0;
month_hours(~isfinite(month_hours)) = 0;

monthly_Puse_MWh   = max(monthly_Puse_MWh, 0);
monthly_target_MWh = max(monthly_target_MWh, 0);
month_hours        = max(month_hours, 0);

% 月度错配信号
charge_source_MWh    = max(monthly_Puse_MWh - monthly_target_MWh, 0);
discharge_target_MWh = max(monthly_target_MWh - monthly_Puse_MWh, 0);

Ph_prev = double(prev.P_MW);
Eh_prev = double(prev.E_MWh);
Ch_prev = double(prev.C_USDyr);

eta_ch  = double(cost_h.eta_ch);
eta_dis = double(cost_h.eta_dis);

assert(isfinite(eta_ch)  && eta_ch  > 0 && eta_ch  <= 1, 'H2 eta_ch invalid.');
assert(isfinite(eta_dis) && eta_dis > 0 && eta_dis <= 1, 'H2 eta_dis invalid.');

if ~isfield(cost_h,'self_discharge_frac_per_hour')
    sd_h = 0;
else
    sd_h = double(cost_h.self_discharge_frac_per_hour);
    if ~isfinite(sd_h) || sd_h < 0
        sd_h = 0;
    end
end

duration_min_h = 720;
if isfield(cfg,'h2') && isfield(cfg.h2,'duration_min_h') && ~isempty(cfg.h2.duration_min_h)
    duration_min_h = double(cfg.h2.duration_min_h);
end

lambda_def = double(cfg.M_slack_USD_per_MWh);
if isfield(cfg,'h2') && isfield(cfg.h2,'lambda_monthly_deficit_USD_per_MWh') && ...
        ~isempty(cfg.h2.lambda_monthly_deficit_USD_per_MWh)
    lambda_def = double(cfg.h2.lambda_monthly_deficit_USD_per_MWh);
end

assert(isfinite(lambda_def) && lambda_def >= 0, 'H2 monthly deficit penalty invalid.');

% 决策变量：
% z = [hch(12); hdis(12); hsoc(12); Ph_add; Eh_add; unmet_deficit(12)]
idx_hch   = 1:M;
idx_hdis  = M + (1:M);
idx_hsoc  = 2*M + (1:M);
idx_Ph_add = 3*M + 1;
idx_Eh_add = 3*M + 2;
idx_unmet  = 3*M + 2 + (1:M);

N = idx_unmet(end);

f = zeros(N,1);

% H2 放电可变运维成本
f(idx_hdis) = double(cost_h.VOM_USD_per_MWh);

% 新增功率与能量容量成本
f(idx_Ph_add) = double(cost_h.fixed_annual_USD_per_MWyr);
f(idx_Eh_add) = double(cost_h.energy_annual_USD_per_MWhyr);

% 月度目标缺口未覆盖惩罚
f(idx_unmet) = lambda_def;

lb = zeros(N,1);
ub = inf(N,1);

% H2 只能从"高于月度目标的 Puse"中充电
ub(idx_hch) = charge_source_MWh;

% H2 放电最多覆盖该月目标缺口
ub(idx_hdis) = discharge_target_MWh;

% 未满足缺口最多等于原始缺口
ub(idx_unmet) = discharge_target_MWh;

% -------------------------------------------------------------------------
% 等式约束 1：月度 SOC 跨月循环
% -------------------------------------------------------------------------
I = [];
J = [];
V = [];
beq = [];
rows = 0;

for m = 1:M
    m2 = m + 1;
    if m == M
        m2 = 1;
    end

    loss_m = 1 - (1 - sd_h)^max(month_hours(m), 0);

    % soc(m2) - (1-loss)*soc(m) - eta_ch*hch(m) + hdis(m)/eta_dis = 0
    rows = rows + 1;

    I = [I, rows, rows, rows, rows]; %#ok<AGROW>
    J = [J, idx_hsoc(m2), idx_hsoc(m), idx_hch(m), idx_hdis(m)]; %#ok<AGROW>
    V = [V, 1, -(1-loss_m), -eta_ch, 1/eta_dis]; %#ok<AGROW>

    beq(rows,1) = 0;
end

% -------------------------------------------------------------------------
% 等式约束 2：每月缺口覆盖
% hdis(m) + unmet_deficit(m) = discharge_target(m)
% -------------------------------------------------------------------------
for m = 1:M
    rows = rows + 1;

    I = [I, rows, rows]; %#ok<AGROW>
    J = [J, idx_hdis(m), idx_unmet(m)]; %#ok<AGROW>
    V = [V, 1, 1]; %#ok<AGROW>

    beq(rows,1) = discharge_target_MWh(m);
end

Aeq = sparse(I,J,V,rows,N);

% -------------------------------------------------------------------------
% 不等式约束：H2 功率、能量容量与最小时长
% -------------------------------------------------------------------------
I = [];
J = [];
V = [];
b = [];
rows = 0;

for m = 1:M
    mh = max(month_hours(m), 1e-9);

    % hch(m) <= (Ph_prev + Ph_add) * month_hours
    rows = rows + 1;
    I = [I, rows, rows]; %#ok<AGROW>
    J = [J, idx_hch(m), idx_Ph_add]; %#ok<AGROW>
    V = [V, 1, -mh]; %#ok<AGROW>
    b(rows,1) = mh * Ph_prev;

    % hdis(m) <= (Ph_prev + Ph_add) * month_hours
    rows = rows + 1;
    I = [I, rows, rows]; %#ok<AGROW>
    J = [J, idx_hdis(m), idx_Ph_add]; %#ok<AGROW>
    V = [V, 1, -mh]; %#ok<AGROW>
    b(rows,1) = mh * Ph_prev;

    % hsoc(m) <= Eh_prev + Eh_add
    rows = rows + 1;
    I = [I, rows, rows]; %#ok<AGROW>
    J = [J, idx_hsoc(m), idx_Eh_add]; %#ok<AGROW>
    V = [V, 1, -1]; %#ok<AGROW>
    b(rows,1) = Eh_prev;
end

% H2 最小时长约束：
% Eh_total >= duration_min_h * Ph_total
% -Eh_add + duration_min_h * Ph_add <= Eh_prev - duration_min_h * Ph_prev
rows = rows + 1;
I = [I, rows, rows];
J = [J, idx_Eh_add, idx_Ph_add]; 
V = [V, -1, duration_min_h]; 
b(rows,1) = Eh_prev - duration_min_h * Ph_prev;

A = sparse(I,J,V,rows,N);

opt = optimoptions('linprog', ...
    'Display','none', ...
    'Algorithm','dual-simplex');

[z, fval, exitflag] = linprog(f, A, b, Aeq, beq, lb, ub, opt);

if exitflag <= 0
    warning('monthly_h2_lp_local failed. exitflag=%d. Return zero H2 and full monthly deficit unmet.', exitflag);

    hch   = zeros(M,1);
    hdis  = zeros(M,1);
    hsoc  = zeros(M,1);
    unmet = discharge_target_MWh;

    Ph_add = 0;
    Eh_add = 0;
    fval = lambda_def * sum(unmet, 'omitnan');

else
    hch   = z(idx_hch);
    hdis  = z(idx_hdis);
    hsoc  = z(idx_hsoc);
    unmet = z(idx_unmet);

    Ph_add = z(idx_Ph_add);
    Eh_add = z(idx_Eh_add);
end

Ph = Ph_prev + Ph_add;
Eh = Eh_prev + Eh_add;

unused_charge_source_MWh = max(0, charge_source_MWh - hch);
direct_after_H2_MWh      = max(0, monthly_Puse_MWh - hch);
final_delivery_MWh       = direct_after_H2_MWh + hdis;

C_add = ...
    double(cost_h.fixed_annual_USD_per_MWyr) * Ph_add + ...
    double(cost_h.energy_annual_USD_per_MWhyr) * Eh_add + ...
    double(cost_h.VOM_USD_per_MWh) * sum(hdis, 'omitnan');

sysH2 = struct();
sysH2.exitflag = exitflag;
sysH2.obj = fval;

sysH2.monthly_Puse_before_H2_MWh = monthly_Puse_MWh;
sysH2.monthly_target_MWh         = monthly_target_MWh;

sysH2.charge_source_MWh          = charge_source_MWh;
sysH2.discharge_target_MWh       = discharge_target_MWh;
sysH2.unused_charge_source_MWh   = unused_charge_source_MWh;
sysH2.unmet_deficit_MWh          = unmet;

sysH2.charge_MWh                 = hch;
sysH2.discharge_MWh              = hdis;
sysH2.soc_MWh                    = hsoc;

sysH2.direct_after_H2_MWh        = direct_after_H2_MWh;
sysH2.final_delivery_MWh         = final_delivery_MWh;

sysH2.P_prev_MW = Ph_prev;
sysH2.E_prev_MWh = Eh_prev;
sysH2.P_add_MW   = Ph_add;
sysH2.E_add_MWh  = Eh_add;
sysH2.P_MW       = Ph;
sysH2.E_MWh      = Eh;

sysH2.C_prev_annual_USDyr  = Ch_prev;
sysH2.C_add_annual_USDyr   = C_add;
sysH2.C_total_annual_USDyr = Ch_prev + C_add;

sysH2.E_charge_h2_MWh             = sum(hch, 'omitnan');
sysH2.E_del_h2_MWh                = sum(hdis, 'omitnan');
sysH2.E_direct_after_H2_MWh       = sum(direct_after_H2_MWh, 'omitnan');
sysH2.E_del_total_after_H2_MWh    = sum(final_delivery_MWh, 'omitnan');
sysH2.E_monthly_unmet_after_H2_MWh = sum(unmet, 'omitnan');
sysH2.E_h2_conversion_loss_MWh    = max(0, sum(hch,'omitnan') - sum(hdis,'omitnan'));

% 兼容旧字段名：这里不再表示真实弃风，只表示未被用于跨月转移的月度富余源
sysH2.surplus_raw_MWh     = charge_source_MWh;
sysH2.headroom_raw_MWh    = discharge_target_MWh;
sysH2.surplus_net_MWh     = charge_source_MWh;
sysH2.headroom_net_MWh    = discharge_target_MWh;
sysH2.E_curt_after_H2_MWh = unused_charge_source_MWh;

% 强制物理 QA
if Ph > 1e-6
    assert(Eh >= duration_min_h * Ph - 1e-4, ...
        'H2 duration constraint violated: E=%.6g, P=%.6g, duration_min=%.6g.', ...
        Eh, Ph, duration_min_h);
end

assert(all(hch <= charge_source_MWh + 1e-6), 'H2 charge exceeds monthly charge source.');
assert(all(hdis <= discharge_target_MWh + 1e-6), 'H2 discharge exceeds monthly discharge target.');
assert(all(direct_after_H2_MWh >= -1e-6), 'direct_after_H2_MWh is negative.');

end

function sys = attach_h2_result_to_sys_local(sys, sysH2, cost_h, Etarget_MWh)
% attach_h2_result_to_sys_local
% -------------------------------------------------------------------------
% 将单独求解的 H2 月度层结果合并回省级 sys。
%
% 关键修正：
%   旧口径：E_del = Puse + H2_discharge
%   新口径：E_del = Puse - H2_charge + H2_discharge
%
% 因为 H2 充电来自月度 Puse 的富余部分，不能同时算作直接交付。
% -------------------------------------------------------------------------

sys.H2 = struct();
sys.H2.P_MW      = sysH2.P_MW;
sys.H2.E_MWh     = sysH2.E_MWh;
sys.H2.P_add_MW  = sysH2.P_add_MW;
sys.H2.E_add_MWh = sysH2.E_add_MWh;
sys.H2.exitflag = sysH2.exitflag;
sys.H2.obj      = sysH2.obj;

sys.H2.P_prev_MW  = sysH2.P_prev_MW;
sys.H2.E_prev_MWh = sysH2.E_prev_MWh;

sys.H2.C_add_annual_USDyr   = sysH2.C_add_annual_USDyr;
sys.H2.C_prev_annual_USDyr  = sysH2.C_prev_annual_USDyr;
sys.H2.C_total_annual_USDyr = sysH2.C_total_annual_USDyr;

% 月度结果
sys.monthly.H2_charge_source_MWh        = sysH2.charge_source_MWh;
sys.monthly.H2_discharge_target_MWh     = sysH2.discharge_target_MWh;
sys.monthly.H2_unused_charge_source_MWh = sysH2.unused_charge_source_MWh;
sys.monthly.H2_unmet_deficit_MWh        = sysH2.unmet_deficit_MWh;

sys.monthly.H2_charge_MWh    = sysH2.charge_MWh;
sys.monthly.H2_discharge_MWh = sysH2.discharge_MWh;
sys.monthly.H2_soc_MWh       = sysH2.soc_MWh;

sys.monthly.direct_after_H2_MWh         = sysH2.direct_after_H2_MWh;
sys.monthly.final_delivery_after_H2_MWh = sysH2.final_delivery_MWh;

% 旧字段兼容：这里不再把 H2 未使用富余解释为系统弃风
if isfield(sys.monthly,'curt_before_H2_MWh')
    sys.monthly.curt_after_H2_MWh = sys.monthly.curt_before_H2_MWh;
else
    sys.monthly.curt_after_H2_MWh = zeros(12,1);
end

% 系统总量更新
sys.E_del_before_H2_MWh          = sys.E_del_vrb_MWh;
sys.E_h2_charge_MWh              = sysH2.E_charge_h2_MWh;
sys.E_del_h2_MWh                 = sysH2.E_del_h2_MWh;
sys.E_del_direct_after_H2_MWh    = sysH2.E_direct_after_H2_MWh;
sys.E_del_MWh                    = sysH2.E_del_total_after_H2_MWh;
sys.E_h2_conversion_loss_MWh     = sysH2.E_h2_conversion_loss_MWh;
sys.E_monthly_unmet_after_H2_MWh = sysH2.E_monthly_unmet_after_H2_MWh;

% H2 的月度错配转移不应改写真实小时弃风口径。
% 原来的 sys.E_curt_before_H2_MWh 仍然是 VRB 后小时弃风。
if isfield(sys,'E_curt_before_H2_MWh')
    sys.E_curt_MWh = sys.E_curt_before_H2_MWh;
else
    sys.E_curt_before_H2_MWh = 0;
    sys.E_curt_MWh = 0;
end

% 年度 slack 重新按最终电交付量计算。
% 注意：这会暴露 H2 转换损失导致的年度交付缺口。
if nargin >= 4 && ~isempty(Etarget_MWh)
    sys.slack_before_H2_MWh = sys.slack_MWh;
    sys.slack_MWh = max(0, double(Etarget_MWh) - sys.E_del_MWh);
end

% 成本更新
if ~isfield(sys,'C_H2_annual_USDyr')
    sys.C_H2_annual_USDyr = 0;
end

old_CH2 = sys.C_H2_annual_USDyr;
sys.C_H2_annual_USDyr = sysH2.C_total_annual_USDyr;

sys.C_total_annual_USDyr = sys.C_total_annual_USDyr - old_CH2 + sys.C_H2_annual_USDyr;

if isfield(sys,'C_marginal_annual_USDyr')
    sys.C_marginal_annual_USDyr = sys.C_marginal_annual_USDyr - old_CH2 + sysH2.C_add_annual_USDyr;
end

sys.LCOE_sys_USD_per_MWh = sys.C_total_annual_USDyr / max(sys.E_del_MWh, 1e-9);

% 记录 H2 成本参数
sys.H2.cost_note = sprintf('H2 energy annual cost = %.3f USD/MWh-yr; fixed annual power cost = %.3f USD/MW-yr.', ...
    double(cost_h.energy_annual_USD_per_MWhyr), ...
    double(cost_h.fixed_annual_USD_per_MWyr));

end

function sysH2 = empty_h2_monthly_result_local()

z = zeros(12,1);

sysH2 = struct();
sysH2.exitflag = 1;
sysH2.obj = 0;

sysH2.monthly_Puse_before_H2_MWh = z;
sysH2.monthly_target_MWh         = z;

sysH2.charge_source_MWh          = z;
sysH2.discharge_target_MWh       = z;
sysH2.unused_charge_source_MWh   = z;
sysH2.unmet_deficit_MWh          = z;

sysH2.charge_MWh    = z;
sysH2.discharge_MWh = z;
sysH2.soc_MWh       = z;

sysH2.direct_after_H2_MWh = z;
sysH2.final_delivery_MWh  = z;

sysH2.P_prev_MW = 0;
sysH2.E_prev_MWh = 0;
sysH2.P_add_MW = 0;
sysH2.E_add_MWh = 0;
sysH2.P_MW = 0;
sysH2.E_MWh = 0;

sysH2.C_prev_annual_USDyr = 0;
sysH2.C_add_annual_USDyr = 0;
sysH2.C_total_annual_USDyr = 0;

sysH2.E_charge_h2_MWh = 0;
sysH2.E_del_h2_MWh = 0;
sysH2.E_direct_after_H2_MWh = 0;
sysH2.E_del_total_after_H2_MWh = 0;
sysH2.E_monthly_unmet_after_H2_MWh = 0;
sysH2.E_h2_conversion_loss_MWh = 0;

% 兼容旧字段
sysH2.surplus_raw_MWh = z;
sysH2.headroom_raw_MWh = z;
sysH2.surplus_net_MWh = z;
sysH2.headroom_net_MWh = z;
sysH2.E_curt_after_H2_MWh = z;

end

function cfg = ensure_runtime_cfg_local(cfg)
% ensure_runtime_cfg_local
% -------------------------------------------------------------------------
% 统一补齐 run_coastal_2025_2050_ramp_learning_lp_v2_0512 所需运行参数。
% 只补数值容差、筛选阈值、开关参数，不改变核心模型机制。
% -------------------------------------------------------------------------

if nargin < 1 || isempty(cfg) || ~isstruct(cfg)
    cfg = struct();
end

% ===================== 基础输入路径与情景 =====================
if ~isfield(cfg,'IN_MAT') || isempty(cfg.IN_MAT)
    cfg.IN_MAT = 'inner_inputs_2016_v3.mat';
end

if ~isfield(cfg,'scenario') || isempty(cfg.scenario)
    cfg.scenario = "mid";
else
    cfg.scenario = string(cfg.scenario);
end

if ~isfield(cfg,'year_start') || isempty(cfg.year_start)
    cfg.year_start = 2025;
end

if ~isfield(cfg,'year_end') || isempty(cfg.year_end)
    cfg.year_end = 2050;
end

if ~isfield(cfg,'verbose') || isempty(cfg.verbose)
    cfg.verbose = true;
end
cfg.verbose = logical(cfg.verbose);

% ===================== 学习情景开关 =====================
% no_storage_learning = true：
%   只冻结储能内生学习，使 BESS/VRB/H2 成本保持 2025 水平；
%   不冻结风电外生成本下降，因为风电成本已经在 prep 的 IN.wind 中逐年写好。
if ~isfield(cfg,'no_storage_learning') || isempty(cfg.no_storage_learning)
    cfg.no_storage_learning = false;
end

% 兼容你以后可能写的 cfg.no_learning=true。
% 这里明确解释为"无储能学习"，不是"所有技术成本都固定"。
if isfield(cfg,'no_learning') && ~isempty(cfg.no_learning)
    cfg.no_storage_learning = logical(cfg.no_learning);
end

cfg.no_storage_learning = logical(cfg.no_storage_learning);

if ~isfield(cfg,'learning_case') || isempty(cfg.learning_case)
    if cfg.no_storage_learning
        cfg.learning_case = "S0_no_learning";
    else
        cfg.learning_case = "S2_exogenous_plus_endogenous";
    end
end
cfg.learning_case = StorageLearningUtils.normalize_learning_case(cfg.learning_case);
cfg.no_storage_learning = cfg.learning_case == "S0_no_learning";

if ~isfield(cfg,'prov_list')
    cfg.prov_list = [];
end

% ===================== 数值清理阈值 =====================
% tiny_x 用于把 LP 求解后的极小数值噪声清零。
% 不建议设太大，否则可能误删真实的小规模开发比例。
if ~isfield(cfg,'tiny_x') || isempty(cfg.tiny_x)
    cfg.tiny_x = 1e-7;
end
cfg.tiny_x = double(cfg.tiny_x);

assert(isfinite(cfg.tiny_x) && cfg.tiny_x >= 0 && cfg.tiny_x < 1e-2, ...
    'cfg.tiny_x must be a finite nonnegative scalar smaller than 1e-2.');

% ===================== 项目侧 BESS ramp 参数 =====================
if ~isfield(cfg,'ramp_rate_site') || isempty(cfg.ramp_rate_site)
    cfg.ramp_rate_site = 0.05;
end

cfg.ramp_rate_site = double(cfg.ramp_rate_site);

assert(isfinite(cfg.ramp_rate_site) && cfg.ramp_rate_site >= 0, ...
    'cfg.ramp_rate_site must be a nonnegative finite scalar.');

if ~isfield(cfg,'site_bess_soc_closure_hours') || isempty(cfg.site_bess_soc_closure_hours)
    cfg.site_bess_soc_closure_hours = 24;
end
cfg.site_bess_soc_closure_hours = double(cfg.site_bess_soc_closure_hours);
assert(isfinite(cfg.site_bess_soc_closure_hours) && cfg.site_bess_soc_closure_hours >= 1, ...
    'cfg.site_bess_soc_closure_hours must be positive and finite.');

if ~isfield(cfg,'lambda_curt_site_USD_per_MWh') || isempty(cfg.lambda_curt_site_USD_per_MWh)
    cfg.lambda_curt_site_USD_per_MWh = 1e6;
end
cfg.lambda_curt_site_USD_per_MWh = double(cfg.lambda_curt_site_USD_per_MWh);

% ===================== 系统侧消纳窗口参数 =====================
if ~isfield(cfg,'absorb') || isempty(cfg.absorb) || ~isstruct(cfg.absorb)
    cfg.absorb = struct();
end

if ~isfield(cfg.absorb,'alpha')
    cfg.absorb.alpha = [];
end

if ~isfield(cfg,'lambda_curt_absorb_USD_per_MWh') || isempty(cfg.lambda_curt_absorb_USD_per_MWh)
    cfg.lambda_curt_absorb_USD_per_MWh = 0;
end
cfg.lambda_curt_absorb_USD_per_MWh = double(cfg.lambda_curt_absorb_USD_per_MWh);

assert(isfinite(cfg.lambda_curt_absorb_USD_per_MWh) && cfg.lambda_curt_absorb_USD_per_MWh >= 0, ...
    'cfg.lambda_curt_absorb_USD_per_MWh must be a nonnegative finite scalar.');

% ===================== 年度目标 slack 惩罚 =====================
if ~isfield(cfg,'delivery') || isempty(cfg.delivery) || ~isstruct(cfg.delivery)
    cfg.delivery = struct();
end
if ~isfield(cfg.delivery,'mode') || isempty(cfg.delivery.mode)
    cfg.delivery.mode = "deliverable_product_curve";
end
cfg.delivery.mode = string(cfg.delivery.mode);
if ~isfield(cfg.delivery,'shape_type') || isempty(cfg.delivery.shape_type)
    cfg.delivery.shape_type = "load_following";
end
cfg.delivery.shape_type = string(cfg.delivery.shape_type);
assert(any(cfg.delivery.shape_type == ["load_following","flat","relaxed_load_following"]), ...
    'cfg.delivery.shape_type must be load_following, flat, or relaxed_load_following.');
if ~isfield(cfg.delivery,'enable_curtailment_cap') || isempty(cfg.delivery.enable_curtailment_cap)
    cfg.delivery.enable_curtailment_cap = true;
end
cfg.delivery.enable_curtailment_cap = logical(cfg.delivery.enable_curtailment_cap);
if ~isfield(cfg.delivery,'curtailment_cap_frac') || isempty(cfg.delivery.curtailment_cap_frac)
    cfg.delivery.curtailment_cap_frac = 0.10;
end
cfg.delivery.curtailment_cap_frac = double(cfg.delivery.curtailment_cap_frac);
assert(isfinite(cfg.delivery.curtailment_cap_frac) && cfg.delivery.curtailment_cap_frac >= 0, ...
    'cfg.delivery.curtailment_cap_frac must be nonnegative and finite.');
if ~isfield(cfg.delivery,'lambda_curtail_USD_per_MWh') || isempty(cfg.delivery.lambda_curtail_USD_per_MWh)
    cfg.delivery.lambda_curtail_USD_per_MWh = 50;
end
cfg.delivery.lambda_curtail_USD_per_MWh = double(cfg.delivery.lambda_curtail_USD_per_MWh);
assert(isfinite(cfg.delivery.lambda_curtail_USD_per_MWh) && cfg.delivery.lambda_curtail_USD_per_MWh >= 0, ...
    'cfg.delivery.lambda_curtail_USD_per_MWh must be nonnegative and finite.');
cfg.lambda_curt_absorb_USD_per_MWh = cfg.delivery.lambda_curtail_USD_per_MWh;

if ~isfield(cfg.delivery,'enable_dev_pos_cap') || isempty(cfg.delivery.enable_dev_pos_cap)
    cfg.delivery.enable_dev_pos_cap = false;
end
cfg.delivery.enable_dev_pos_cap = logical(cfg.delivery.enable_dev_pos_cap);
if ~isfield(cfg.delivery,'dev_pos_cap_frac') || isempty(cfg.delivery.dev_pos_cap_frac)
    cfg.delivery.dev_pos_cap_frac = 0.30;
end
cfg.delivery.dev_pos_cap_frac = double(cfg.delivery.dev_pos_cap_frac);
assert(isfinite(cfg.delivery.dev_pos_cap_frac) && cfg.delivery.dev_pos_cap_frac >= 0, ...
    'cfg.delivery.dev_pos_cap_frac must be nonnegative and finite.');
if ~isfield(cfg.delivery,'lambda_shape_pos_USD_per_MWh') || isempty(cfg.delivery.lambda_shape_pos_USD_per_MWh)
    cfg.delivery.lambda_shape_pos_USD_per_MWh = 0;
end
if ~isfield(cfg.delivery,'lambda_shape_neg_USD_per_MWh') || isempty(cfg.delivery.lambda_shape_neg_USD_per_MWh)
    cfg.delivery.lambda_shape_neg_USD_per_MWh = 0;
end
if ~isfield(cfg.delivery,'enforce_hourly_shape_exact') || isempty(cfg.delivery.enforce_hourly_shape_exact)
    cfg.delivery.enforce_hourly_shape_exact = false;
end
cfg.delivery.enforce_hourly_shape_exact = logical(cfg.delivery.enforce_hourly_shape_exact);
if ~isfield(cfg.delivery,'lambda_shape_short_USD_per_MWh') || isempty(cfg.delivery.lambda_shape_short_USD_per_MWh)
    cfg.delivery.lambda_shape_short_USD_per_MWh = 1000;
end
if ~isfield(cfg.delivery,'lambda_shape_over_USD_per_MWh') || isempty(cfg.delivery.lambda_shape_over_USD_per_MWh)
    cfg.delivery.lambda_shape_over_USD_per_MWh = 100;
end
if ~isfield(cfg.delivery,'scale_shape_penalty_by_beta') || isempty(cfg.delivery.scale_shape_penalty_by_beta)
    cfg.delivery.scale_shape_penalty_by_beta = true;
end
cfg.delivery.lambda_shape_short_USD_per_MWh = double(cfg.delivery.lambda_shape_short_USD_per_MWh);
cfg.delivery.lambda_shape_over_USD_per_MWh = double(cfg.delivery.lambda_shape_over_USD_per_MWh);
cfg.delivery.scale_shape_penalty_by_beta = logical(cfg.delivery.scale_shape_penalty_by_beta);
assert(all(isfinite([cfg.delivery.lambda_shape_short_USD_per_MWh cfg.delivery.lambda_shape_over_USD_per_MWh])) && ...
    cfg.delivery.lambda_shape_short_USD_per_MWh >= 0 && cfg.delivery.lambda_shape_over_USD_per_MWh >= 0, ...
    'delivery soft shape penalties must be nonnegative finite scalars.');
if ~isfield(cfg.delivery,'shape_credit_min_frac') || isempty(cfg.delivery.shape_credit_min_frac)
    cfg.delivery.shape_credit_min_frac = 0.80;
end
if ~isfield(cfg.delivery,'lambda_credit_gap_USD_per_MWh') || isempty(cfg.delivery.lambda_credit_gap_USD_per_MWh)
    cfg.delivery.lambda_credit_gap_USD_per_MWh = 1000;
end
if ~isfield(cfg.delivery,'lambda_shape_quality_slack_USD_per_MWh') || isempty(cfg.delivery.lambda_shape_quality_slack_USD_per_MWh)
    cfg.delivery.lambda_shape_quality_slack_USD_per_MWh = 1000;
end
cfg.delivery.shape_credit_min_frac = double(cfg.delivery.shape_credit_min_frac);
cfg.delivery.lambda_credit_gap_USD_per_MWh = double(cfg.delivery.lambda_credit_gap_USD_per_MWh);
cfg.delivery.lambda_shape_quality_slack_USD_per_MWh = double(cfg.delivery.lambda_shape_quality_slack_USD_per_MWh);
assert(cfg.delivery.shape_credit_min_frac >= 0 && cfg.delivery.shape_credit_min_frac <= 1, ...
    'cfg.delivery.shape_credit_min_frac must be within [0,1].');
assert(isfinite(cfg.delivery.lambda_credit_gap_USD_per_MWh) && cfg.delivery.lambda_credit_gap_USD_per_MWh >= 0, ...
    'cfg.delivery.lambda_credit_gap_USD_per_MWh must be nonnegative and finite.');
cfg.delivery.lambda_shape_pos_USD_per_MWh = double(cfg.delivery.lambda_shape_pos_USD_per_MWh);
cfg.delivery.lambda_shape_neg_USD_per_MWh = double(cfg.delivery.lambda_shape_neg_USD_per_MWh);
assert(all(isfinite([cfg.delivery.lambda_shape_pos_USD_per_MWh cfg.delivery.lambda_shape_neg_USD_per_MWh])) && ...
    cfg.delivery.lambda_shape_pos_USD_per_MWh >= 0 && cfg.delivery.lambda_shape_neg_USD_per_MWh >= 0, ...
    'delivery shape penalties must be nonnegative finite scalars.');
if ~isfield(cfg.delivery,'keep_legacy_Pabsorb_field') || isempty(cfg.delivery.keep_legacy_Pabsorb_field)
    cfg.delivery.keep_legacy_Pabsorb_field = true;
end
cfg.delivery.keep_legacy_Pabsorb_field = logical(cfg.delivery.keep_legacy_Pabsorb_field);
if ~isfield(cfg.delivery,'enable_excess_cap') || isempty(cfg.delivery.enable_excess_cap)
    cfg.delivery.enable_excess_cap = true;
end
cfg.delivery.enable_excess_cap = logical(cfg.delivery.enable_excess_cap);
if ~isfield(cfg.delivery,'excess_cap_frac') || isempty(cfg.delivery.excess_cap_frac)
    cfg.delivery.excess_cap_frac = 0.10;
end
if ~isfield(cfg.delivery,'lambda_excess_overcap_USD_per_MWh') || isempty(cfg.delivery.lambda_excess_overcap_USD_per_MWh)
    cfg.delivery.lambda_excess_overcap_USD_per_MWh = 1000;
end
cfg.delivery.excess_cap_frac = double(cfg.delivery.excess_cap_frac);
cfg.delivery.lambda_excess_overcap_USD_per_MWh = double(cfg.delivery.lambda_excess_overcap_USD_per_MWh);
assert(isfinite(cfg.delivery.excess_cap_frac) && cfg.delivery.excess_cap_frac >= 0, ...
    'cfg.delivery.excess_cap_frac must be nonnegative and finite.');
assert(isfinite(cfg.delivery.lambda_excess_overcap_USD_per_MWh) && cfg.delivery.lambda_excess_overcap_USD_per_MWh >= 0, ...
    'cfg.delivery.lambda_excess_overcap_USD_per_MWh must be nonnegative and finite.');

% Delivery responsibility fields use cfg.delivery first, with cfg.h2 kept
% only as a legacy fallback for older callers.
delivery_defaults = struct( ...
    'monthly_shape_driver',"rho", ...
    'rho_shape_start',0.05, ...
    'rho_shape_full',0.20, ...
    'beta_shape_min',0.25, ...
    'beta_shape_max',1.00, ...
    'lambda_monthly_deficit_USD_per_MWh',cfg.M_slack_USD_per_MWh);
delivery_names = fieldnames(delivery_defaults);
for idelivery = 1:numel(delivery_names)
    delivery_name = delivery_names{idelivery};
    if ~isfield(cfg.delivery,delivery_name) || isempty(cfg.delivery.(delivery_name))
        if isfield(cfg,'h2') && isfield(cfg.h2,delivery_name) && ~isempty(cfg.h2.(delivery_name))
            cfg.delivery.(delivery_name) = cfg.h2.(delivery_name); % legacy fallback
        else
            cfg.delivery.(delivery_name) = delivery_defaults.(delivery_name);
        end
    end
end
cfg.delivery.monthly_shape_driver = string(cfg.delivery.monthly_shape_driver);
cfg.delivery.rho_shape_start = double(cfg.delivery.rho_shape_start);
cfg.delivery.rho_shape_full = double(cfg.delivery.rho_shape_full);
cfg.delivery.beta_shape_min = double(cfg.delivery.beta_shape_min);
cfg.delivery.beta_shape_max = double(cfg.delivery.beta_shape_max);
cfg.delivery.lambda_monthly_deficit_USD_per_MWh = double(cfg.delivery.lambda_monthly_deficit_USD_per_MWh);
assert(any(cfg.delivery.monthly_shape_driver == ["rho","year"]), ...
    'cfg.delivery.monthly_shape_driver must be "rho" or "year".');
assert(cfg.delivery.rho_shape_full > cfg.delivery.rho_shape_start, ...
    'cfg.delivery.rho_shape_full must be greater than cfg.delivery.rho_shape_start.');
assert(cfg.delivery.beta_shape_min >= 0 && cfg.delivery.beta_shape_max <= 1 && ...
    cfg.delivery.beta_shape_max >= cfg.delivery.beta_shape_min, ...
    'cfg.delivery beta_shape bounds must satisfy 0 <= min <= max <= 1.');
assert(isfinite(cfg.delivery.lambda_monthly_deficit_USD_per_MWh) && ...
    cfg.delivery.lambda_monthly_deficit_USD_per_MWh >= 0, ...
    'cfg.delivery.lambda_monthly_deficit_USD_per_MWh must be nonnegative and finite.');

if ~isfield(cfg,'sys_bess') || isempty(cfg.sys_bess) || ~isstruct(cfg.sys_bess)
    cfg.sys_bess = struct();
end
if ~isfield(cfg.sys_bess,'enabled') || isempty(cfg.sys_bess.enabled)
    cfg.sys_bess.enabled = true;
end
cfg.sys_bess.enabled = logical(cfg.sys_bess.enabled);
if ~isfield(cfg.sys_bess,'duration_h') || isempty(cfg.sys_bess.duration_h)
    cfg.sys_bess.duration_h = 2;
end
if ~isfield(cfg.sys_bess,'RTE') || isempty(cfg.sys_bess.RTE)
    cfg.sys_bess.RTE = 0.90;
end
if ~isfield(cfg.sys_bess,'enable_daily_soc_closure') || isempty(cfg.sys_bess.enable_daily_soc_closure)
    cfg.sys_bess.enable_daily_soc_closure = true;
end
if ~isfield(cfg.sys_bess,'soc_closure_hours') || isempty(cfg.sys_bess.soc_closure_hours)
    cfg.sys_bess.soc_closure_hours = 24;
end
if ~isfield(cfg.sys_bess,'enable_throughput_cap') || isempty(cfg.sys_bess.enable_throughput_cap)
    cfg.sys_bess.enable_throughput_cap = true;
end
if ~isfield(cfg.sys_bess,'max_cycles_per_day') || isempty(cfg.sys_bess.max_cycles_per_day)
    cfg.sys_bess.max_cycles_per_day = 1.0;
end
cfg.sys_bess.duration_h = double(cfg.sys_bess.duration_h);
cfg.sys_bess.RTE = double(cfg.sys_bess.RTE);
cfg.sys_bess.enable_daily_soc_closure = logical(cfg.sys_bess.enable_daily_soc_closure);
cfg.sys_bess.soc_closure_hours = double(cfg.sys_bess.soc_closure_hours);
cfg.sys_bess.enable_throughput_cap = logical(cfg.sys_bess.enable_throughput_cap);
cfg.sys_bess.max_cycles_per_day = double(cfg.sys_bess.max_cycles_per_day);
assert(isfinite(cfg.sys_bess.duration_h) && cfg.sys_bess.duration_h > 0, ...
    'cfg.sys_bess.duration_h must be positive and finite.');
assert(isfinite(cfg.sys_bess.RTE) && cfg.sys_bess.RTE > 0 && cfg.sys_bess.RTE <= 1, ...
    'cfg.sys_bess.RTE must be in (0,1].');
assert(isfinite(cfg.sys_bess.soc_closure_hours) && cfg.sys_bess.soc_closure_hours > 0, ...
    'cfg.sys_bess.soc_closure_hours must be positive and finite.');
assert(isfinite(cfg.sys_bess.max_cycles_per_day) && cfg.sys_bess.max_cycles_per_day >= 0, ...
    'cfg.sys_bess.max_cycles_per_day must be nonnegative and finite.');

if ~isfield(cfg,'M_slack_USD_per_MWh') || isempty(cfg.M_slack_USD_per_MWh)
    cfg.M_slack_USD_per_MWh = 1e5;
end
cfg.M_slack_USD_per_MWh = double(cfg.M_slack_USD_per_MWh);

assert(isfinite(cfg.M_slack_USD_per_MWh) && cfg.M_slack_USD_per_MWh >= 0, ...
    'cfg.M_slack_USD_per_MWh must be a nonnegative finite scalar.');

% ===================== VRB 参数 =====================
if ~isfield(cfg,'vrb') || isempty(cfg.vrb) || ~isstruct(cfg.vrb)
    cfg.vrb = struct();
end

if ~isfield(cfg.vrb,'external_learning_mode') || isempty(cfg.vrb.external_learning_mode)
    cfg.vrb.external_learning_mode = "modest_15pct_2050";
end
cfg.vrb.external_learning_mode = string(cfg.vrb.external_learning_mode);

if ~isfield(cfg.vrb,'external_factor_years') || isempty(cfg.vrb.external_factor_years)
    cfg.vrb.external_factor_years = [2025 2030 2035 2040 2045 2050];
end
if ~isfield(cfg.vrb,'external_factor_values') || isempty(cfg.vrb.external_factor_values)
    cfg.vrb.external_factor_values = [1.00 0.97 0.94 0.90 0.87 0.85];
end

if ~isfield(cfg.vrb,'duration_min_h') || isempty(cfg.vrb.duration_min_h)
    cfg.vrb.duration_min_h = 6;
end

if ~isfield(cfg.vrb,'duration_max_h') || isempty(cfg.vrb.duration_max_h)
    cfg.vrb.duration_max_h = 12;
end

cfg.vrb.duration_min_h = double(cfg.vrb.duration_min_h);
cfg.vrb.duration_max_h = double(cfg.vrb.duration_max_h);

assert(isfinite(cfg.vrb.duration_min_h) && cfg.vrb.duration_min_h >= 0, ...
    'cfg.vrb.duration_min_h must be a nonnegative finite scalar.');

assert(isfinite(cfg.vrb.duration_max_h) && cfg.vrb.duration_max_h >= cfg.vrb.duration_min_h, ...
    'cfg.vrb.duration_max_h must be finite and no smaller than duration_min_h.');

% ===================== VRB 角色边界参数 =====================
% VRB 是系统侧日内/跨日储能，不应无限扩张为"所有超窗电量的唯一吸收器"。
% power_cap_frac_of_wind 表示 VRB 功率容量不超过累计海风装机的一定比例。
% 主情景建议 0.25；敏感性可做 0.15、0.25、0.35。
if ~isfield(cfg.vrb,'enable_power_cap') || isempty(cfg.vrb.enable_power_cap)
    cfg.vrb.enable_power_cap = false;
end
cfg.vrb.enable_power_cap = logical(cfg.vrb.enable_power_cap);

if ~isfield(cfg.vrb,'power_cap_frac_of_wind') || isempty(cfg.vrb.power_cap_frac_of_wind)
    cfg.vrb.power_cap_frac_of_wind = 0.30;
end
cfg.vrb.power_cap_frac_of_wind = double(cfg.vrb.power_cap_frac_of_wind);

assert(isfinite(cfg.vrb.power_cap_frac_of_wind) && ...
    cfg.vrb.power_cap_frac_of_wind >= 0 && cfg.vrb.power_cap_frac_of_wind <= 2, ...
    'cfg.vrb.power_cap_frac_of_wind must be finite and within [0,2].');

if ~isfield(cfg.vrb,'cap_basis') || isempty(cfg.vrb.cap_basis)
    cfg.vrb.cap_basis = "peak_shape";
end
cfg.vrb.cap_basis = string(cfg.vrb.cap_basis);
assert(any(cfg.vrb.cap_basis == ["peak_absorb","peak_shape","wind_capacity"]), ...
    'cfg.vrb.cap_basis must be "peak_shape", "peak_absorb", or "wind_capacity".');

if ~isfield(cfg.vrb,'power_cap_frac_of_peak_absorb') || isempty(cfg.vrb.power_cap_frac_of_peak_absorb)
    cfg.vrb.power_cap_frac_of_peak_absorb = 0.6;
end
cfg.vrb.power_cap_frac_of_peak_absorb = double(cfg.vrb.power_cap_frac_of_peak_absorb);
assert(isfinite(cfg.vrb.power_cap_frac_of_peak_absorb) && ...
    cfg.vrb.power_cap_frac_of_peak_absorb >= 0 && cfg.vrb.power_cap_frac_of_peak_absorb <= 2, ...
    'cfg.vrb.power_cap_frac_of_peak_absorb must be finite and within [0,2].');

if ~isfield(cfg.vrb,'enable_72h_soc_closure') || isempty(cfg.vrb.enable_72h_soc_closure)
    cfg.vrb.enable_72h_soc_closure = true;
end
cfg.vrb.enable_72h_soc_closure = logical(cfg.vrb.enable_72h_soc_closure);

if ~isfield(cfg.vrb,'soc_closure_hours') || isempty(cfg.vrb.soc_closure_hours)
    cfg.vrb.soc_closure_hours = 72;
end
cfg.vrb.soc_closure_hours = double(cfg.vrb.soc_closure_hours);
assert(isfinite(cfg.vrb.soc_closure_hours) && cfg.vrb.soc_closure_hours > 0, ...
    'cfg.vrb.soc_closure_hours must be positive and finite.');

% VRB 年循环次数上限：防止代表周中被无限高频使用。
% 1 表示平均每天最多 1 次等效满充循环。
if ~isfield(cfg.vrb,'enable_throughput_cap') || isempty(cfg.vrb.enable_throughput_cap)
    cfg.vrb.enable_throughput_cap = true;
end
cfg.vrb.enable_throughput_cap = logical(cfg.vrb.enable_throughput_cap);

if ~isfield(cfg.vrb,'max_cycles_per_day') || isempty(cfg.vrb.max_cycles_per_day)
    cfg.vrb.max_cycles_per_day = 1.0;
end
cfg.vrb.max_cycles_per_day = double(cfg.vrb.max_cycles_per_day);

assert(isfinite(cfg.vrb.max_cycles_per_day) && cfg.vrb.max_cycles_per_day >= 0, ...
    'cfg.vrb.max_cycles_per_day must be a nonnegative finite scalar.');

% ===================== H2 月度层参数 =====================
if ~isfield(cfg,'h2') || isempty(cfg.h2) || ~isstruct(cfg.h2)
    cfg.h2 = struct();
end

if ~isfield(cfg.h2,'enable') || isempty(cfg.h2.enable)
    cfg.h2.enable = true;
end
cfg.h2.enable = logical(cfg.h2.enable);

if ~isfield(cfg.h2,'separate_monthly_lp') || isempty(cfg.h2.separate_monthly_lp)
    cfg.h2.separate_monthly_lp = false;
end
cfg.h2.separate_monthly_lp = logical(cfg.h2.separate_monthly_lp);
if ~isfield(cfg.h2,'enable_monthly_credit_target') || isempty(cfg.h2.enable_monthly_credit_target)
    cfg.h2.enable_monthly_credit_target = false;
end
cfg.h2.enable_monthly_credit_target = logical(cfg.h2.enable_monthly_credit_target);

if ~isfield(cfg.h2,'target_alloc') || isempty(cfg.h2.target_alloc)
    cfg.h2.target_alloc = "load_share";
else
    cfg.h2.target_alloc = lower(string(cfg.h2.target_alloc));
end

assert(any(cfg.h2.target_alloc == ["load_share","hour_share"]), ...
    'cfg.h2.target_alloc must be "load_share" or "hour_share".');

if ~isfield(cfg.h2,'duration_min_h') || isempty(cfg.h2.duration_min_h)
    cfg.h2.duration_min_h = 720;
end
cfg.h2.duration_min_h = double(cfg.h2.duration_min_h);

assert(isfinite(cfg.h2.duration_min_h) && cfg.h2.duration_min_h >= 0, ...
    'cfg.h2.duration_min_h must be a nonnegative finite scalar.');

if ~isfield(cfg.h2,'cyclic_soc') || isempty(cfg.h2.cyclic_soc)
    cfg.h2.cyclic_soc = true;
end
cfg.h2.cyclic_soc = logical(cfg.h2.cyclic_soc);
if ~isfield(cfg.h2,'enforce_implied_hourly_dis_power_cap') || isempty(cfg.h2.enforce_implied_hourly_dis_power_cap)
    cfg.h2.enforce_implied_hourly_dis_power_cap = true;
end
cfg.h2.enforce_implied_hourly_dis_power_cap = logical(cfg.h2.enforce_implied_hourly_dis_power_cap);
if ~isfield(cfg.h2,'implied_hourly_dis_power_cap_tol_MW') || isempty(cfg.h2.implied_hourly_dis_power_cap_tol_MW)
    cfg.h2.implied_hourly_dis_power_cap_tol_MW = 1e-6;
end
cfg.h2.implied_hourly_dis_power_cap_tol_MW = double(cfg.h2.implied_hourly_dis_power_cap_tol_MW);
assert(isfinite(cfg.h2.implied_hourly_dis_power_cap_tol_MW) && cfg.h2.implied_hourly_dis_power_cap_tol_MW >= 0, ...
    'cfg.h2.implied_hourly_dis_power_cap_tol_MW must be nonnegative and finite.');

if ~isfield(cfg.h2,'lambda_monthly_deficit_USD_per_MWh') || isempty(cfg.h2.lambda_monthly_deficit_USD_per_MWh)
    cfg.h2.lambda_monthly_deficit_USD_per_MWh = cfg.M_slack_USD_per_MWh;
end
cfg.h2.lambda_monthly_deficit_USD_per_MWh = double(cfg.h2.lambda_monthly_deficit_USD_per_MWh);

assert(isfinite(cfg.h2.lambda_monthly_deficit_USD_per_MWh) && ...
       cfg.h2.lambda_monthly_deficit_USD_per_MWh >= 0, ...
    'cfg.h2.lambda_monthly_deficit_USD_per_MWh must be a nonnegative finite scalar.');
if ~isfield(cfg.h2,'enable_monthly_direction_gate') || isempty(cfg.h2.enable_monthly_direction_gate)
    cfg.h2.enable_monthly_direction_gate = true;
end
cfg.h2.enable_monthly_direction_gate = logical(cfg.h2.enable_monthly_direction_gate);
if ~isfield(cfg.h2,'monthly_direction_gate_deadband_share') || isempty(cfg.h2.monthly_direction_gate_deadband_share)
    cfg.h2.monthly_direction_gate_deadband_share = 0.01;
end
cfg.h2.monthly_direction_gate_deadband_share = double(cfg.h2.monthly_direction_gate_deadband_share);
assert(isfinite(cfg.h2.monthly_direction_gate_deadband_share) && ...
    cfg.h2.monthly_direction_gate_deadband_share >= 0, ...
    'cfg.h2.monthly_direction_gate_deadband_share must be nonnegative and finite.');
if ~isfield(cfg.h2,'monthly_direction_gate_neutral_mode') || isempty(cfg.h2.monthly_direction_gate_neutral_mode)
    cfg.h2.monthly_direction_gate_neutral_mode = "zero";
end
cfg.h2.monthly_direction_gate_neutral_mode = string(cfg.h2.monthly_direction_gate_neutral_mode);
assert(cfg.h2.monthly_direction_gate_neutral_mode == "zero", ...
    'Only monthly_direction_gate_neutral_mode="zero" is supported.');
if ~isfield(cfg.h2,'monthly_direction_gate_ref_method') || isempty(cfg.h2.monthly_direction_gate_ref_method)
    cfg.h2.monthly_direction_gate_ref_method = "fixed_plus_unique_screened_candidates";
end
cfg.h2.monthly_direction_gate_ref_method = string(cfg.h2.monthly_direction_gate_ref_method);
assert(cfg.h2.monthly_direction_gate_ref_method == "fixed_plus_unique_screened_candidates", ...
    'Unsupported H2 monthly direction gate reference method.');

% ===================== H2 可用年份 =====================
if ~isfield(cfg.h2,'start_year') || isempty(cfg.h2.start_year)
    cfg.h2.start_year = 2030;
end
cfg.h2.start_year = round(double(cfg.h2.start_year));

assert(isfinite(cfg.h2.start_year) && cfg.h2.start_year >= 1900, ...
    'cfg.h2.start_year must be a finite calendar year.');

% ===================== H2 月度责任爬坡方式 =====================
if ~isfield(cfg.h2,'monthly_shape_driver') || isempty(cfg.h2.monthly_shape_driver)
    cfg.h2.monthly_shape_driver = "rho";
end
cfg.h2.monthly_shape_driver = string(cfg.h2.monthly_shape_driver);

assert(any(cfg.h2.monthly_shape_driver == ["rho","year"]), ...
    'cfg.h2.monthly_shape_driver must be "rho" or "year".');

% 渗透率爬坡参数
if ~isfield(cfg.h2,'rho_shape_start') || isempty(cfg.h2.rho_shape_start)
    cfg.h2.rho_shape_start = 0.05;
end

if ~isfield(cfg.h2,'rho_shape_full') || isempty(cfg.h2.rho_shape_full)
    cfg.h2.rho_shape_full = 0.20;
end

cfg.h2.rho_shape_start = double(cfg.h2.rho_shape_start);
cfg.h2.rho_shape_full  = double(cfg.h2.rho_shape_full);

assert(isfinite(cfg.h2.rho_shape_start) && isfinite(cfg.h2.rho_shape_full), ...
    'cfg.h2.rho_shape_start and cfg.h2.rho_shape_full must be finite.');

assert(cfg.h2.rho_shape_full > cfg.h2.rho_shape_start, ...
    'cfg.h2.rho_shape_full must be greater than cfg.h2.rho_shape_start.');

% 年份爬坡兜底参数
if ~isfield(cfg.h2,'monthly_shape_years') || isempty(cfg.h2.monthly_shape_years)
    cfg.h2.monthly_shape_years = [2025 2030 2035 2040 2045 2050];
end

if ~isfield(cfg.h2,'monthly_shape_weight') || isempty(cfg.h2.monthly_shape_weight)
    cfg.h2.monthly_shape_weight = [0.25 0.45 0.60 0.75 0.90 1.00];
end

cfg.h2.monthly_shape_years  = double(cfg.h2.monthly_shape_years(:));
cfg.h2.monthly_shape_weight = double(cfg.h2.monthly_shape_weight(:));

assert(numel(cfg.h2.monthly_shape_years) == numel(cfg.h2.monthly_shape_weight), ...
    'cfg.h2.monthly_shape_years and cfg.h2.monthly_shape_weight must have the same length.');

[cfg.h2.monthly_shape_years, ordShape] = sort(cfg.h2.monthly_shape_years);
cfg.h2.monthly_shape_weight = cfg.h2.monthly_shape_weight(ordShape);

assert(all(diff(cfg.h2.monthly_shape_years) > 0), ...
    'cfg.h2.monthly_shape_years must be strictly increasing.');

cfg.h2.monthly_shape_weight = min(max(cfg.h2.monthly_shape_weight, 0), 1);

% ===================== 年度超额软上限参数 =====================
if ~isfield(cfg,'excess') || isempty(cfg.excess) || ~isstruct(cfg.excess)
    cfg.excess = struct();
end

if ~isfield(cfg.excess,'cap_frac') || isempty(cfg.excess.cap_frac)
    cfg.excess.cap_frac = cfg.delivery.excess_cap_frac;
end
cfg.excess.cap_frac = double(cfg.excess.cap_frac);

assert(isfinite(cfg.excess.cap_frac) && cfg.excess.cap_frac >= 0, ...
    'cfg.excess.cap_frac must be a nonnegative finite scalar.');

if ~isfield(cfg.excess,'penalty_USD_per_MWh') || isempty(cfg.excess.penalty_USD_per_MWh)
    cfg.excess.penalty_USD_per_MWh = cfg.delivery.lambda_excess_overcap_USD_per_MWh;
end
cfg.excess.penalty_USD_per_MWh = double(cfg.excess.penalty_USD_per_MWh);

assert(isfinite(cfg.excess.penalty_USD_per_MWh) && cfg.excess.penalty_USD_per_MWh >= 0, ...
    'cfg.excess.penalty_USD_per_MWh must be a nonnegative finite scalar.');
cfg.delivery.excess_cap_frac = cfg.excess.cap_frac;
cfg.delivery.lambda_excess_overcap_USD_per_MWh = cfg.excess.penalty_USD_per_MWh;


% ===================== LP 求解与失败诊断参数 =====================
if ~isfield(cfg,'lp') || isempty(cfg.lp) || ~isstruct(cfg.lp)
    cfg.lp = struct();
end

% outer LP 失败或 exitflag=0 时是否自动换算法重试。
% 正式主模型建议保留 true：不改变模型约束，只提高数值稳健性。
if ~isfield(cfg.lp,'solver') || isempty(cfg.lp.solver)
    if ~isfield(cfg.lp,'use_gurobi_if_available') || isempty(cfg.lp.use_gurobi_if_available)
        cfg.lp.use_gurobi_if_available = true;
    end
    cfg.lp.use_gurobi_if_available = logical(cfg.lp.use_gurobi_if_available);
    if cfg.lp.use_gurobi_if_available && ~isempty(which('gurobi'))
        cfg.lp.solver = "gurobi";
    else
        cfg.lp.solver = "linprog";
    end
else
    cfg.lp.solver = lower(string(cfg.lp.solver));
end
if ~isfield(cfg.lp,'use_gurobi_if_available') || isempty(cfg.lp.use_gurobi_if_available)
    cfg.lp.use_gurobi_if_available = true;
end
cfg.lp.use_gurobi_if_available = logical(cfg.lp.use_gurobi_if_available);
assert(any(cfg.lp.solver == ["linprog","gurobi"]), ...
    'cfg.lp.solver must be "linprog" or "gurobi".');
if cfg.lp.solver == "gurobi"
    assert(~isempty(which('gurobi')), ...
        'cfg.lp.solver="gurobi", but the Gurobi MATLAB interface is not on the MATLAB path.');
end
if ~isfield(cfg.lp,'gurobi_method') || isempty(cfg.lp.gurobi_method)
    cfg.lp.gurobi_method = -1;
end
cfg.lp.gurobi_method = double(cfg.lp.gurobi_method);
if ~isfield(cfg.lp,'gurobi_threads') || isempty(cfg.lp.gurobi_threads)
    cfg.lp.gurobi_threads = 0;
end
cfg.lp.gurobi_threads = double(cfg.lp.gurobi_threads);
if ~isfield(cfg.lp,'gurobi_time_limit_s') || isempty(cfg.lp.gurobi_time_limit_s)
    cfg.lp.gurobi_time_limit_s = inf;
end
cfg.lp.gurobi_time_limit_s = double(cfg.lp.gurobi_time_limit_s);

if ~isfield(cfg.lp,'retry_on_fail') || isempty(cfg.lp.retry_on_fail)
    cfg.lp.retry_on_fail = true;
end
cfg.lp.retry_on_fail = logical(cfg.lp.retry_on_fail);

% 主算法：大多数年份 dual-simplex 更快。
if ~isfield(cfg.lp,'primary_algorithm') || isempty(cfg.lp.primary_algorithm)
    cfg.lp.primary_algorithm = "dual-simplex";
else
    cfg.lp.primary_algorithm = string(cfg.lp.primary_algorithm);
end

% 备用算法：用于处理退化 LP 或 dual-simplex 过早停止。
if ~isfield(cfg.lp,'fallback_algorithm') || isempty(cfg.lp.fallback_algorithm)
    cfg.lp.fallback_algorithm = "interior-point";
else
    cfg.lp.fallback_algorithm = string(cfg.lp.fallback_algorithm);
end

% 迭代次数放宽。只影响求解器，不改变模型机制。
if ~isfield(cfg.lp,'max_iterations') || isempty(cfg.lp.max_iterations)
    cfg.lp.max_iterations = 2e5;
end
cfg.lp.max_iterations = double(cfg.lp.max_iterations);

% 求解容差。正式批量跑不要设得过严，避免退化 LP 卡住。
if ~isfield(cfg.lp,'constraint_tolerance') || isempty(cfg.lp.constraint_tolerance)
    cfg.lp.constraint_tolerance = 1e-7;
end
cfg.lp.constraint_tolerance = double(cfg.lp.constraint_tolerance);

if ~isfield(cfg.lp,'optimality_tolerance') || isempty(cfg.lp.optimality_tolerance)
    cfg.lp.optimality_tolerance = 1e-7;
end
cfg.lp.optimality_tolerance = double(cfg.lp.optimality_tolerance);

% 正式批量跑：默认不做重型失败诊断、不保存失败矩阵。
% 需要重新定位某个省-年时，再在 main 里临时改成 true。
if ~isfield(cfg.lp,'debug_on_fail') || isempty(cfg.lp.debug_on_fail)
    cfg.lp.debug_on_fail = false;
end
cfg.lp.debug_on_fail = logical(cfg.lp.debug_on_fail);

if ~isfield(cfg.lp,'save_on_fail') || isempty(cfg.lp.save_on_fail)
    cfg.lp.save_on_fail = false;
end
cfg.lp.save_on_fail = logical(cfg.lp.save_on_fail);

% 是否打印每次 linprog 尝试。正式全沿海建议 false。
if ~isfield(cfg.lp,'print_solver_trials') || isempty(cfg.lp.print_solver_trials)
    cfg.lp.print_solver_trials = false;
end
cfg.lp.print_solver_trials = logical(cfg.lp.print_solver_trials);

% 是否在使用备用求解器时打印 trial 表。
% 建议 true：正常年份不刷屏，只有 fallback 时提示。
if ~isfield(cfg.lp,'print_fallback_trials') || isempty(cfg.lp.print_fallback_trials)
    cfg.lp.print_fallback_trials = true;
end
cfg.lp.print_fallback_trials = logical(cfg.lp.print_fallback_trials);

% ===================== 临时 debug 开关默认关闭 =====================
% 这两个只是浙江2035诊断用，正式主模型必须默认关闭。
if ~isfield(cfg,'debug_supply') || isempty(cfg.debug_supply)
    cfg.debug_supply = false;
end
cfg.debug_supply = logical(cfg.debug_supply);

if ~isfield(cfg,'debug_slack') || isempty(cfg.debug_slack)
    cfg.debug_slack = false;
end
cfg.debug_slack = logical(cfg.debug_slack);


% ===================== 候选筛选参数 =====================
if ~isfield(cfg,'screen') || isempty(cfg.screen) || ~isstruct(cfg.screen)
    cfg.screen = struct();
end

if ~isfield(cfg.screen,'keepN_eachMetric') || isempty(cfg.screen.keepN_eachMetric)
    cfg.screen.keepN_eachMetric = 150;
end

if ~isfield(cfg.screen,'minEwind_MWh') || isempty(cfg.screen.minEwind_MWh)
    cfg.screen.minEwind_MWh = 1e5;
end

cfg.screen.keepN_eachMetric = double(cfg.screen.keepN_eachMetric);
cfg.screen.minEwind_MWh     = double(cfg.screen.minEwind_MWh);

assert(isfinite(cfg.screen.keepN_eachMetric) && cfg.screen.keepN_eachMetric >= 1, ...
    'cfg.screen.keepN_eachMetric must be a positive finite scalar.');

assert(isfinite(cfg.screen.minEwind_MWh) && cfg.screen.minEwind_MWh >= 0, ...
    'cfg.screen.minEwind_MWh must be a nonnegative finite scalar.');

end

function shape = build_h2_monthly_shape_info_local(IN, pid, iy_all, y, Etarget_MWh, h2_target, cfg)
% build_h2_monthly_shape_info_local
% -------------------------------------------------------------------------
% 计算 H2 月度责任强度 shape_weight。
%
% 推荐主逻辑：
%   driver = "rho"
%   rho_py = Etarget_MWh / annual_load_MWh
%   shape_weight = clip((rho_py - rho_start)/(rho_full-rho_start), 0, 1)
%
% 兜底逻辑：
%   如果 rho 无法计算，则使用年份爬坡。
% -------------------------------------------------------------------------

shape = struct();

driver = string(cfg.delivery.monthly_shape_driver);
rho_start = double(cfg.delivery.rho_shape_start);
rho_full  = double(cfg.delivery.rho_shape_full);

rho_py = NaN;
rho_source = "unavailable";

% ---------- 优先方法 1：若 h2_target.basis_MWh 是月度负荷电量，则直接用它 ----------
% 对 target_alloc="load_share" 时，这通常等于月度负荷电量。
if isstruct(h2_target) && isfield(h2_target, 'basis_MWh') && ~isempty(h2_target.basis_MWh)
    basis = double(h2_target.basis_MWh(:));
    basis_sum = sum(basis(isfinite(basis)));

    if basis_sum > 1e-9
        rho_py = double(Etarget_MWh) / basis_sum;
        rho_source = "Etarget_MWh / sum(h2_target.basis_MWh)";
    end
end

% ---------- 兜底方法 2：尝试从 IN.demand.D_MW 计算年度负荷 ----------
if ~isfinite(rho_py) || rho_py < 0
    try
        if isfield(IN, 'demand') && isfield(IN.demand, 'D_MW') && ...
                isfield(IN, 'profiles') && isfield(IN.profiles, 'w_hours_y')

            D = squeeze(double(IN.demand.D_MW(pid, iy_all, :)));
            w = double(IN.profiles.w_hours_y(iy_all, :)).';

            if numel(D) == numel(w)
                Eload_MWh = sum(D(:) .* w(:), 'omitnan');

                if Eload_MWh > 1e-9
                    rho_py = double(Etarget_MWh) / Eload_MWh;
                    rho_source = "Etarget_MWh / annual_load_from_IN.demand.D_MW";
                end
            end
        end
    catch
        % 不报错，继续使用年份兜底
    end
end

% ---------- 计算 rho 驱动权重 ----------
if driver == "rho" && isfinite(rho_py) && rho_py >= 0
    wgt = (rho_py - rho_start) / max(rho_full - rho_start, 1e-12);
    wgt = min(1, max(0, wgt));
    used_driver = "rho";
else
    % 年份兜底
    wgt = get_h2_monthly_shape_weight_by_year_local(cfg, y);
    used_driver = "year_fallback";
end

shape.weight = double(wgt);
shape.driver = used_driver;
shape.rho_py = double(rho_py);
shape.rho_source = rho_source;
shape.rho_start = rho_start;
shape.rho_full = rho_full;

end

function wgt = get_h2_monthly_shape_weight_by_year_local(cfg, current_year)
% get_h2_monthly_shape_weight_by_year_local
% -------------------------------------------------------------------------
% 当 rho 无法计算时，用年份爬坡作为兜底。
% -------------------------------------------------------------------------

yrs = double(cfg.h2.monthly_shape_years(:));
ww  = double(cfg.h2.monthly_shape_weight(:));

ok = isfinite(yrs) & isfinite(ww);
yrs = yrs(ok);
ww  = ww(ok);

if numel(yrs) < 2 || numel(yrs) ~= numel(ww)
    wgt = 1.0;
    return;
end

[yrs, ord] = sort(yrs);
ww = ww(ord);

[yrs, ia] = unique(yrs, 'stable');
ww = ww(ia);

if numel(yrs) < 2
    wgt = min(max(ww(1), 0), 1);
    return;
end

y = double(current_year);

if ~isfinite(y)
    wgt = ww(end);
elseif y <= yrs(1)
    wgt = ww(1);
elseif y >= yrs(end)
    wgt = ww(end);
else
    wgt = interp1(yrs, ww, y, 'linear');
end

wgt = min(max(double(wgt), 0), 1);

end

function shape_weight = compute_h2_shape_weight_local(cfg)
% compute_h2_shape_weight_local
% -------------------------------------------------------------------------
% 计算 H2 月度形状责任权重。
%
% 含义：
% shape_weight = 0：不要求 H2 承担月度形状责任；
% shape_weight = 1：全部年度目标都要按照月度目标形状交付；
% 0~1：只有部分年度目标承担月度形状责任。
% -------------------------------------------------------------------------

shape_weight = 0;

if ~isfield(cfg,'h2') || isempty(cfg.h2) || ~isstruct(cfg.h2)
    return;
end

if ~isfield(cfg,'current_year') || isempty(cfg.current_year)
    return;
end

y = double(cfg.current_year);

% 1) 年份可用性
if isfield(cfg.h2,'start_year') && ~isempty(cfg.h2.start_year)
    if y < double(cfg.h2.start_year)
        shape_weight = 0;
        return;
    end
end

% 2) 优先使用渗透率 rho 驱动
rho_py = NaN;
if isfield(cfg,'current_h2_rho') && ~isempty(cfg.current_h2_rho)
    rho_py = double(cfg.current_h2_rho);
elseif isfield(cfg,'current_rho') && ~isempty(cfg.current_rho)
    rho_py = double(cfg.current_rho);
end

if isfield(cfg,'delivery') && isfield(cfg.delivery,'rho_shape_start') && ~isempty(cfg.delivery.rho_shape_start)
    rho_start = double(cfg.delivery.rho_shape_start);
elseif isfield(cfg.h2,'rho_shape_start') && ~isempty(cfg.h2.rho_shape_start)
    rho_start = double(cfg.h2.rho_shape_start); % legacy fallback
else
    rho_start = 0.05;
end

if isfield(cfg,'delivery') && isfield(cfg.delivery,'rho_shape_full') && ~isempty(cfg.delivery.rho_shape_full)
    rho_full = double(cfg.delivery.rho_shape_full);
elseif isfield(cfg.h2,'rho_shape_full') && ~isempty(cfg.h2.rho_shape_full)
    rho_full = double(cfg.h2.rho_shape_full); % legacy fallback
else
    rho_full = 0.20;
end

if isfinite(rho_py) && rho_full > rho_start
    shape_weight_rho = (rho_py - rho_start) / (rho_full - rho_start);
    shape_weight_rho = max(0, min(1, shape_weight_rho));
else
    shape_weight_rho = 0;
end

% 3) 年份兜底爬坡，可选
if isfield(cfg.h2,'year_shape_start') && ~isempty(cfg.h2.year_shape_start)
    y0 = double(cfg.h2.year_shape_start);
else
    y0 = double(cfg.h2.start_year);
end

if isfield(cfg.h2,'year_shape_full') && ~isempty(cfg.h2.year_shape_full)
    y1 = double(cfg.h2.year_shape_full);
else
    y1 = 2050;
end

if y1 > y0
    shape_weight_year = (y - y0) / (y1 - y0);
    shape_weight_year = max(0, min(1, shape_weight_year));
else
    shape_weight_year = double(y >= y0);
end

% 4) 推荐：rho 驱动为主，年份兜底为辅，取二者较大值
% ------------------------------------------------------------
% 权重选择逻辑：
% driver = "rho"  时，只要 rho 可用，就使用 rho 权重；
%                  年份权重只在 rho 无法计算时兜底。
% driver = "year" 时，才使用年份爬坡。
% ------------------------------------------------------------

driver = "rho";
if isfield(cfg, 'delivery') && isfield(cfg.delivery, 'monthly_shape_driver') && ~isempty(cfg.delivery.monthly_shape_driver)
    driver = string(cfg.delivery.monthly_shape_driver);
elseif isfield(cfg.h2, 'monthly_shape_driver') && ~isempty(cfg.h2.monthly_shape_driver)
    driver = string(cfg.h2.monthly_shape_driver); % legacy fallback
end

rho_available = isfinite(rho_py) && rho_py >= 0 && rho_full > rho_start;

if driver == "rho"
    if rho_available
        shape_weight = shape_weight_rho;
    else
        shape_weight = shape_weight_year;
    end

elseif driver == "year"
    shape_weight = shape_weight_year;

else
    error('cfg.delivery.monthly_shape_driver must be "rho" or "year".');
end

shape_weight = max(0, min(1, double(shape_weight)));


end

function rho_y = get_policy_rho_local(policy, scenario_name, pid, iy_all)

scenario_name = lower(string(scenario_name));

switch scenario_name
    case "low"
        field = 'rho_low';
    case "high"
        field = 'rho_high';
    otherwise
        field = 'rho_mid';
end

rho_y = NaN;

if isfield(policy, field)
    R = double(policy.(field));
    if pid <= size(R,1) && iy_all <= size(R,2)
        rho_y = R(pid, iy_all);
    elseif iy_all <= size(R,1) && pid <= size(R,2)
        rho_y = R(iy_all, pid);
    end
end

if ~isfinite(rho_y)
    rho_y = 0;
end

rho_y = max(0, double(rho_y));

end

function IN = ensure_wind_exog_cost_fields_local(IN)
% ensure_wind_exog_cost_fields_local
% -------------------------------------------------------------------------
% 兼容旧版 inner_inputs：
% 如果 prep 阶段还没有保存 wind_cost_factor_by_year，则补为全 1。
% 这不会改变旧模型结果，但可以让 run 和诊断表统一字段。
% -------------------------------------------------------------------------

assert(isfield(IN,'CFG') && isfield(IN.CFG,'YEARS'), ...
    'IN.CFG.YEARS missing.');
assert(isfield(IN,'wind') && isstruct(IN.wind), ...
    'IN.wind missing.');

years = double(IN.CFG.YEARS(:));
nY = numel(years);

if ~isfield(IN.wind,'wind_cost_factor_by_year') || isempty(IN.wind.wind_cost_factor_by_year)
    IN.wind.wind_cost_factor_by_year = ones(1,nY,'single');

    tmp = struct();
    tmp.enable = false;
    tmp.profile_used = "legacy_no_wind_exog";
    tmp.note = "No exogenous offshore-wind cost decline field found; factors set to 1.";
    IN.wind.wind_exog_cost = tmp;
else
    f = double(IN.wind.wind_cost_factor_by_year(:));
    assert(numel(f) == nY, ...
        'IN.wind.wind_cost_factor_by_year length must match IN.CFG.YEARS.');
    assert(all(isfinite(f)) && all(f > 0), ...
        'IN.wind.wind_cost_factor_by_year must be positive finite values.');
    IN.wind.wind_cost_factor_by_year = single(f(:).');
end

end


function f = get_wind_cost_factor_local(IN, iy_all)
% get_wind_cost_factor_local
% -------------------------------------------------------------------------
% 读取指定模型年份的风电外生成本系数。
% -------------------------------------------------------------------------

if isfield(IN,'wind') && isfield(IN.wind,'wind_cost_factor_by_year') && ...
        numel(IN.wind.wind_cost_factor_by_year) >= iy_all
    f = double(IN.wind.wind_cost_factor_by_year(iy_all));
else
    f = 1.0;
end

if ~isfinite(f) || f <= 0
    warning('[WIND_EXOG_COST] invalid wind cost factor at iy_all=%d. Reset to 1.', iy_all);
    f = 1.0;
end

end

function qa_previous_storage_state_local(prev, cfg, prov_name, y)
% qa_previous_storage_state_local
% -------------------------------------------------------------------------
% 检查跨期继承的 VRB/H2 容量状态是否与当前 duration 参数明显冲突。
% 这一步不改变模型，只提前打印潜在问题。
% -------------------------------------------------------------------------

tolP = 1e-6;

% ---------- VRB ----------
if isfield(prev,'vrb_P_MW') && isfield(prev,'vrb_E_MWh') && prev.vrb_P_MW > tolP

    dur_v = prev.vrb_E_MWh / max(prev.vrb_P_MW, 1e-9);

    dur_min = NaN;
    dur_max = NaN;

    if isfield(cfg,'vrb') && isfield(cfg.vrb,'duration_min_h')
        dur_min = double(cfg.vrb.duration_min_h);
    end
    if isfield(cfg,'vrb') && isfield(cfg.vrb,'duration_max_h')
        dur_max = double(cfg.vrb.duration_max_h);
    end

    if isfinite(dur_min) && dur_v < dur_min * (1 - 1e-6)
        warning(['[PRE-LP STORAGE QA] %s %d: existing VRB duration %.3f h ', ...
                 'is below cfg.vrb.duration_min_h %.3f h. LP may need forced energy correction.'], ...
                 string(prov_name), y, dur_v, dur_min);
    end

    if isfinite(dur_max) && dur_v > dur_max * (1 + 1e-6)
        warning(['[PRE-LP STORAGE QA] %s %d: existing VRB duration %.3f h ', ...
                 'is above cfg.vrb.duration_max_h %.3f h. LP may need forced power correction.'], ...
                 string(prov_name), y, dur_v, dur_max);
    end
end

% ---------- H2 ----------
if isfield(prev,'h2_P_MW') && isfield(prev,'h2_E_MWh') && prev.h2_P_MW > tolP

    dur_h = prev.h2_E_MWh / max(prev.h2_P_MW, 1e-9);

    h2_min = NaN;
    if isfield(cfg,'h2') && isfield(cfg.h2,'duration_min_h')
        h2_min = double(cfg.h2.duration_min_h);
    end

    if isfinite(h2_min) && dur_h < h2_min * (1 - 1e-6)
        warning(['[PRE-LP STORAGE QA] %s %d: existing H2 duration %.3f h ', ...
                 'is below cfg.h2.duration_min_h %.3f h. LP may need forced H2 energy correction.'], ...
                 string(prov_name), y, dur_h, h2_min);
    end
end

end

function pairs = build_soc_boundary_pairs_local(T, closure_hours)
% Return [block_start_state, next_block_start_state] pairs.
% The last (possibly shorter) block closes from its start back to state 1.
    T = double(T);
    closure_hours = double(closure_hours);
    assert(isfinite(T) && T >= 1 && mod(T,1)==0, 'T must be a positive integer.');
    assert(isfinite(closure_hours) && closure_hours >= 1 && mod(closure_hours,1)==0, ...
        'closure_hours must be a positive integer.');

    starts = (1:closure_hours:T)';
    next_starts = [starts(2:end); 1];
    pairs = [starts, next_starts];
end

function qa_learning_diag_local(Tdiag, learning_case)
learning_case = string(learning_case);
tol = 1e-9;

assert(istable(Tdiag), 'learning diagnostics must be a table.');
assert(all(Tdiag.ExternalFactor <= 1 + tol) && all(Tdiag.ExternalFactor > 0), ...
    'External learning factors must be within (0,1].');
assert(all(Tdiag.InternalMultiplier <= 1 + tol) && all(Tdiag.InternalMultiplier > 0), ...
    'Internal learning multipliers must be within (0,1].');

if learning_case == "S0_no_learning"
    assert(all(abs(Tdiag.ExternalFactor - 1) <= tol), ...
        'S0 external factors must equal 1.');
    assert(all(abs(Tdiag.InternalMultiplier - 1) <= tol), ...
        'S0 internal multipliers must equal 1.');
    assert(all(abs(Tdiag.FinalCost - Tdiag.C_2025) <= max(1e-6, tol .* max(1,Tdiag.C_2025))), ...
        'S0 final storage costs must equal 2025 costs.');
elseif learning_case == "S1_exogenous_only"
    assert(all(abs(Tdiag.InternalMultiplier - 1) <= tol), ...
        'S1 internal multipliers must equal 1.');
elseif any(learning_case == ["S2_exogenous_plus_endogenous","S3_exogenous_plus_high_endogenous"])
    assert(all(Tdiag.FinalCost <= Tdiag.C_2025 .* Tdiag.ExternalFactor + 1e-6), ...
        'S2/S3 final cost should not exceed external-learning-only cost.');
end
end

function [z, fval, exitflag, out, solve_diag] = solve_outer_lp_robust_local( ...
    f, A, b, Aeq, beq, lb, ub, cfg, meta)

z = [];
fval = NaN;
exitflag = -999;
out = struct('message', 'linprog was not called.');

solve_diag = struct();
solve_diag.success = false;
solve_diag.success_algorithm = "";
solve_diag.success_exitflag = NaN;
solve_diag.success_message = "";
solve_diag.used_fallback = false;
solve_diag.n_trials = 0;

trial_algorithm = strings(0,1);
trial_exitflag  = zeros(0,1);
trial_fval      = zeros(0,1);
trial_iterations = zeros(0,1);
trial_message   = strings(0,1);
trial_error     = strings(0,1);

if ~isfield(cfg,'lp') || isempty(cfg.lp) || ~isstruct(cfg.lp)
    cfg.lp = struct();
end

if isfield(cfg.lp,'solver') && string(cfg.lp.solver) == "gurobi"
    [z, fval, exitflag, out] = solve_lp_gurobi_local(f, A, b, Aeq, beq, lb, ub, cfg);
    solve_diag.success = exitflag > 0;
    solve_diag.success_algorithm = "gurobi";
    solve_diag.success_exitflag = exitflag;
    solve_diag.success_message = string(out.message);
    solve_diag.used_fallback = false;
    solve_diag.n_trials = 1;
    solve_diag.trials = table("gurobi", exitflag, fval, NaN, string(out.message), "", ...
        'VariableNames', {'Algorithm','Exitflag','Fval','Iterations','Message','Error'});
    return;
end

primary_alg = "dual-simplex";
fallback_alg = "interior-point";
retry_on_fail = true;
max_iter = 2e5;
ctol = 1e-7;
otol = 1e-7;
print_trials = false;
print_fallback_trials = true;

if isfield(cfg.lp,'primary_algorithm') && ~isempty(cfg.lp.primary_algorithm)
    primary_alg = string(cfg.lp.primary_algorithm);
end
if isfield(cfg.lp,'fallback_algorithm') && ~isempty(cfg.lp.fallback_algorithm)
    fallback_alg = string(cfg.lp.fallback_algorithm);
end
if isfield(cfg.lp,'retry_on_fail') && ~isempty(cfg.lp.retry_on_fail)
    retry_on_fail = logical(cfg.lp.retry_on_fail);
end
if isfield(cfg.lp,'max_iterations') && ~isempty(cfg.lp.max_iterations)
    max_iter = double(cfg.lp.max_iterations);
end
if isfield(cfg.lp,'constraint_tolerance') && ~isempty(cfg.lp.constraint_tolerance)
    ctol = double(cfg.lp.constraint_tolerance);
end
if isfield(cfg.lp,'optimality_tolerance') && ~isempty(cfg.lp.optimality_tolerance)
    otol = double(cfg.lp.optimality_tolerance);
end
if isfield(cfg.lp,'print_solver_trials') && ~isempty(cfg.lp.print_solver_trials)
    print_trials = logical(cfg.lp.print_solver_trials);
end
if isfield(cfg.lp,'print_fallback_trials') && ~isempty(cfg.lp.print_fallback_trials)
    print_fallback_trials = logical(cfg.lp.print_fallback_trials);
end

algorithms = primary_alg;
if retry_on_fail && fallback_alg ~= primary_alg
    algorithms = [primary_alg, fallback_alg];
end

best_exitflag = -Inf;
best_z = [];
best_fval = NaN;
best_out = out;

for ia = 1:numel(algorithms)

    alg = algorithms(ia);

    eflag_tmp = -999;
    ftmp = NaN;
    iter_tmp = NaN;
    msg_tmp = "";
    err_tmp = "";
    ztmp = [];

    try
        opt = make_linprog_options_safe_local(alg, max_iter, ctol, otol);

        [ztmp, ftmp, eflag_tmp, out_tmp] = linprog( ...
            f, A, b, Aeq, beq, lb, ub, opt);

        if isstruct(out_tmp) && isfield(out_tmp,'message')
            msg_tmp = string(out_tmp.message);
        end
        if isstruct(out_tmp) && isfield(out_tmp,'iterations')
            iter_tmp = double(out_tmp.iterations);
        end

    catch ME
        out_tmp = struct();
        out_tmp.message = ME.message;
        eflag_tmp = -999;
        msg_tmp = "linprog call failed before returning output.";
        err_tmp = string(ME.message);
    end

    % ---------- sanitize trial outputs ----------
    if isempty(eflag_tmp) || ~isscalar(eflag_tmp) || ~isfinite(double(eflag_tmp))
        eflag_tmp = -997;
    end
    
    if isempty(ftmp) || ~isscalar(ftmp) || ~isfinite(double(ftmp))
        ftmp_scalar = NaN;
    else
        ftmp_scalar = double(ftmp);
    end
    
    if isempty(iter_tmp) || ~isscalar(iter_tmp) || ~isfinite(double(iter_tmp))
        iter_scalar = NaN;
    else
        iter_scalar = double(iter_tmp);
    end
    
    if isempty(msg_tmp)
        msg_tmp = "";
    else
        msg_tmp = string(msg_tmp);
    end
    
    if isempty(err_tmp)
        err_tmp = "";
    else
        err_tmp = string(err_tmp);
    end
    
    valid_z_tmp = ~isempty(ztmp) && isvector(ztmp) && ...
        numel(ztmp) == numel(f) && all(isfinite(ztmp(:)));
    
    trial_algorithm(end+1,1)  = alg; %#ok<AGROW>
    trial_exitflag(end+1,1)   = double(eflag_tmp); %#ok<AGROW>
    trial_fval(end+1,1)       = ftmp_scalar; %#ok<AGROW>
    trial_iterations(end+1,1) = iter_scalar; %#ok<AGROW>
    trial_message(end+1,1)    = msg_tmp; %#ok<AGROW>
    trial_error(end+1,1)      = err_tmp; %#ok<AGROW>

    if double(eflag_tmp) > best_exitflag
        best_exitflag = double(eflag_tmp);
    
        if valid_z_tmp
            best_z = ztmp(:);
        else
            best_z = [];
        end
    
        best_fval = ftmp_scalar;
        best_out = out_tmp;
    end
    
    if double(eflag_tmp) > 0 && valid_z_tmp
        z = ztmp(:);
        fval = ftmp_scalar;
        exitflag = double(eflag_tmp);
        out = out_tmp;
    
        solve_diag.success = true;
        solve_diag.success_algorithm = alg;
        solve_diag.success_exitflag = double(eflag_tmp);
        solve_diag.success_message = msg_tmp;
        solve_diag.used_fallback = ia > 1;
        solve_diag.n_trials = ia;
    
        break;
    end
end

if ~solve_diag.success
    z = best_z;
    fval = best_fval;
    exitflag = best_exitflag;
    out = best_out;

    if isempty(z)
        z = zeros(numel(f),1);
    end
end

solve_diag.trials = table( ...
    trial_algorithm, trial_exitflag, trial_fval, trial_iterations, trial_message, trial_error, ...
    'VariableNames', {'Algorithm','Exitflag','Fval','Iterations','Message','Error'} ...
);

do_print_trials = print_trials || ...
                  ~solve_diag.success || ...
                  (solve_diag.used_fallback && print_fallback_trials);

    if do_print_trials
        if isfield(meta,'prov_name') && isfield(meta,'current_year')
            fprintf('\n[LP SOLVER TRIALS] %s %d\n', string(meta.prov_name), meta.current_year);
        else
            fprintf('\n[LP SOLVER TRIALS]\n');
        end
        disp(solve_diag.trials);
    end

end

function [x, fval, exitflag, out] = solve_lp_gurobi_local(f, A, b, Aeq, beq, lb, ub, cfg)
% Pure-LP adapter. It preserves the same objective, bounds, and matrices
% used by linprog; only the solver backend changes.

model = struct();
model.A = sparse([A; Aeq]);
model.obj = double(f(:));
model.rhs = double([b(:); beq(:)]);
model.sense = [repmat('<', size(A,1), 1); repmat('=', size(Aeq,1), 1)];
model.lb = double(lb(:));
model.ub = double(ub(:));
model.modelsense = 'min';

params = struct();
params.OutputFlag = 0;
params.Method = double(cfg.lp.gurobi_method);
params.FeasibilityTol = max(1e-9, min(1e-2, double(cfg.lp.constraint_tolerance)));
params.OptimalityTol = max(1e-9, min(1e-2, double(cfg.lp.optimality_tolerance)));
if isfinite(cfg.lp.gurobi_threads) && cfg.lp.gurobi_threads > 0
    params.Threads = round(cfg.lp.gurobi_threads);
end
if isfinite(cfg.lp.gurobi_time_limit_s) && cfg.lp.gurobi_time_limit_s > 0
    params.TimeLimit = cfg.lp.gurobi_time_limit_s;
end

x = [];
fval = NaN;
exitflag = -999;
out = struct('message',"Gurobi was not called.",'status',"NOT_CALLED");
try
    result = gurobi(model, params);
    status = string(result.status);
    out = result;
    out.message = status;
    out.status = status;
    if isfield(result,'x') && numel(result.x) == numel(f) && all(isfinite(result.x))
        x = double(result.x(:));
    end
    if isfield(result,'objval') && isfinite(result.objval)
        fval = double(result.objval);
    elseif ~isempty(x)
        fval = double(f(:)' * x(:));
    end

    switch status
        case "OPTIMAL"
            exitflag = 1;
        case "SUBOPTIMAL"
            exitflag = 2;
        case "INFEASIBLE"
            exitflag = -2;
        case "UNBOUNDED"
            exitflag = -3;
        case "INF_OR_UNBD"
            exitflag = -4;
        otherwise
            exitflag = 0;
    end
catch ME
    out = struct('message',string(ME.message),'status',"ERROR");
end
end

function opt = make_linprog_options_safe_local(alg, max_iter, ctol, otol)
% make_linprog_options_safe_local
% -------------------------------------------------------------------------
% 不同 MATLAB 版本对 linprog 选项支持略有差异，所以用 try-catch 保守构造。
% -------------------------------------------------------------------------

try
    opt = optimoptions('linprog', ...
        'Display', 'none', ...
        'Algorithm', char(alg), ...
        'MaxIterations', max_iter, ...
        'ConstraintTolerance', ctol, ...
        'OptimalityTolerance', otol);
catch
    opt = optimoptions('linprog', ...
        'Display', 'none', ...
        'Algorithm', char(alg), ...
        'MaxIterations', max_iter);
end

end

function diag = diagnose_outer_lp_failure_local( ...
    f, A, b, Aeq, beq, lb, ub, IDX, ...
    w, month, Pf, Pmat, Pdelivery_target_MW, ...
    H2_target_MWh, Etarget_MWh, E_upper_soft_MWh, ...
    prev, cfg, meta, z_last, solve_diag)
% diagnose_outer_lp_failure_local
% -------------------------------------------------------------------------
% 失败后做三类检查：
% 1) 矩阵/边界是否有 NaN/Inf 或 lb>ub；
% 2) 构造一个保守可行点 idle solution，检查残差；
% 3) 保存完整 LP，用于之后单独 load 调试。
% -------------------------------------------------------------------------

diag = struct();

N = numel(f);
T = IDX.T;
M = IDX.M;

diag.prov_name = string(meta.prov_name);
diag.year = meta.current_year;
diag.nCand = meta.nCand;
diag.Nvar = N;
diag.Nineq = size(A,1);
diag.Neq = size(Aeq,1);
diag.nnz_A = nnz(A);
diag.nnz_Aeq = nnz(Aeq);

diag.any_nan_f = any(~isfinite(f));
diag.any_nan_b = any(~isfinite(b));
diag.any_nan_beq = any(~isfinite(beq));
diag.any_nan_lb = any(~isfinite(lb) & ~isinf(lb));
diag.any_nan_ub = any(~isfinite(ub) & ~isinf(ub));
diag.n_bad_bounds = sum(lb > ub + 1e-9);

coef_abs = [abs(nonzeros(A)); abs(nonzeros(Aeq))];
if isempty(coef_abs)
    diag.coef_abs_min = NaN;
    diag.coef_abs_max = NaN;
    diag.coef_scale_ratio = NaN;
else
    diag.coef_abs_min = min(coef_abs);
    diag.coef_abs_max = max(coef_abs);
    diag.coef_scale_ratio = diag.coef_abs_max / max(diag.coef_abs_min, realmin);
end

% ---------- 构造一个保守 idle feasible candidate ----------
% 含义：
% 不新增候选风电、不使用新增储能；
% 既有风电优先进入消纳窗口，剩余作为弃风；
% 年度不足由 slack 覆盖，月度不足由 mdef 覆盖。
z0 = zeros(N,1);

puse0 = max(Pf(:), 0);
curt0 = max(Pf(:) - puse0, 0);

z0(IDX.idx_puse) = puse0;
z0(IDX.idx_curt) = curt0;
z0(IDX.idx_credit_gap) = 0;

% VRB 既有容量保持中位 SOC，不充不放
if isfield(prev,'vrb_E_MWh') && isfinite(prev.vrb_E_MWh) && prev.vrb_E_MWh > 0
    z0(IDX.idx_socv) = 0.5 * double(prev.vrb_E_MWh);
end

% 月度目标缺口由 mdef 覆盖
Puse_m0 = accumarray(month(:), puse0(:).*w(:), [M,1], @sum, 0);
z0(IDX.idx_emonth) = Puse_m0;
z0(IDX.idx_mdef) = max(double(H2_target_MWh(:)) - Puse_m0, 0);
for m = 1:M
    idx_m = find(month == m);
    e = Pdelivery_target_MW(idx_m) .* w(idx_m);
    if sum(e) <= 0
        e = w(idx_m);
    end
    theta_e = e ./ max(sum(e), 1e-12);
    z0(IDX.idx_pfinal(idx_m)) = Puse_m0(m) .* theta_e ./ max(w(idx_m), 1e-12);
end

E_final0 = sum(puse0(:).*w(:), 'omitnan');

% 年度不足由 slack 覆盖
z0(IDX.idx_slack) = max(0, double(Etarget_MWh) - E_final0);
E_credit0 = sum(z0(IDX.idx_pfinal) .* w(:), 'omitnan');
z0(IDX.idx_shape_quality_slack) = 0;

% 年度超过软上限由 excess_overcap 覆盖
z0(IDX.idx_excess) = max(0, E_final0 - double(E_upper_soft_MWh));

% ---------- 残差 ----------
eq_res0 = Aeq*z0 - beq;
ineq_res0 = A*z0 - b;
lb_res0 = lb - z0;
ub_res0 = z0 - ub;

diag.idle_max_eq_abs = safe_max_abs_local(eq_res0);
diag.idle_max_ineq_violation = safe_max_pos_local(ineq_res0);
diag.idle_max_lb_violation = safe_max_pos_local(lb_res0);
diag.idle_max_ub_violation = safe_max_pos_local(ub_res0);

tol_feas = 1e-5 * max(1, max(abs([b(:); beq(:); 1]), [], 'omitnan'));
diag.idle_feasible_by_residual = ...
    diag.idle_max_eq_abs <= tol_feas && ...
    diag.idle_max_ineq_violation <= tol_feas && ...
    diag.idle_max_lb_violation <= tol_feas && ...
    diag.idle_max_ub_violation <= tol_feas;

% 如果 linprog 返回了最后一次迭代解，也检查一下残差
if ~isempty(z_last) && numel(z_last) == N && all(isfinite(z_last))
    diag.last_max_eq_abs = safe_max_abs_local(Aeq*z_last - beq);
    diag.last_max_ineq_violation = safe_max_pos_local(A*z_last - b);
    diag.last_max_lb_violation = safe_max_pos_local(lb - z_last);
    diag.last_max_ub_violation = safe_max_pos_local(z_last - ub);
else
    diag.last_max_eq_abs = NaN;
    diag.last_max_ineq_violation = NaN;
    diag.last_max_lb_violation = NaN;
    diag.last_max_ub_violation = NaN;
end

% ---------- 关键规模量 ----------
diag.Etarget_TWh = double(Etarget_MWh) / 1e6;
diag.Edelivery_target_TWh = sum(Pdelivery_target_MW(:).*w(:), 'omitnan') / 1e6;
diag.Efixed_idle_TWh = E_final0 / 1e6;
diag.Eslack_idle_TWh = z0(IDX.idx_slack) / 1e6;
diag.Emdef_idle_TWh = sum(z0(IDX.idx_mdef), 'omitnan') / 1e6;
diag.Eupper_soft_TWh = double(E_upper_soft_MWh) / 1e6;

if ~isempty(Pmat)
    E_cand_each = sum(Pmat .* w(:), 1, 'omitnan');
    diag.Ecand_sum_TWh = sum(E_cand_each, 'omitnan') / 1e6;
    diag.Ecand_max_TWh = max(E_cand_each, [], 'omitnan') / 1e6;
else
    diag.Ecand_sum_TWh = 0;
    diag.Ecand_max_TWh = 0;
end

fprintf('\n================ OUTER LP FAILURE DIAG ================\n');
fprintf('Case: %s %d | nCand=%d | N=%d | Nineq=%d | Neq=%d\n', ...
    string(diag.prov_name), diag.year, diag.nCand, diag.Nvar, diag.Nineq, diag.Neq);
fprintf('Etarget=%.3f TWh, Eabsorb=%.3f TWh, fixed-idle-delivery=%.3f TWh, idle-slack=%.3f TWh\n', ...
    diag.Etarget_TWh, diag.Eabsorb_TWh, diag.Efixed_idle_TWh, diag.Eslack_idle_TWh);
fprintf('coef scale: min=%.3e, max=%.3e, ratio=%.3e\n', ...
    diag.coef_abs_min, diag.coef_abs_max, diag.coef_scale_ratio);
fprintf('bad bounds=%d | NaN f=%d, b=%d, beq=%d\n', ...
    diag.n_bad_bounds, diag.any_nan_f, diag.any_nan_b, diag.any_nan_beq);
fprintf('Idle residual: eq=%.3e, ineq=%.3e, lb=%.3e, ub=%.3e | feasible=%d\n', ...
    diag.idle_max_eq_abs, diag.idle_max_ineq_violation, ...
    diag.idle_max_lb_violation, diag.idle_max_ub_violation, ...
    diag.idle_feasible_by_residual);

if isfield(solve_diag,'trials') && ~isempty(solve_diag.trials)
    disp('linprog trials:');
    disp(struct2table(solve_diag.trials));
end

% ---------- 保存完整 LP ----------
if isfield(cfg,'lp') && isfield(cfg.lp,'save_on_fail') && cfg.lp.save_on_fail

    pstr = regexprep(char(string(diag.prov_name)), '[^\w]', '_');
    fname = sprintf('debug_outerLP_%s_%04d_%s.mat', ...
        pstr, round(double(diag.year)), datestr(now,'yyyymmdd_HHMMSS'));

    save(fname, ...
        'diag', 'solve_diag', ...
        'f', 'A', 'b', 'Aeq', 'beq', 'lb', 'ub', ...
        'IDX', 'w', 'month', 'Pf', 'Pmat', 'Pdelivery_target_MW', ...
        'H2_target_MWh', 'Etarget_MWh', 'E_upper_soft_MWh', ...
        'prev', 'meta', '-v7.3');

    fprintf('[OUTER LP FAILURE DIAG] saved LP debug file: %s\n', fname);
end

fprintf('=======================================================\n');

end

function v = safe_max_abs_local(x)

if isempty(x)
    v = 0;
    return;
end

x = full(x(:));
x = x(isfinite(x));

if isempty(x)
    v = 0;
else
    v = max(abs(x));
end

end

function W_MW = get_pkg_w_mw_for_vrb_cap_local(pkg, label)
%GET_PKG_W_MW_FOR_VRB_CAP_LOCAL
% 从 site package 中稳健读取风电装机容量 W_MW。
% VRB 角色上限必须依赖风电容量，因此这里要求 package 至少包含一个容量字段。

if nargin < 2 || isempty(label)
    label = 'pkg';
end

W_MW = NaN;

candidate_fields = { ...
    'W_MW', ...
    'Wfull_MW', ...
    'Cap_MW', ...
    'cap_MW', ...
    'capacity_MW', ...
    'wind_MW'};

for ii = 1:numel(candidate_fields)
    f = candidate_fields{ii};

    if isfield(pkg, f) && ~isempty(pkg.(f)) && isnumeric(pkg.(f))
        tmp = double(pkg.(f));

        if isscalar(tmp) && isfinite(tmp) && tmp >= 0
            W_MW = tmp;
            break;
        end
    end
end

assert(isfinite(W_MW) && W_MW >= 0, ...
    '[VRB role cap] Cannot read wind capacity W_MW from %s. Please check site package fields.', label);

end
