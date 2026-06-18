%% prep_inner_inputs_2016.m  (MATLAB R2025a)原版
% 目标：只做"内层数据输入装配 + 2016时间片聚合"，不做任何优化。
% 输出：inner_inputs_2016.mat
%
% 你已有底座来自 build_wind_storage_localmodel.m 保存的 wind_CF_storage_base.mat：
%   - CF_hourly{nK}: [nCell x 8760]
%   - eff_factor_all: [nCell x nK]
%   - P_off_MW: [nCell x nK]   (格点最大可建装机)
%   - LCOE_MW:  [nCell x nK]   (无储能 LCOE)
% 省份归属严格来自当前 Level-0 0.25° 地理表：
%   - G.grid_id / G.prov_id / G.prov_name
%
% -------------------------------------------------------------------------

clc; clear; close all;

%% ===================== 0) 用户配置 =====================
CFG = struct();
% Running a script section from the MATLAB Editor may execute an Editor_*
% temporary copy under AppData. Locate the real directory containing the
% Level-0 MAT instead of trusting mfilename alone.
EXPECTED_SCRIPT_DIR = 'D:\CodexWork\ThesisCode_Review\src_rev03_realyear_cf_025deg_20260610';
scriptOnPath = which('prep_inner_inputs_2016_v3_0511');
candidateDirs = {fileparts(mfilename('fullpath')), fileparts(scriptOnPath), pwd, EXPECTED_SCRIPT_DIR};
CFG.SCRIPT_DIR = '';
for iPath = 1:numel(candidateDirs)
    candidateDir = candidateDirs{iPath};
    if ~isempty(candidateDir) && isfile(fullfile(candidateDir, 'wind_CF_storage_base_v2.mat'))
        CFG.SCRIPT_DIR = candidateDir;
        break;
    end
end
assert(~isempty(CFG.SCRIPT_DIR), ['Cannot locate wind_CF_storage_base_v2.mat. ' ...
    'Expected it under D:\CodexWork or on the MATLAB path.']);
fprintf('[PATH] SCRIPT_DIR = %s\n', CFG.SCRIPT_DIR);

% --- 输入文件 ---
CFG.BASE_MAT = fullfile(CFG.SCRIPT_DIR, 'wind_CF_storage_base_v2.mat');
CFG.PROVINCE_QA_DIR = fullfile(CFG.SCRIPT_DIR, 'province_assignment_QA');

% --- 负荷数据 ---
CFG.DEMAND_PREPROC_DIR = 'D:\WORK\广能所\小论文\数据\沿海地区负载数据\preprocessed';
CFG.SEASON_COEFF_MAT = '';
CFG.SEASON_COEFF_XLSX = 'D:\WORK\广能所\小论文\数据\沿海地区负载数据\season_coeff_by_prov.xlsx';
CFG.DEMAND_UNIT_SCALE = 1.0;   % 若 Excel 是 kW，则改成 1e-3

% --- 研究期与时间片 ---
CFG.YEARS = (2025:5:2050)';    % 固定：2025,2030,...,2050
CFG.BASE_YEAR_FOR_CAL = 2025;  % Full real-year CF calendar (Beijing time)
CFG.TIME_MODE = "full8760";
CFG.TSLICE = struct('M',12,'D',7,'H',24);  % 2016 = 12*7*24

% --- 代表周（Representative Week）配置 ---
CFG.REPWEEK = struct();
CFG.REPWEEK.enable = false;

% 每个月选一个连续 7×24h 周块
CFG.REPWEEK.block_hours = 168;          % 7*24
CFG.REPWEEK.start_dow = 1;              % 1=Monday
CFG.REPWEEK.require_midnight = true;    % 从 00:00 开始
CFG.REPWEEK.require_within_same_month = true;

% 代表周选择方法：对候选周块的"区域锚定信号"做 medoid
CFG.REPWEEK.select_method = 'medoid';   % 当前推荐固定为 medoid
CFG.REPWEEK.anchor_k = 1;               % 用第1个机型（默认 8MW）做区域锚定
CFG.REPWEEK.weight_mode = 'capmax';     % 区域锚定信号权重：capmax / uniform

% 若某月找不到合法周块，是否允许跨月（当前不建议）
CFG.REPWEEK.allow_cross_month_fallback = false;

% 输出诊断
CFG.REPWEEK.save_diag = false;

% --- W 四档 ---
CFG.W_FRAC = [0.25 0.50 0.75 1.00];

% --- 机型演化 ---
CFG.TURB = struct();
CFG.TURB.name = ["8MW","15MW","25MW"]';
CFG.TURB.first_year = [2025; 2030; 2040];
CFG.TURB.P_rated_MW = [8; 15; 25];

% --- 负荷增长 ---
CFG.DEMAND_BASE_YEAR = 2019;
CFG.growthFcn = @(y) growth_piecewise(y, CFG.DEMAND_BASE_YEAR);

% ===================== FLOATING unlock config =====================
CFG.FLOAT = struct();
CFG.FLOAT.d_fix_max_m = 60;
CFG.FLOAT.d_float_max_m = 200;
CFG.FLOAT.year_start = 2035;
CFG.FLOAT.year_mature = 2050;
CFG.FLOAT.ramp = 'sigmoid';
CFG.FLOAT.sigmoid_k = 8;
CFG.FLOAT.capex_mult_years = [2025 2050];
CFG.FLOAT.capex_mult_vals = [2.0 1.0];
CFG.FLOAT.apply_mode = 'capex';

% ===================== EXOGENOUS OFFSHORE WIND COST DECLINE =====================
% 说明：
% 1) 这是"海上风电行业整体外生降本"，不是储能内生学习；
% 2) 它对所有站点、所有机型按年份统一乘一个成本系数；
% 3) 它与漂浮式 capex_mult_site_year 是两层不同机制：
%    - capex_mult_site_year：站点异质性，反映漂浮式相对固定式的成本溢价；
%    - wind_cost_factor_by_year：时间趋势，反映海上风电行业整体降本。
%
% 最终风电年化成本：
% C_wind(s,k,y) = C_wind0(s,k) * capex_mult_site_year(s,y) * wind_cost_factor(y)

CFG.WIND_EXOG_COST = struct();

% 是否启用外生风电降本
CFG.WIND_EXOG_COST.enable = true;

% 主情景：medium。建议先用 medium 跑主结果，再用 conservative/none 做敏感性。
% 可选：
%   'medium'       : 2025->2050 降至 0.54，主情景，中性偏乐观；
%   'conservative' : 2025->2050 降至 0.66，保守情景；
%   'none'         : 不考虑风电外生降本，全为 1；
%   'custom'       : 使用下面 custom_years/custom_factors。
CFG.WIND_EXOG_COST.profile = "medium";

% medium 路径：参考 IRENA/NREL 等长期降本趋势构造，不是逐点复现某一机构预测。
CFG.WIND_EXOG_COST.medium_years   = [2025 2030 2035 2040 2045 2050];
CFG.WIND_EXOG_COST.medium_factors = [1.00 0.88 0.78 0.68 0.60 0.54];

% conservative 路径：用于敏感性分析。
CFG.WIND_EXOG_COST.conservative_years   = [2025 2030 2035 2040 2045 2050];
CFG.WIND_EXOG_COST.conservative_factors = [1.00 0.93 0.87 0.80 0.73 0.66];

% custom 路径：如果你以后想手动指定。
CFG.WIND_EXOG_COST.custom_years   = [2025 2030 2035 2040 2045 2050];
CFG.WIND_EXOG_COST.custom_factors = [1.00 0.88 0.78 0.68 0.60 0.54];

% 防止外推或误填导致成本过低。
CFG.WIND_EXOG_COST.factor_floor = 0.30;
CFG.WIND_EXOG_COST.factor_cap   = 1.20;

% 说明字段，保存到 inner.wind 里，便于论文和诊断追踪。
CFG.WIND_EXOG_COST.note = ...
    "Exogenous offshore-wind cost decline factor, uniformly applied by model year.";

% ===================== EXOGENOUS STORAGE LEARNING ASSUMPTIONS =====================
CFG.STORAGE_EXOG_LEARNING = struct();
CFG.STORAGE_EXOG_LEARNING.EV_years = [2025 2030 2035 2040 2045 2050];
CFG.STORAGE_EXOG_LEARNING.EV_Q_index = [1.00 2.50 3.75 4.60 5.30 6.00];
CFG.STORAGE_EXOG_LEARNING.theta_EV_to_BESS = 0.5;
CFG.STORAGE_EXOG_LEARNING.LR_BESS_ext = 0.18;
CFG.STORAGE_EXOG_LEARNING.H2_ext_years = [2025 2030 2035 2040 2045 2050];
CFG.STORAGE_EXOG_LEARNING.H2_ext_factor = [1.00 0.80 0.68 0.58 0.50 0.45];
CFG.STORAGE_EXOG_LEARNING.note = ...
    "Runtime model uses these assumptions for BESS EV-spillover and H2 exogenous cost decline scenarios.";

% --- 输出 ---
CFG.OUT_MAT = fullfile(CFG.SCRIPT_DIR, 'inner_inputs_2016_v3.mat');

% --- 显示 ---
CFG.verbose = true;

%% ===================== 1) 读取 Level-0 底座 MAT =====================
assert(isfile(CFG.BASE_MAT), 'Missing BASE_MAT: %s', CFG.BASE_MAT);
S0 = load(CFG.BASE_MAT);

% ---- 优先读取新版字段 ----
CF_hourly_gross = pickFieldFallback(S0, {'CF_hourly_gross','CF_hourly'});
CF_hourly_net_static = pickFieldFallback(S0, {'CF_hourly_net_static'});
eff_total_static_all = pickFieldFallback(S0, {'eff_total_static_all','eff_factor_all'});
P_off_MW = pickFieldFallback(S0, {'P_off_MW'});
LCOE0_USD_per_MWh = pickFieldFallback(S0, {'LCOE0_USD_per_MWh','LCOE_MW'});
fixed_annual_cost_USDyr = pickFieldFallback(S0, {'fixed_annual_cost_USDyr'});
capex_total_USD = pickFieldFallback(S0, {'capex_total_USD'});
capex_base_USD = pickFieldFallback(S0, {'capex_base_USD'});
capex_site_adder_USD = pickFieldFallback(S0, {'capex_site_adder_USD'});
NH = double(pickFieldFallback(S0, {'NH'}));

assert(iscell(CF_hourly_gross), 'CF_hourly_gross must be a cell array.');
nK0 = numel(CF_hourly_gross);

% ---- geo / layout / meta ----
assert(isfield(S0,'geo') && isstruct(S0.geo), 'BASE_MAT missing geo struct.');
assert(isfield(S0,'layout') && isstruct(S0.layout), 'BASE_MAT missing layout struct.');
geo = S0.geo;
layout = S0.layout;

[lon, lat, bm, A_km2] = extract_geo_minimal_new(S0);

nCell = numel(lon);

assert(size(eff_total_static_all,1)==nCell && size(eff_total_static_all,2)==nK0, ...
    'eff_total_static_all size mismatch');
assert(size(P_off_MW,1)==nCell && size(P_off_MW,2)==nK0, ...
    'P_off_MW size mismatch');
assert(NH == size(CF_hourly_gross{1},2), 'NH mismatch with CF_hourly_gross hours');

if CFG.verbose
    fprintf('[BASE] nCell=%d, nK=%d, NH=%d\n', nCell, nK0, NH);
end

%% ===================== 2) 构造站点与省份映射 =====================
% 新 0.25° 底座优先从 Level-0 地理表构造站点。每行对应一个完整矩形
% 小型风电场，buildable_share 仅用于缩放可建面积/装机上限。
assert(isfield(S0,'G') && istable(S0.G), ...
    'Current Level-0 base must contain the 0.25-degree geographic table G.');
assert(all(ismember({'grid_id','prov_id','prov_name'}, S0.G.Properties.VariableNames)), ...
    'Current Level-0 G must contain grid_id, prov_id, and prov_name. Legacy 253-site fallback is disabled.');
assert(height(S0.G) == nCell, 'Level-0 G row count must equal nCell.');

sites = struct();
sites.id = (1:nCell)';
sites.cell_id = (1:nCell)';
sites.grid_id = double(S0.G.grid_id(:));
sites.lon = lon(:);
sites.lat = lat(:);
sites.bm = bm(:);
sites.A_km2 = A_km2(:);
sites.prov_id_raw = double(S0.G.prov_id(:));
sites.prov_name = string(S0.G.prov_name(:));
fprintf('[SITES] built strictly from current Level-0 0.25-degree grid table: n=%d\n', nCell);

requireField(sites,'cell_id');
requireField(sites,'prov_id_raw');

idxSitesGlobal = sites.cell_id(:);         % 对应 Level-0 nCell 的索引
prov_id_raw_site = sites.prov_id_raw(:);

nS = numel(idxSitesGlobal);
assert(all(idxSitesGlobal>=1 & idxSitesGlobal<=nCell), 'sites.cell_id out of range');

% 省名（若有）
if isfield(sites,'prov_name')
    prov_name_site = string(sites.prov_name(:));
else
    prov_name_site = strings(nS,1);
end

assert(all(isfinite(prov_id_raw_site)) && all(prov_id_raw_site >= 1), ...
    'Current Level-0 contains missing or invalid prov_id values.');
assert(all(strlength(prov_name_site) > 0), ...
    'Current Level-0 contains missing prov_name values.');

% One authoritative province ID system for every downstream model array.
% Keep raw geographic IDs for QA and map them to continuous model IDs.
[prov_id_raw_order,~,prov_id_model] = unique(prov_id_raw_site, 'sorted');
sites.prov_id = double(prov_id_model);
prov_id_site = sites.prov_id(:);


% 省列表
    % 若 prov_id 与 unique 结果不一致，不强制报错（可能 prov_id 已经是你自己的编码）
    % 没省名也能跑：用 prov_id 的唯一值当"省集合"

% Province-level arrays are indexed by numeric prov_id. Override the
% first-occurrence name order above with the exact prov_id=1..nProv order.
% Otherwise accumarray(prov_id, ...) values are displayed and matched to
% demand using the wrong province names.
prov_ids = unique(prov_id_site, 'sorted');
nProv = numel(prov_ids);
assert(isequal(prov_ids(:), (1:nProv)'), ...
    'prov_id must be contiguous 1..nProv for province-level aggregation.');
prov_names = strings(nProv,1);
for ip = 1:nProv
    namesForId = unique(prov_name_site(prov_id_site == ip));
    assert(numel(namesForId) == 1, ...
        'prov_id=%d must map to exactly one prov_name.', ip);
    prov_names(ip) = namesForId;
end
assert(numel(unique(prov_names)) == nProv, ...
    'Each prov_name must map to exactly one prov_id.');
fprintf('[PROV] canonical order follows prov_id=1..%d: %s\n', ...
    nProv, strjoin(prov_names, ', '));
assert(numel(prov_id_raw_order) == nProv, 'Raw/model province ID count mismatch.');
for ip = 1:nProv
    assert(all(prov_name_site(prov_id_site == ip) == prov_names(ip)), ...
        'Internal prov_id=%d does not align with prov_names row %d.', ip, ip);
end

%% ===== (DIAG) Current 0.25-degree province assignment QA =====
province_assignment_qa = buildProvinceAssignmentQA(sites, CFG.PROVINCE_QA_DIR);


%% ===================== 3) 机型顺序对齐（Level-0 字段 与 CFG.TURB.name） =====================
% Level-0 里 genName 可能有，也可能没有；这里尽量稳健对齐
if isfield(S0,'genName')
    genName0 = string(S0.genName(:));
elseif isfield(layout,'genName')
    genName0 = string(layout.genName(:));
else
    genName0 = CFG.TURB.name;
end

[permK, ok] = map_genName_to_turbines(genName0, CFG.TURB.name);
assert(ok, 'genName 与 turbines.name 无法对齐，请检查 genName=%s', strjoin(genName0, ','));

% ---- 按新口径字段重排 ----
CF_hourly_gross = CF_hourly_gross(permK);

if exist('CF_hourly_net_static','var') && ~isempty(CF_hourly_net_static)
    CF_hourly_net_static = CF_hourly_net_static(permK);
end

eff_total_static_all = eff_total_static_all(:,permK);
P_off_MW = P_off_MW(:,permK);
LCOE0_USD_per_MWh = LCOE0_USD_per_MWh(:,permK);

if exist('fixed_annual_cost_USDyr','var') && ~isempty(fixed_annual_cost_USDyr)
    fixed_annual_cost_USDyr = fixed_annual_cost_USDyr(:,permK);
end
if exist('capex_total_USD','var') && ~isempty(capex_total_USD)
    capex_total_USD = capex_total_USD(:,permK);
end
if exist('capex_base_USD','var') && ~isempty(capex_base_USD)
    capex_base_USD = capex_base_USD(:,permK);
end
if exist('capex_site_adder_USD','var') && ~isempty(capex_site_adder_USD)
    capex_site_adder_USD = capex_site_adder_USD(:,permK);
end

% ---- 若 layout 里也有机型顺序相关字段，也同步重排 ----
if isfield(layout,'Prated_MW')
    layout.Prated_MW = layout.Prated_MW(permK);
end
if isfield(layout,'D_rotor_m')
    layout.D_rotor_m = layout.D_rotor_m(permK);
end
if isfield(layout,'rho_Wm2')
    layout.rho_Wm2 = layout.rho_Wm2(permK);
end
if isfield(layout,'rho_MWkm2')
    layout.rho_MWkm2 = layout.rho_MWkm2(permK);
end
if isfield(layout,'genName')
    layout.genName = string(layout.genName(permK));
end

turbines = CFG.TURB;
nK = numel(turbines.name);


%% ===================== 4) Build full-year hourly index =====================
% 目标：
% 1) 构造 12 × 7 × 24 = 2016 时间片；
% 2) 保存每个时间片属于哪个月、代表周第几小时；
% 3) 保存每个规划年份下，每个时间片对应的年度小时权重；
% 4) 保存每个月的真实小时数，用于后续月度能量平衡 / H2 储能层。

