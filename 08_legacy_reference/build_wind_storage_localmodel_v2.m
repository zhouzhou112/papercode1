%% build_wind_storage_localmodel.m
% Level-0 静态资源与成本底座生成器
%
% 作用：
% 1) 从 geoCSV + CF netCDF 生成风电 gross CF / static-net CF / 厂址可建装机；
% 2) 生成风电本体静态成本底座（2025 USD）；
% 3) 保存地理字段、布局字段、成本分解字段，供后续 prep / 主循环使用。
%
% 注意：
% - 本脚本不包含任何动态平滑约束；
% - 不包含项目侧出口海缆容量约束；
% - 不包含系统侧吸纳边界；
% - 输出的静态净出力口径采用 gross × eff_total_static。
%
% 统一单位：
% - 功率：MW
% - 电量：MWh
% - 成本：2025 USD / 2025 USD/yr / 2025 USD/MWh

clear; clc;

%% ===== 0.1 用户路径与文件名 =====
% Running a script section from the MATLAB Editor may execute an Editor_*
% temporary copy under AppData. Resolve the real project directory by
% checking the required project inputs instead of trusting mfilename alone.
EXPECTED_SCRIPT_DIR = 'D:\CodexWork\ThesisCode_Review\src_rev03_realyear_cf_025deg_20260610';
scriptOnPath = which('build_wind_storage_localmodel_v2');
candidateDirs = {fileparts(mfilename('fullpath')), fileparts(scriptOnPath), pwd, EXPECTED_SCRIPT_DIR};
SCRIPT_DIR = '';
for iPath = 1:numel(candidateDirs)
    candidateDir = candidateDirs{iPath};
    if isempty(candidateDir)
        continue;
    end
    candidateRoot = fileparts(fileparts(candidateDir));
    candidateGeoCSV = fullfile(candidateRoot, 'arcgis-Project1210v7_025deg', ...
        'derived', 'offshore_wind_sites_025deg_masked.csv');
    candidateCF = fullfile(candidateRoot, 'arcgis-Project1210v7_025deg', ...
        'derived', 'offshore_wind_realyear_BJT_2025.nc');
    if isfile(candidateGeoCSV) && isfile(candidateCF)
        SCRIPT_DIR = candidateDir;
        break;
    end
end
assert(~isempty(SCRIPT_DIR), ['Cannot locate the real project directory. ' ...
    'Expected it under D:\CodexWork or on the MATLAB path.']);

PROJECT_ROOT = fileparts(fileparts(SCRIPT_DIR));
fprintf('[PATH] SCRIPT_DIR  = %s\n', SCRIPT_DIR);
fprintf('[PATH] PROJECT_ROOT = %s\n', PROJECT_ROOT);
geoCSV = fullfile(PROJECT_ROOT, 'arcgis-Project1210v7_025deg', 'derived', ...
    'offshore_wind_sites_025deg_masked.csv');

cfFiles = {
    fullfile(PROJECT_ROOT, 'arcgis-Project1210v7_025deg', 'derived', 'offshore_wind_realyear_BJT_2025.nc'), ...
    fullfile(PROJECT_ROOT, 'arcgis-Project1210v7_025deg', 'derived', 'offshore_wind_realyear_BJT_2025.nc'), ...
    fullfile(PROJECT_ROOT, 'arcgis-Project1210v7_025deg', 'derived', 'offshore_wind_realyear_BJT_2025.nc') ...
    };

genName = {'8MW','15MW','25MW'};
Prated_MW = [8, 15, 25];
D_rotor_m = [175, 236, 305];

outMAT = fullfile(SCRIPT_DIR, 'wind_CF_storage_base_v2.mat');
legacyBaseMAT = fullfile(PROJECT_ROOT, 'ThesisCode_Review', ...
    'src_rev02_shaped_delivery_competition_20260604', 'wind_CF_storage_base_v2.mat');

%% ===== 0.2 成本基年、单位与常数 =====
COST_BASE_YEAR = 2025;
CURRENCY = 'USD';

% 场站布局：7D × 7D
spacingD = 7;
nGen = numel(Prated_MW);
rho_Wm2 = zeros(1,nGen);

for j = 1:nGen
    A_turb = (spacingD * D_rotor_m(j))^2; % 每台机组占地面积 (m2)
    rho_Wm2(j) = Prated_MW(j)*1e6 / A_turb; % W/m2
end
rho_MWkm2 = rho_Wm2; % 数值上等同，语义上理解为 MW/km2

% 运行参数
UTI = 0.95;
ARR = 0.90;
FEN = 0.02;

% 静态损耗多项式参数
polyLoss.d0 = 0.0207;
polyLoss.d1 = 7.3e-4;
polyLoss.d2 = -1.6e-5;
polyLoss.d3 = 1.7e-7;
polyLoss.d4 = -8.6e-10;
polyLoss.d5 = -1.57e-12;
polyLoss.e1 = 1.5e-5;
polyLoss.e2 = -4.7e-8;
polyLoss.e3 = 8.2e-11;
polyLoss.e4 = -4.1e-14;

% 成本参数（统一解释为 2025 USD）
mu_baseline_USD_per_kW = 1500;   % 基准 CAPEX
Ry = 0.03;                       % 年固定运维比例
r = 0.05;                        % 折现率
T_life = 25;                     % 寿命
CRF = r * (1+r)^T_life / ((1+r)^T_life - 1);

