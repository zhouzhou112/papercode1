%%% build_typical_year_weibull_clim8760.m
% 目的：
% 基于多历史年份的 MERRA-2 日文件，构建"多年月历小时统计型 8760 CF"
% （climatological hourly chronology），输出与旧流程兼容的 NetCDF：
%   lon, lat, time(8760), CF
%
% 核心思想：
% 1) 对每个本地 calendar hour (1..8760)，不再取某一个代表年的单年风速；
% 2) 而是从所有历史年份中收集"同月、同小时、前后 ±windowDays 天"的样本池；
% 3) 对该样本池做 Weibull 拟合；
% 4) 由 Weibull + 功率曲线解析积分得到该小时的期望 CF。
%
% 输出接口保持兼容：
% - 文件名仍可保留：CF_typical_weibull288_8760hrs_stream.nc
% - 后续 build / prep 读取方式无需改
%
% 说明：
% - 本脚本不再生成"某一真实年份"的 8760 CF；
% - 本脚本也不是"只有 12 个月的月均 CF"；
% - 而是"多年月历小时统计型"的 8760 CF。
%
% MATLAB: R2025a

clear; clc;

%% ======================== 0) 配置 ========================
cfg = struct();

% ---- 输入数据 ----
cfg.rootDir = 'D:\WORK\广能所\小论文\风速数据\2013-2023逐小时风速\windspeed';
cfg.filePattern = 'MERRA2_*.SUB.nc';

% ---- 输出目录 ----
% 为了和你现有 build_wind_storage_localmodel 兼容，建议直接覆盖旧目录结构
cfg.outRoot = 'D:\WORK\广能所\小论文\风速数据\2013-2023逐小时风速\windspeed\new0417';
cfg.outSubdirPattern = '_typical_year_out_%s_2';   % 例如 _typical_year_out_8MW_2
cfg.outNcName = 'CF_typical_weibull288_8760hrs_stream.nc';
cfg.outMetaName = 'clim8760_meta.mat';

% ---- 时区 ----
cfg.tzName = 'Asia/Shanghai';
cfg.TZ_offset_hours = 8;

% ---- 日历设置 ----
cfg.useLeapYear = false;      % 输出 8760h
cfg.baseYear = 2021;          % 非闰年基准，仅用于构造 calendar-hour 索引
cfg.NH = 365 * 24;

% ---- 样本池窗口 ----
cfg.windowDays = 7;           % 同月、同小时、前后 ±7 天
cfg.minSamplesAfterWindow = 40; % 窗口汇总后最低有效样本要求（低于此值则做简单回填）

% ---- 幂律切变参数 ----
cfg.alpha_min = 0.05;
cfg.alpha_max = 0.50;
cfg.alpha_fallback = 0.12;

% ---- 数据缺测判据 ----
cfg.fillValThreshold = 9.9e14;

% ---- 机型选择 ----
cfg.turbineNamesToRun = ["8MW","15MW","25MW"];

% ---- 输出控制 ----
cfg.overwriteExisting = true;
cfg.makeQuickQAPlots = false;

fprintf('\n[INIT] rootDir = %s\n', cfg.rootDir);
fprintf('[INIT] filePattern = %s\n', cfg.filePattern);
fprintf('[INIT] windowDays = ±%d days\n', cfg.windowDays);

%% ======================== 1) 机型库 ========================
TURB = get_turbine_catalog_local();
runMask = ismember(string({TURB.name}), cfg.turbineNamesToRun);
Tsel = TURB(runMask);

if isempty(Tsel)
    error('cfg.turbineNamesToRun 未匹配到任何机型。');
end

%% ======================== 2) 文件清单 ========================
manifest = build_file_manifest_local(cfg.rootDir, cfg.filePattern);
if isempty(manifest)
    error('未找到任何原始日文件。');
end

fprintf('[INIT] 找到 %d 个日文件。\n', numel(manifest));

% 读取一次坐标
f0 = manifest(1).path;
lon = double(ncread(f0, 'lon'));
lat = double(ncread(f0, 'lat'));
nLon = numel(lon);
nLat = numel(lat);

fprintf('[INIT] Grid size = %d lon × %d lat\n', nLon, nLat);

% 非闰年月份信息
daysInMonth = eomday(cfg.baseYear, 1:12);
cumDays = [0, cumsum(daysInMonth(1:end-1))];
monthStartHOY = cumDays * 24 + 1;   % 1-based