assert(NH == 8760, 'Full-year mode requires NH=8760, got %d.', NH);
TS = build_timeslice_index_full_year(CFG.BASE_YEAR_FOR_CAL, NH);

nY = numel(CFG.YEARS);

% ---------- 4.1 每年每个时间片的年度小时权重 ----------
% w_hours_y(iy,t) 表示：规划年份 y 中，时间片 t 在全年代表多少小时。
% 例如某月有 5 个周一，则该月"周一0点"这个时间片权重为 5。
w_hours_y = ones(nY, TS.T);

% ---------- 4.2 每年每月小时数 ----------
% month_hours_y(iy,m) = 规划年份 y 的第 m 月小时数。
% 后续月度 H2 层、月度弃风率、月度净余量都会用到。
month_hours_y = repmat(TS.month_hours, nY, 1);

% ---------- 4.3 写回 TS，统一保存 ----------
TS.w_hours_y     = w_hours_y;        % [nYear x 8760]
TS.month_hours_y = month_hours_y;    % [nYear × 12]

% 每个月对应的 168 个时间片编号
TS.t_by_month = cell(TS.M, 1);
for m = 1:TS.M
    TS.t_by_month{m} = find(TS.month(:) == m);
    assert(numel(TS.t_by_month{m}) == TS.month_hours(m), ...
        'Month %d hourly index count mismatch.', m);
end

% 代表周内部第几个小时：1~168
TS.weekhour = mod((0:TS.T-1)', 168) + 1;  % Full8760 mode: weekhour is only a rolling hour-of-week index, not representative-week position.

% 月内连续性标记：用于 ramp / SOC / rolling window 时避免跨月误连
TS.same_month_pair = false(TS.T, 1);
TS.same_month_pair(2:end) = (TS.month(2:end) == TS.month(1:end-1));

TS.is_month_start = false(TS.T,1);
TS.is_month_end = false(TS.T,1);
for m = 1:12
    TS.is_month_start(TS.t_by_month{m}(1)) = true;
    TS.is_month_end(TS.t_by_month{m}(end)) = true;
end

% 厂址级 BESS 默认按月闭合
block_id = ones(TS.T,1);

% ---------- 4.4 QA ----------
TS.qa = struct('note',"Full 8760-hour real-year chronology", ...
    'T',TS.T,'year_hours',sum(w_hours_y,2), ...
    'month_hours_y',month_hours_y,'calendar_year',CFG.BASE_YEAR_FOR_CAL);

if CFG.verbose
    fprintf('[TS] T = %d, sum(w_hours_y) range = [%.0f, %.0f] hours/year.\n', ...
        TS.T, min(TS.qa.year_hours), max(TS.qa.year_hours));

    fprintf('[TS] month_hours_y check: min=%.0f, max=%.0f hours/month.\n', ...
        min(month_hours_y(:)), max(month_hours_y(:)));
end

%% ===================== 5) Wind: preserve full 8760-hour chronology =====================
profiles = struct();
profiles.T = TS.T;

% 时间片归属
profiles.month = TS.month;
profiles.dow   = TS.dow;
profiles.hour  = TS.hour;

% 月内代表周结构
profiles.weekhour        = TS.weekhour;
profiles.t_by_month      = TS.t_by_month;
profiles.same_month_pair = TS.same_month_pair;
profiles.is_month_start  = TS.is_month_start;
profiles.is_month_end    = TS.is_month_end;

% 权重
profiles.block_id       = block_id;
profiles.w_hours_y      = w_hours_y;
profiles.month_hours_y  = month_hours_y;

if CFG.verbose
    fprintf('[WIND] building full-year chronology -> g_pu_gross / g_pu_static_net (nS=%d,nK=%d,T=%d)...\n', ...
        nS, nK, TS.T);
end

cellIdx = idxSitesGlobal;

profiles.g_pu_gross = zeros(nS,nK,TS.T,'single');
profiles.g_pu_static_net = zeros(nS,nK,TS.T,'single');
for k = 1:nK
    cfk = single(CF_hourly_gross{k}(cellIdx,:));
    profiles.g_pu_gross(:,k,:) = reshape(cfk,nS,1,TS.T);
    profiles.g_pu_static_net(:,k,:) = reshape(cfk .* single(eff_total_static_all(cellIdx,k)),nS,1,TS.T);
end
profiles.g_pu = profiles.g_pu_static_net;
profiles.eff_total_static = eff_total_static_all(cellIdx,:);
profiles.repweek = struct('enabled',false,'method',"none_full8760");
profiles.ramp_diag = struct('note',"Full 8760-hour chronology; no representative-week compression.");

if CFG.verbose
    fprintf('[WIND] full-year profiles.g_pu range: min=%.4g p50=%.4g max=%.4g\n', ...
        min(profiles.g_pu(:),[],'omitnan'), ...
        median(profiles.g_pu(:),'omitnan'), ...
        max(profiles.g_pu(:),[],'omitnan'));
end

%% ===================== 6) 站点/机型底座字段：capMax、风电成本、geo =====================
wind = struct();

capMax_MW = P_off_MW(cellIdx,:);   % [nS x nK]
wind.capMax_MW = capMax_MW;

wind.LCOE0_USD_per_MWh = LCOE0_USD_per_MWh(cellIdx,:);
wind.C_wind_annual0_USDyr = fixed_annual_cost_USDyr(cellIdx,:);

wind.lon = lon(cellIdx);
wind.lat = lat(cellIdx);
wind.bm = bm(cellIdx);
wind.A_km2 = A_km2(cellIdx);
wind.DL_km = double(geo.DL_km(cellIdx));
wind.DP_m = double(geo.DP_m(cellIdx));

% 若底座中有成本分解，则一并保留
if ~isempty(capex_total_USD)
    wind.capex_total0_USD = capex_total_USD(cellIdx,:);
end
if ~isempty(capex_base_USD)
    wind.capex_base0_USD = capex_base_USD(cellIdx,:);
end
if ~isempty(capex_site_adder_USD)
    wind.capex_site_adder0_USD = capex_site_adder_USD(cellIdx,:);
end

%% ===================== 7) W 四档候选（静态 + 年份版） =====================
W = struct();
W.frac = CFG.W_FRAC(:);
nW = numel(W.frac);

% 静态版本
W.W_MW = zeros(nS, nK, nW, 'single');
for iw = 1:nW
    W.W_MW(:,:,iw) = single(capMax_MW .* W.frac(iw));
end
W.buildableMask = isfinite(capMax_MW) & (capMax_MW > 0);

%% ===================== 漂浮式PATCH_FLOAT_B3_BEGIN =====================
% 依赖：CFG.FLOAT, geo.DP_m, wind.bm, wind.A_km2, wind.capMax_MW, rho_MWkm2, cellIdx, nS

years = CFG.YEARS(:);
nY = numel(years);
nK = size(wind.capMax_MW, 2);

% --- 站点维度的静态属性（关键：用 cellIdx 把全域 geo 切到站点）---
DP_site = double(geo.DP_m(cellIdx));          % [nS x 1] m
bm0     = double(wind.bm(:));                 % [nS x 1]
A_site  = double(wind.A_km2(:));              % [nS x 1] km2

% --- 功率密度：从 layout 直接读取，避免依赖外部临时变量 rho_MWkm2 ---
if isfield(layout, 'rho_MWkm2')
    rho = double(layout.rho_MWkm2(:))';       % [1 x nK] MW/km2
elseif isfield(layout, 'rho_Wm2')
    rho = double(layout.rho_Wm2(:))';         % 数值上等同于 MW/km2
else
    error('layout 缺少 rho_MWkm2 / rho_Wm2。');
end

assert(numel(DP_site)==nS, 'DP_site mismatch nS');
assert(all(isfinite(DP_site) & DP_site>=0), 'DP_site must be finite and >=0');
assert(all(isfinite(bm0) & bm0>=0), 'bm must be >=0');
assert(all(isfinite(A_site) & A_site>=0), 'A_km2 must be >=0');
assert(numel(rho)==nK, 'rho length mismatch with nK');
assert(all(isfinite(rho) & rho>0), 'rho must be finite and >0');

% --- 1) 年份爬坡因子 rampEff(y) ∈ [0,1] ---
ramp = zeros(nY,1);
for iy = 1:nY
    y = years(iy);
    if y < CFG.FLOAT.year_start
        ramp(iy) = 0;
    elseif y >= CFG.FLOAT.year_mature
        ramp(iy) = 1;
    else
        ramp(iy) = (y - CFG.FLOAT.year_start) / (CFG.FLOAT.year_mature - CFG.FLOAT.year_start);
    end
end
ramp = max(0, min(1, ramp));

switch lower(CFG.FLOAT.ramp)
    case 'linear'
        rampEff = ramp;
    case 'sigmoid'
        ksig = double(CFG.FLOAT.sigmoid_k);
        z  = 1./(1+exp(-ksig*(ramp-0.5)));     % (0,1)
        z0 = 1./(1+exp(-ksig*(0-0.5)));
        z1 = 1./(1+exp(-ksig*(1-0.5)));
        rampEff = (z - z0) ./ max(z1 - z0, 1e-12);
    otherwise
        error("CFG.FLOAT.ramp must be 'linear' or 'sigmoid'.");
end

% --- 2) dmax(year)：当年可开发最大水深 ---
dmax_year = CFG.FLOAT.d_fix_max_m + ...
    (CFG.FLOAT.d_float_max_m - CFG.FLOAT.d_fix_max_m) .* rampEff;   % [nY x 1]

% --- 3) bm_year：随年可建占比（硬阈值：Depth<=dmax）---
bm_year = zeros(nS, nY, 'single');
for iy = 1:nY
    bm_year(:,iy) = single(bm0) .* single(DP_site <= dmax_year(iy));
end

% --- 4) capMax_MW_year：用 A*b*m*rho 重算（最可解释）---
capMax_MW_year = zeros(nS, nK, nY, 'single');
for iy = 1:nY
    capMax_MW_year(:,:,iy) = single(A_site) .* bm_year(:,iy) .* single(rho); % [nS x nK]
end

% 静态一致性检查（只 warning，不中断）
cap_static_re = single(A_site .* bm0) .* single(rho);
relerr = abs(cap_static_re - single(wind.capMax_MW)) ./ max(single(wind.capMax_MW), 1e-6);
mederr = median(relerr(:), 'omitnan');
if mederr > 0.05
    warning('capMax recompute deviates from wind.capMax_MW (median relerr=%.2f). Check rho/bm/A.', mederr);
end

% --- 5) 漂浮式识别 + 成本乘子（只对 depth>d_fix 且当年可建的点）---
mult_y = interp1(double(CFG.FLOAT.capex_mult_years(:)), double(CFG.FLOAT.capex_mult_vals(:)), ...
                 years, 'linear', 'extrap');
mult_y = max(mult_y, 1);  % >=1

isFloat_site_year = false(nS, nY);
capex_mult_site_year = ones(nS, nY, 'single');

for iy = 1:nY
    isFloat_site_year(:,iy) = (DP_site > CFG.FLOAT.d_fix_max_m) & (DP_site <= dmax_year(iy));
    capex_mult_site_year(isFloat_site_year(:,iy),iy) = single(mult_y(iy));
end

% --- 6) buildableMask_year：外层候选过滤用 ---
buildableMask_year = (capMax_MW_year > 0);         % logical [nS x nK x nY]
W.buildableMask_year = buildableMask_year;
W.buildableMask = (wind.capMax_MW > 0);            % 保留旧字段，向后兼容

% --- 7) 写入 wind（供 code2 / inner 用）---
wind.DP_m = DP_site;
wind.floatCfg = CFG.FLOAT;
wind.dmax_year = dmax_year;
wind.bm_year = bm_year;
wind.capMax_MW_year = capMax_MW_year;
wind.isFloat_site_year = isFloat_site_year;
wind.capex_mult_site_year = capex_mult_site_year;

% ===================== PATCH_FLOAT_B3_END =====================

%% --- 8) 风电年化固定成本的年份版本：漂浮式乘子 + 外生风电降本因子 ---
% 原始逻辑：
%   C_wind_year = C_wind0 * capex_mult_site_year
%
% 新逻辑：
%   C_wind_year = C_wind0 * capex_mult_site_year * wind_cost_factor_by_year
%
% 注意：
% - capex_mult_site_year 是站点-年份异质性，主要反映固定式/漂浮式成熟度；
% - wind_cost_factor_by_year 是行业整体外生降本，对所有站点统一施加；
% - 不改变 capMax_MW_year、不改变 CF、不改变候选站点可用性，只改变风电年化成本。

assert(exist('capex_mult_site_year','var') == 1, ...
    'capex_mult_site_year is missing before constructing annual wind costs.');
assert(size(capex_mult_site_year,1) == nS && size(capex_mult_site_year,2) == nY, ...
    'capex_mult_site_year must be [nS x nY].');

% ---- 8.1 生成外生风电成本系数 ----
[wind_cost_factor_by_year, wind_cost_factor_profile] = ...
    make_wind_exog_cost_factor_local(double(years(:)), CFG.WIND_EXOG_COST);

wind_cost_factor_by_year = double(wind_cost_factor_by_year(:));
assert(numel(wind_cost_factor_by_year) == nY, ...
    'wind_cost_factor_by_year length must equal nY.');
assert(all(isfinite(wind_cost_factor_by_year)) && all(wind_cost_factor_by_year > 0), ...
    'wind_cost_factor_by_year must be positive finite values.');

% ---- 8.2 保存"无风电外生降本"的成本，用于 QA 和敏感性追踪 ----
wind.C_wind_annual_year_USDyr_no_wind_exog = zeros(nS, nK, nY, 'single');

% ---- 8.3 保存"最终进入优化"的风电年化成本 ----
wind.C_wind_annual_year_USDyr = zeros(nS, nK, nY, 'single');

if ~(strcmpi(CFG.FLOAT.apply_mode, 'capex') || strcmpi(CFG.FLOAT.apply_mode, 'lcoe'))
    error('CFG.FLOAT.apply_mode must be capex or lcoe.');
end

for iy = 1:nY
    fy = wind_cost_factor_by_year(iy);

    for k = 1:nK
        C_no_exog = double(wind.C_wind_annual0_USDyr(:,k)) .* ...
                    double(capex_mult_site_year(:,iy));

        wind.C_wind_annual_year_USDyr_no_wind_exog(:,k,iy) = single(C_no_exog);

        wind.C_wind_annual_year_USDyr(:,k,iy) = single(C_no_exog .* fy);
    end
end

% ---- 8.4 元数据保存 ----
wind.wind_exog_cost = CFG.WIND_EXOG_COST;
wind.wind_exog_cost.profile_used = string(wind_cost_factor_profile);
wind.wind_cost_factor_by_year = single(wind_cost_factor_by_year(:).');
wind.wind_cost_factor_years = single(years(:).');

% ---- 8.5 QA：风电外生成本系数与成本矩阵检查 ----
assert(size(wind.C_wind_annual_year_USDyr,1) == nS && ...
       size(wind.C_wind_annual_year_USDyr,2) == nK && ...
       size(wind.C_wind_annual_year_USDyr,3) == nY, ...
       'C_wind_annual_year_USDyr must be [nS x nK x nY].');

assert(all(isfinite(wind.C_wind_annual_year_USDyr(:)) | isnan(wind.C_wind_annual_year_USDyr(:))), ...
    'C_wind_annual_year_USDyr contains non-finite values.');

% 对非 NaN、正成本条目，检查施加外生因子后的比例是否正确
for iy = 1:nY
    C0 = double(wind.C_wind_annual_year_USDyr_no_wind_exog(:,:,iy));
    C1 = double(wind.C_wind_annual_year_USDyr(:,:,iy));
    mask = isfinite(C0) & isfinite(C1) & C0 > 0;

    if any(mask(:))
        ratio_med = median(C1(mask) ./ C0(mask), 'omitnan');
        if abs(ratio_med - wind_cost_factor_by_year(iy)) > 1e-5
            warning('[WIND_EXOG_COST] Year %d median applied factor %.6f differs from target %.6f.', ...
                years(iy), ratio_med, wind_cost_factor_by_year(iy));
        end
    end
end

if CFG.verbose
    fprintf('\n[WIND_EXOG_COST] profile = %s\n', string(wind_cost_factor_profile));
    disp(table(double(years(:)), wind_cost_factor_by_year(:), ...
        'VariableNames', {'Year','WindCostFactor'}));
end

%% --- 9) W 的年份版本 ---
W.W_MW_year = zeros(nS, nK, nW, nY, 'single');
for iy = 1:nY
    for iw = 1:nW
        W.W_MW_year(:,:,iw,iy) = single(wind.capMax_MW_year(:,:,iy) .* W.frac(iw));
    end
end


%% ===================== 10) 省级负荷：拼成 2016 序列（可选，但你要求"要拼出来"） =====================
% 负荷输出 demand.D_MW: [nProv x nYear x T]
% 这里需要你提供：每省 preprocessed Excel + 每省季节因子（最好）
DemandCfg = struct();
DemandCfg.preproc_dir  = CFG.DEMAND_PREPROC_DIR;
DemandCfg.unitScale    = CFG.DEMAND_UNIT_SCALE;
DemandCfg.growthFcn    = CFG.growthFcn;
DemandCfg.verbose      = CFG.verbose;

% 读取每省季节因子（若没有则退回通用 season_coeff）
SeasonCoeff = load_season_coeff_by_prov(CFG, prov_names);

demand = make_demand_2016_from_workday_holiday(prov_names, CFG.YEARS, TS, SeasonCoeff, DemandCfg);

% % ==== UNIT sanity check (after demand built) ====
% peak2025 = squeeze(max(demand.D_MW(:,1,:), [], 3)); % [nProv x 1]
% disp(table(prov_names, peak2025, 'VariableNames', {'prov','peakMW_2025'}));
% 经验判断：省级峰值一般是 1e3~1e5 MW 量级；若出现 1e6 以上，多半单位没缩放