% 距离/水深静态站址附加成本系数
z0 = 0.7714;
z1 = 5.7e-6;
z2 = 0.8368;
z3 = 8.4e-3;

NH = 8760;

fprintf('功率密度 (MW/km2): 8/15/25MW = %.2f / %.2f / %.2f\n', rho_MWkm2);

%% ===== 0.3 读取并校验 geoCSV =====
fprintf('读取地理约束表：%s\n', geoCSV);
G = readtable(geoCSV);

requiredVars = {'grid_id','POINT_X','POINT_Y','DL_km_mean','DP_m_mean', ...
    'buildable_share','area_km2','prov_name','prov_id'};
for ii = 1:numel(requiredVars)
    assert(ismember(requiredVars{ii}, G.Properties.VariableNames), ...
        'geoCSV 缺少字段: %s', requiredVars{ii});
end

lon = double(G.POINT_X(:));
lat = double(G.POINT_Y(:));
grid_id = double(G.grid_id(:));
DL_km = double(G.DL_km_mean(:));
DP_m = double(G.DP_m_mean(:));
bm = double(G.buildable_share(:));
A_km2 = double(G.area_km2(:));

nCell = height(G);

% ---------- 基本校验 ----------
assert(all(isfinite(lon)) && all(isfinite(lat)), '经纬度存在 NaN/Inf。');
assert(all(isfinite(DL_km)) && all(DL_km >= 0), 'DL_km_mean 必须为非负有限值。');
assert(all(isfinite(DP_m)) && all(DP_m >= 0), 'DP_m_mean 必须为非负有限值。');
assert(all(isfinite(A_km2)) && all(A_km2 >= 0), 'area_km2 必须为非负有限值。');
assert(all(isfinite(bm)) && all(bm >= 0), 'buildable_share 必须为非负有限值。');

% 若 buildable_share 是 0-100，则自动换算到 0-1
if max(bm,[],'omitnan') > 1.5 && max(bm,[],'omitnan') <= 100.5
    fprintf('[INFO] 检测到 buildable_share 似乎为百分数，自动除以 100。\n');
    bm = bm / 100;
end
bm = min(max(bm,0),1);

% 重复点检查
XY = [lon lat];
[~, ia] = unique(XY, 'rows', 'stable');
if numel(ia) < nCell
    warning('geoCSV 中存在重复经纬度点：%d 个重复。', nCell - numel(ia));
end

% 可建设面积 (m2)
S_m2 = A_km2 .* bm * 1e6;

% ---------- 静态总损耗 FLS ----------
DL = DL_km;
DP = DP_m;

FLS = polyLoss.d0 ...
    + polyLoss.d1.*DL + polyLoss.d2.*DL.^2 + polyLoss.d3.*DL.^3 + polyLoss.d4.*DL.^4 + polyLoss.d5.*DL.^5 ...
    + polyLoss.e1.*DP + polyLoss.e2.*DP.^2 + polyLoss.e3.*DP.^3 + polyLoss.e4.*DP.^4;

FLS = max(0, min(0.3, FLS));

% ---------- 地理 / 布局结构 ----------
geo = struct();
geo.lon = lon;
geo.lat = lat;
geo.DL_km = DL_km;
geo.DP_m = DP_m;
geo.bm = bm;
geo.A_km2 = A_km2;
geo.S_m2 = S_m2;
geo.FLS_static = FLS;
geo.EFF_total_static_base = UTI .* ARR .* (1 - FEN) .* (1 - FLS);

layout = struct();
layout.spacingD = spacingD;
layout.Prated_MW = Prated_MW(:);
layout.D_rotor_m = D_rotor_m(:);
layout.rho_Wm2 = rho_Wm2(:);
layout.rho_MWkm2 = rho_MWkm2(:);
layout.genName = string(genName(:));

meta = struct();
meta.script = mfilename;
meta.created_on = string(datetime('now'));
meta.cost_base_year = COST_BASE_YEAR;
meta.currency = CURRENCY;
meta.units = struct( ...
    'power', 'MW', ...
    'energy', 'MWh', ...
    'cost_total', '2025 USD', ...
    'cost_annual', '2025 USD/yr', ...
    'cost_energy', '2025 USD/MWh', ...
    'distance', 'km', ...
    'depth', 'm', ...
    'area', 'km2');
meta.notes = [
    "Level-0 只生成静态资源与成本底座，不包含动态平滑或系统约束。"
    "主模型静态净出力口径 = gross CF × eff_total_static。"
    "距离/水深项统一解释为静态站址附加成本（site-specific adder）。"
    "每个 0.25° 格点按完整矩形小型风电场建模；area_km2 为完整矩形面积。"
    "掩膜仅通过 buildable_share 缩放可建面积和装机上限，不修改格点 CF。"
    ];
meta.cf_source = cfFiles{1};
meta.cf_time_basis = "Beijing natural year";
meta.cf_shared_across_turbines = false;
meta.cf_turbine_mapping_method = ...
    "Zarr is 15MW CF; 8MW/25MW use signed conditional median gains relative to legacy 15MW CF.";
meta.cf_turbine_mapping_note = ...
    "Statistical transition method; preserves real-year weather chronology but is not a wind-speed physical recalculation.";

%% ===== 0.3.1 Learn conditional turbine-CF gains from the legacy base =====
assert(isfile(legacyBaseMAT), 'Missing legacy three-turbine CF base: %s', legacyBaseMAT);
fprintf('[CF-MAP] Learning conditional turbine gains from: %s\n', legacyBaseMAT);
legacyInfo = whos('-file', legacyBaseMAT);
legacyNames = string({legacyInfo.name});
if any(legacyNames == "CF_hourly_gross")
    legacy = load(legacyBaseMAT, 'CF_hourly_gross');
    legacyCF = legacy.CF_hourly_gross;