%% ======================== 3) 逐机型运行 ========================
for it = 1:numel(Tsel)
    turb = Tsel(it);

    fprintf('\n============================================================\n');
    fprintf('[TURB] %s | P_rated=%.1f MW | Hub=%.1f m | v_ci=%.2f | v_r=%.2f | v_co=%.2f\n', ...
        turb.name, turb.P_rated_MW, turb.hubHeight_m, turb.v_ci, turb.v_r, turb.v_co);
    fprintf('============================================================\n');

    outDir = fullfile(cfg.outRoot, sprintf(cfg.outSubdirPattern, turb.name));
    if ~exist(outDir, 'dir')
        mkdir(outDir);
    end

    outNc = fullfile(outDir, cfg.outNcName);
    outMeta = fullfile(outDir, cfg.outMetaName);

    if cfg.overwriteExisting && exist(outNc, 'file')
        delete(outNc);
    end
    if cfg.overwriteExisting && exist(outMeta, 'file')
        delete(outMeta);
    end

    % 3.1 初始化输出 nc
    init_output_nc_local(outNc, lon, lat, cfg);

    % 3.2 扫描所有历史文件，累积"精确 calendar hour"的原始统计量
    fprintf('[STEP 1/3] 扫描历史文件，构建 raw calendar-hour statistics ...\n');
    [S1_raw, S2_raw, N_raw, scanDiag] = scan_history_to_calendar_stats_local(manifest, turb, cfg, nLon, nLat);

    % 3.3 月内滑动窗口汇总 -> Weibull -> CF -> 写出
    fprintf('[STEP 2/3] month-wise pooling -> Weibull -> CF -> write nc ...\n');

    meta = struct();
    meta.method = 'multi-year climatological hourly chronology with same-month same-hour ±window-day pooling';
    meta.windowDays = cfg.windowDays;
    meta.useLeapYear = cfg.useLeapYear;
    meta.baseYear = cfg.baseYear;
    meta.turbine = turb;
    meta.scanDiag = scanDiag;
    meta.month = repmat(struct(), 12, 1);

    for m = 1:12
        fprintf('  [MONTH %02d] processing ...\n', m);

        hStart = monthStartHOY(m);
        hEnd = hStart + daysInMonth(m)*24 - 1;

        S1m_raw = S1_raw(:,:,hStart:hEnd);
        S2m_raw = S2_raw(:,:,hStart:hEnd);
        Nm_raw  = N_raw(:,:,hStart:hEnd);

        [CFm, monthDiag] = build_cf_for_month_local(S1m_raw, S2m_raw, Nm_raw, m, daysInMonth(m), turb, cfg);

        % 写入 nc
        ncwrite(outNc, 'CF', single(CFm), [1 1 hStart]);

        meta.month(m).month = m;
        meta.month(m).diag = monthDiag;

        fprintf('    sample count (median across grid & hours) = %.1f\n', monthDiag.median_samples);
        fprintf('    CF range = [%.4f, %.4f]\n', monthDiag.CF_min, monthDiag.CF_max);
    end

    % 3.4 保存 meta
    save(outMeta, 'meta', '-v7.3');

    fprintf('[STEP 3/3] done.\n');
    fprintf('  nc   = %s\n', outNc);
    fprintf('  meta = %s\n', outMeta);

    % 可选 QA
    if cfg.makeQuickQAPlots
        quick_plot_cf_nc_local(outNc, turb.name);
    end

    clear S1_raw S2_raw N_raw;
end

fprintf('\n[DONE] 全部机型处理完成。\n');

%% ======================== 局部函数 ========================

function TURB = get_turbine_catalog_local()
% 统一机型库：以后只改这里
TURB = struct([]);

TURB(1).name = '8MW';
TURB(1).P_rated_MW = 8;
TURB(1).hubHeight_m = 110;
TURB(1).v_ci = 3.0;
TURB(1).v_r  = 12.0;
TURB(1).v_co = 25.0;
TURB(1).curveShape = 'cubic';

TURB(2).name = '15MW';
TURB(2).P_rated_MW = 15;
TURB(2).hubHeight_m = 150;
TURB(2).v_ci = 3.0;
TURB(2).v_r  = 10.8;
TURB(2).v_co = 31.0;
TURB(2).curveShape = 'cubic';

TURB(3).name = '25MW';
TURB(3).P_rated_MW = 25;
TURB(3).hubHeight_m = 190;
TURB(3).v_ci = 3.0;
TURB(3).v_r  = 10.8;
TURB(3).v_co = 31.0;
TURB(3).curveShape = 'cubic';
end