%% ===================== 11) 省级技术潜力上限：WcapMax / EtechMax =====================
% 目的：
%   WcapMax_MW_prov_year(p,y): 省 p 在年份 y、考虑可用机型后的"宽松技术容量上限"（MW）
%   EtechMax_MWh_prov_year(p,y): 省 p 在年份 y、对应的理论年发电量技术上限（MWh/yr）
%   WbestForE_MW_prov_year(p,y): 实现 EtechMax 时所对应的装机规模（MW）
%
% 说明：
%   - 主模型发电口径使用 profiles.g_pu = gross × eff_total_static
%   - 若想做"毛发电量技术潜力"，可改用 profiles.g_pu_gross
%   - WcapMax 与 EtechMax 必须分开：前者是容量上限，后者是能量上限
%   - 技术潜力计算不应受闰年/星期分布扰动影响，因此统一使用固定 8760h 参考权重
%
% 关键原则：
%   不能用"最大可建装机 × 来自另一机型的最大单位发电量"拼接。
%   对每个站点、每个机型，必须先算：
%       Emax_ik = capMax(i,k,y) * unitE(i,k)
%   再在同一机型下选最优。

% ---- 站点省份 ID ----
prov_id_site = sites.prov_id(:);
assert(numel(prov_id_site)==nS, 'sites.prov_id size mismatch with nS');
assert(all(prov_id_site>=1 & prov_id_site<=nProv), 'sites.prov_id must be in [1..nProv]');

nYear = numel(CFG.YEARS);
T = TS.T;

assert(isfield(profiles,'g_pu'), 'profiles.g_pu not found.');
g_pu_use = profiles.g_pu;   % [nS x nK x T], 主模型口径：gross × eff_total_static

% ---- 固定 8760h 参考权重（关键修复）----
% 用研究期第一年（2025）的时间片权重作为基准，再归一到 8760 小时。
% 这样技术潜力与目标不受闰年/星期构成差异影响。
w_energy_ref = double(w_hours_y(1,:));     % 2025 非闰年
w_energy_ref = w_energy_ref(:);            % [T x 1]
w_energy_ref = 8760 * w_energy_ref / sum(w_energy_ref);

profiles.w_energy_ref = reshape(w_energy_ref,1,[]);
profiles.energy_weight_mode = "fixed_8760_reference_from_2025";

% ---- 预计算：单位 MW 年电量（固定对所有年份共用）----
% unitE_all(i,k) = sum_t g_pu(i,k,t) * w_energy_ref(t)
unitE_all = -inf(nS, nK);   % MWh / MW / yr
for k = 1:nK
    g = reshape(double(g_pu_use(:,k,:)), nS, T);   % [nS x T]
    unitE_all(:,k) = g * w_energy_ref;             % [nS x 1]
end
unitE_all(~isfinite(unitE_all)) = -inf;

% ---- 初始化输出 ----
potential = struct();
potential.note = [ ...
    "WcapMax: 当年可用机型下的宽松技术容量上限（MW）" ...
    "EtechMax: 当年可用机型下的理论年发电量技术上限（MWh/yr）" ...
    "WbestForE: 实现 EtechMax 所对应的装机规模（MW）" ...
    "统一使用固定 8760h 参考权重，消除闰年/日历扰动。" ...
    ];
potential.WcapMax_MW_prov_year    = zeros(nProv, nYear);
potential.WbestForE_MW_prov_year  = zeros(nProv, nYear);
potential.EtechMax_MWh_prov_year  = zeros(nProv, nYear);
potential.kBest_site_year         = zeros(nS, nYear, 'uint8');
potential.unitE_MWh_per_MW_year   = unitE_all;   % 便于诊断

potential.prov_id_order = (1:nProv)';
potential.prov_names = prov_names;

if CFG.verbose
    fprintf('[POTENTIAL] computing WcapMax / WbestForE / EtechMax with fixed 8760h reference weights...\n');
end

for iy = 1:nYear
    year = CFG.YEARS(iy);

    % ---- 当期可用机型 ----
    availK = (CFG.TURB.first_year(:) <= year);
    if ~any(availK)
        warning('[POTENTIAL] No available turbine at year %d. Set potentials to 0.', year);
        continue;
    end

    % ---- 年份对应的站点-机型最大可建装机 ----
    capY = double(wind.capMax_MW_year(:,:,iy));   % [nS x nK]
    capY(~isfinite(capY)) = 0;
    capY(capY < 0) = 0;
    capY(:,~availK) = 0;

    % ---- 容量上限：在可用机型中取 max(capY) ----
    WcapMax_site = max(capY, [], 2, 'omitnan');
    WcapMax_site(~isfinite(WcapMax_site)) = 0;
    WcapMax_site(WcapMax_site < 0) = 0;

    % ---- 同一机型下的年发电上限 ----
    Emax_ik = capY .* unitE_all;      % [nS x nK]
    Emax_ik(~isfinite(Emax_ik)) = -inf;
    Emax_ik(:,~availK) = -inf;

    % ---- 选使 Emax 最大的同一机型 ----
    [Ebest_site, kBest] = max(Emax_ik, [], 2);

    WbestForE_site = zeros(nS,1);
    valid = isfinite(Ebest_site) & (Ebest_site > 0) & (kBest >= 1);

    if any(valid)
        idxSite = find(valid);
        idxLinear = sub2ind(size(capY), idxSite, kBest(valid));
        WbestForE_site(valid) = capY(idxLinear);
    end

    % 兜底
    Ebest_site(~valid) = 0;
    WbestForE_site(~valid) = 0;
    kBest(~valid) = 0;

    potential.kBest_site_year(:,iy) = uint8(kBest);

    % ---- 省级聚合 ----
    potential.WcapMax_MW_prov_year(:,iy)   = accumarray(prov_id_site, WcapMax_site,   [nProv 1], @sum, 0);
    potential.WbestForE_MW_prov_year(:,iy) = accumarray(prov_id_site, WbestForE_site, [nProv 1], @sum, 0);
    potential.EtechMax_MWh_prov_year(:,iy) = accumarray(prov_id_site, Ebest_site,     [nProv 1], @sum, 0);
end

% ---- 自检：随着机型扩展与漂浮式解锁，WcapMax / EtechMax 理论上应非下降 ----
% In 2025 only the 8 MW turbine is available. Province WcapMax must equal
% the Level-0 8 MW capacity summed by the same prov_id.
expectedWcap2025 = accumarray(prov_id_site, double(wind.capMax_MW_year(:,1,1)), ...
    [nProv 1], @sum, 0);
maxWcap2025Diff_MW = max(abs(potential.WcapMax_MW_prov_year(:,1) - expectedWcap2025));
assert(maxWcap2025Diff_MW < 1e-3, ...
    'Province WcapMax 2025 failed the Level-0 capacity identity check.');
potential.qa_WcapMax2025_identity_maxdiff_MW = maxWcap2025Diff_MW;
fprintf('[POTENTIAL-QA] 2025 province WcapMax identity max diff = %.3g MW\n', ...
    maxWcap2025Diff_MW);

tolMono = 1e-6;
dW = diff(potential.WcapMax_MW_prov_year,1,2);
dE = diff(potential.EtechMax_MWh_prov_year,1,2);

if any(dW(:) < -tolMono)
    warning('[POTENTIAL] WcapMax has decreasing entries across years. Check capMax_MW_year / unlock logic.');
end
if any(dE(:) < -tolMono)
    warning('[POTENTIAL] EtechMax has decreasing entries across years. Check capMax_MW_year / g_pu / unlock logic.');
end

% ---- 打印：按省×年份展示数量级（GW / TWh）----
try
    years = CFG.YEARS(:)';
    if exist('prov_names','var') && ~isempty(prov_names)
        pnames = string(prov_names(:));
    elseif isfield(sites,'prov_name')
        [pnames,~,~] = unique(string(sites.prov_name(:)),'stable');
    else
        pnames = "prov_"+string((1:nProv)');
    end

    Tcap = array2table(potential.WcapMax_MW_prov_year/1e3, ...
        'VariableNames', "Y"+string(years), ...
        'RowNames', cellstr(pnames));
    disp('===== WcapMax (GW) by Province × Year =====');
    disp(Tcap);

    Tbest = array2table(potential.WbestForE_MW_prov_year/1e3, ...
        'VariableNames', "Y"+string(years), ...
        'RowNames', cellstr(pnames));
    disp('===== WbestForE (GW) by Province × Year =====');
    disp(Tbest);

    T_Etech = array2table(potential.EtechMax_MWh_prov_year/1e6, ...
        'VariableNames', "Y"+string(years), ...
        'RowNames', cellstr(pnames));
    disp('===== EtechMax (TWh/yr) by Province × Year =====');
    disp(T_Etech);

    [sortedGW, idx] = sort(potential.WcapMax_MW_prov_year(:,end)/1e3, 'descend');
    disp('===== Ranking by 2050 WcapMax (GW) =====');
    disp(table(pnames(idx), sortedGW, 'VariableNames', {'Province','WcapMax_GW_2050'}));
catch
end


%% ===================== 11.2) 情景化"电量目标" =====================
scenario = struct();
scenario.note = [ ...
    "负荷年电量与技术潜力统一采用固定 8760h 参考权重。" ...
    "先对 EtechMax 做单调化（作为保险），再构造目标电量路径，截断并强制单调不减。" ...
    "rho 仅作为诊断量，不作为主模型直接输入。" ...
    ];

nYear = numel(CFG.YEARS);
T_ts  = TS.T;

% ---- 用同一固定参考权重计算各省年负荷电量 ----
Eload_MWh_prov_year = zeros(nProv, nYear);
for iy = 1:nYear
    for ip = 1:nProv
        L = reshape(double(demand.D_MW(ip,iy,:)), T_ts, 1);   % [T x 1]
        Eload_MWh_prov_year(ip,iy) = sum(L .* w_energy_ref, 'omitnan');
    end
end

% ---- 对 EtechMax 做单调化（保险措施）----
potential.EtechMax_MWh_prov_year_raw = potential.EtechMax_MWh_prov_year;
EtechMax_mono = potential.EtechMax_MWh_prov_year;

for iy = 2:nYear
    EtechMax_mono(:,iy) = max(EtechMax_mono(:,iy), EtechMax_mono(:,iy-1));
end

potential.EtechMax_MWh_prov_year = EtechMax_mono;

% ---- 技术上限占比（诊断量）----
rhoMax = EtechMax_mono ./ max(Eload_MWh_prov_year, 1e-6);

% ---- 基准情景：各省统一 share 路径（stylized scenario）----
rho2025_low  = 0.02;  rho2050_low  = 0.10;
rho2025_mid  = 0.04;  rho2050_mid  = 0.20;
rho2025_high = 0.06;  rho2050_high = 0.30;

rho_low_raw  = zeros(nProv, nYear);
rho_mid_raw  = zeros(nProv, nYear);
rho_high_raw = zeros(nProv, nYear);

for iy = 1:nYear
    s = (CFG.YEARS(iy) - CFG.YEARS(1)) / (CFG.YEARS(end) - CFG.YEARS(1));
    s = max(0, min(1, s));
    rho_low_raw(:,iy)  = rho2025_low  + (rho2050_low  - rho2025_low ) * s;
    rho_mid_raw(:,iy)  = rho2025_mid  + (rho2050_mid  - rho2025_mid ) * s;
    rho_high_raw(:,iy) = rho2025_high + (rho2050_high - rho2025_high) * s;
end

% ---- 转成目标电量，并受技术上限约束 ----
Etarget_low_MWh  = min(rho_low_raw  .* Eload_MWh_prov_year, EtechMax_mono);
Etarget_mid_MWh  = min(rho_mid_raw  .* Eload_MWh_prov_year, EtechMax_mono);
Etarget_high_MWh = min(rho_high_raw .* Eload_MWh_prov_year, EtechMax_mono);

% ---- 强制目标电量单调不减 ----
for ip = 1:nProv
    for iy = 2:nYear
        Etarget_low_MWh(ip,iy)  = max(Etarget_low_MWh(ip,iy),  Etarget_low_MWh(ip,iy-1));
        Etarget_mid_MWh(ip,iy)  = max(Etarget_mid_MWh(ip,iy),  Etarget_mid_MWh(ip,iy-1));
        Etarget_high_MWh(ip,iy) = max(Etarget_high_MWh(ip,iy), Etarget_high_MWh(ip,iy-1));
    end
end

% ---- 由目标电量反推诊断用 share ----
rho_low  = Etarget_low_MWh  ./ max(Eload_MWh_prov_year, 1e-6);
rho_mid  = Etarget_mid_MWh  ./ max(Eload_MWh_prov_year, 1e-6);
rho_high = Etarget_high_MWh ./ max(Eload_MWh_prov_year, 1e-6);

scenario.Eload_MWh_prov_year  = Eload_MWh_prov_year;
scenario.rhoMax               = rhoMax;
scenario.rho_low              = rho_low;
scenario.rho_mid              = rho_mid;
scenario.rho_high             = rho_high;
scenario.Etarget_low_MWh      = Etarget_low_MWh;
scenario.Etarget_mid_MWh      = Etarget_mid_MWh;
scenario.Etarget_high_MWh     = Etarget_high_MWh;

% policy：主模型真正使用的输入
policy = struct();
policy.note = "外层年度平滑后交付电量目标（MWh/yr），低/中/高三情景。";
policy.Etarget_low_MWh  = Etarget_low_MWh;
policy.Etarget_mid_MWh  = Etarget_mid_MWh;
policy.Etarget_high_MWh = Etarget_high_MWh;

% ---- 打印 ----
years = CFG.YEARS(:)';
if exist('prov_names','var') && ~isempty(prov_names)
    pnames = string(prov_names(:));
elseif isfield(sites,'prov_name')
    [pnames,~,~] = unique(string(sites.prov_name(:)),'stable');
else
    pnames = "prov_"+string((1:nProv)');
end

T_Eload = array2table(scenario.Eload_MWh_prov_year/1e6, ...
    'VariableNames', "Y"+string(years), 'RowNames', cellstr(pnames));
disp('===== Eload (TWh/yr) by Province × Year =====');
disp(T_Eload);

T_Etech = array2table(potential.EtechMax_MWh_prov_year/1e6, ...
    'VariableNames', "Y"+string(years), 'RowNames', cellstr(pnames));
disp('===== EtechMax (TWh/yr) by Province × Year =====');
disp(T_Etech);

T_rhoMax = array2table(scenario.rhoMax, ...
    'VariableNames', "Y"+string(years), 'RowNames', cellstr(pnames));
disp('===== rhoMax = EtechMax / Eload (unitless) =====');
disp(T_rhoMax);

disp('===== rho_low (unitless) =====');
disp(array2table(scenario.rho_low, 'VariableNames',"Y"+string(years),'RowNames',cellstr(pnames)));
disp('===== rho_mid (unitless) =====');
disp(array2table(scenario.rho_mid, 'VariableNames',"Y"+string(years),'RowNames',cellstr(pnames)));
disp('===== rho_high (unitless) =====');
disp(array2table(scenario.rho_high, 'VariableNames',"Y"+string(years),'RowNames',cellstr(pnames)));

Etarget_low_TWh  = scenario.Etarget_low_MWh  / 1e6;
Etarget_mid_TWh  = scenario.Etarget_mid_MWh  / 1e6;
Etarget_high_TWh = scenario.Etarget_high_MWh / 1e6;

disp('===== E_target_low (TWh/yr) =====');
disp(array2table(Etarget_low_TWh,  'VariableNames',"Y"+string(years),'RowNames',cellstr(pnames)));
disp('===== E_target_mid (TWh/yr) =====');
disp(array2table(Etarget_mid_TWh,  'VariableNames',"Y"+string(years),'RowNames',cellstr(pnames)));
disp('===== E_target_high (TWh/yr) =====');
disp(array2table(Etarget_high_TWh, 'VariableNames',"Y"+string(years),'RowNames',cellstr(pnames)));

% ---- Sanity checks ----
tol = 1e-6;

assert(all(policy.Etarget_low_MWh(:)  <= potential.EtechMax_MWh_prov_year(:) + tol), 'E_target_low exceeds EtechMax.');
assert(all(policy.Etarget_mid_MWh(:)  <= potential.EtechMax_MWh_prov_year(:) + tol), 'E_target_mid exceeds EtechMax.');
assert(all(policy.Etarget_high_MWh(:) <= potential.EtechMax_MWh_prov_year(:) + tol), 'E_target_high exceeds EtechMax.');

assert(all(scenario.rho_low(:)  >= -tol & scenario.rho_low(:)  <= scenario.rhoMax(:)+tol), 'rho_low out of bounds');
assert(all(scenario.rho_mid(:)  >= -tol & scenario.rho_mid(:)  <= scenario.rhoMax(:)+tol), 'rho_mid out of bounds');
assert(all(scenario.rho_high(:) >= -tol & scenario.rho_high(:) <= scenario.rhoMax(:)+tol), 'rho_high out of bounds');

assert(all(diff(policy.Etarget_low_MWh,  1, 2) >= -tol, 'all'), 'Etarget_low is not nondecreasing.');
assert(all(diff(policy.Etarget_mid_MWh,  1, 2) >= -tol, 'all'), 'Etarget_mid is not nondecreasing.');
assert(all(diff(policy.Etarget_high_MWh, 1, 2) >= -tol, 'all'), 'Etarget_high is not nondecreasing.');

[sortedTWh, idx] = sort(Etarget_mid_TWh(:,end), 'descend');
disp('===== Ranking: 2050 E_target_mid (TWh/yr) =====');
disp(table(pnames(idx), sortedTWh, 'VariableNames', {'Province','Etarget_mid_TWh_2050'}));

%% ===================== 12) policy / cost（雏形可跑版） =====================
% ---- policy：用负荷占比定义年海风送出电量目标 ----
policy = struct();
policy.note = "外层电量目标（MWh/yr）。低/中/高三情景。";
policy.Etarget_low_MWh  = Etarget_low_TWh  * 1e6;
policy.Etarget_mid_MWh  = Etarget_mid_TWh  * 1e6;
policy.Etarget_high_MWh = Etarget_high_TWh * 1e6;