elseif any(legacyNames == "CF_hourly")
    legacy = load(legacyBaseMAT, 'CF_hourly');
    legacyCF = legacy.CF_hourly;
else
    error('Legacy base contains neither CF_hourly_gross nor CF_hourly.');
end
assert(iscell(legacyCF) && numel(legacyCF) >= nGen, ...
    'Legacy CF base must contain at least %d turbine CF matrices.', nGen);

cfMap = buildConditionalGainMap(legacyCF(1:nGen), genName);
meta.cf_turbine_mapping = cfMap.meta;
clear legacy legacyCF legacyInfo legacyNames;

%% ===== 0.4 对各机型逐一生成 gross/static-net CF、装机与成本底座 =====
CF_hourly_gross = cell(nGen,1);        % {j}: [nCell × 8760]
CF_hourly_net_static = cell(nGen,1);   % {j}: [nCell × 8760]

CF_mean_gross = nan(nCell, nGen);
CF_mean_net_static = nan(nCell, nGen);

P_off_MW = nan(nCell, nGen);                % 可建装机
E_year_MWh = nan(nCell, nGen);              % 静态净口径年发电量
eff_total_static_all = nan(nCell, nGen);    % 静态净化因子

capex_base_USD = nan(nCell, nGen);          % 基准 CAPEX（不含站址附加）
capex_site_multiplier = nan(nCell, nGen);   % 站址乘子
capex_site_adder_USD = nan(nCell, nGen);    % 站址附加部分
capex_total_USD = nan(nCell, nGen);         % 总 CAPEX
opex_annual_USDyr = nan(nCell, nGen);       % 年固定运维
fixed_annual_cost_USDyr = nan(nCell, nGen); % 年化总固定成本
capex_total_USD_per_MW = nan(nCell, nGen);  % 单位功率 CAPEX
LCOE0_USD_per_MWh = nan(nCell, nGen);       % 静态底座 LCOE

for j = 1:nGen
    fprintf('\n[GEN] %s: 读取 CF 并生成底座字段...\n', genName{j});

    cf_nc = cfFiles{j};
    grid_id_cf = double(ncread(cf_nc, 'grid_id'));
    CF = double(ncread(cf_nc, 'CF')); % [grid_id × time], each row is one rectangular wind farm
    if size(CF,1) ~= numel(grid_id_cf) && size(CF,2) == numel(grid_id_cf)
        CF = CF.';
    end
    assert(size(CF,1) == numel(grid_id_cf), ...
        'CF 第一维必须与 grid_id 对齐：size=%s, nGrid=%d', mat2str(size(CF)), numel(grid_id_cf));
    if size(CF,2) ~= NH
        error('CF 文件 %s 的时间维度不是 %d 小时。', cf_nc, NH);
    end

    % ---------- 按 grid_id 精确匹配完整矩形场址 CF 到 geoCSV ----------
    [tf_grid, idx_grid] = ismember(grid_id, grid_id_cf);
    assert(all(tf_grid), '[%s] geoCSV 中有 %d 个 grid_id 不存在于 CF 文件。', ...
        genName{j}, sum(~tf_grid));
    assert(numel(unique(grid_id)) == nCell, 'geoCSV 中 grid_id 必须唯一。');
    CF_sel = CF(idx_grid, :);                 % [nCell × 8760]
    CF_sel = max(0, min(1, CF_sel));          % 保底夹在 [0,1]
    if j ~= cfMap.referenceIndex
        CF_sel = applyConditionalGainMap(CF_sel, cfMap, j);
    end
    CF_hourly_gross{j} = CF_sel;

    cfmean_gross = mean(CF_sel, 2, 'omitnan');
    CF_mean_gross(:,j) = cfmean_gross;

    % ---------- 可建装机 ----------
    P_off_W = rho_Wm2(j) .* S_m2;
    P_off = P_off_W / 1e6;   % MW
    P_off(bm <= 0) = 0;
    P_off_MW(:,j) = P_off;

    % ---------- 静态净化因子 ----------
    eff_total = UTI .* ARR .* (1 - FEN) .* (1 - FLS);
    eff_total_static_all(:,j) = eff_total;

    CF_net_static = CF_sel .* eff_total;
    CF_hourly_net_static{j} = CF_net_static;
    CF_mean_net_static(:,j) = mean(CF_net_static, 2, 'omitnan');

    % ---------- 静态净口径年发电量 ----------
    E_year = P_off .* cfmean_gross * NH .* eff_total; % MWh
    E_year(bm <= 0 | cfmean_gross <= 0 | P_off <= 0) = NaN;
    E_year_MWh(:,j) = E_year;

    % ---------- 成本分解 ----------
    site_multiplier = (z0 + z1.*DL_km) .* (z2 + z3.*DP_m);
    site_multiplier(~isfinite(site_multiplier) | site_multiplier <= 0) = NaN;
    capex_site_multiplier(:,j) = site_multiplier;

    capex_base = mu_baseline_USD_per_kW * 1000 .* P_off;      % USD
    capex_total = capex_base .* site_multiplier;              % USD
    capex_adder = capex_total - capex_base;                   % USD

    opex_annual = Ry .* capex_total;
    fixed_annual = capex_total .* CRF + opex_annual;

    lcoe0 = fixed_annual ./ E_year;                           % USD/MWh
    lcoe0(E_year <= 0 | isnan(E_year) | ~isfinite(lcoe0)) = NaN;

    capex_base_USD(:,j) = capex_base;
    capex_site_adder_USD(:,j) = capex_adder;
    capex_total_USD(:,j) = capex_total;
    opex_annual_USDyr(:,j) = opex_annual;
    fixed_annual_cost_USDyr(:,j) = fixed_annual;
    capex_total_USD_per_MW(:,j) = capex_total ./ max(P_off, 1e-9);
    LCOE0_USD_per_MWh(:,j) = lcoe0;