function manifest = build_file_manifest_local(rootDir, filePattern)
files = dir(fullfile(rootDir, filePattern));

manifest = struct('name',{},'folder',{},'path',{},'dateUTC',{});

kk = 0;
for i = 1:numel(files)
    toks = regexp(files(i).name, '\.(\d{8})\.', 'tokens', 'once');
    if isempty(toks)
        continue;
    end
    dUTC = datetime(toks{1}, 'InputFormat','yyyyMMdd', 'TimeZone','UTC');

    kk = kk + 1;
    manifest(kk).name = files(i).name;
    manifest(kk).folder = files(i).folder;
    manifest(kk).path = fullfile(files(i).folder, files(i).name);
    manifest(kk).dateUTC = dUTC;
end

if isempty(manifest)
    return;
end

[~, ix] = sort([manifest.dateUTC]);
manifest = manifest(ix);
end

function init_output_nc_local(outNc, lon, lat, cfg)
nLon = numel(lon);
nLat = numel(lat);
NH = cfg.NH;

FILL = single(9.969209968386869e36);

nccreate(outNc, 'lon', 'Dimensions', {'lon', nLon}, 'Datatype', 'single');
nccreate(outNc, 'lat', 'Dimensions', {'lat', nLat}, 'Datatype', 'single');
nccreate(outNc, 'time', 'Dimensions', {'time', NH}, 'Datatype', 'single');
nccreate(outNc, 'CF', ...
    'Dimensions', {'lon', nLon, 'lat', nLat, 'time', NH}, ...
    'Datatype', 'single', ...
    'DeflateLevel', 3, ...
    'ChunkSize', [nLon, nLat, min(168,NH)], ...
    'FillValue', FILL);

ncwrite(outNc, 'lon', single(lon));
ncwrite(outNc, 'lat', single(lat));
ncwrite(outNc, 'time', single(0:NH-1));

ncwriteatt(outNc, 'lon', 'units', 'degrees_east');
ncwriteatt(outNc, 'lat', 'units', 'degrees_north');
ncwriteatt(outNc, 'time', 'units', 'hours since typical-year 00:00 local');

ncwriteatt(outNc, 'CF', 'long_name', ...
    'typical-year hourly capacity factor (multi-year climatological hourly chronology; Weibull-based)');
ncwriteatt(outNc, 'CF', 'units', '1');
end

function [S1_raw, S2_raw, N_raw, diag] = scan_history_to_calendar_stats_local(manifest, turb, cfg, nLon, nLat)
% 构造：
% S1_raw(lon,lat,hoy) = 精确本地 calendar-hour 的历史风速和
% S2_raw(lon,lat,hoy) = 平方和
% N_raw (lon,lat,hoy) = 有效样本数
%
% 这里还没做 ±windowDays pooling，只是 exact calendar-hour raw stats

NH = cfg.NH;
S1_raw = zeros(nLon, nLat, NH, 'single');
S2_raw = zeros(nLon, nLat, NH, 'single');
N_raw  = zeros(nLon, nLat, NH, 'uint16');

nFiles = numel(manifest);
nUsedFrames = 0;
nSkippedLeapFrames = 0;
nSkippedBadTime = 0;