% 如果你想保留rho也行
policy.rho_low  = rho_low;
policy.rho_mid  = rho_mid;
policy.rho_high = rho_high;

nY = numel(CFG.YEARS);


%% ===================== 12.1) absorb_window：省级消纳窗口参数 =====================
% 作用：
% 1) 不做完整电力系统调度；
% 2) 不要求海风+储能直接满足负荷；
% 3) 仅用省级负荷曲线定义海风可消纳空间的时序形状：
%       P_absorb_max(p,y,t) = alpha(p,y,scenario) * D(p,y,t)
% 4) 超出消纳窗口的电量可由 VRB 吸收、转移，否则计入系统侧错配/弃风。
%
% 关键修改：
% - 不再使用所有年份固定 alpha；
% - alpha 与年度海风电量目标份额 rho 挂钩：
%       alpha(p,y) = min(alpha_max, max(alpha_min, rho(p,y) + margin))
% - alpha 仍然是外生给定参数，不依赖本期优化出来的装机，避免内生循环。

absorb_window = struct();

absorb_window.note = ["Rev02 legacy alpha profile for shaped delivery. " + ...
    "Load curve defines temporal delivery-shape reference, not a hard physical absorption window. " + ...
    "Alpha is dynamically linked to exogenous annual offshore-wind penetration target rho."
];
absorb_window.rev02_semantics = "legacy_shape_reference_not_hard_cap";

absorb_window.enabled = true;

% ---------- 1) 动态 alpha 参数 ----------
% alpha_min：早期最低直接消纳比例，避免窗口过窄导致过度配储。
% alpha_max：长期最高直接消纳比例，避免窗口过宽导致 VRB/H2 永不触发。
% margin：在年度电量份额 rho 基础上给予一定调度裕度。
%
% 建议基准值：
%   alpha_min = 0.10
%   alpha_max = 0.35
%   margin    = 0.06
%
% 后续敏感性分析可设置：
%   Tight   : alpha_min=0.08, alpha_max=0.30, margin=0.04
%   Baseline: alpha_min=0.10, alpha_max=0.35, margin=0.06
%   Loose   : alpha_min=0.12, alpha_max=0.40, margin=0.08

absorb_window.alpha_mode = "dynamic_rho_plus_margin";
absorb_window.alpha_min  = 0.08;
absorb_window.alpha_max  = 0.40;
absorb_window.alpha_margin = 0.10;

% fallback 默认值：只在没有 alpha_by_prov_year 时使用
absorb_window.alpha_default = absorb_window.alpha_min;

% ---------- 2) 省份与年份维度 ----------
prov_names_for_aw = string(demand.prov_names(:));
absorb_window.prov_names = prov_names_for_aw;

nProv_aw = numel(prov_names_for_aw);
nYear_aw = numel(CFG.YEARS);

% ---------- 3) 读取三情景 rho ----------
% 这里要求 policy.rho_low / rho_mid / rho_high 均为 [nProv × nYear]
rho_struct = struct();
rho_struct.low  = double(policy.rho_low);
rho_struct.mid  = double(policy.rho_mid);
rho_struct.high = double(policy.rho_high);

scen_list = ["low", "mid", "high"];

absorb_window.rho_by_prov_year   = struct();
absorb_window.alpha_by_prov_year = struct();

for iscn = 1:numel(scen_list)
    scen = scen_list(iscn);

    R = rho_struct.(scen);

    % 兼容误转置：如果是 [nYear × nProv]，自动转回 [nProv × nYear]
    if isequal(size(R), [nYear_aw, nProv_aw])
        R = R.';
    end

    assert(isequal(size(R), [nProv_aw, nYear_aw]), ...
        'policy.rho_%s size mismatch. Expected [%d x %d], got [%d x %d].', ...
        scen, nProv_aw, nYear_aw, size(R,1), size(R,2));

    R(~isfinite(R)) = 0;
    R = max(R, 0);

    A = R + absorb_window.alpha_margin;
    A = min(absorb_window.alpha_max, max(absorb_window.alpha_min, A));

    assert(all(isfinite(A(:))) && all(A(:) > 0 & A(:) < 1), ...
        'Computed alpha_by_prov_year.%s contains invalid values.', scen);

    absorb_window.rho_by_prov_year.(scen)   = R;
    absorb_window.alpha_by_prov_year.(scen) = A;
end

% ---------- 4) 兼容旧代码字段 ----------
% 旧字段 alpha_by_prov 只保留为 mid 情景 2025 年的兜底值。
% 真正运行时应读取 alpha_by_prov_year.(scenario)(pid,iy)。
absorb_window.alpha_by_prov = absorb_window.alpha_by_prov_year.mid(:, 1);

% ---------- 5) VRB 消纳窗口参数 ----------
% 日内/跨日滚动窗口长度，给 VRB 层使用。
absorb_window.H_hours_list = [24, 72];
absorb_window.H_main_hours = 72;

% 兼容部分旧函数字段名
absorb_window.H_main_h = absorb_window.H_main_hours;

% 窗口内未吸收错配电量的软约束惩罚
absorb_window.lambda_absorb_curt_USD_per_MWh = 1e6;

% ---------- 6) H2 月度层参数 ----------
% 月度弃风率上限，给 H2 月度层使用。
absorb_window.monthly_curt_rate_max = 0.05;

% 兼容部分旧函数字段名
absorb_window.monthly_curt_max_rate = absorb_window.monthly_curt_rate_max;

% ---------- 7) QA ----------
validate_absorb_window_local(absorb_window, demand, policy, CFG);
print_absorb_window_alpha_qa_local(absorb_window, CFG);

%% ===================== 12.2) cost：三类储能技术参数 + 学习元数据 =====================
% 口径说明：
% 1) 本文以2025年作为技术成本锚点；
% 2) 2025年之后成本由学习曲线更新；
% 3) 优化边界为中国沿海海上风电，学习边界按技术分别定义：
%    - BESS：采用中国全社会新型储能累计量，反映制造端全国溢出；
%    - VRB ：采用全球/中国早期商业化累计量，反映早期技术学习；
%    - H2  ：采用全球P2P氢储能示范规模锚点，必须做敏感性分析。

cost = struct();
cost.note = "Technology baseline is 2025. Q0 is the initial effective learning stock at the beginning of 2025.";
cost.currency = "USD";
cost.price_year = 2025;
cost.discount_rate = 0.07; %贴现率

cost.storage = struct([]);

% -------------------------------------------------------------------------
% 1) BESS：项目侧短时平滑，固定时长，按能量容量学习
% -------------------------------------------------------------------------
cost.storage(1).name = "BESS";
cost.storage(1).full_name = "Lithium-ion battery energy storage system";
cost.storage(1).role = "site-level short-duration smoothing";
cost.storage(1).time_scale = "hourly";
cost.storage(1).annuity_mode = "fixed_duration";  % 固定时长：E = P * duration_h

% 成本锚点与2025外生预热成本
cost.storage(1).capex_2025_USD_per_MWh = 120000;
cost.storage(1).capex0_USD_per_MWh     = cost.storage(1).capex_2025_USD_per_MWh;
% 运维与技术参数
cost.storage(1).FOM_USD_per_MWyr = 2500;           % fixed O&M, USD/MW/yr
cost.storage(1).VOM_USD_per_MWh = 0.5;             % variable O&M, USD/MWh discharged
cost.storage(1).RTE = 0.90;
cost.storage(1).duration_h = 2;
cost.storage(1).self_discharge_pct_per_day = 0.05;
cost.storage(1).life_year = 15;

% 学习参数：只按能量容量学习
cost.storage(1).learn = struct();
cost.storage(1).learn.LR = 0.18;
cost.storage(1).learn.Q0 = 160000;                    % MWh, 2025 global/reference cumulative energy capacity
cost.storage(1).learn.Qunit = "MWh";
cost.storage(1).learn.boundary = "China national cumulative deployment";
cost.storage(1).learn.note = ...
    "Q0 approximated from China's new energy storage stock at end-2024 multiplied by Li-ion technology share.";

% -------------------------------------------------------------------------
% 2) VRB：液流电池，系统侧日内/跨日消纳窗口调节，能量容量学习
% -------------------------------------------------------------------------
cost.storage(2).name = "VRB";
cost.storage(2).full_name = "Vanadium redox flow battery";
cost.storage(2).role = "system-level diurnal and multi-day energy shifting";
cost.storage(2).time_scale = "daily_to_short_multiday";
cost.storage(2).annuity_mode = "power_energy_split";  % P/E 解耦

% 功率侧成本：（不参与学习，反映电堆+电力电子+BOP） ----
% NREL ATB 2023：VRB功率成本约150-300 USD/kW
% 中国市场（大连荣科2024）：电堆约1000-1200 CNY/kW ≈ 140-170 USD/kW
% 取中值，含安装和集成：200,000 USD/MW
cost.storage(2).power_capex_2025_USD_per_MW = 200000;
cost.storage(2).power_capex0_USD_per_MW     = cost.storage(2).power_capex_2025_USD_per_MW;
% 能量侧成本：（参与学习，反映钒电解液+储液罐） ----
% 现在拆开：能量侧单独约150-250 USD/kWh
% PNNL 2022：钒电解液成本约80-150 USD/kWh，含储液罐约120-200 USD/kWh
% 取中值相加：250,000 USD/MWh（2025锚点）
cost.storage(2).capex_2025_USD_per_MWh = 250000;
cost.storage(2).capex0_USD_per_MWh     = cost.storage(2).capex_2025_USD_per_MWh;
% 运维与技术参数
% FOM拆分为功率相关（电堆维护）和能量相关（电解液管理）
% 按NREL口径：功率侧O&M约15-25 USD/kW/yr，取20,000 USD/MW/yr
cost.storage(2).FOM_USD_per_MWyr = 20000;           % power-related fixed O&M, USD/MW/yr
% 能量侧 FOM：电解液管理、储液系统维护等。
% 如果你希望更保守，可设为 0；主模型建议先保留 2500。
cost.storage(2).energy_FOM_USD_per_MWhyr = 0;
cost.storage(2).VOM_USD_per_MWh = 1.5;
cost.storage(2).RTE = 0.75;
% 时间尺度约束：
% VRB 只承担日内/短跨日调节，不允许变成季节性储能。
% 主模型建议 4-12h；敏感性可做 4-8h、6-12h。
cost.storage(2).duration_h     = 8;     % reference only
cost.storage(2).duration_min_h = 6;
cost.storage(2).duration_max_h = 12;

% 自放电：如果后续代码按"百分数/日"读取，则0.20表示0.20%/day；
% 如果代码按"比例/日"读取，应改为0.002。这里保留 pct 字段，并新增 frac 字段做兼容
cost.storage(2).self_discharge_pct_per_day = 0.20;
cost.storage(2).self_discharge_frac_per_day = cost.storage(2).self_discharge_pct_per_day / 100;
cost.storage(2).life_year = 20;

% 学习参数：只按能量容量学习
cost.storage(2).learn = struct();
cost.storage(2).learn.LR = 0.12;
cost.storage(2).learn.Q0 = 3000;                    % MWh
cost.storage(2).learn.Qunit = "MWh";
cost.storage(2).learn.boundary = "Global/China early commercial VRB deployment";
cost.storage(2).learn.source_note = ...
    "VRB is in early commercialization. Q0 uses 3 GWh as a conservative early-deployment anchor.";

% -------------------------------------------------------------------------
% 3) H2：氢储能，月度/季节尺度能量转移，只按储氢能量容量学习
% -------------------------------------------------------------------------
cost.storage(3).name = "H2";
cost.storage(3).full_name = "Complete hydrogen energy storage system, power-to-power";
cost.storage(3).role = "monthly-to-seasonal energy shifting";
cost.storage(3).time_scale = "monthly";
cost.storage(3).annuity_mode = "monthly_energy_layer";    
% 重要：H2不应使用BESS/VRB的小时层annualize函数。
%       H2成本应在月度能量平衡层中按E_H2_cap_MWh年化。
% 储氢能量容量成本：参与学习
% 功率侧部件：当前先不学习，只作为固定参数传给主模型
% cost.storage(3).electrolyzer_capex0_USD_per_MW = 1200000;   % 电解槽 USD/kW
% cost.storage(3).electrolyzer_capex_2025_exo_USD_per_MW = 800000;
% cost.storage(3).fuelcell_capex0_USD_per_MW = 900000;      % 燃料电池/H2轮机
% cost.storage(3).fuelcell_capex_2025_exo_USD_per_MW = 800000;

cost.storage(3).capex_2025_USD_per_MWh = 25000;
cost.storage(3).capex0_USD_per_MWh     = cost.storage(3).capex_2025_USD_per_MWh;
% 技术与运维参数
cost.storage(3).FOM_USD_per_MWyr = 15000;          % 可理解为功率侧固定O&M占位
cost.storage(3).VOM_USD_per_MWh = 8.0;
cost.storage(3).RTE = 0.38;                        % round-trip efficiency 综合往返效率
cost.storage(3).eta_el = 0.70;                     % electricity -> H2 电→氢效率
cost.storage(3).eta_fc = 0.54;                     % H2 -> electricity 氢→电效率
cost.storage(3).duration_h = 720;                  % 参考值：30天，不强制绑定
cost.storage(3).self_discharge_pct_per_day = 0.001;
cost.storage(3).life_year = 20;

% 学习参数：只按储氢能量容量学习
cost.storage(3).learn = struct();
cost.storage(3).learn.enabled = true;
cost.storage(3).learn.part = "h2_storage_energy";
cost.storage(3).learn.LR = 0.10;
cost.storage(3).learn.Q0 = 1000;                    % MWh_e equivalent
cost.storage(3).learn.Qunit = "MWh";
cost.storage(3).learn.boundary = "Global P2P hydrogen storage demonstration scale";
cost.storage(3).learn.source_note = ...
    "P2P hydrogen storage deployment is still very limited. Q0=1 GWh_e is a scenario anchor and must be tested in sensitivity analysis.";

%% -------------------------------------------------------------------------
% 成本参数 QA：先规范字段，再校验
% -------------------------------------------------------------------------

% 保证新旧接口都有锚点年份字段
if ~isfield(cost, 'anchor_year') || isempty(cost.anchor_year)
    cost.anchor_year = 2025;
end
if ~isfield(cost, 'price_year') || isempty(cost.price_year)
    cost.price_year = cost.anchor_year;
end

% 关键：先统一 cost.storage 的字段集合，避免 MATLAB 结构体数组赋值错误
[cost, costQA] = normalize_storage_cost_block_local(cost);

% 再做严格校验
validate_storage_cost_block_local(cost);

% 保存 QA 信息，便于后续检查
cost.qa = costQA;

fprintf('[COST] Storage technologies calibrated at %d cost level:\n', cost.anchor_year);
for is = 1:numel(cost.storage)
    st = cost.storage(is);
    fprintf(' - %-4s capex=%8.0f USD/MWh, RTE=%.2f, dur=%.1fh, LR=%.2f, Q0=%.3f GWh\n', ...
        char(string(st.name)), ...
        st.capex_2025_USD_per_MWh, ...
        st.RTE, ...
        st.duration_h, ...
        st.learn.LR, ...
        st.learn.Q0/1e3);
end


%% ===================== 10) 打包保存 =====================
% ---- province order final QA ----
assert(numel(prov_names) == nProv, 'prov_names length mismatch with nProv.');
assert(isequal(string(demand.prov_names(:)), string(prov_names(:))), ...
    'demand.prov_names must follow canonical prov_names order.');
assert(isequal(string(potential.prov_names(:)), string(prov_names(:))), ...
    'potential.prov_names must follow canonical prov_names order.');
if exist('absorb_window','var') && isfield(absorb_window,'prov_names')
    assert(isequal(string(absorb_window.prov_names(:)), string(prov_names(:))), ...
        'absorb_window.prov_names must follow canonical prov_names order.');
end

% ---- site-to-province identity QA ----
for ip = 1:nProv
    idx = sites.prov_id == ip;
    assert(any(idx), 'Province model id %d has no sites.', ip);
    assert(all(string(sites.prov_name(idx)) == string(prov_names(ip))), ...
        'Site province names do not match canonical prov_names at model id %d.', ip);
end
fprintf('[PROV-QA] sites / demand / potential / absorb_window orders are identical.\n');

inner = struct();
inner.CFG = CFG;

inner.sites = sites;
inner.province_assignment_qa = province_assignment_qa;
inner.turbines = turbines;

inner.timeslice = TS;
inner.profiles = profiles;
% 新增：省级海风消纳窗口参数
inner.absorb_window = absorb_window;
inner.wind = wind;
inner.W = W;
inner.demand = demand;
inner.potential = potential;
inner.scenario = scenario;
inner.policy = policy;
inner.cost = cost;

if isfield(inner,'CFG') && isfield(inner.CFG,'growthFcn')
    inner.CFG = rmfield(inner.CFG,'growthFcn');
end

inner.CFG.growthFcn_name = "growth_piecewise";

[outDir,~,~] = fileparts(CFG.OUT_MAT);
assert(isfolder(outDir), 'Missing output directory: %s', outDir);
if isfile(CFG.OUT_MAT)
    [ok,msg] = fileattrib(CFG.OUT_MAT, '+w');
    if ~ok
        error('Cannot make OUT_MAT writable: %s\n%s', CFG.OUT_MAT, msg);
    end
end

save(CFG.OUT_MAT, 'inner', '-v7.3');
fprintf('\nSaved -> %s\n', CFG.OUT_MAT);

%% ===================== 11) 快速自检（可删） =====================
if CFG.verbose
    fprintf('[SANITY] g_pu range: min=%.4g p50=%.4g max=%.4g\n', ...
        min(inner.profiles.g_pu(:),[],'omitnan'), median(inner.profiles.g_pu(:),'omitnan'), max(inner.profiles.g_pu(:),[],'omitnan'));
    fprintf('[SANITY] demand D_MW total (first year) sum=%.4g (MW*hour-weight)\n', ...
        sum(inner.demand.D_MW(:,1,:).*reshape(inner.profiles.w_hours_y(1,:),1,1,[]),'all','omitnan'));