end


%% ===== 0.5 兼容旧接口（保留） =====
% 为了让旧版 prep 不至于立刻炸掉，保留兼容字段：
CF_hourly = CF_hourly_gross;
eff_factor_all = eff_total_static_all;
LCOE_MW = LCOE0_USD_per_MWh;

%% ===== 0.6 保存 =====
fprintf('\n[STEP 0] 保存基础结果到 MAT: %s\n', outMAT);

save(outMAT, ...
    'G', ...
    'grid_id','lon','lat','DL_km','DP_m','bm','A_km2','S_m2','FLS','NH', ...
    'genName','Prated_MW','D_rotor_m','rho_Wm2','rho_MWkm2', ...
    'P_off_MW','E_year_MWh', ...
    'CF_hourly_gross','CF_hourly_net_static','CF_mean_gross','CF_mean_net_static', ...
    'eff_total_static_all', ...
    'capex_base_USD','capex_site_multiplier','capex_site_adder_USD','capex_total_USD', ...
    'opex_annual_USDyr','fixed_annual_cost_USDyr','capex_total_USD_per_MW', ...
    'LCOE0_USD_per_MWh', ...
    ... % backward compatibility
    'CF_hourly','eff_factor_all','LCOE_MW', ...
    ... % structs
    'geo','layout','meta', ...
    '-v7.3');

fprintf('[STEP 0] 完成。\n');


%% ===== 0.5 静态 LCOE 诊断：2025 CAPEX 锚点一致性检查 =====
% 目的：
% 1) 检查当前静态成本底座下的 LCOE 是否落在合理区间；
% 2) 全部诊断输出统一使用 USD/MWh；
% 3) 不改变模型结果，只诊断当前 capex、CF、损耗和 LCOE 的一致性。

fprintf('\n[DIAG-LCOE] 开始静态 LCOE 诊断...\n');

% -------------------------------------------------------------------------
% 1) 目标 LCOE 区间换算
% -------------------------------------------------------------------------
% 你当前采用：
% 10000 RMB/kW ≈ 1500 USD/kW
% 因此隐含汇率为：
% 1 USD ≈ 10000/1500 RMB
%
% 国内工程造价口径 0.25–0.33 RMB/kWh
% 换算为 USD/MWh：
% USD/MWh = RMB/kWh * 1000 / (RMB/USD)

fx_RMB_per_USD_ref = 10000 / 1500;
target_LCOE_USD_per_MWh = [0.25, 0.33] * 1000 / fx_RMB_per_USD_ref;

fprintf('[DIAG-LCOE] 参考目标区间 = %.2f–%.2f USD/MWh\n', ...
    target_LCOE_USD_per_MWh(1), target_LCOE_USD_per_MWh(2));

% -------------------------------------------------------------------------
% 2) 准备诊断容器
% -------------------------------------------------------------------------
Gen = strings(nGen,1);
N_valid = zeros(nGen,1);
P_total_GW = nan(nGen,1);
E_total_TWh = nan(nGen,1);

CAPEX_wmean_USD_per_kW = nan(nGen,1);
CAPEX_p50_USD_per_kW = nan(nGen,1);

CFgross_wmean = nan(nGen,1);
CFnet_wmean = nan(nGen,1);
Eff_wmean = nan(nGen,1);
FLS_wmean = nan(nGen,1);
SiteMultiplier_wmean = nan(nGen,1);
SiteMultiplier_p50 = nan(nGen,1);

LCOE_wmean_USD_per_MWh = nan(nGen,1);
LCOE_p05_USD_per_MWh = nan(nGen,1);
LCOE_p25_USD_per_MWh = nan(nGen,1);
LCOE_p50_USD_per_MWh = nan(nGen,1);
LCOE_p75_USD_per_MWh = nan(nGen,1);
LCOE_p95_USD_per_MWh = nan(nGen,1);

Share_in_target_unweighted_pct = nan(nGen,1);
Share_in_target_Eweighted_pct = nan(nGen,1);

Max_abs_LCOE_recalc_diff = nan(nGen,1);

% 用于保存极端点诊断
lowExtreme = table();
highExtreme = table();

% -------------------------------------------------------------------------
% 3) 分机型统计
% -------------------------------------------------------------------------
annual_factor = CRF + Ry;