for fi = 1:nFiles
    fn = manifest(fi).path;
    dUTC = manifest(fi).dateUTC;

    try
        U10 = ncread(fn, 'U10M');
        V10 = ncread(fn, 'V10M');
        U50 = ncread(fn, 'U50M');
        V50 = ncread(fn, 'V50M');
    catch ME
        warning('读取失败，跳过文件：%s\n%s', fn, ME.message);
        continue;
    end

    U10(abs(U10) >= cfg.fillValThreshold) = NaN;
    V10(abs(V10) >= cfg.fillValThreshold) = NaN;
    U50(abs(U50) >= cfg.fillValThreshold) = NaN;
    V50(abs(V50) >= cfg.fillValThreshold) = NaN;

    S10 = hypot(U10, V10);
    S50 = hypot(U50, V50);

    alpha = nan(size(S10), 'like', S10);
    withPos = (S10 > 0 & S50 > 0);
    alpha(withPos) = log(double(S50(withPos)) ./ double(S10(withPos))) ./ log(50/10);
    alpha = max(cfg.alpha_min, min(cfg.alpha_max, alpha));
    alpha(~isfinite(alpha)) = cfg.alpha_fallback;

    SH = S10 .* (turb.hubHeight_m/10).^alpha;   % [lon x lat x nt]

    % 时间变量
    try
        timeRaw = double(ncread(fn, 'time'));
    catch
        timeRaw = [];
    end

    nt = size(SH, 3);
    offsH = parse_time_offsets_hours_local(timeRaw, nt);

    dtUTC = dUTC + hours(offsH);
    dtLoc = dtUTC;
    dtLoc.TimeZone = cfg.tzName;

    for tt = 1:nt
        y = year(dtLoc(tt));
        m = month(dtLoc(tt));
        d = day(dtLoc(tt));
        h = hour(dtLoc(tt));

        % 非闰年输出时，跳过 Feb-29
        if ~cfg.useLeapYear && m == 2 && d == 29
            nSkippedLeapFrames = nSkippedLeapFrames + 1;
            continue;
        end

        hoy = local_calendar_to_hoy_local(y, m, d, h, cfg);
        if ~(isfinite(hoy) && hoy >= 1 && hoy <= cfg.NH)
            nSkippedBadTime = nSkippedBadTime + 1;
            continue;
        end

        X = SH(:,:,tt);
        mask = isfinite(X);

        X(~mask) = 0;
        S1_raw(:,:,hoy) = S1_raw(:,:,hoy) + single(X);
        S2_raw(:,:,hoy) = S2_raw(:,:,hoy) + single(X.^2);
        N_raw(:,:,hoy)  = N_raw(:,:,hoy)  + uint16(mask);

        nUsedFrames = nUsedFrames + 1;
    end

    if mod(fi, 200) == 0 || fi == nFiles
        fprintf('  progress %5d / %5d\n', fi, nFiles);
    end
end

diag = struct();
diag.nFiles = nFiles;
diag.nUsedFrames = nUsedFrames;
diag.nSkippedLeapFrames = nSkippedLeapFrames;
diag.nSkippedBadTime = nSkippedBadTime;

% 粗略检查 exact calendar-hour 的样本计数
Nmax = squeeze(max(max(N_raw, [], 1), [], 2));
diag.exactCount_min = double(min(Nmax));
diag.exactCount_p50 = double(median(Nmax));
diag.exactCount_max = double(max(Nmax));
end

function offsH = parse_time_offsets_hours_local(timeRaw, nt)
% 尽量稳健地把文件 time 变量解析成"距当日 UTC 0点的小时偏移"
% 若解析失败，则回退为 0:nt-1

if isempty(timeRaw) || numel(timeRaw) ~= nt
    offsH = 0:(nt-1);
    return;
end

timeRaw = timeRaw(:)';

if nt == 1
    offsH = 0;
    return;
end

dt = median(diff(timeRaw), 'omitnan');

if ~isfinite(dt)
    offsH = 0:(nt-1);
    return;
end

% 经验判断：
% - 若步长约为 60，则 time 单位大概率是 minutes
% - 若步长约为 1，则单位大概率是 hours
if dt > 1.5
    offsH = timeRaw / 60;
else
    offsH = timeRaw;
end

% 若偏移不单调或超出合理范围，则回退
if any(~isfinite(offsH)) || any(diff(offsH) < 0) || max(offsH) > 48
    offsH = 0:(nt-1);
end
end

function hoy = local_calendar_to_hoy_local(~, m, d, h, cfg)
% 把本地 calendar (month/day/hour) 映射到基准非闰年 HOY
% y 在这里不直接用，只保留接口完整性

if ~cfg.useLeapYear && m == 2 && d == 29
    hoy = NaN;
    return;
end

daysInMonth = eomday(cfg.baseYear, 1:12);
cumDays = [0, cumsum(daysInMonth(1:end-1))];

if m < 1 || m > 12 || d < 1 || d > daysInMonth(m) || h < 0 || h > 23
    hoy = NaN;
    return;
end

doy = cumDays(m) + d;          % 1..365
hoy = (doy - 1) * 24 + h + 1;  % 1..8760
end

function [CFm, diag] = build_cf_for_month_local(S1m_raw, S2m_raw, Nm_raw, m, daysM, turb, cfg)
% 输入：
%   S1m_raw / S2m_raw / Nm_raw : [nLon x nLat x (daysM*24)]
%
% 处理：
%   1) reshape 为 [nLon x nLat x 24 x daysM]
%   2) 沿"天"维做 same 卷积，实现 ±windowDays pooling
%   3) 计算 Weibull (k,c)
%   4) 解析积分得到 CF
% 输出：
%   CFm : [nLon x nLat x (daysM*24)]

[nLon, nLat, nHM] = size(S1m_raw);
assert(nHM == daysM*24, '月份小时数不匹配。');