end

% (A) 权重总小时数应该约等于 8760（允许极小误差）
wh = inner.profiles.w_hours_y(1,:);
fprintf('[SANITY] sum(w_hours_y first year)=%.6f (should be ~8760)\n', sum(wh,'omitnan'));
assert(abs(sum(wh,'omitnan') - 8760) < 1e-3, 'w_hours_y does not sum to 8760!');

% (B) 各省年电量与之前Eload表一致性（若你已算scenario.Eload_MWh_prov_year）
E_from_demand = squeeze(sum(inner.demand.D_MW(:,1,:) .* reshape(wh,1,1,[]), 3, 'omitnan')); % [nProv x 1] MWh
fprintf('[SANITY] Eload_from_demand total=%.3f TWh\n', sum(E_from_demand)/1e6);
%%
S = load(CFG.OUT_MAT);
size(S.inner.profiles.g_pu)
size(S.inner.profiles.g_pu_gross)
S.inner.profiles.repweek
S.inner.profiles.ramp_diag
%% ===================== Local helper functions =====================
function TS = build_timeslice_index_full_year(calendarYear, NH)
%BUILD_TIMESLICE_INDEX_FULL_YEAR Preserve every chronological hour.
    dt = datetime(calendarYear,1,1,0,0,0) + hours(0:NH-1);
    assert(year(dt(end)) == calendarYear, 'NH extends beyond calendar year.');

    TS = struct();
    TS.mode = "full8760";
    TS.calendar_year = calendarYear;
    TS.T = NH;
    TS.M = 12;
    TS.D = 7;
    TS.H = 24;
    TS.datetime = dt(:);
    TS.month = month(dt(:));
    % MATLAB weekday: Sunday=1. Convert to Monday=1,...,Sunday=7.
    TS.dow = mod(weekday(dt(:)) + 5, 7) + 1;
    TS.hour = hour(dt(:));
    TS.day_of_year = day(dt(:),'dayofyear');
    TS.month_hours = arrayfun(@(m)eomday(calendarYear,m)*24,1:12);
end

function requireField(S, f)
    assert(isfield(S,f), 'Missing field: %s', f);
end

function qa = buildProvinceAssignmentQA(sites, outDir)
% Export statistics, a complete assignment list, boundary-near candidates,
% and a province-colored map for the current 0.25-degree sites.

if ~isfolder(outDir)
    mkdir(outDir);
end

cell_id = double(sites.cell_id(:));
grid_id = double(sites.grid_id(:));
lon = double(sites.lon(:));
lat = double(sites.lat(:));
prov_id = double(sites.prov_id(:));
prov_name = string(sites.prov_name(:));
buildable_share = double(sites.bm(:));
area_km2 = double(sites.A_km2(:));
buildable_area_km2 = area_km2 .* buildable_share;

assert(numel(unique(grid_id)) == numel(grid_id), 'Province QA: grid_id must be unique.');
assert(all(isfinite(lon)) && all(isfinite(lat)), 'Province QA: lon/lat contain NaN/Inf.');

% Every province name must map to exactly one model province ID and vice versa.
[nameList,~,nameGroup] = unique(prov_name, 'stable');
nameToIdCount = splitapply(@(x) numel(unique(x)), prov_id, nameGroup);
assert(all(nameToIdCount == 1), 'Province QA: one prov_name maps to multiple prov_id values.');
[idList,~,idGroup] = unique(prov_id, 'stable');
idToNameCount = splitapply(@(x) numel(unique(x)), prov_name, idGroup);
assert(all(idToNameCount == 1), 'Province QA: one prov_id maps to multiple prov_name values.');

site_count = splitapply(@numel, grid_id, nameGroup);
model_prov_id = splitapply(@(x) x(1), prov_id, nameGroup);
total_area_km2 = splitapply(@sum, area_km2, nameGroup);
total_buildable_area_km2 = splitapply(@sum, buildable_area_km2, nameGroup);
mean_buildable_share = splitapply(@mean, buildable_share, nameGroup);
lon_min = splitapply(@min, lon, nameGroup);
lon_max = splitapply(@max, lon, nameGroup);
lat_min = splitapply(@min, lat, nameGroup);
lat_max = splitapply(@max, lat, nameGroup);

summary = table(nameList, model_prov_id, site_count, total_area_km2, ...
    total_buildable_area_km2, mean_buildable_share, lon_min, lon_max, lat_min, lat_max, ...
    'VariableNames', {'prov_name','prov_id','site_count','total_area_km2', ...
    'buildable_area_km2','mean_buildable_share','lon_min','lon_max','lat_min','lat_max'});
summary = sortrows(summary, 'prov_id');