for j = 1:nGen

    Gen(j) = string(genName{j});

    valid = isfinite(LCOE0_USD_per_MWh(:,j)) ...
        & isfinite(E_year_MWh(:,j)) ...
        & isfinite(P_off_MW(:,j)) ...
        & E_year_MWh(:,j) > 0 ...
        & P_off_MW(:,j) > 0;

    N_valid(j) = sum(valid);

    if N_valid(j) == 0
        warning('[DIAG-LCOE] %s 没有有效站址，跳过。', genName{j});
        continue;
    end

    lcoe = LCOE0_USD_per_MWh(valid,j);
    wE = E_year_MWh(valid,j);

    capex_USD_per_kW = capex_total_USD_per_MW(valid,j) / 1000;
    cfgross = CF_mean_gross(valid,j);
    cfnet = CF_mean_net_static(valid,j);
    eff = eff_total_static_all(valid,j);
    fls = FLS(valid);
    smul = capex_site_multiplier(valid,j);

    % ---- 加权统计：按静态年发电量加权 ----
    wsum = sum(wE);

    P_total_GW(j) = sum(P_off_MW(valid,j)) / 1000;
    E_total_TWh(j) = sum(E_year_MWh(valid,j)) / 1e6;

    CAPEX_wmean_USD_per_kW(j) = sum(capex_USD_per_kW .* wE) / wsum;
    CFgross_wmean(j) = sum(cfgross .* wE) / wsum;
    CFnet_wmean(j) = sum(cfnet .* wE) / wsum;
    Eff_wmean(j) = sum(eff .* wE) / wsum;
    FLS_wmean(j) = sum(fls .* wE) / wsum;
    SiteMultiplier_wmean(j) = sum(smul .* wE) / wsum;

    LCOE_wmean_USD_per_MWh(j) = sum(lcoe .* wE) / wsum;

    % ---- 非加权分位数：避免依赖 prctile 工具箱 ----
    lcoe_sort = sort(lcoe(:));
    n = numel(lcoe_sort);
    qpos = max(1, min(n, round(1 + (n-1) * [0.05 0.25 0.50 0.75 0.95])));

    LCOE_p05_USD_per_MWh(j) = lcoe_sort(qpos(1));
    LCOE_p25_USD_per_MWh(j) = lcoe_sort(qpos(2));
    LCOE_p50_USD_per_MWh(j) = lcoe_sort(qpos(3));
    LCOE_p75_USD_per_MWh(j) = lcoe_sort(qpos(4));
    LCOE_p95_USD_per_MWh(j) = lcoe_sort(qpos(5));

    capex_sort = sort(capex_USD_per_kW(:));
    CAPEX_p50_USD_per_kW(j) = capex_sort(max(1, min(numel(capex_sort), round(1 + (numel(capex_sort)-1)*0.50))));

    smul_sort = sort(smul(:));
    SiteMultiplier_p50(j) = smul_sort(max(1, min(numel(smul_sort), round(1 + (numel(smul_sort)-1)*0.50))));

    inBand = lcoe >= target_LCOE_USD_per_MWh(1) ...
        & lcoe <= target_LCOE_USD_per_MWh(2);

    Share_in_target_unweighted_pct(j) = 100 * sum(inBand) / numel(inBand);
    Share_in_target_Eweighted_pct(j) = 100 * sum(wE(inBand)) / sum(wE);

    % ---- 公式复算一致性检查 ----
    % capex_USD_per_kW * 1000 = USD/MW
    % 每 MW 年发电量 = CF_gross * 8760 * eff_total, MWh/MW/yr
    lcoe_recalc = capex_USD_per_kW .* 1000 .* annual_factor ./ ...
        max(cfgross .* NH .* eff, 1e-12);

    Max_abs_LCOE_recalc_diff(j) = max(abs(lcoe - lcoe_recalc), [], 'omitnan');

    % ---- 取最低和最高的若干站址，辅助判断异常来源 ----
    [~, idxSortLow] = sort(lcoe, 'ascend');
    [~, idxSortHigh] = sort(lcoe, 'descend');

    originalIdx = find(valid);
    nPick = min(10, numel(lcoe));

    idxLow = originalIdx(idxSortLow(1:nPick));
    idxHigh = originalIdx(idxSortHigh(1:nPick));

    Tlow = table();
    Tlow.Gen = repmat(string(genName{j}), nPick, 1);
    Tlow.RankType = repmat("Lowest_LCOE", nPick, 1);
    Tlow.CellIndex = idxLow(:);
    Tlow.lon = lon(idxLow);
    Tlow.lat = lat(idxLow);
    Tlow.DL_km = DL_km(idxLow);
    Tlow.DP_m = DP_m(idxLow);
    Tlow.buildable_share = bm(idxLow);
    Tlow.P_off_MW = P_off_MW(idxLow,j);
    Tlow.CF_gross = CF_mean_gross(idxLow,j);
    Tlow.CF_net_static = CF_mean_net_static(idxLow,j);
    Tlow.FLS_static = FLS(idxLow);
    Tlow.SiteMultiplier = capex_site_multiplier(idxLow,j);
    Tlow.CAPEX_USD_per_kW = capex_total_USD_per_MW(idxLow,j) / 1000;
    Tlow.LCOE_USD_per_MWh = LCOE0_USD_per_MWh(idxLow,j);

    Thigh = table();
    Thigh.Gen = repmat(string(genName{j}), nPick, 1);
    Thigh.RankType = repmat("Highest_LCOE", nPick, 1);
    Thigh.CellIndex = idxHigh(:);
    Thigh.lon = lon(idxHigh);
    Thigh.lat = lat(idxHigh);
    Thigh.DL_km = DL_km(idxHigh);
    Thigh.DP_m = DP_m(idxHigh);
    Thigh.buildable_share = bm(idxHigh);
    Thigh.P_off_MW = P_off_MW(idxHigh,j);
    Thigh.CF_gross = CF_mean_gross(idxHigh,j);
    Thigh.CF_net_static = CF_mean_net_static(idxHigh,j);
    Thigh.FLS_static = FLS(idxHigh);
    Thigh.SiteMultiplier = capex_site_multiplier(idxHigh,j);
    Thigh.CAPEX_USD_per_kW = capex_total_USD_per_MW(idxHigh,j) / 1000;
    Thigh.LCOE_USD_per_MWh = LCOE0_USD_per_MWh(idxHigh,j);

    lowExtreme = [lowExtreme; Tlow]; %#ok<AGROW>
    highExtreme = [highExtreme; Thigh]; %#ok<AGROW>