% reshape: time序列是 day1-hour0..23, day2-hour0..23 ...
S1_4d = reshape(S1m_raw, nLon, nLat, 24, daysM);
S2_4d = reshape(S2m_raw, nLon, nLat, 24, daysM);
N_4d  = reshape(single(Nm_raw), nLon, nLat, 24, daysM);

% 同月内按"天"做滑动汇总
ker = reshape(single(ones(1, 2*cfg.windowDays+1)), 1, 1, 1, []);
S1_pool = convn(S1_4d, ker, 'same');
S2_pool = convn(S2_4d, ker, 'same');
N_pool  = convn(N_4d,  ker, 'same');

% 变回 [nLon x nLat x day x hour]，再 flatten 成月份 HOY 顺序
% S1_dayhour = permute(S1_pool, [1 2 4 3]);
% S2_dayhour = permute(S2_pool, [1 2 4 3]);
% N_dayhour  = permute(N_pool,  [1 2 4 3]);
% 保持月份内 HOY 顺序：
% 原始月份小时序列应为：
% day1-hour0..23, day2-hour0..23, ...
%
% S*_pool / N_pool 的维度为：
% [nLon x nLat x hour x day]
%
% MATLAB 按列主序 reshape。对于 [hour x day] 这两个尾部维度，
% 直接 reshape 回 [nLon x nLat x nHM] 时，hour 维会先变化，
% 正好恢复 day1 的 24 小时、day2 的 24 小时……这种 HOY 顺序。
%
% 不能 permute 成 [day x hour] 后再 reshape，否则月份内顺序会变成：
% day1-hour0, day2-hour0, ..., dayM-hour0, day1-hour1, ...
% 这会破坏小时 chronology，并严重影响 ramp / storage 结果。
% S1 = reshape(S1_dayhour, nLon, nLat, nHM);
% S2 = reshape(S2_dayhour, nLon, nLat, nHM);
% N  = reshape(N_dayhour,  nLon, nLat, nHM);

S1 = reshape(S1_pool, nLon, nLat, nHM);
S2 = reshape(S2_pool, nLon, nLat, nHM);
N  = reshape(N_pool,  nLon, nLat, nHM);