% Flag sites near another province's grid centers. These are review
% candidates, not automatic errors. 0.36 degree covers diagonal neighbors
% of the 0.25-degree grid with a small tolerance.
n = numel(grid_id);
lonScale = cosd((lat + lat.') / 2);
distanceDeg = hypot((lon - lon.') .* lonScale, lat - lat.');
sameProvince = prov_name == prov_name.';
distanceDeg(sameProvince) = Inf;
[nearest_other_prov_distance_deg, nearestIndex] = min(distanceDeg, [], 2);
nearest_other_prov = prov_name(nearestIndex);
is_boundary_candidate = nearest_other_prov_distance_deg <= 0.36;

assignments = table(cell_id, grid_id, lon, lat, prov_id, prov_name, ...
    area_km2, buildable_share, buildable_area_km2, ...
    is_boundary_candidate, nearest_other_prov, nearest_other_prov_distance_deg);
boundaryCandidates = sortrows(assignments(is_boundary_candidate,:), ...
    'nearest_other_prov_distance_deg');

summaryCSV = fullfile(outDir, 'province_assignment_summary.csv');
assignmentCSV = fullfile(outDir, 'province_assignment_all_sites.csv');
boundaryCSV = fullfile(outDir, 'province_assignment_boundary_candidates.csv');
mapPNG = fullfile(outDir, 'province_assignment_map.png');
writetable(summary, summaryCSV);
writetable(assignments, assignmentCSV);
writetable(boundaryCandidates, boundaryCSV);

fig = figure('Visible','off', 'Color','w', 'Position',[100 100 1500 820]);
tiledlayout(fig, 1, 2, 'TileSpacing','compact', 'Padding','compact');
axMap = nexttile;
hold(axMap, 'on');
colors = lines(height(summary));
for i = 1:height(summary)
    idx = prov_name == summary.prov_name(i);
    scatter(axMap, lon(idx), lat(idx), 18, colors(i,:), 'filled', ...
        'DisplayName', char(summary.prov_name(i)));
end
scatter(axMap, lon(is_boundary_candidate), lat(is_boundary_candidate), ...
    42, 'k', 'o', 'LineWidth',0.65, 'DisplayName','Boundary review candidate');
axis(axMap, 'equal');
grid(axMap, 'on');
xlabel(axMap, 'Longitude');
ylabel(axMap, 'Latitude');
title(axMap, sprintf('Current province assignment: %d sites; boundary candidates: %d', ...
    n, nnz(is_boundary_candidate)));
legend(axMap, 'Location','eastoutside');

axCount = nexttile;
barh(axCount, categorical(summary.prov_name), summary.site_count, ...
    'FaceColor',[0.25 0.55 0.80]);
grid(axCount, 'on');
xlabel(axCount, 'Site count');
title(axCount, 'Sites by province');
exportgraphics(fig, mapPNG, 'Resolution', 180);
close(fig);

fprintf('[PROV-QA] Current Level-0 assignments: %d sites, %d provinces.\n', n, height(summary));
fprintf('[PROV-QA] Boundary-near review candidates: %d (not necessarily errors).\n', ...
    nnz(is_boundary_candidate));
fprintf('[PROV-QA] Outputs -> %s\n', outDir);
disp(summary(:, {'prov_name','prov_id','site_count','buildable_area_km2'}));

qa = struct();
qa.source = "Current Level-0 G; legacy level1_inputs.mat and prov.csv are disabled.";
qa.boundary_candidate_threshold_degree = 0.36;
qa.n_sites = n;
qa.n_provinces = height(summary);
qa.n_boundary_candidates = nnz(is_boundary_candidate);
qa.summary = summary;
qa.paths = struct('summary_csv',summaryCSV, 'all_sites_csv',assignmentCSV, ...
    'boundary_candidates_csv',boundaryCSV, 'map_png',mapPNG);
end

function val = pickFieldFallback(S, candidates)
% pickFieldFallback
% 在结构体 S 中按顺序查找字段名 candidates，返回第一个找到的字段值。
% candidates: cell array / string array
%
% 用法：
%   x = pickFieldFallback(S0, {'CF_hourly_gross','CF_hourly'});

    if isstring(candidates)
        candidates = cellstr(candidates);
    end

    assert(iscell(candidates) && ~isempty(candidates), ...
        'candidates must be a non-empty cell array or string array.');

    for i = 1:numel(candidates)
        fn = candidates{i};
        if isfield(S, fn)
            val = S.(fn);
            return;
        end
    end

    error('Missing required field. None of these fields were found: %s', ...
        strjoin(candidates, ', '));
end

function [lon, lat, bm, A_km2] = extract_geo_minimal_new(S)
% 优先从新版 geo 结构读取；必要时回退到旧字段

if isfield(S,'geo') && isstruct(S.geo)
    lon = double(S.geo.lon(:));
    lat = double(S.geo.lat(:));
    bm = double(S.geo.bm(:));
    A_km2 = double(S.geo.A_km2(:));
    return;
end

% fallback
if isfield(S,'lon') && isfield(S,'lat')
    lon = double(S.lon(:));
    lat = double(S.lat(:));
else
    assert(isfield(S,'G') && istable(S.G), 'No geo struct, lon/lat, or table G in BASE_MAT.');
    lon = double(S.G.lon(:));
    lat = double(S.G.lat(:));
end

if isfield(S,'bm')
    bm = double(S.bm(:));
elseif isfield(S,'buildable_share')
    bm = double(S.buildable_share(:));
elseif isfield(S,'G') && any(strcmpi('buildable_share', S.G.Properties.VariableNames))
    bm = double(S.G.buildable_share(:));
else
    error('No bm/buildable_share found in BASE_MAT.');
end

if isfield(S,'A_km2')
    A_km2 = double(S.A_km2(:));
elseif isfield(S,'Area_km2')
    A_km2 = double(S.Area_km2(:));
elseif isfield(S,'G') && any(strcmpi('area_km2', S.G.Properties.VariableNames))
    A_km2 = double(S.G.area_km2(:));
else
    error('No A_km2/area_km2 found in BASE_MAT.');
end

bm_max = max(bm,[],'omitnan');
if bm_max > 1.5 && bm_max <= 100.5
    warning('buildable_share seems like 0-100%%. Auto divide by 100.');
    bm = bm / 100;
end
end

function [permK, ok] = map_genName_to_turbines(genName, turNames)
    % 用 "MW 数字"做稳健匹配（允许 genName=GW175-8.0MW 这种）
    genName = string(genName(:));
    turNames = string(turNames(:));

    nums = nan(numel(genName),1);
    for i=1:numel(genName)
        s = genName(i);
        tok = regexp(s, '(\d+)\s*MW', 'tokens', 'once');
        if ~isempty(tok)
            nums(i) = str2double(tok{1});
        else
            tok2 = regexp(s, '(\d+(\.\d+)?)', 'tokens', 'once');
            if ~isempty(tok2)
                nums(i) = str2double(tok2{1});
            end
        end
    end

    turNums = nan(numel(turNames),1);
    for i=1:numel(turNames)
        tok = regexp(turNames(i), '(\d+)\s*MW', 'tokens', 'once');
        turNums(i) = str2double(tok{1});
    end

    permK = zeros(numel(turNames),1);
    ok = true;
    for k=1:numel(turNames)
        [~,ii] = min(abs(nums - turNums(k)));
        if isnan(nums(ii)), ok = false; return; end
        permK(k) = ii;
    end
    ok = numel(unique(permK)) == numel(permK);
end

function TS = build_timeslice_index_2016(shape)
%BUILD_TIMESLICE_INDEX_2016
% 构造 12 × 7 × 24 = 2016 代表周时间片索引。
%
% 输出：
%   TS.id3(m,d,h+1)  -> 时间片编号 tid
%   TS.month(tid)    -> 月份 1..12
%   TS.dow(tid)      -> 代表周日序 1..7
%   TS.hour(tid)     -> 小时 0..23
%   TS.weekhour(tid) -> 月内代表周小时序号 1..168

    requiredFields = ["M","D","H"];
    for f = requiredFields
        assert(isfield(shape, f), 'CFG.TSLICE 缺少字段 %s。', f);
    end

    M = double(shape.M);
    D = double(shape.D);
    H = double(shape.H);

    assert(M == 12, '当前模型要求 M=12，但得到 M=%g。', M);
    assert(D == 7,  '当前模型要求 D=7，但得到 D=%g。', D);
    assert(H == 24, '当前模型要求 H=24，但得到 H=%g。', H);

    T = M * D * H;

    id3   = zeros(M, D, H);
    month = zeros(T, 1);
    dow   = zeros(T, 1);
    hour  = zeros(T, 1);

    tid = 0;
    for m = 1:M
        for d = 1:D
            for h = 0:(H-1)
                tid = tid + 1;
                id3(m,d,h+1) = tid;

                month(tid) = m;
                dow(tid)   = d;
                hour(tid)  = h;
            end
        end
    end

    TS = struct();
    TS.M = M;
    TS.D = D;
    TS.H = H;
    TS.T = T;

    TS.id3   = id3;
    TS.month = month;
    TS.dow   = dow;
    TS.hour  = hour;

    TS.weekhour = (dow - 1) * H + hour + 1;

    TS.t_by_month = cell(M, 1);
    for m = 1:M
        TS.t_by_month{m} = find(month == m);
    end

    TS.same_month_pair = false(T, 1);
    TS.same_month_pair(2:end) = (month(2:end) == month(1:end-1));

    TS.is_month_start = (TS.weekhour == 1);
    TS.is_month_end   = (TS.weekhour == D * H);

    % 基础 QA
    assert(all(TS.weekhour >= 1 & TS.weekhour <= D*H), ...
        'TS.weekhour 超出 1..168 范围。');

    for m = 1:M
        assert(numel(TS.t_by_month{m}) == D*H, ...
            '第 %d 月时间片数不是 %d。', m, D*H);
    end
end

function y = pick_calendar_year(NH, yDefault)
    % NH=8760 用非闰年；NH=8784 用闰年
    if NH==8784
        y = 2020;
    elseif NH==8760
        y = yDefault;
    else
        warning('NH=%d not 8760/8784. Use %d as calendar year (best-effort).', NH, yDefault);
        y = yDefault;
    end
end

function [mon, dowMon1, hod] = build_calendar_vectors_8760(NH, year)
    % 将 0..NH-1 小时映射到 month / day-of-week / hour
    t0 = datetime(year,1,1,0,0,0,'TimeZone','UTC');
    tt = t0 + hours(0:(NH-1));

    mon = month(tt);
    hod = hour(tt);

    dow = weekday(tt,'dayofweek'); % 1=Sunday ... 7=Saturday
    % 转成 1=Monday ... 7=Sunday
    dowMon1 = mod(dow+5,7)+1;
end

function w = compute_w_hours_2016_by_year(year, TS)
    % 每个时间片(t)对应的"出现小时数"（由该年该月该星期几出现几次决定）
    % 例如：某月有 5 个周一，则该月周一每小时权重=5
    w = zeros(1, TS.T);

    for m=1:12
        % 该月所有日期
        days = eomday(year,m);
        dd = (1:days)';
        dt = datetime(year,m,dd,0,0,0,'TimeZone','UTC');

        dow = weekday(dt,'dayofweek');
        dowMon1 = mod(dow+5,7)+1; % 1=Mon ... 7=Sun

        cnt = accumarray(dowMon1, 1, [7,1], @sum, 0); % 每个dow出现天数
        for d=1:7
            for h=0:23
                tid = TS.id3(m,d,h+1);
                w(tid) = cnt(d); % 每小时出现 cnt(d) 次
            end
        end
    end
end

function SeasonCoeff = load_season_coeff_by_prov(CFG, prov_names)
    % 返回 SeasonCoeff.coeff: [nProv x 12]
    prov_names = string(prov_names(:));
    nProv = numel(prov_names);

    % 默认通用（仅兜底，不建议长期用）
    coeff_default = [1.1, 1.0, 0.9, 0.8, 0.9, 1.0, 1.2, 1.3, 1.1, 1.0, 0.95, 0.9];

    coeff = repmat(coeff_default, nProv, 1);

    % 方案A：mat
    if ~isempty(CFG.SEASON_COEFF_MAT) && isfile(CFG.SEASON_COEFF_MAT)
        S = load(CFG.SEASON_COEFF_MAT);
        % TODO(需你提供): mat 内部字段名按你的实际来；这里假设：
        %   S.SeasonCoeff.prov_names (string), S.SeasonCoeff.coeff (double nProv x 12)
        if isfield(S,'SeasonCoeff')
            SC = S.SeasonCoeff;
            if isfield(SC,'prov_names') && isfield(SC,'coeff')
                [~,loc] = ismember(prov_names, string(SC.prov_names(:)));
                ok = loc>0;
                coeff(ok,:) = SC.coeff(loc(ok),:);
                return;
            end
        end
        warning('SeasonCoeff mat found but format not matched. Use default coeff.');
    end

    % 方案B：xlsx
    if ~isempty(CFG.SEASON_COEFF_XLSX) && isfile(CFG.SEASON_COEFF_XLSX)
        T = readtable(CFG.SEASON_COEFF_XLSX);
        % TODO(需你提供): xlsx 格式：第一列 prov_name，后12列按 Jan..Dec 或 1..12
        v = string(T.Properties.VariableNames);
        assert(any(v=="prov_name"), 'season coeff xlsx must contain column "prov_name".');

        P = string(T.prov_name);
        [~,loc] = ismember(prov_names, P);
        ok = loc>0;

        monthCols = setdiff(v, "prov_name", 'stable');
        assert(numel(monthCols)>=12, 'season coeff xlsx must have >=12 month columns.');

        M = table2array(T(:, monthCols(1:12)));
        coeff(ok,:) = M(loc(ok),:);
    end
    % ---- 统一输出（不管走没走到分支，都保证 SeasonCoeff 有值）----
    SeasonCoeff = struct();
    SeasonCoeff.prov_names = prov_names;
    SeasonCoeff.coeff = coeff;
end

function demand = make_demand_2016_from_workday_holiday(prov_names, years, TS, SeasonCoeff, Cfg)
    % demand.D_MW: [nProv x nYear x T]
    prov_names = string(prov_names(:));
    years = years(:);
    nProv = numel(prov_names);
    nY = numel(years);
    T = TS.T;

    D_MW = nan(nProv, nY, T, 'single');

    for ip = 1:nProv
        prov = prov_names(ip);
        prov_cn = prov_to_cn_filename(prov); 

        % 文件名：默认直接用 prov + "_preprocessed.xlsx"
        % TODO(若你的 prov_names 不是中文): 这里需要你提供"省名->文件名"的映射规则

        xlsx = fullfile(Cfg.preproc_dir, prov_cn + "_preprocessed.xlsx");
        
        % 若仍找不到，再尝试 prov 原样（兼容你后续可能改成英文文件名）
        if ~isfile(xlsx)
            xlsx2 = fullfile(Cfg.preproc_dir, prov + "_preprocessed.xlsx");
            if isfile(xlsx2)
                xlsx = xlsx2;
            end
        end
        
        if ~isfile(xlsx)
            warning('[DEMAND] file not found: %s. Fill zeros.', xlsx);
            D_MW(ip,:,:) = 0;
            continue;
        end

        [workday24, holiday24] = read_workday_holiday_24h(xlsx);
        workday24 = workday24(:) * Cfg.unitScale;
        holiday24 = holiday24(:) * Cfg.unitScale;

        % 代表周：Mon..Fri 用 workday，Sat/Sun 用 holiday
        week7x24 = zeros(7,24);
        week7x24(1:5,:) = repmat(workday24', 5, 1);
        week7x24(6:7,:) = repmat(holiday24', 2, 1);

        for iy = 1:nY
            y = years(iy);
            g = Cfg.growthFcn(y);
            if isfield(TS,'mode') && string(TS.mode) == "full8760"
                for tid = 1:T
                    m = TS.month(tid);
                    d = TS.dow(tid);
                    h = TS.hour(tid) + 1;
                    D_MW(ip,iy,tid) = single(week7x24(d,h) * SeasonCoeff.coeff(ip,m) * g);
                end
            else
                for m = 1:12
                    sc = SeasonCoeff.coeff(ip,m);
                    for d = 1:7
                        for h = 0:23
                            tid = TS.id3(m,d,h+1);
                            D_MW(ip,iy,tid) = single(week7x24(d,h+1) * sc * g);
                        end
                    end
                end
            end
        end
    end

    demand = struct();
    demand.prov_names = prov_names;
    demand.years = years;
    demand.D_MW = D_MW;

    if Cfg.verbose
        fprintf('[DEMAND] built demand.D_MW: [%d x %d x %d]\n', nProv, nY, T);
    end
end

function [workday24, holiday24] = read_workday_holiday_24h(xlsx)
    % 读 Excel 里 sheet: Workday / Holiday
    % 默认第二列是数值（与你 load_2_month 一致）
    W = readmatrix(xlsx, 'Sheet', 'Workday');
    H = readmatrix(xlsx, 'Sheet', 'Holiday');

    % 兼容：可能有表头或空行
    W = W(~all(isnan(W),2),:);
    H = H(~all(isnan(H),2),:);

    assert(size(W,1)>=24 && size(H,1)>=24, 'Workday/Holiday need >=24 rows.');

    if size(W,2) >= 2, workday24 = W(1:24,2); else, workday24 = W(1:24,1); end
    if size(H,2) >= 2, holiday24 = H(1:24,2); else, holiday24 = H(1:24,1); end
end

function g = growth_piecewise(y, baseYear)
    % 沿用你 load_2_month 的增长率口径：
    % <2030: 3% ; 2030-2039: 2% ; 2040+: 1%
    if y < 2030
        g = 1.03^(y-baseYear);
    elseif y < 2040
        g = 1.03^(2030-baseYear) * 1.02^(y-2029);
    else
        g = 1.03^(2030-baseYear) * 1.02^(2040-2029) * 1.01^(y-2039);
    end
end

function prov_cn = prov_to_cn_filename(prov_any)
% prov_to_cn_filename
% 输入可能是：中文(福建/福建省)、英文(Fujian)、缩写(FJ)、或带空格
% 输出：用于文件名的中文省名（不带"省/市"等后缀）
%
% 你的文件命名： "福建_preprocessed.xlsx"

    s = string(prov_any);
    s = strtrim(s);
    s = erase(s, ["省","市","自治区","壮族自治区","回族自治区","维吾尔自治区","特别行政区"]);
    s_up = upper(s);
    s_low = lower(s);

    % 1) 如果本来就是中文省名，直接返回
    % 简单判断：含中文字符就当中文
    if any(isstrprop(char(s), 'alpha') == 0) && any(double(char(s)) > 127)
        prov_cn = s;
        return;
    end

    % 2) 英文/拼音/缩写 -> 中文
    map_en2cn = containers.Map( ...
        ["fujian","guangdong","guangxi","hainan","jiangsu","zhejiang","shandong","hebei","liaoning","shanghai","tianjin"], ...
        ["福建","广东","广西","海南","江苏","浙江","山东","河北","辽宁","上海","天津"] );

    map_abbr2cn = containers.Map( ...
        ["FJ","GD","GX","HN","JS","ZJ","SD","HB","LN","SH","TJ"], ...
        ["福建","广东","广西","海南","江苏","浙江","山东","河北","辽宁","上海","天津"] );

    if isKey(map_abbr2cn, s_up)
        prov_cn = map_abbr2cn(s_up);
        return;
    end

    if isKey(map_en2cn, s_low)
        prov_cn = map_en2cn(s_low);
        return;
    end

    % 3) 兜底：原样返回（可能你文件名未来改成英文）
    warning('prov_to_cn_filename: 未识别省名 "%s"，将原样用于文件名。', s);
    prov_cn = s;
end


function Corr = read_corridor_calib(csvPath)
% CSV 必须至少包含：
% prov_name, cap_offshore_MW, util_hours
% 允许列名大小写差异；prov_name 可用英文（建议与你 pnames 一致）
    T = readtable(csvPath, 'TextType','string');

    vn = lower(string(T.Properties.VariableNames));
    getcol = @(name) T{:, find(vn==lower(string(name)),1,'first')};

    % prov_name
    iProv = find(vn=="prov_name" | vn=="prov", 1, 'first');
    assert(~isempty(iProv), 'corridor_calib.csv missing column prov_name');
    prov_name = string(T{:, iProv});

    % cap_offshore_MW
    iCap = find(vn=="cap_offshore_mw" | vn=="cap_mw" | vn=="k0_mw", 1, 'first');
    assert(~isempty(iCap), 'corridor_calib.csv missing column cap_offshore_MW (or cap_MW / K0_MW)');
    cap_offshore_MW = double(T{:, iCap});

    % util_hours
    iH = find(vn=="util_hours" | vn=="hours" | vn=="h0", 1, 'first');
    assert(~isempty(iH), 'corridor_calib.csv missing column util_hours (or hours / H0)');
    util_hours = double(T{:, iH});

    Corr = struct();
    Corr.prov_key = norm_prov_name(prov_name);
    Corr.cap_offshore_MW = cap_offshore_MW;
    Corr.util_hours = util_hours;
end

function key = norm_prov_name(name)
% 统一省名用于匹配：小写 + 去空格/符号
    name = string(name);
    name = lower(name);
    name = regexprep(name, '\s+', '');      % 去空格
    name = regexprep(name, 'province', ''); % 可选
    name = regexprep(name, '[^a-z0-9\u4e00-\u9fa5]', ''); % 保留中英文数字
    key = name;
end

function C0 = infer_exportcap_from_K0H0(ip, iy0, K0_MW, H0_h, prov_id_site, capMax_MW, g_pu, w_hours_y, turbines, CFG)
% 用"优先高CF站点"填充到 K0，再求常数 cap 使得 delivered energy = K0*H0

    T = size(g_pu,3);

    % 权重统一到 8760 口径（避免闰年 8784 把利用小时搞偏）
    w = double(w_hours_y(iy0,:));
    w = reshape(w, 1, T);
    w = w * (8760/sum(w));

    % 该省站点
    idxS = find(prov_id_site == ip);
    if isempty(idxS)
        C0 = inf; return;
    end

    year0 = CFG.YEARS(iy0);

    % 哪些机型在 year0 解锁
    firstY = double([turbines.first_year]);
    availK = firstY <= year0;
    if ~any(availK)
        C0 = inf; return;
    end

    % 每个站点选 year0 可用机型里"年发电最高"的那台（与你 potential 算法一致口径）
    unitE = zeros(numel(idxS), sum(availK)); % MWh per MW (因为 g_pu 是 p.u.)
    kList = find(availK);
    wcol = w(:);   % [T x 1] 统一成列向量，避免 squeeze 的形状坑
    nSprov = numel(idxS);
    
    for ii = 1:numel(kList)
        k = kList(ii);
    
        % 强制 gp 为 [nSprov x T]，不受 idxS=1 时 squeeze 影响
        gp = reshape(double(g_pu(idxS, k, :)), nSprov, T);
    
        % 每 MW 年电量（MWh/MW/yr）
        unitE(:,ii) = gp * wcol;   % [nSprov x T] * [T x 1] -> [nSprov x 1]
    end

    [unitE_best, loc] = max(unitE, [], 2);
    kBest = kList(loc);

    % 站点可建装机上限（取对应机型 kBest）
    capSiteMax = zeros(numel(idxS),1);
    for i = 1:numel(idxS)
        capSiteMax(i) = double(capMax_MW(idxS(i), kBest(i)));
    end

    % 按 unitE_best 从高到低排序，优先装机
    [~, ord] = sort(unitE_best, 'descend');

    capAlloc = zeros(numel(idxS),1);
    rem = K0_MW;
    for jj = 1:numel(ord)
        s = ord(jj);
        if rem <= 0, break; end
        take = min(capSiteMax(s), rem);
        if take > 0
            capAlloc(s) = take;
            rem = rem - take;
        end
    end

    Kfilled = sum(capAlloc);
    if Kfilled <= 0
        C0 = inf; return;
    end

    % 构造该"基准年装机规模"的出力序列 Pwind(t) (MW)
    P = zeros(1,T);
    for i = 1:numel(idxS)
        if capAlloc(i) <= 0, continue; end
        s = idxS(i);
        k = kBest(i);
        P = P + capAlloc(i) * reshape(double(g_pu(s,k,:)), 1, T);
    end

    Eobs = K0_MW * H0_h;    % MWh（用 K0 而不是 Kfilled，默认你提供的装机是想要复现的）
    Emax = sum(P .* w);     % 不限通道的最大可发

    if Eobs >= Emax * (1 - 1e-6)
        % 利用小时高到几乎不需要削顶 → 通道近似无限
        C0 = inf;
        return;
    end

    % 二分求 C，使 sum(min(P,C)*w) = Eobs
    lo = 0.0;
    hi = max(P) + 1e-6;
    for it = 1:60
        mid = 0.5*(lo+hi);
        Edel = sum(min(P, mid) .* w);
        if Edel < Eobs
            lo = mid;
        else
            hi = mid;
        end
    end
    C0 = hi;
end

function Rep = select_monthly_repweeks_typical_year(CF_hourly_gross, P_off_MW, cellIdx, tMon, tDowMon1, tHour, CFG)
% 从当前 8760 typical-year 中，每个月选择一个连续 168h 代表周
% 选择逻辑：对候选周块的"区域锚定信号"做 medoid

NH = numel(tMon);
assert(NH >= CFG.REPWEEK.block_hours, 'NH is shorter than representative week length.');

anchor_k = CFG.REPWEEK.anchor_k;
assert(anchor_k >= 1 && anchor_k <= numel(CF_hourly_gross), 'CFG.REPWEEK.anchor_k out of range.');

% ---- 区域锚定信号：对站点集合做加权平均 CF ----
CF_anchor_all = double(CF_hourly_gross{anchor_k}(cellIdx, :));   % [nS x 8760]

switch lower(CFG.REPWEEK.weight_mode)
    case 'capmax'
        w_site = double(P_off_MW(cellIdx, anchor_k));
        w_site(~isfinite(w_site) | w_site < 0) = 0;
        if sum(w_site) <= 0
            warning('Representative-week anchor weights are all zero. Fallback to uniform weights.');
            w_site = ones(size(w_site));
        end
    case 'uniform'
        w_site = ones(numel(cellIdx),1);
    otherwise
        error('Unsupported CFG.REPWEEK.weight_mode = %s', CFG.REPWEEK.weight_mode);
end

w_site = w_site(:) / sum(w_site);
anchor_signal = w_site' * CF_anchor_all;   % [1 x 8760]

Rep = struct();
Rep.start_idx = nan(12,1);
Rep.block_idx = cell(12,1);
Rep.start_month = (1:12)';
Rep.anchor_signal_name = "regional_weighted_cf";
Rep.anchor_k = anchor_k;
Rep.weight_mode = string(CFG.REPWEEK.weight_mode);
Rep.n_candidates = zeros(12,1);

H = CFG.REPWEEK.block_hours;

for m = 1:12
    % 只允许"周一 00:00"起始
    cand_start = find(tMon == m & tDowMon1 == CFG.REPWEEK.start_dow & tHour == 0);

    valid_start = [];
    for s = cand_start(:)'
        e = s + H - 1;
        if e > NH
            continue;
        end

        if CFG.REPWEEK.require_within_same_month
            if ~all(tMon(s:e) == m)
                continue;
            end
        end

        valid_start(end+1,1) = s; %#ok<AGROW>
    end

    if isempty(valid_start)
        if CFG.REPWEEK.allow_cross_month_fallback
            for s = cand_start(:)'
                e = s + H - 1;
                if e <= NH
                    valid_start(end+1,1) = s; %#ok<AGROW>
                end
            end
        end
    end

    assert(~isempty(valid_start), 'Month %d has no valid representative-week candidates.', m);

    Rep.n_candidates(m) = numel(valid_start);

    % 候选周块的区域锚定曲线
    A = zeros(numel(valid_start), H);
    for i = 1:numel(valid_start)
        idx = valid_start(i):(valid_start(i)+H-1);
        A(i,:) = anchor_signal(idx);
    end

    % medoid 选择
    iBest = choose_medoid_block(A);
    sBest = valid_start(iBest);

    Rep.start_idx(m) = sBest;
    Rep.block_idx{m} = sBest:(sBest+H-1);
end
end

function iBest = choose_medoid_block(A)
% A: [nBlock x H]
% 选取到其它周块总距离最小的 medoid 块

nB = size(A,1);
if nB == 1
    iBest = 1;
    return;
end

D = zeros(nB, nB);
for i = 1:nB
    ai = A(i,:);
    dif = A - ai;
    D(i,:) = sum(dif.^2, 2)';
end

[~, iBest] = min(sum(D,2));
end

function profiles = build_profiles_from_repweeks(profiles, TS, CF_hourly_gross, eff_total_static_all, cellIdx, Rep, CFG)
% 用每月连续 168h 代表周直接切块，生成新的 g_pu_gross / g_pu_static_net

nS = numel(cellIdx);
nK = numel(CF_hourly_gross);
T = TS.T;
assert(T == 12*7*24, 'This helper assumes T = 12*7*24 = 2016.');

g_pu_gross = zeros(nS, nK, T, 'single');
g_pu_static_net = zeros(nS, nK, T, 'single');

for m = 1:12
    idxWeek = Rep.block_idx{m};
    assert(numel(idxWeek) == 168, 'Representative week must have 168 hours.');

    % 月 m 在 TS 中对应的 168 个 tid
    tidVec = zeros(168,1);
    pos = 0;
    for d = 1:7
        for h = 0:23
            pos = pos + 1;
            tidVec(pos) = TS.id3(m,d,h+1);
        end
    end

    for k = 1:nK
        CFk = double(CF_hourly_gross{k});             % [nCell x 8760]
        cfWeek = CFk(cellIdx, idxWeek);               % [nS x 168]

        g_pu_gross(:,k,tidVec) = single(cfWeek);
        g_pu_static_net(:,k,tidVec) = single(cfWeek .* eff_total_static_all(cellIdx,k));
    end
end

profiles.g_pu_gross = g_pu_gross;
profiles.g_pu = g_pu_static_net;                % 主模型继续用 static-net
profiles.g_pu_static_net = g_pu_static_net;
profiles.eff_total_static = eff_total_static_all(cellIdx,:);

profiles.repweek = struct();
profiles.repweek.method = string(CFG.REPWEEK.select_method);
profiles.repweek.start_idx = Rep.start_idx;
profiles.repweek.block_idx = Rep.block_idx;
profiles.repweek.anchor_signal_name = Rep.anchor_signal_name;
profiles.repweek.anchor_k = Rep.anchor_k;
profiles.repweek.weight_mode = Rep.weight_mode;
profiles.repweek.n_candidates = Rep.n_candidates;
end

function ramp_diag = compute_repweek_ramp_diag(profiles, TS)
% 对新构造的代表周曲线做块内 ramp 诊断

g = profiles.g_pu_gross;   % [nS x nK x 2016]
[nS, nK, ~] = size(g);

site_max_dg_pu = zeros(nS, nK, 'single');
site_p95_dg_pu = zeros(nS, nK, 'single');

for s = 1:nS
    for k = 1:nK
        dg_all = [];
        for m = 1:12
            tidVec = zeros(168,1);
            pos = 0;
            for d = 1:7
                for h = 0:23
                    pos = pos + 1;
                    tidVec(pos) = TS.id3(m,d,h+1);
                end
            end

            gm = double(reshape(g(s,k,tidVec), [], 1));
            dg = abs(diff(gm));
            dg_all = [dg_all; dg]; %#ok<AGROW>
        end

        if isempty(dg_all)
            site_max_dg_pu(s,k) = 0;
            site_p95_dg_pu(s,k) = 0;
        else
            site_max_dg_pu(s,k) = max(dg_all);
            site_p95_dg_pu(s,k) = prctile(dg_all, 95);
        end
    end
end

ramp_diag = struct();
ramp_diag.site_max_dg_pu = site_max_dg_pu;
ramp_diag.site_p95_dg_pu = site_p95_dg_pu;
ramp_diag.note = "Diagnostics computed from representative-week chronology, not month-dow-hour averages.";
end

function month_hours_y = compute_month_hours_from_w(TS, w_hours_y, years)
%COMPUTE_MONTH_HOURS_FROM_W
% 根据 2016 时间片权重 w_hours_y 汇总每个年份、每个月的小时数。
%
% 输入：
%   TS.month    [T×1]
%   w_hours_y   [nYear×T]
%   years       [nYear×1]
%
% 输出：
%   month_hours_y [nYear×12]

    years = double(years(:));
    nY = numel(years);

    assert(size(w_hours_y,1) == nY, ...
        'w_hours_y 行数与 CFG.YEARS 数量不一致。');

    assert(size(w_hours_y,2) == TS.T, ...
        'w_hours_y 列数与 TS.T 不一致。');

    month_hours_y = zeros(nY, 12);

    for iy = 1:nY
        for m = 1:12
            idx = (TS.month(:) == m);
            month_hours_y(iy,m) = sum(w_hours_y(iy,idx), 'omitnan');
        end
    end

    % QA：每月小时数应等于 eomday(year,m)*24
    for iy = 1:nY
        y = years(iy);
        for m = 1:12
            expected = eomday(y,m) * 24;
            got = month_hours_y(iy,m);

            assert(abs(got - expected) < 1e-9, ...
                ['month_hours_y 校验失败：year=%d, month=%d, ', ...
                 'got=%.6f, expected=%.6f。'], ...
                 y, m, got, expected);
        end
    end
end

function QA = qa_timeslice_month_mapping(TS, w_hours_y, month_hours_y, years)
%QA_TIMESLICE_MONTH_MAPPING
% 对 2016 时间片、年度小时权重、月度小时数做一致性检查。

    years = double(years(:));
    nY = numel(years);

    QA = struct();
    QA.note = "QA for 12×7×24 representative-week time slices.";
    QA.years = years;

    QA.T = TS.T;
    QA.M = TS.M;
    QA.D = TS.D;
    QA.H = TS.H;

    QA.year_hours = sum(w_hours_y, 2);
    QA.month_hours_y = month_hours_y;

    QA.expected_year_hours = zeros(nY, 1);
    QA.max_abs_month_hour_error = zeros(nY, 1);

    for iy = 1:nY
        y = years(iy);

        expected_month = zeros(1,12);
        for m = 1:12
            expected_month(m) = eomday(y,m) * 24;
        end

        QA.expected_year_hours(iy) = sum(expected_month);
        QA.max_abs_month_hour_error(iy) = max(abs(month_hours_y(iy,:) - expected_month));

        assert(abs(QA.year_hours(iy) - QA.expected_year_hours(iy)) < 1e-9, ...
            '年份 %d 的年度小时数不一致：got=%.6f, expected=%.6f。', ...
            y, QA.year_hours(iy), QA.expected_year_hours(iy));

        assert(QA.max_abs_month_hour_error(iy) < 1e-9, ...
            '年份 %d 的月度小时数存在误差，max error=%.6g。', ...
            y, QA.max_abs_month_hour_error(iy));
    end

    % 时间片结构检查
    QA.n_month_start = sum(TS.is_month_start);
    QA.n_month_end   = sum(TS.is_month_end);

    assert(QA.n_month_start == 12, ...
        'is_month_start 数量应为 12，但得到 %d。', QA.n_month_start);

    assert(QA.n_month_end == 12, ...
        'is_month_end 数量应为 12，但得到 %d。', QA.n_month_end);

    % 跨月边界应有 11 个断点：2月开始、3月开始、...、12月开始
    QA.n_cross_month_pairs = sum(~TS.same_month_pair(2:end));
    assert(QA.n_cross_month_pairs == 11, ...
        '跨月边界数量应为 11，但得到 %d。', QA.n_cross_month_pairs);
end

function [cost, QA] = normalize_storage_cost_block_local(cost)
%NORMALIZE_STORAGE_COST_BLOCK_LOCAL
% 统一三类储能技术 cost.storage 的字段口径，兼容新旧代码接口。
%
% 解决的问题：
% 1) 新参数使用 capex_2025_USD_per_MWh；
% 2) 旧主循环 / 学习函数可能仍读取 capex_2025_exo_USD_per_MWh；
% 3) BESS、VRB、H2 字段不完全一致，不能直接 cost.storage(s)=st；
% 4) 统一后再 validate，避免结构体字段不一致报错。

    assert(isstruct(cost), 'cost must be a struct.');
    assert(isfield(cost, 'storage') && ~isempty(cost.storage), ...
        'cost.storage is missing or empty.');
    assert(isstruct(cost.storage), 'cost.storage must be a struct array.');

    if ~isfield(cost, 'anchor_year') || isempty(cost.anchor_year)
        cost.anchor_year = 2025;
    end
    if ~isfield(cost, 'price_year') || isempty(cost.price_year)
        cost.price_year = cost.anchor_year;
    end
    if ~isfield(cost, 'currency') || isempty(cost.currency)
        cost.currency = "USD";
    end
    if ~isfield(cost, 'discount_rate') || isempty(cost.discount_rate)
        cost.discount_rate = 0.07;
    end

    nS = numel(cost.storage);
    stCell = cell(nS, 1);

    QA = struct();
    QA.n_storage = nS;
    QA.names = strings(nS, 1);
    QA.capex_2025_USD_per_MWh = nan(nS, 1);
    QA.has_old_alias = false(nS, 1);
    QA.note = "Storage cost block normalized before validation.";

    for s = 1:nS
        st = cost.storage(s);

        % ---------- name ----------
        if ~isfield(st, 'name') || isempty(st.name)
            st.name = sprintf("STO%d", s);
        end
        st.name = string(st.name);
        nm = st.name;

        % ---------- 元信息字段 ----------
        st = ensure_field_local(st, 'full_name', "");
        st = ensure_field_local(st, 'role', "");
        st = ensure_field_local(st, 'time_scale', "");
        st = ensure_field_local(st, 'annuity_mode', infer_annuity_mode_local(nm));

        % ---------- CAPEX 字段兼容 ----------
        % 新字段：capex_2025_USD_per_MWh
        % 旧字段：capex_2025_exo_USD_per_MWh
        % 主循环可能还读旧字段，所以两个都保留，数值必须一致。
        has_new = isfield(st, 'capex_2025_USD_per_MWh') && ~isempty(st.capex_2025_USD_per_MWh);
        has_old = isfield(st, 'capex_2025_exo_USD_per_MWh') && ~isempty(st.capex_2025_exo_USD_per_MWh);

        if has_new && ~has_old
            st.capex_2025_exo_USD_per_MWh = st.capex_2025_USD_per_MWh;
        elseif ~has_new && has_old
            st.capex_2025_USD_per_MWh = st.capex_2025_exo_USD_per_MWh;
        elseif has_new && has_old
            vNew = double(st.capex_2025_USD_per_MWh);
            vOld = double(st.capex_2025_exo_USD_per_MWh);
            if abs(vNew - vOld) > max(1e-6, 1e-6 * max(abs(vNew), abs(vOld)))
                warning(['[COST][%s] capex_2025_USD_per_MWh and ', ...
                         'capex_2025_exo_USD_per_MWh differ. ', ...
                         'Using capex_2025_USD_per_MWh and overwriting old alias.'], nm);
                st.capex_2025_exo_USD_per_MWh = st.capex_2025_USD_per_MWh;
            end
        else
            error(['cost.storage(%d:%s) must contain either ', ...
                   'capex_2025_USD_per_MWh or capex_2025_exo_USD_per_MWh.'], ...
                   s, nm);
        end

        % 为学习函数和无学习情景准备统一字段
        if ~isfield(st, 'capex0_USD_per_MWh') || isempty(st.capex0_USD_per_MWh)
            st.capex0_USD_per_MWh = st.capex_2025_USD_per_MWh;
        end
        if ~isfield(st, 'capex_y_USD_per_MWh') || isempty(st.capex_y_USD_per_MWh)
            st.capex_y_USD_per_MWh = st.capex_2025_USD_per_MWh;
        end

        % ---------- 运维与技术字段 ----------
        st = ensure_field_local(st, 'FOM_USD_per_MWyr', 0);
        st = ensure_field_local(st, 'VOM_USD_per_MWh', 0);
        st = ensure_field_local(st, 'RTE', nan);
        st = ensure_field_local(st, 'duration_h', nan);
        st = ensure_field_local(st, 'self_discharge_pct_per_day', 0);
        st = ensure_field_local(st, 'life_year', nan);

        % ---------- 可选功率侧字段 ----------
        % VRB 当前可只按能量容量学习；保留功率侧字段，防止主模型后续扩展时报缺字段。
        st = ensure_field_local(st, 'power_capex_2025_USD_per_MW', 0);

        % ---------- H2 可选字段 ----------
        % 如果 H2 没写 eta_el / eta_fc，则用 RTE 做保底拆分。
        if strcmpi(nm, "H2") || strcmpi(nm, "HYDROGEN")
            if ~isfield(st, 'eta_el') || isempty(st.eta_el)
                st.eta_el = sqrt(double(st.RTE));
            end
            if ~isfield(st, 'eta_fc') || isempty(st.eta_fc)
                st.eta_fc = sqrt(double(st.RTE));
            end
            st = ensure_field_local(st, 'electrolyzer_capex_2025_exo_USD_per_MW', 0);
            st = ensure_field_local(st, 'fuelcell_capex_2025_exo_USD_per_MW', 0);
        else
            st = ensure_field_local(st, 'eta_el', []);
            st = ensure_field_local(st, 'eta_fc', []);
            st = ensure_field_local(st, 'electrolyzer_capex_2025_exo_USD_per_MW', 0);
            st = ensure_field_local(st, 'fuelcell_capex_2025_exo_USD_per_MW', 0);
        end

        % ---------- learn 字段 ----------
        if ~isfield(st, 'learn') || isempty(st.learn)
            error('cost.storage(%d:%s) missing learn struct.', s, nm);
        end
        assert(isstruct(st.learn), 'cost.storage(%d:%s).learn must be a struct.', s, nm);

        st.learn = normalize_learn_block_local(st.learn, nm);

        % ---------- QA ----------
        QA.names(s) = nm;
        QA.capex_2025_USD_per_MWh(s) = double(st.capex_2025_USD_per_MWh);
        QA.has_old_alias(s) = isfield(st, 'capex_2025_exo_USD_per_MWh');

        stCell{s} = st;
    end

    % 关键：统一所有 storage 元素的字段集合，再一次性重建 struct array
    cost.storage = harmonize_storage_struct_array_local(stCell);