end

% -------------------------------------------------------------------------
% 4) 汇总为表格
% -------------------------------------------------------------------------
diag_lcoe_by_gen = table( ...
    Gen, ...
    N_valid, ...
    P_total_GW, ...
    E_total_TWh, ...
    CAPEX_wmean_USD_per_kW, ...
    CAPEX_p50_USD_per_kW, ...
    CFgross_wmean, ...
    CFnet_wmean, ...
    Eff_wmean, ...
    FLS_wmean, ...
    SiteMultiplier_wmean, ...
    SiteMultiplier_p50, ...
    LCOE_wmean_USD_per_MWh, ...
    LCOE_p05_USD_per_MWh, ...
    LCOE_p25_USD_per_MWh, ...
    LCOE_p50_USD_per_MWh, ...
    LCOE_p75_USD_per_MWh, ...
    LCOE_p95_USD_per_MWh, ...
    Share_in_target_unweighted_pct, ...
    Share_in_target_Eweighted_pct, ...
    Max_abs_LCOE_recalc_diff);

diag_lcoe_extreme_sites = [lowExtreme; highExtreme];

diag_lcoe_cfg = struct();
diag_lcoe_cfg.capex_anchor_USD_per_kW = mu_baseline_USD_per_kW;
diag_lcoe_cfg.fx_RMB_per_USD_ref = fx_RMB_per_USD_ref;
diag_lcoe_cfg.target_LCOE_USD_per_MWh = target_LCOE_USD_per_MWh;
diag_lcoe_cfg.Ry = Ry;
diag_lcoe_cfg.r = r;
diag_lcoe_cfg.T_life = T_life;
diag_lcoe_cfg.CRF = CRF;
diag_lcoe_cfg.annual_factor = annual_factor;
diag_lcoe_cfg.note = "All diagnostic LCOE outputs are in USD/MWh.";

% -------------------------------------------------------------------------
% 5) 打印结果
% -------------------------------------------------------------------------
fprintf('\n[DIAG-LCOE] 分机型 LCOE 诊断结果，单位：USD/MWh\n');
disp(diag_lcoe_by_gen);

fprintf('[DIAG-LCOE] 目标区间：%.2f–%.2f USD/MWh\n', ...
    target_LCOE_USD_per_MWh(1), target_LCOE_USD_per_MWh(2));

fprintf('[DIAG-LCOE] LCOE 复算最大误差，理论上应接近 0：\n');
for j = 1:nGen
    fprintf('  %s: %.6e USD/MWh\n', genName{j}, Max_abs_LCOE_recalc_diff(j));
end

% % -------------------------------------------------------------------------
% % 6) 输出 CSV，方便查看
% % -------------------------------------------------------------------------
% [outDir,~,~] = fileparts(outMAT);
% if isempty(outDir)
%     outDir = pwd;
% end
% 
% diagCSV1 = fullfile(outDir, 'diag_lcoe_by_gen_2025_USD_per_MWh.csv');
% diagCSV2 = fullfile(outDir, 'diag_lcoe_extreme_sites_2025_USD_per_MWh.csv');
% 
% writetable(diag_lcoe_by_gen, diagCSV1);
% writetable(diag_lcoe_extreme_sites, diagCSV2);
% 
% fprintf('[DIAG-LCOE] 已输出诊断表：\n');
% fprintf('  %s\n', diagCSV1);
% fprintf('  %s\n', diagCSV2);

% -------------------------------------------------------------------------
% 7) 自动提示是否明显偏离目标区间
% -------------------------------------------------------------------------
for j = 1:nGen
    if isnan(LCOE_wmean_USD_per_MWh(j))
        continue;
    end

    if LCOE_wmean_USD_per_MWh(j) < target_LCOE_USD_per_MWh(1)
        fprintf('[DIAG-LCOE][WARN] %s 电量加权平均 LCOE = %.2f USD/MWh，低于目标区间下限 %.2f USD/MWh。\n', ...
            genName{j}, LCOE_wmean_USD_per_MWh(j), target_LCOE_USD_per_MWh(1));
        fprintf('  建议优先检查：capex_site_multiplier 是否把 1500 USD/kW 的总投资基准再次压低。\n');
    elseif LCOE_wmean_USD_per_MWh(j) > target_LCOE_USD_per_MWh(2)
        fprintf('[DIAG-LCOE][WARN] %s 电量加权平均 LCOE = %.2f USD/MWh，高于目标区间上限 %.2f USD/MWh。\n', ...
            genName{j}, LCOE_wmean_USD_per_MWh(j), target_LCOE_USD_per_MWh(2));
        fprintf('  建议优先检查：净 CF 是否偏低、FLS 是否过高、O&M 比例是否偏高、站址附加成本是否过强。\n');
    else
        fprintf('[DIAG-LCOE][OK] %s 电量加权平均 LCOE = %.2f USD/MWh，位于目标区间内。\n', ...
            genName{j}, LCOE_wmean_USD_per_MWh(j));
    end