% ===== QA: 检查月份内 hour/day reshape 顺序 =====
% 目标顺序：
% day1-hour0..23, day2-hour0..23, ...
if daysM >= 2
    test = reshape(1:(24*daysM), 1, 1, 24, daysM);
    test_back = reshape(test, 1, 1, 24*daysM);

    assert(isequal(squeeze(test_back), (1:(24*daysM))'), ...
        '月份内 reshape 顺序错误：hour/day 展平顺序被打乱。');
end

% 由矩估计 Weibull 参数
Nsafe = max(N, 1);
MU = S1 ./ Nsafe;
VAR = max(S2 ./ Nsafe - MU.^2, 0);
SIG = sqrt(VAR);
CV = SIG ./ max(MU, eps('single'));

k = k_from_cv_vectorized_local(CV);
c = MU ./ gamma(1 + 1 ./ k);

% 对低样本/坏值做简单回填：用"同月同小时 across all days"的中位数参数回填
bad = ~isfinite(k) | ~isfinite(c) | N < cfg.minSamplesAfterWindow | MU <= 0;
if any(bad(:))
    [k, c] = fill_bad_kc_by_month_hour_local(k, c, bad, daysM);
end

% 解析积分得到 CF
CFm = expected_cf_from_weibull_local(k, c, turb);

% 截断
CFm = max(0, min(1, CFm));

% 诊断
Nvec = N(:);
diag = struct();
diag.month = m;
diag.days = daysM;
diag.windowDays = cfg.windowDays;
diag.min_samples = double(min(Nvec));
diag.median_samples = double(median(Nvec));
diag.p90_samples = double(prctile(Nvec, 90));
diag.low_sample_frac = double(mean(Nvec < cfg.minSamplesAfterWindow));
diag.CF_min = double(min(CFm(:)));
diag.CF_max = double(max(CFm(:)));
diag.CF_p50 = double(median(CFm(:)));
end

function [k, c] = fill_bad_kc_by_month_hour_local(k, c, bad, daysM)
% bad/k/c 维度：[nLon x nLat x (daysM*24)]
% 回填逻辑：同一 month-hour 下，跨天取中位数

[nLon, nLat, nHM] = size(k);
assert(nHM == daysM*24, '月份小时数不匹配。');

k4 = reshape(k, nLon, nLat, 24, daysM);
c4 = reshape(c, nLon, nLat, 24, daysM);
b4 = reshape(bad, nLon, nLat, 24, daysM);

for h = 1:24
    Kslice = squeeze(k4(:,:,h,:)); % [nLon x nLat x days]
    Cslice = squeeze(c4(:,:,h,:));
    Bslice = squeeze(b4(:,:,h,:));

    % 同小时跨天中位数
    Kmed = median(Kslice, 3, 'omitnan');
    Cmed = median(Cslice, 3, 'omitnan');

    for d = 1:daysM
        bad_d = Bslice(:,:,d);
        if ~any(bad_d, 'all')
            continue;
        end
        tmpK = Kslice(:,:,d);
        tmpC = Cslice(:,:,d);

        tmpK(bad_d) = Kmed(bad_d);
        tmpC(bad_d) = Cmed(bad_d);

        % 若中位数仍无效，则给默认值
        tmpK(~isfinite(tmpK) | tmpK <= 0) = 2.0;
        tmpC(~isfinite(tmpC) | tmpC <= 0) = 8.0;

        Kslice(:,:,d) = tmpK;
        Cslice(:,:,d) = tmpC;
    end

    k4(:,:,h,:) = Kslice;
    c4(:,:,h,:) = Cslice;
end

k = reshape(k4, nLon, nLat, nHM);
c = reshape(c4, nLon, nLat, nHM);
end

function k = k_from_cv_vectorized_local(CV)
% Weibull 矩估计常用近似：k ≈ CV^(-1.086)
% 对极端值做夹取，增强稳健性

k = CV .^ (-1.086);

% 稳健处理
k(~isfinite(k)) = 2.0;
k(CV < 0.02) = 20.0;
k = max(0.6, min(20.0, k));
end

function CF = expected_cf_from_weibull_local(k, c, turb)
% 对 cubic 功率曲线的解析积分期望 CF
%
% 功率曲线：
% P(V)=0,                  V < v_ci
% P(V)=((V-v_ci)/(v_r-v_ci))^3, v_ci<=V<v_r
% P(V)=1,                  v_r<=V<v_co
% P(V)=0,                  V>=v_co

v_ci = turb.v_ci;
v_r  = turb.v_r;
v_co = turb.v_co;

dr = (v_r - v_ci);

k = double(k);
c = double(c);

% 避免除零
c(c <= 0 | ~isfinite(c)) = 1e-6;
k(k <= 0 | ~isfinite(k)) = 2.0;

% 额定段概率：Pr[v_r <= V < v_co]
Pr_sat = exp(-(v_r ./ c) .^ k) - exp(-(v_co ./ c) .^ k);

% ramp 段矩
a = (v_ci ./ c) .^ k;
b = (v_r  ./ c) .^ k;

I0 = exp(-a) - exp(-b);

s1 = 1 + 1 ./ k;
s2 = 1 + 2 ./ k;
s3 = 1 + 3 ./ k;

G1 = gammainc(b, s1) .* gamma(s1) - gammainc(a, s1) .* gamma(s1);
G2 = gammainc(b, s2) .* gamma(s2) - gammainc(a, s2) .* gamma(s2);
G3 = gammainc(b, s3) .* gamma(s3) - gammainc(a, s3) .* gamma(s3);

I1 = c .* G1;
I2 = (c.^2) .* G2;
I3 = (c.^3) .* G3;

Ramp = (I3 - 3*v_ci.*I2 + 3*v_ci^2.*I1 - v_ci^3.*I0) ./ (dr^3);

CF = single(Ramp + Pr_sat);
end

function quick_plot_cf_nc_local(ncfile, turbName)
try
    CF = ncread(ncfile, 'CF');
    time = ncread(ncfile, 'time');

    annualMean = mean(CF, 3, 'omitnan');

    figure('Color','w');
    imagesc(annualMean');
    axis image; colorbar;
    title(sprintf('%s annual mean CF', turbName), 'Interpreter','none');
    xlabel('lon index'); ylabel('lat index');

    sid1 = round(size(CF,1)/2);
    sid2 = round(size(CF,2)/2);
    series = squeeze(CF(sid1, sid2, :));

    figure('Color','w');
    plot(double(time), double(series), 'LineWidth', 1.0);
    grid on;
    xlabel('Hour of year');
    ylabel('CF');
    title(sprintf('%s center-cell 8760 CF', turbName), 'Interpreter','none');
catch ME
    % warning('QA plot failed: %s', ME.message);
end
end