end


function validate_storage_cost_block_local(cost)
%VALIDATE_STORAGE_COST_BLOCK_LOCAL
% 严格校验三技术储能参数块。
% 注意：本函数应在 normalize_storage_cost_block_local 之后调用。

    assert(isstruct(cost), 'cost must be a struct.');
    assert(isfield(cost, 'storage') && ~isempty(cost.storage), ...
        'cost.storage is missing or empty.');
    assert(isstruct(cost.storage), 'cost.storage must be a struct array.');

    assert(isfield(cost, 'anchor_year') && cost.anchor_year == 2025, ...
        'cost.anchor_year must be 2025.');
    assert(isfield(cost, 'discount_rate') && isfinite(cost.discount_rate) && ...
        cost.discount_rate >= 0 && cost.discount_rate < 1, ...
        'cost.discount_rate must be in [0,1).');

    reqFields = { ...
        'name', ...
        'capex_2025_USD_per_MWh', ...
        'capex_2025_exo_USD_per_MWh', ...
        'capex0_USD_per_MWh', ...
        'capex_y_USD_per_MWh', ...
        'FOM_USD_per_MWyr', ...
        'VOM_USD_per_MWh', ...
        'RTE', ...
        'duration_h', ...
        'self_discharge_pct_per_day', ...
        'life_year', ...
        'learn'};

    nS = numel(cost.storage);
    names = strings(nS, 1);

    for s = 1:nS
        st = cost.storage(s);
        nm = string(st.name);
        names(s) = nm;

        for i = 1:numel(reqFields)
            f = reqFields{i};
            assert(isfield(st, f), ...
                'cost.storage(%d:%s) missing field %s.', s, nm, f);
        end

        assert_numeric_positive_scalar_local(st.capex_2025_USD_per_MWh, ...
            sprintf('cost.storage(%d:%s).capex_2025_USD_per_MWh', s, nm));
        assert_numeric_positive_scalar_local(st.capex_2025_exo_USD_per_MWh, ...
            sprintf('cost.storage(%d:%s).capex_2025_exo_USD_per_MWh', s, nm));
        assert_numeric_positive_scalar_local(st.capex0_USD_per_MWh, ...
            sprintf('cost.storage(%d:%s).capex0_USD_per_MWh', s, nm));
        assert_numeric_positive_scalar_local(st.capex_y_USD_per_MWh, ...
            sprintf('cost.storage(%d:%s).capex_y_USD_per_MWh', s, nm));

        assert_numeric_nonnegative_scalar_local(st.FOM_USD_per_MWyr, ...
            sprintf('cost.storage(%d:%s).FOM_USD_per_MWyr', s, nm));
        assert_numeric_nonnegative_scalar_local(st.VOM_USD_per_MWh, ...
            sprintf('cost.storage(%d:%s).VOM_USD_per_MWh', s, nm));

        assert(isnumeric(st.RTE) && isscalar(st.RTE) && isfinite(st.RTE) && ...
            st.RTE > 0 && st.RTE <= 1, ...
            'cost.storage(%d:%s).RTE must be within (0,1].', s, nm);

        assert_numeric_positive_scalar_local(st.duration_h, ...
            sprintf('cost.storage(%d:%s).duration_h', s, nm));
        assert_numeric_nonnegative_scalar_local(st.self_discharge_pct_per_day, ...
            sprintf('cost.storage(%d:%s).self_discharge_pct_per_day', s, nm));
        assert_numeric_positive_scalar_local(st.life_year, ...
            sprintf('cost.storage(%d:%s).life_year', s, nm));

        assert(isstruct(st.learn), 'cost.storage(%d:%s).learn must be struct.', s, nm);
        assert(isfield(st.learn, 'LR'), 'cost.storage(%d:%s).learn missing LR.', s, nm);
        assert(isfield(st.learn, 'Q0'), 'cost.storage(%d:%s).learn missing Q0.', s, nm);
        assert(isfield(st.learn, 'Qunit'), 'cost.storage(%d:%s).learn missing Qunit.', s, nm);

        assert(isnumeric(st.learn.LR) && isscalar(st.learn.LR) && ...
            isfinite(st.learn.LR) && st.learn.LR > 0 && st.learn.LR < 1, ...
            'cost.storage(%d:%s).learn.LR must be within (0,1).', s, nm);

        assert_numeric_positive_scalar_local(st.learn.Q0, ...
            sprintf('cost.storage(%d:%s).learn.Q0', s, nm));

        assert(strcmpi(string(st.learn.Qunit), "MWh"), ...
            'cost.storage(%d:%s).learn.Qunit must be MWh.', s, nm);

        % 新旧 CAPEX 别名必须一致，避免主循环读错字段
        dCap = abs(double(st.capex_2025_USD_per_MWh) - double(st.capex_2025_exo_USD_per_MWh));
        tol = max(1e-6, 1e-8 * abs(double(st.capex_2025_USD_per_MWh)));
        assert(dCap <= tol, ...
            ['cost.storage(%d:%s) has inconsistent capex_2025_USD_per_MWh ', ...
             'and capex_2025_exo_USD_per_MWh.'], s, nm);
    end

    assert(numel(unique(upper(names))) == nS, ...
        'cost.storage names must be unique.');

    fprintf('[QA][cost] storage block passed validation: %s\n', ...
        strjoin(cellstr(names(:).'), ', '));
end


function print_storage_cost_qa_local(cost)
    % print_storage_cost_qa_local
    % 打印三类储能技术参数表，方便人工核对。
    
    n = numel(cost.storage);
    
    Tech      = strings(n,1);
    Capex2025 = zeros(n,1);
    FOM       = zeros(n,1);
    VOM       = zeros(n,1);
    RTE       = zeros(n,1);
    Dur_h     = zeros(n,1);
    Life_yr   = zeros(n,1);
    LR        = zeros(n,1);
    Q0_GWh    = zeros(n,1);
    Part      = strings(n,1);
    
    for s = 1:n
        st = cost.storage(s);
    
        Tech(s)       = string(st.name);
        Capex2025(s)  = double(st.capex_2025_USD_per_MWh);
        FOM(s)        = double(st.FOM_USD_per_MWyr);
        VOM(s)        = double(st.VOM_USD_per_MWh);
        RTE(s)        = double(st.RTE);
        Dur_h(s)      = double(st.duration_h);
        Life_yr(s)    = double(st.life_year);
        LR(s)         = double(st.learn.LR);
        Q0_GWh(s)     = double(st.learn.Q0) / 1e3;
        Part(s)       = string(st.learn.part);
    end
    
    Tcost = table(Tech, Capex2025, FOM, VOM, RTE, Dur_h, Life_yr, LR, Q0_GWh, Part);
    
    fprintf('\n[COST][QA] Storage technologies calibrated at %d cost level.\n', cost.anchor_year);
    fprintf('[COST][QA] Official CAPEX field: capex_2025_USD_per_MWh.\n');
    fprintf('[COST][QA] capex0_USD_per_MWh and capex_2025_exo_USD_per_MWh are compatibility aliases only.\n');
    disp(Tcost);

end


function validate_absorb_window_local(absorb_window, demand, policy, CFG)
%VALIDATE_ABSORB_WINDOW_LOCAL
% 检查省级海风消纳窗口参数。
%
% 支持两种模式：
% 1) 静态 alpha_default / alpha_by_prov；
% 2) 动态 alpha_by_prov_year.low/mid/high。
%
% 推荐使用动态模式：
%   alpha(p,y,scenario) = clip(rho(p,y,scenario) + margin, alpha_min, alpha_max)

    if nargin < 2, demand = struct(); end
    if nargin < 3, policy = struct(); end
    if nargin < 4, CFG = struct(); end

    assert(isstruct(absorb_window), 'absorb_window must be a struct.');
    assert(isfield(absorb_window,'enabled'), 'absorb_window.enabled missing.');
    assert(isfield(absorb_window,'alpha_default'), 'absorb_window.alpha_default missing.');
    assert(isfield(absorb_window,'prov_names'), 'absorb_window.prov_names missing.');

    alpha0 = double(absorb_window.alpha_default);
    assert(isfinite(alpha0) && alpha0 > 0 && alpha0 < 1, ...
        'absorb_window.alpha_default must be in (0,1).');

    prov_names = string(absorb_window.prov_names(:));
    nProv = numel(prov_names);
    assert(nProv > 0, 'absorb_window.prov_names is empty.');

    if isfield(demand, 'prov_names')
        dn = string(demand.prov_names(:));
        assert(numel(dn) == nProv, ...
            'absorb_window.prov_names and demand.prov_names length mismatch.');
        assert(all(dn == prov_names), ...
            'absorb_window.prov_names must follow demand.prov_names order.');
    end

    if isfield(CFG, 'YEARS')
        nYear = numel(CFG.YEARS);
    elseif isfield(policy, 'rho_mid')
        nYear = size(policy.rho_mid, 2);
    else
        nYear = [];
    end

    % ---------- alpha_min / alpha_max / margin ----------
    if isfield(absorb_window, 'alpha_min')
        assert(isnumeric(absorb_window.alpha_min) && isscalar(absorb_window.alpha_min) && ...
            isfinite(absorb_window.alpha_min), 'absorb_window.alpha_min must be finite scalar.');
    end

    if isfield(absorb_window, 'alpha_max')
        assert(isnumeric(absorb_window.alpha_max) && isscalar(absorb_window.alpha_max) && ...
            isfinite(absorb_window.alpha_max), 'absorb_window.alpha_max must be finite scalar.');
    end

    if isfield(absorb_window, 'alpha_min') && isfield(absorb_window, 'alpha_max')
        assert(absorb_window.alpha_min > 0 && absorb_window.alpha_min < absorb_window.alpha_max, ...
            'Require 0 < alpha_min < alpha_max.');
        assert(absorb_window.alpha_max < 1, ...
            'absorb_window.alpha_max must be < 1.');
    end

    if isfield(absorb_window, 'alpha_margin')
        assert(isnumeric(absorb_window.alpha_margin) && isscalar(absorb_window.alpha_margin) && ...
            isfinite(absorb_window.alpha_margin) && absorb_window.alpha_margin >= 0, ...
            'absorb_window.alpha_margin must be finite nonnegative scalar.');
    end

    % ---------- old compatibility alpha_by_prov ----------
    if isfield(absorb_window, 'alpha_by_prov')
        alpha_p = double(absorb_window.alpha_by_prov(:));
        assert(numel(alpha_p) == nProv, ...
            'absorb_window.alpha_by_prov length mismatch with prov_names.');
        assert(all(isfinite(alpha_p)) && all(alpha_p > 0 & alpha_p < 1), ...
            'absorb_window.alpha_by_prov must be within (0,1).');
    end

    % ---------- dynamic alpha_by_prov_year ----------
    if isfield(absorb_window, 'alpha_by_prov_year')
        Astruct = absorb_window.alpha_by_prov_year;
        assert(isstruct(Astruct), 'absorb_window.alpha_by_prov_year must be a struct.');

        scen_list = ["low", "mid", "high"];

        for is = 1:numel(scen_list)
            scen = scen_list(is);

            assert(isfield(Astruct, scen), ...
                'absorb_window.alpha_by_prov_year missing scenario: %s', scen);

            A = double(Astruct.(scen));

            assert(isnumeric(A) && ismatrix(A) && ~isempty(A), ...
                'alpha_by_prov_year.%s must be a non-empty numeric matrix.', scen);

            assert(size(A,1) == nProv, ...
                'alpha_by_prov_year.%s row size must equal nProv=%d.', scen, nProv);

            if ~isempty(nYear)
                assert(size(A,2) == nYear, ...
                    'alpha_by_prov_year.%s column size must equal nYear=%d.', scen, nYear);
            end

            assert(all(isfinite(A(:))), ...
                'alpha_by_prov_year.%s contains NaN/Inf.', scen);

            assert(all(A(:) > 0 & A(:) < 1), ...
                'alpha_by_prov_year.%s must be within (0,1).', scen);
        end
    end

    % ---------- rho_by_prov_year ----------
    if isfield(absorb_window, 'rho_by_prov_year')
        Rstruct = absorb_window.rho_by_prov_year;
        assert(isstruct(Rstruct), 'absorb_window.rho_by_prov_year must be a struct.');

        scen_list = ["low", "mid", "high"];

        for is = 1:numel(scen_list)
            scen = scen_list(is);

            if isfield(Rstruct, scen)
                R = double(Rstruct.(scen));
                assert(size(R,1) == nProv, ...
                    'rho_by_prov_year.%s row size must equal nProv=%d.', scen, nProv);
                if ~isempty(nYear)
                    assert(size(R,2) == nYear, ...
                        'rho_by_prov_year.%s column size must equal nYear=%d.', scen, nYear);
                end
                assert(all(isfinite(R(:))) && all(R(:) >= 0), ...
                    'rho_by_prov_year.%s must be finite and nonnegative.', scen);
            end
        end
    end

    % ---------- H / monthly curt ----------
    assert(isfield(absorb_window,'H_main_hours') && ...
        isnumeric(absorb_window.H_main_hours) && isscalar(absorb_window.H_main_hours) && ...
        absorb_window.H_main_hours > 0, ...
        'absorb_window.H_main_hours invalid.');

    assert(isfield(absorb_window,'lambda_absorb_curt_USD_per_MWh') && ...
        absorb_window.lambda_absorb_curt_USD_per_MWh >= 0, ...
        'absorb_window.lambda_absorb_curt_USD_per_MWh invalid.');

    assert(isfield(absorb_window,'monthly_curt_rate_max') && ...
        absorb_window.monthly_curt_rate_max >= 0 && absorb_window.monthly_curt_rate_max <= 1, ...
        'absorb_window.monthly_curt_rate_max must be in [0,1].');

    fprintf('\n[QA][absorb_window] mode=%s, alpha_default=%.3f, H_main=%d h, monthly_curt_max=%.2f%%\n', ...
        string(getfield_with_default_local(absorb_window, 'alpha_mode', "static")), ...
        alpha0, absorb_window.H_main_hours, 100*absorb_window.monthly_curt_rate_max);

    if isfield(absorb_window,'alpha_by_prov_year')
        A = absorb_window.alpha_by_prov_year.mid;
        fprintf('[QA][absorb_window] dynamic alpha(mid): range=[%.3f, %.3f], 2025 median=%.3f, final-year median=%.3f\n', ...
            min(A(:)), max(A(:)), median(A(:,1),'omitnan'), median(A(:,end),'omitnan'));
    elseif isfield(absorb_window,'alpha_by_prov')
        alpha_p = absorb_window.alpha_by_prov(:);
        fprintf('[QA][absorb_window] static alpha_by_prov range=[%.3f, %.3f]\n', ...
            min(alpha_p), max(alpha_p));
    end
end


function print_absorb_window_alpha_qa_local(absorb_window, CFG)
%PRINT_ABSORB_WINDOW_ALPHA_QA_LOCAL
% 打印动态 alpha 的人工核对表，重点看 mid 情景下 2025 / 2030 / 2040 / 2050。

    if ~isfield(absorb_window, 'alpha_by_prov_year')
        return;
    end

    years = double(CFG.YEARS(:).');
    prov_names = string(absorb_window.prov_names(:));

    A = double(absorb_window.alpha_by_prov_year.mid);
    R = double(absorb_window.rho_by_prov_year.mid);

    target_years = [2025, 2030, 2040, 2050];
    keep = ismember(years, target_years);

    if ~any(keep)
        keep = true(size(years));
    end

    fprintf('\n[QA][absorb_window] mid-scenario dynamic alpha by province-year:\n');

    Tout = table();
    Tout.Province = prov_names;

    yy = years(keep);
    for j = 1:numel(yy)
        iy = find(years == yy(j), 1, 'first');
        Tout.("rho_" + string(yy(j)))   = R(:,iy);
        Tout.("alpha_" + string(yy(j))) = A(:,iy);
    end

    disp(Tout);
end


function v = getfield_with_default_local(s, f, default_value)
%GETFIELD_WITH_DEFAULT_LOCAL
% 小工具：避免为了打印 QA 单独写很多 isfield。

    if isstruct(s) && isfield(s, f)
        v = s.(f);
    else
        v = default_value;
    end
end

function st = ensure_field_local(st, fieldName, defaultVal)
% 若字段不存在或为空，则补默认值。
    if ~isfield(st, fieldName) || isempty(st.(fieldName))
        st.(fieldName) = defaultVal;
    end
end

function mode = infer_annuity_mode_local(name)
% 根据技术名称给出默认年化模式。只是元数据，不直接决定优化。
    name = upper(string(name));
    if name == "BESS"
        mode = "fixed_duration";
    elseif name == "VRB"
        mode = "energy_learning";
    elseif name == "H2" || name == "HYDROGEN"
        mode = "h2_energy_learning";
    else
        mode = "generic_energy_learning";
    end
end

function learn = normalize_learn_block_local(learn, storageName)
% 统一 learn 子结构字段。
    if ~isfield(learn, 'enabled') || isempty(learn.enabled)
        learn.enabled = true;
    end
    if ~isfield(learn, 'LR') || isempty(learn.LR)
        error('%s learn.LR is missing.', storageName);
    end
    if ~isfield(learn, 'Q0') || isempty(learn.Q0)
        error('%s learn.Q0 is missing.', storageName);
    end
    if ~isfield(learn, 'Qunit') || isempty(learn.Qunit)
        learn.Qunit = "MWh";
    end
    if ~isfield(learn, 'part') || isempty(learn.part)
        learn.part = infer_learn_part_local(storageName);
    end
    if ~isfield(learn, 'boundary') || isempty(learn.boundary)
        learn.boundary = "";
    end
    if ~isfield(learn, 'source_note') || isempty(learn.source_note)
        learn.source_note = "";
    end

    learn.Qunit = string(learn.Qunit);
    learn.part = string(learn.part);
    learn.boundary = string(learn.boundary);
    learn.source_note = string(learn.source_note);

    % Wright learning exponent: cost = cost0 * (Q/Q0)^(-b)
    learn.b = -log2(1 - double(learn.LR));
end

function part = infer_learn_part_local(storageName)
    nm = upper(string(storageName));
    if nm == "BESS"
        part = "battery_energy";
    elseif nm == "VRB"
        part = "flow_battery_energy";
    elseif nm == "H2" || nm == "HYDROGEN"
        part = "h2_storage_energy";
    else
        part = "storage_energy";
    end
end

function storage = harmonize_storage_struct_array_local(stCell)
% 将 cell 中字段不一致的 struct 统一成同字段 struct array。
% 这是修复"在不同结构体之间进行下标赋值"的关键函数。

    nS = numel(stCell);
    assert(nS >= 1, 'stCell must be non-empty.');

    canonical = { ...
        'name', ...
        'full_name', ...
        'role', ...
        'time_scale', ...
        'annuity_mode', ...
        'capex_2025_USD_per_MWh', ...
        'capex_2025_exo_USD_per_MWh', ...
        'capex0_USD_per_MWh', ...
        'capex_y_USD_per_MWh', ...
        'power_capex_2025_USD_per_MW', ...
        'electrolyzer_capex_2025_exo_USD_per_MW', ...
        'fuelcell_capex_2025_exo_USD_per_MW', ...
        'FOM_USD_per_MWyr', ...
        'VOM_USD_per_MWh', ...
        'RTE', ...
        'eta_el', ...
        'eta_fc', ...
        'duration_h', ...
        'self_discharge_pct_per_day', ...
        'life_year', ...
        'learn'};

    allFields = canonical(:).';

    % 收集额外字段，防止你在 cost.storage 里加了 source_note 等信息后丢失
    for s = 1:nS
        fns = fieldnames(stCell{s});
        for i = 1:numel(fns)
            if ~any(strcmp(allFields, fns{i}))
                allFields{end+1} = fns{i}; %#ok<AGROW>
            end
        end
    end

    % 给每个技术补齐字段
    for s = 1:nS
        st = stCell{s};
        for i = 1:numel(allFields)
            f = allFields{i};
            if ~isfield(st, f)
                st.(f) = default_value_for_storage_field_local(f);
            end
        end
        st = orderfields(st, allFields);
        stCell{s} = st;
    end

    storage = [stCell{:}];
end

function v = default_value_for_storage_field_local(f)
% 只用于补齐非核心字段；核心字段会在 validate 中严格检查。
    switch f
        case {'name','full_name','role','time_scale','annuity_mode'}
            v = "";
        case 'learn'
            v = struct();
        otherwise
            v = [];
    end
end

function assert_numeric_positive_scalar_local(x, varName)
    assert(isnumeric(x) && isscalar(x) && isfinite(x) && x > 0, ...
        '%s must be a positive finite numeric scalar.', varName);
end

function assert_numeric_nonnegative_scalar_local(x, varName)
    assert(isnumeric(x) && isscalar(x) && isfinite(x) && x >= 0, ...
        '%s must be a non-negative finite numeric scalar.', varName);
end

function [factor_by_year, profile_used] = make_wind_exog_cost_factor_local(years_model, cfgW)
% make_wind_exog_cost_factor_local
% -------------------------------------------------------------------------
% 根据 CFG.WIND_EXOG_COST 生成模型年份对应的海上风电外生成本系数。
%
% 输出：
%   factor_by_year : [nY x 1] double
%   profile_used   : string
% -------------------------------------------------------------------------

years_model = double(years_model(:));
nY = numel(years_model);

if nargin < 2 || isempty(cfgW) || ~isstruct(cfgW)
    cfgW = struct();
end

if ~isfield(cfgW,'enable') || isempty(cfgW.enable)
    cfgW.enable = true;
end

if ~logical(cfgW.enable)
    factor_by_year = ones(nY,1);
    profile_used = "disabled";
    return;
end

if ~isfield(cfgW,'profile') || isempty(cfgW.profile)
    cfgW.profile = "medium";
end

profile = lower(string(cfgW.profile));

switch profile
    case "none"
        anchor_years = [min(years_model); max(years_model)];
        anchor_vals  = [1; 1];
        profile_used = "none";

    case "medium"
        assert(isfield(cfgW,'medium_years') && isfield(cfgW,'medium_factors'), ...
            'CFG.WIND_EXOG_COST medium_years/medium_factors missing.');
        anchor_years = double(cfgW.medium_years(:));
        anchor_vals  = double(cfgW.medium_factors(:));
        profile_used = "medium";

    case "conservative"
        assert(isfield(cfgW,'conservative_years') && isfield(cfgW,'conservative_factors'), ...
            'CFG.WIND_EXOG_COST conservative_years/conservative_factors missing.');
        anchor_years = double(cfgW.conservative_years(:));
        anchor_vals  = double(cfgW.conservative_factors(:));
        profile_used = "conservative";

    case "custom"
        assert(isfield(cfgW,'custom_years') && isfield(cfgW,'custom_factors'), ...
            'CFG.WIND_EXOG_COST custom_years/custom_factors missing.');
        anchor_years = double(cfgW.custom_years(:));
        anchor_vals  = double(cfgW.custom_factors(:));
        profile_used = "custom";

    otherwise
        error('Unknown CFG.WIND_EXOG_COST.profile: %s', string(cfgW.profile));
end

assert(numel(anchor_years) == numel(anchor_vals), ...
    'Wind exogenous cost anchor years and factors must have same length.');
assert(numel(anchor_years) >= 2, ...
    'At least two wind exogenous cost anchor points are required.');
assert(all(isfinite(anchor_years)) && all(isfinite(anchor_vals)), ...
    'Wind exogenous cost anchor years/factors must be finite.');
assert(all(anchor_vals > 0), ...
    'Wind exogenous cost factors must be positive.');

% 排序，防止用户输入年份乱序
[anchor_years, ord] = sort(anchor_years);
anchor_vals = anchor_vals(ord);

% 同一年不能重复给两个值
assert(numel(unique(anchor_years)) == numel(anchor_years), ...
    'Wind exogenous cost anchor years contain duplicates.');

factor_by_year = interp1(anchor_years, anchor_vals, years_model, 'linear', 'extrap');

if isfield(cfgW,'factor_floor') && ~isempty(cfgW.factor_floor)
    factor_floor = double(cfgW.factor_floor);
else
    factor_floor = 0.30;
end

if isfield(cfgW,'factor_cap') && ~isempty(cfgW.factor_cap)
    factor_cap = double(cfgW.factor_cap);
else
    factor_cap = 1.20;
end

assert(isfinite(factor_floor) && isfinite(factor_cap) && factor_floor > 0 && factor_cap >= factor_floor, ...
    'Invalid wind exogenous cost factor floor/cap.');

factor_by_year = min(max(factor_by_year, factor_floor), factor_cap);

% 对当前 2025—2050 研究期，通常应是非上升路径。这里只警告，不强行报错，
% 方便以后做反事实情景。
if any(diff(factor_by_year) > 1e-8)
    warning('[WIND_EXOG_COST] factor_by_year is increasing in some years. Please check the scenario setting.');
end

end