end

fprintf('[DIAG-LCOE] 静态 LCOE 诊断完成。\n');

% ===== 0.6 资源排序诊断：优质站址是否落入目标 LCOE 区间 =====
fprintf('\n[DIAG-LCOE-RANK] 按 LCOE 从低到高排序，检查优质资源成本...\n');

rankShares = [0.05 0.10 0.20 0.30 0.50];

RankGen = strings(0,1);
TopShare = zeros(0,1);
N_pick = zeros(0,1);
P_pick_GW = zeros(0,1);
E_pick_TWh = zeros(0,1);
LCOE_Ew_USD_per_MWh = zeros(0,1);
CAPEX_Ew_USD_per_kW = zeros(0,1);
CFnet_Ew = zeros(0,1);
CFgross_Ew = zeros(0,1);

for j = 1:nGen

    valid = isfinite(LCOE0_USD_per_MWh(:,j)) ...
        & isfinite(E_year_MWh(:,j)) ...
        & isfinite(P_off_MW(:,j)) ...
        & E_year_MWh(:,j) > 0 ...
        & P_off_MW(:,j) > 0;

    idx = find(valid);
    if isempty(idx)
        continue;
    end

    [~, ord] = sort(LCOE0_USD_per_MWh(idx,j), 'ascend');
    idx_sorted = idx(ord);

    for s = 1:numel(rankShares)

        nPick = max(1, round(rankShares(s) * numel(idx_sorted)));
        idp = idx_sorted(1:nPick);

        wE = E_year_MWh(idp,j);
        wsum = sum(wE);

        RankGen(end+1,1) = string(genName{j}); %#ok<SAGROW>
        TopShare(end+1,1) = rankShares(s); %#ok<SAGROW>
        N_pick(end+1,1) = nPick; %#ok<SAGROW>
        P_pick_GW(end+1,1) = sum(P_off_MW(idp,j)) / 1000; %#ok<SAGROW>
        E_pick_TWh(end+1,1) = sum(E_year_MWh(idp,j)) / 1e6; %#ok<SAGROW>

        LCOE_Ew_USD_per_MWh(end+1,1) = sum(LCOE0_USD_per_MWh(idp,j).*wE) / wsum; %#ok<SAGROW>
        CAPEX_Ew_USD_per_kW(end+1,1) = sum((capex_total_USD_per_MW(idp,j)/1000).*wE) / wsum; %#ok<SAGROW>
        CFnet_Ew(end+1,1) = sum(CF_mean_net_static(idp,j).*wE) / wsum; %#ok<SAGROW>
        CFgross_Ew(end+1,1) = sum(CF_mean_gross(idp,j).*wE) / wsum; %#ok<SAGROW>
    end
end

diag_lcoe_ranked_resource = table( ...
    RankGen, TopShare, N_pick, P_pick_GW, E_pick_TWh, ...
    LCOE_Ew_USD_per_MWh, CAPEX_Ew_USD_per_kW, CFgross_Ew, CFnet_Ew);

disp(diag_lcoe_ranked_resource);

%  diagCSV3 = fullfile(outDir, 'diag_lcoe_ranked_resource_2025_USD_per_MWh.csv');
% writetable(diag_lcoe_ranked_resource, diagCSV3);

% fprintf('[DIAG-LCOE-RANK] 已输出排序资源诊断表：\n');
% fprintf('  %s\n', diagCSV3);

% ===== 0.7 LCOE 口径敏感性诊断：识别偏高来源 =====
fprintf('\n[DIAG-LCOE-SENS] 开始 LCOE 口径敏感性诊断...\n');

SensGen = strings(0,1);
CaseName = strings(0,1);
LCOE_Ew_USD_per_MWh_sens = zeros(0,1);
CAPEX_Ew_USD_per_kW_sens = zeros(0,1);
CFnet_Ew_sens = zeros(0,1);
AnnualFactor_sens = zeros(0,1);

for j = 1:nGen

    valid = isfinite(LCOE0_USD_per_MWh(:,j)) ...
        & isfinite(E_year_MWh(:,j)) ...
        & isfinite(P_off_MW(:,j)) ...
        & E_year_MWh(:,j) > 0 ...
        & P_off_MW(:,j) > 0;

    if ~any(valid)
        continue;
    end

    cfg = CF_mean_gross(valid,j);
    capex_now = capex_total_USD_per_MW(valid,j) / 1000;
    capex_no_site = repmat(mu_baseline_USD_per_kW, sum(valid), 1);

    eff_now = eff_total_static_all(valid,j);

    % 一个较温和的静态净化假设，仅用于诊断，不直接替代主模型
    % 例如 UTI=0.97, ARR=0.95, FEN=0.02, FLS不变
    eff_mild = 0.97 .* 0.95 .* (1 - FEN) .* (1 - FLS(valid));

    Ry_now = Ry;
    Ry_low = 0.02;

    af_now = CRF + Ry_now;
    af_lowOpex = CRF + Ry_low;

    cases = {
        "Current",              capex_now,     eff_now,  af_now;
        "No_site_multiplier",   capex_no_site, eff_now,  af_now;
        "OPEX_2pct",            capex_now,     eff_now,  af_lowOpex;
        "Mild_losses",          capex_now,     eff_mild, af_now;
        "No_site_OPEX2_Mild",   capex_no_site, eff_mild, af_lowOpex
    };

    for c = 1:size(cases,1)

        cname = cases{c,1};
        capx = cases{c,2};
        effx = cases{c,3};
        afx = cases{c,4};

        cfnetx = cfg .* effx;
        lcoex = capx .* 1000 .* afx ./ max(cfnetx .* NH, 1e-12);

        % 用当前资源电量权重，保持资源池比较一致
        wE = E_year_MWh(valid,j);
        wsum = sum(wE);

        SensGen(end+1,1) = string(genName{j}); %#ok<SAGROW>
        CaseName(end+1,1) = string(cname); %#ok<SAGROW>
        LCOE_Ew_USD_per_MWh_sens(end+1,1) = sum(lcoex .* wE) / wsum; %#ok<SAGROW>
        CAPEX_Ew_USD_per_kW_sens(end+1,1) = sum(capx .* wE) / wsum; %#ok<SAGROW>
        CFnet_Ew_sens(end+1,1) = sum(cfnetx .* wE) / wsum; %#ok<SAGROW>
        AnnualFactor_sens(end+1,1) = afx; %#ok<SAGROW>
    end
end

diag_lcoe_sensitivity = table( ...
    SensGen, CaseName, ...
    LCOE_Ew_USD_per_MWh_sens, ...
    CAPEX_Ew_USD_per_kW_sens, ...
    CFnet_Ew_sens, ...
    AnnualFactor_sens);

disp(diag_lcoe_sensitivity);

% diagCSV4 = fullfile(outDir, 'diag_lcoe_sensitivity_2025_USD_per_MWh.csv');
% writetable(diag_lcoe_sensitivity, diagCSV4);
% 
% fprintf('[DIAG-LCOE-SENS] 已输出敏感性诊断表：\n');
% fprintf('  %s\n', diagCSV4);

%% ===== Local helper functions =====
function cfMap = buildConditionalGainMap(legacyCF, genName)
% Learn median(CF_turbine - CF_15MW | CF_15MW) using robust CF bins.

binWidth = 0.01;
centers = (0:binWidth:0.95)';
nBin = numel(centers);
nGen = numel(legacyCF);

referenceIndex = 2;
baseAll = double(legacyCF{referenceIndex}(:));
validBase = isfinite(baseAll) & baseAll >= 0 & baseAll <= 1;
base = baseAll(validBase);
binIndex = round(base / binWidth) + 1;
binIndex = min(max(binIndex, 1), nBin);

gain = zeros(nBin, nGen);
sampleCount = accumarray(binIndex, 1, [nBin, 1], @sum, 0);

for j = 1:nGen
    if j == referenceIndex
        continue;
    end
    targetAll = double(legacyCF{j}(:));
    target = targetAll(validBase);
    valid = isfinite(target);
    delta = target(valid) - base(valid);
    idx = binIndex(valid);
    rawGain = accumarray(idx, delta, [nBin, 1], @median, NaN);

    populated = isfinite(rawGain);
    assert(nnz(populated) >= 10, ...
        'Too few populated legacy CF bins for turbine %s.', genName{j});
    rawGain = interp1(centers(populated), rawGain(populated), centers, ...
        'linear', 'extrap');
    rawGain = smoothdata(rawGain, 'movmedian', 5);

    % Preserve calm-hour zeros and taper gains near the shared 0.95 cap.
    rawGain(1) = 0;
    taper = min(1, max(0, (0.95 - centers) / 0.10));
    rawGain = rawGain .* taper;
    gain(:,j) = rawGain;
end

mappedCurve = min(0.95, max(0, centers + gain));
mappedCurve(:,referenceIndex) = centers;

cfMap = struct();
cfMap.referenceIndex = referenceIndex;
cfMap.binWidth = binWidth;
cfMap.centers = centers;
cfMap.gain = gain;
cfMap.mappedCurve = mappedCurve;
cfMap.cap = 0.95;
cfMap.meta = struct();
cfMap.meta.method = "signed legacy conditional median gain by 15MW-CF bin";
cfMap.meta.reference_turbine = string(genName{referenceIndex});
cfMap.meta.target_turbines = string(genName(:));
cfMap.meta.bin_width = binWidth;
cfMap.meta.bin_centers = centers;
cfMap.meta.conditional_gain = gain;
cfMap.meta.mapped_curve = mappedCurve;
cfMap.meta.legacy_sample_count_by_bin = sampleCount;
cfMap.meta.calm_hour_rule = "Input CF=0 remains 0.";
cfMap.meta.high_cf_rule = "Gain tapers to zero from CF=0.85 to the common cap 0.95.";

fprintf('[CF-MAP] Conditional gain summary:\n');
for j = 1:nGen
    if j == referenceIndex
        continue;
    end
    fprintf('  %s: gain min=%.4f, p50=%.4f, max=%.4f\n', genName{j}, ...
        min(gain(:,j)), median(gain(:,j)), max(gain(:,j)));
end
end

function mapped = applyConditionalGainMap(baseCF, cfMap, turbineIndex)
% Apply learned gains while preserving the real-year weather chronology.

gain = interp1(cfMap.centers, cfMap.gain(:,turbineIndex), baseCF, ...
    'linear', 'extrap');
mapped = min(cfMap.cap, max(0, baseCF + gain));
mapped(baseCF <= 0) = 0;
assert(all(isfinite(mapped(:))), 'Conditional CF mapping produced NaN/Inf.');
assert(all(mapped(:) >= 0 & mapped(:) <= cfMap.cap + 1e-12), ...
    'Conditional CF mapping produced values outside the allowed range.');
end
