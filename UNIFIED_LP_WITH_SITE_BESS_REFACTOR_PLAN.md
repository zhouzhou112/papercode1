# Rev04 统一 LP 重构工程文档：将项目级 ramp smoothing 子 LP 迁移为主 LP 中的格点侧储能与调度约束

## 0. 任务目标

当前 Rev04 项目采用“两阶段”结构：

```text
第一阶段：
对每个海上风电候选格点 / site / turbine package 单独调用 rev04_smooth_project_profile_ramp_lp，
得到 ramp-limited output profile、项目侧 BESS 容量、项目侧弃风。

第二阶段：
主 LP 使用预处理后的固定 profile_MW，通过开发比例 x_i 选择候选包，
并优化省级系统 BESS / VRB / H2、shaped delivery、弃电等。
```

本次重构目标是取消第一阶段的项目级 ramp smoothing 子 LP，将其完整迁移进主 LP。

重构后的模型应成为一个统一的线性规划问题：

```text
统一主 LP 同时决定：
1. 每个候选格点 / package 的风电开发比例 x_i；
2. 每个格点自身配储功率容量 PsiteBESS_i；
3. 每个格点自身配储能量容量 EsiteBESS_i；
4. 每个格点 8760 小时充电、放电、SOC、弃风和并网出力；
5. 省级系统 BESS / VRB / H2 容量与调度；
6. shaped-delivery 交付曲线。
```

本次重构不是把 ramp smoothing 简化为“pgrid <= raw*x + 弃风”，而是要把原项目级子 LP 中的“格点自身储能容量 + 储能运行 + ramp 约束”完整迁移到主 LP。

---

## 1. 总体修改原则

### 1.1 必须保留的原有模型逻辑

除项目级 ramp smoothing 子 LP 的迁移外，以下逻辑必须保持不变：

1. 省份-年份-情景递推逻辑；
2. learning curve 成本递推逻辑；
3. 候选 site / turbine / package 生成逻辑；
4. 开发比例变量 `x_i ∈ [0,1]`；
5. 同一 site 下不同 turbine / package 的互斥约束；
6. 省级系统 BESS / VRB / H2 容量与调度；
7. shaped-delivery 的年度、月度、小时带约束；
8. frontier 模式；
9. diagnostic slack 逻辑；
10. dispatch tie-break 逻辑；
11. Gurobi LP 求解框架；
12. 原有结果字段尽量保持兼容。

### 1.2 必须删除或旁路的逻辑

必须删除或旁路：

```matlab
rev04_smooth_project_profile_ramp_lp(...)
```

不再对每个候选格点 / package 单独求解 ramp smoothing 子 LP。

不得把该子 LP 替换成简单规则平滑函数后继续向主 LP 输入固定 profile。主 LP 必须直接拥有格点级小时调度变量。

### 1.3 本次不应做的事情

本次重构不要做以下事情：

1. 不要把模型改成 MILP；
2. 不要把模型改成 QP；
3. 不要删除原有省级系统储能；
4. 不要删除 shaped-delivery 约束；
5. 不要删除 frontier 模式；
6. 不要只用 `pgrid <= raw*x` 和弃风来近似 ramp；
7. 不要在 `i,t` 双循环中反复 append 超大稀疏矩阵；
8. 不要重写整个项目框架。

---

## 2. 重构后的数学模型

### 2.1 集合

```text
i ∈ I：候选海上风电格点 / site / turbine package
t ∈ T：小时，t = 1,...,8760
m ∈ M：月份，m = 1,...,12
s ∈ S：site
```

---

## 3. 参数

### 3.1 风电格点参数

```text
Cap_i
```

候选包 i 的最大可开发风电容量，单位 MW。

```text
g_{i,t}
```

候选包 i 在小时 t 的原始容量因子。

```text
RawProfile_{i,t} = Cap_i * g_{i,t}
```

候选包 i 在小时 t 的原始可发功率，单位 MW。

```text
RawMWh_i = Σ_t RawProfile_{i,t}
```

候选包 i 的年度原始可发电量。

```text
r_i
```

候选包 i 的最大允许并网爬坡比例，单位 pu/h。

```text
Cwind_i
```

候选包 i 的风电年度化成本。

### 3.2 格点侧储能参数

应从原 `rev04_smooth_project_profile_ramp_lp.m` 及相关配置中迁移参数，包括但不限于：

```text
η_ch_site
η_dis_site
site_bess_power_cost_USD_per_MWyr
site_bess_energy_cost_USD_per_MWhyr
site_bess_vom_USD_per_MWh
site_bess_duration_h
site_bess_duration_min_h
site_bess_duration_max_h
site_bess_power_max_ratio
site_bess_energy_max_ratio
```

如果原子 LP 使用固定时长，则使用：

```text
EsiteBESS_i = duration_site * PsiteBESS_i
```

如果原子 LP 使用时长区间，则使用：

```text
duration_min_site * PsiteBESS_i <= EsiteBESS_i <= duration_max_site * PsiteBESS_i
```

如果原子 LP 有其他 BESS 约束，需要迁移到主 LP，除非它们只是子 LP 求解器参数或缓存参数。

### 3.3 系统层参数

继续使用原主 LP 参数：

```text
Fixed_t
FixedRawMWh
FixedCurtMWh
Etarget
shape_t
Pshape_t = Etarget * shape_t
γ = max_curtailment_frac
系统 BESS / VRB / H2 成本与效率参数
delivery band 参数
frontier 参数
dispatch tie-break 参数
diagnostic slack 参数
```

---

## 4. 决策变量

### 4.1 原有规划变量

```text
x_i ∈ [0,1]
```

候选包 i 的风电开发比例。

### 4.2 新增格点侧并网出力变量

```text
pgrid_{i,t} ≥ 0
```

候选包 i 在小时 t 经过自身储能平滑后的实际并网出力。

### 4.3 新增格点侧储能运行变量

```text
ch_site_{i,t} ≥ 0
dis_site_{i,t} ≥ 0
soc_site_{i,t} ≥ 0
curt_site_{i,t} ≥ 0
```

分别表示候选包 i 在小时 t 的格点侧储能充电、放电、SOC 和项目侧弃风。

### 4.4 新增格点侧储能容量变量

```text
PsiteBESS_i ≥ 0
EsiteBESS_i ≥ 0
```

分别表示候选包 i 的项目侧 / 格点侧储能功率容量和能量容量。

注意：这两个变量是主 LP 的容量扩展变量，不是预先由子 LP 算好的参数。

### 4.5 原有系统变量

继续保留原有主 LP 变量：

```text
Pdel_t
Pcredit_t
CurtSys_t

Bch_t, Bdis_t, BSOC_t, BaddP, BaddE
Vch_t, Vdis_t, VSOC_t, VaddP, VaddE
Hel_t, Hgen_t, HSOC_t, HelAddP, HgenAddP, HAddE
P2H_t, P2HAddP
Econtract
diagnostic slack variables
dispatch tie-break variables
```

具体是否启用 H2、P2H、frontier、slack、tie-break，仍按原配置。

---

## 5. 目标函数

固定目标路径模式下，目标仍为最小化年度化成本：

```text
min
    Σ_i Cwind_i * x_i

  + Σ_i CsiteBESS_P * PsiteBESS_i
  + Σ_i CsiteBESS_E * EsiteBESS_i
  + Σ_i Σ_t CsiteBESS_VOM * dis_site_{i,t}

  + 系统 BESS 容量成本
  + 系统 BESS 运行成本
  + 系统 VRB 容量成本
  + 系统 VRB 运行成本
  + 系统 H2 容量成本
  + 系统 H2 运行成本
  + P2H 相关成本或收益
  + dispatch tie-break 成本
  + diagnostic slack 惩罚成本
```

重要变化：

```text
P.annual_cost_USDyr 不再包含 rev04_smooth_project_profile_ramp_lp 计算出来的 project_bess_annual_cost。
```

应改为：

```text
P.annual_cost_USDyr = P.wind_annual_cost_USDyr
```

项目侧 BESS 成本由主 LP 中的 `PsiteBESS_i` 和 `EsiteBESS_i` 决定。

frontier 模式仍然保持原逻辑：

```text
max Econtract
```

并保留原有工程成本阈值约束。此时工程成本表达式中也必须包含格点侧 BESS 容量成本和运行成本。

---

## 6. 新增和修改后的约束

### 6.1 格点侧风电-储能-弃风-并网能量平衡

对每个候选包 i、小时 t：

```text
pgrid_{i,t}
+ ch_site_{i,t}
+ curt_site_{i,t}
- dis_site_{i,t}
= RawProfile_{i,t} * x_i
```

等价解释：

```text
原始风电可发出力 + 储能放电
= 并网出力 + 储能充电 + 弃风
```

这是迁移原项目级 ramp smoothing 子 LP 的核心约束。

注意：有了格点侧储能之后，不能再使用 `pgrid <= RawProfile*x` 作为主要资源约束，因为储能放电时 `pgrid` 可以高于当前小时原始风电出力。

### 6.2 格点侧储能 SOC 约束

对每个候选包 i、小时 t：

```text
soc_site_{i,t}
=
soc_site_{i,t-1}
+ η_ch_site * ch_site_{i,t}
- dis_site_{i,t} / η_dis_site
```

SOC closure 方式必须参考原 `rev04_smooth_project_profile_ramp_lp.m`。

如果原子 LP 使用年度循环，则迁移为：

```text
soc_site_{i,8760} = soc_site_{i,0}
```

如果原子 LP 使用日循环、周循环、固定初值或其他 closure 方式，应保持一致。

### 6.3 格点侧储能功率约束

```text
0 <= ch_site_{i,t} <= PsiteBESS_i
```

```text
0 <= dis_site_{i,t} <= PsiteBESS_i
```

### 6.4 格点侧储能能量约束

```text
0 <= soc_site_{i,t} <= EsiteBESS_i
```

### 6.5 格点侧储能时长约束

如果原子 LP 使用固定时长：

```text
EsiteBESS_i = duration_site * PsiteBESS_i
```

如果使用时长区间：

```text
duration_min_site * PsiteBESS_i <= EsiteBESS_i
```

```text
EsiteBESS_i <= duration_max_site * PsiteBESS_i
```

### 6.6 格点侧储能与风电开发容量联动

为避免 `x_i = 0` 时建设无意义的格点侧储能，增加：

```text
PsiteBESS_i <= site_bess_power_max_ratio * Cap_i * x_i
```

```text
EsiteBESS_i <= site_bess_energy_max_ratio * Cap_i * x_i
```

若原子 LP 中已有等价上限，应迁移原逻辑。若没有，第一版建议采用配置参数，例如：

```text
site_bess_power_max_ratio = 1.0
site_bess_energy_max_ratio = site_bess_duration_h * site_bess_power_max_ratio
```

该约束只用于容量联动和数值稳定，不应改变主模型其他逻辑。

### 6.7 格点并网 ramp 约束

对每个候选包 i、小时 t = 2,...,T：

```text
pgrid_{i,t} - pgrid_{i,t-1}
<= r_i * Cap_i * x_i
```

```text
pgrid_{i,t-1} - pgrid_{i,t}
<= r_i * Cap_i * x_i
```

等价于：

```text
|pgrid_{i,t} - pgrid_{i,t-1}| <= r_i * Cap_i * x_i
```

注意：ramp 约束作用于经过格点侧储能平滑后的并网出力 `pgrid`，而不是作用于原始风电出力。

不要使用：

```text
[P(t)-P(t-1)] / P(t) <= r
```

应使用已开发容量作为基准：

```text
r_i * Cap_i * x_i
```

是否添加首尾小时 ramp closure，应参考原 `rev04_smooth_project_profile_ramp_lp.m`。如果原子 LP 未强制年度首尾 ramp，则第一版也不强制。

### 6.8 格点并网容量上界

需要检查原 `rev04_smooth_project_profile_ramp_lp.m` 中是否限制 `output_pu <= 1`。

如果原子 LP 限制并网输出不超过风电开发容量，则加入：

```text
pgrid_{i,t} <= Cap_i * x_i
```

这是推荐的默认做法，表示储能只用于平滑，不用于提高场站最大并网容量。

如果原子 LP 允许储能叠加送出，则可使用：

```text
pgrid_{i,t} <= Cap_i * x_i + PsiteBESS_i
```

但第一版建议优先复现原子 LP 的输出上界逻辑。

### 6.9 主系统小时电力平衡

当前主 LP 使用：

```text
Fixed_t + Σ_i Pprofile_{i,t} * x_i
```

作为新老风电总供给。

重构后必须改为：

```text
Fixed_t + Σ_i pgrid_{i,t}
```

系统平衡约束为：

```text
Pdel_t
+ CurtSys_t
+ Bch_t - Bdis_t
+ Vch_t - Vdis_t
+ Hel_t - Hgen_t
+ P2H_t
=
Fixed_t + Σ_i pgrid_{i,t}
```

符号方向按照原 `rev04_solve_core_lp.m` 的矩阵写法保持一致即可。

### 6.10 年度弃电比例约束

有了显式格点侧弃风变量后，年度总弃电为：

```text
TotalCurt
=
FixedCurtMWh
+ Σ_t CurtSys_t
+ Σ_i Σ_t curt_site_{i,t}
```

年度原始可发电量为：

```text
TotalRaw
=
FixedRawMWh
+ Σ_i RawMWh_i * x_i
```

弃电比例约束：

```text
TotalCurt <= γ * TotalRaw
```

整理为标准线性不等式：

```text
Σ_t CurtSys_t
+ Σ_i Σ_t curt_site_{i,t}
- γ * Σ_i RawMWh_i * x_i
<=
γ * FixedRawMWh - FixedCurtMWh
```

注意：不要再用 `RawProfile*x - pgrid` 表示弃风，因为 `pgrid` 包含储能放电，某些小时可能高于当前小时原始风电出力。

### 6.11 同一 site 下不同机型 / package 互斥约束

保留原约束：

```text
Σ_{i ∈ site(s)} x_i <= 1 - used_frac_s
```

不做改变。

### 6.12 系统 BESS / VRB / H2 约束

原有省级系统储能约束全部保留，包括：

```text
SOC_t = SOC_{t-1} + η_ch * charge_t - discharge_t / η_dis
charge_t <= existing_power + added_power
discharge_t <= existing_power + added_power
SOC_t <= existing_energy + added_energy
duration_min * P <= E <= duration_max * P
```

格点侧储能与省级系统储能是两层不同储能：

```text
格点侧储能：负责单个海上风电格点 / package 的并网 ramp 平滑；
省级系统储能：负责系统 shaped delivery、负荷跟随、系统充放电调节。
```

不要删除或合并二者。

---

## 7. 文件级修改方案

### 7.1 修改文件：`01_core_code/rev04_build_site_packages.m`

#### 7.1.1 取消 ramp 子 LP

删除或旁路：

```matlab
sm = rev04_smooth_project_profile_ramp_lp(...)
```

以及与 ramp 子 LP 相关的缓存逻辑：

```matlab
ramp_smooth_cache
disk_cache_enable
cache_key
cache_file
sm.output_pu
sm.curt_pu
sm.P_bess_pu
sm.E_bess_puh
```

#### 7.1.2 保留候选包生成

继续保留：

```matlab
site_idx
available_turbines
cap = I.wind.capMax_MW_year(si,ti,iy)
raw_pu = squeeze(raw_profiles(si,ti,:))
wind_cost = I.wind.C_wind_annual_year_USDyr(si,ti,iy)
ramp_limit = rev04_project_ramp_limit(...)
```

#### 7.1.3 输出字段调整

每个候选包应写入：

```matlab
cap_MW(end+1,1) = cap;
raw_MWh(end+1,1) = cap * sum(raw_pu);
wind_annual_cost_USDyr(end+1,1) = wind_cost;
annual_cost_USDyr(end+1,1) = wind_cost;

raw_profile_cells{end+1,1} = single(cap * raw_pu);
profile_cells{end+1,1} = single(cap * raw_pu);  % 仅兼容旧输出，不再作为固定调度使用

ramp_limit_pu_per_h(end+1,1) = ramp_limit;
```

项目级预优化相关字段置零或标记为 unified LP：

```matlab
project_curt_MWh(end+1,1) = 0;
project_bess_annual_cost_USDyr(end+1,1) = 0;
package_P_MW(end+1,1) = 0;
package_E_MWh(end+1,1) = 0;

post_ramp_max(end+1,1) = NaN;
post_ramp_p95(end+1,1) = NaN;
smooth_status(end+1,1) = "unified_lp";
```

保留原始 ramp 统计量用于诊断：

```matlab
raw_ramp = abs(diff(raw_pu));
raw_ramp_p50 = prctile(raw_ramp, 50);
raw_ramp_p85 = prctile(raw_ramp, 85);
raw_ramp_p90 = prctile(raw_ramp, 90);
raw_ramp_p95 = prctile(raw_ramp, 95);
```

#### 7.1.4 输出结构要求

确保 `P` 至少包含：

```matlab
P.profile_MW
P.raw_profile_MW
P.site_idx
P.turbine_idx
P.package_idx
P.cap_MW
P.raw_MWh
P.project_curt_MWh
P.annual_cost_USDyr
P.wind_annual_cost_USDyr
P.project_bess_annual_cost_USDyr
P.project_bess_P_MW
P.project_bess_E_MWh
P.ramp_limit_pu_per_h
P.raw_ramp_p50
P.raw_ramp_p85
P.raw_ramp_p90
P.raw_ramp_p95
P.post_ramp_max
P.post_ramp_p95
P.smooth_status
P.rdu_id
P.area_dev_km2
P.density_MW_per_km2
P.site_rows
P.site_remaining_frac
P.n
```

其中：

```matlab
P.profile_MW = P.raw_profile_MW
```

只是为了兼容旧字段，不应再在主 LP 电力平衡中作为固定调度曲线使用。

### 7.2 修改文件：`01_core_code/rev04_solve_core_lp.m`

这是本次修改的核心文件。

#### 7.2.1 新增变量索引

在原有：

```matlab
idx.x = alloc(P.n);
```

之后新增：

```matlab
idx.pgrid = alloc(P.n * T);
idx.site_ch = alloc(P.n * T);
idx.site_dis = alloc(P.n * T);
idx.site_soc = alloc(P.n * T);
idx.site_curt = alloc(P.n * T);
idx.site_bess_P = alloc(P.n);
idx.site_bess_E = alloc(P.n);
```

建议统一使用以下展开方式：

```matlab
pgrid_mat    = reshape(z(idx.pgrid),    T, P.n);
site_ch_mat  = reshape(z(idx.site_ch),  T, P.n);
site_dis_mat = reshape(z(idx.site_dis), T, P.n);
site_soc_mat = reshape(z(idx.site_soc), T, P.n);
site_curt_mat= reshape(z(idx.site_curt),T, P.n);
```

即变量顺序为：

```text
[p(:,1); p(:,2); ...; p(:,N)]
```

当 `P.n == 0` 时，上述变量长度为 0，主 LP 应仍可运行。

#### 7.2.2 变量上下界

所有新增小时变量下界为 0：

```matlab
lb(idx.pgrid) = 0;
lb(idx.site_ch) = 0;
lb(idx.site_dis) = 0;
lb(idx.site_soc) = 0;
lb(idx.site_curt) = 0;
lb(idx.site_bess_P) = 0;
lb(idx.site_bess_E) = 0;
```

上界一般保持 `inf`，由约束控制。

#### 7.2.3 目标函数新增格点侧储能成本

在目标函数中加入：

```matlab
f(idx.site_bess_P) = site_bess_power_cost_USD_per_MWyr;
f(idx.site_bess_E) = site_bess_energy_cost_USD_per_MWhyr;
f(idx.site_dis) = site_bess_vom_USD_per_MWh;
```

其中成本参数应从原项目级 BESS smoothing 配置或系统 BESS 成本配置中读取，保持原项目侧 BESS 的成本口径。

同时确保：

```matlab
f(idx.x) = P.annual_cost_USDyr;
```

此时 `P.annual_cost_USDyr` 应等于纯风电年度化成本，不再包含项目侧 BESS 预优化成本。

frontier 模式下，工程成本阈值表达式也必须包括：

```matlab
site_bess_power_cost * site_bess_P
site_bess_energy_cost * site_bess_E
site_bess_vom * site_dis
```

#### 7.2.4 删除主平衡中固定 profile 乘 x 的写法

原主 LP 小时平衡中如果存在：

```matlab
Aeq(:,idx.x) = -sparse(double(P.profile_MW));
```

必须删除。

替换为对 `idx.pgrid` 的小时聚合：

```matlab
% fixed_profile + sum_i pgrid(t,i) enters system balance
```

若原平衡矩阵符号为供给项负号，则应构造：

```matlab
rows = repmat((1:T)', P.n, 1);
cols = idx.pgrid(:);
vals = -ones(P.n*T, 1);
Aeq = Aeq + sparse(rows, cols, vals, T, nvar);
```

符号应与原 `P.profile_MW*x` 在平衡中的符号保持一致。

#### 7.2.5 新增格点侧能量平衡等式

对每个 i,t 添加：

```text
pgrid_{i,t}
+ site_ch_{i,t}
+ site_curt_{i,t}
- site_dis_{i,t}
- RawProfile_{i,t} * x_i
= 0
```

矩阵形式：

```text
+1 * pgrid
+1 * site_ch
+1 * site_curt
-1 * site_dis
-RawProfile(t,i) * x_i
= 0
```

该等式行数为：

```text
P.n * T
```

必须使用稀疏矩阵一次性构造。

#### 7.2.6 新增格点侧 SOC 等式

对每个 i,t 添加：

```text
site_soc_{i,t}
- site_soc_{i,t-1}
- η_ch_site * site_ch_{i,t}
+ site_dis_{i,t} / η_dis_site
= 0
```

SOC closure 方式必须参考原 `rev04_smooth_project_profile_ramp_lp.m`。

如果原子 LP 年度循环，则对 t=1 使用上一时刻为 t=T：

```text
soc_{i,1} - soc_{i,T} - η_ch ch_{i,1} + dis_{i,1}/η_dis = 0
```

如果原子 LP 使用固定初值或其他 closure，则迁移原逻辑。

#### 7.2.7 新增格点侧储能功率不等式

对每个 i,t：

```text
site_ch_{i,t} - PsiteBESS_i <= 0
```

```text
site_dis_{i,t} - PsiteBESS_i <= 0
```

#### 7.2.8 新增格点侧储能能量不等式

对每个 i,t：

```text
site_soc_{i,t} - EsiteBESS_i <= 0
```

#### 7.2.9 新增格点侧储能时长约束

若固定时长：

```text
EsiteBESS_i - duration_site * PsiteBESS_i = 0
```

若时长区间：

```text
duration_min_site * PsiteBESS_i - EsiteBESS_i <= 0
```

```text
EsiteBESS_i - duration_max_site * PsiteBESS_i <= 0
```

#### 7.2.10 新增格点侧储能与风电开发容量联动约束

```text
PsiteBESS_i - site_bess_power_max_ratio * Cap_i * x_i <= 0
```

```text
EsiteBESS_i - site_bess_energy_max_ratio * Cap_i * x_i <= 0
```

#### 7.2.11 新增格点并网 ramp 约束

对每个 i,t=2,...,T：

```text
pgrid_{i,t} - pgrid_{i,t-1} - r_i * Cap_i * x_i <= 0
```

```text
pgrid_{i,t-1} - pgrid_{i,t} - r_i * Cap_i * x_i <= 0
```

如原子 LP 有年度首尾 ramp，增加 t=1 与 t=T 的首尾约束；否则不加。

#### 7.2.12 新增格点并网容量约束

默认建议添加：

```text
pgrid_{i,t} - Cap_i * x_i <= 0
```

即：

```text
pgrid_{i,t} <= Cap_i * x_i
```

这表示项目侧储能只用于平滑，不扩大场站最大并网容量。

如果检查原 `rev04_smooth_project_profile_ramp_lp.m` 后发现其允许 output 超过 1 pu，则改为：

```text
pgrid_{i,t} <= Cap_i * x_i + PsiteBESS_i
```

第一版应优先复现原子 LP 的输出上界逻辑。

#### 7.2.13 修改年度弃电约束

原约束若使用：

```matlab
P.project_curt_MWh
```

必须改为显式格点侧弃风变量：

```text
Σ_t CurtSys_t
+ Σ_i Σ_t curt_site_{i,t}
- γ * Σ_i RawMWh_i * x_i
<=
γ * state.fixed_raw_MWh - state.fixed_project_curt_MWh
```

不要使用：

```text
RawProfile*x - pgrid
```

作为弃风，因为 `pgrid` 已经包含项目侧储能放电。

#### 7.2.14 修改结果输出

在 `package_result` 或等价结果打包函数中新增：

```matlab
out.pgrid_MW
out.site_ch_MW
out.site_dis_MW
out.site_soc_MWh
out.site_curt_MW
out.site_bess_P_add_MW
out.site_bess_E_add_MWh
out.grid_dispatch_profile_MW
out.grid_dispatch_MWh
out.site_curt_MWh
out.site_bess_annual_cost_USDyr
out.grid_ramp_max_MW_per_h
out.grid_ramp_allowed_MW_per_h
out.grid_ramp_violation_max_MW
```

建议：

```matlab
pgrid_mat = reshape(zv(idx.pgrid), T, P.n);
site_ch_mat = reshape(zv(idx.site_ch), T, P.n);
site_dis_mat = reshape(zv(idx.site_dis), T, P.n);
site_soc_mat = reshape(zv(idx.site_soc), T, P.n);
site_curt_mat = reshape(zv(idx.site_curt), T, P.n);

out.pgrid_MW = pgrid_mat;
out.site_ch_MW = site_ch_mat;
out.site_dis_MW = site_dis_mat;
out.site_soc_MWh = site_soc_mat;
out.site_curt_MW = site_curt_mat;

out.site_bess_P_add_MW = zv(idx.site_bess_P);
out.site_bess_E_add_MWh = zv(idx.site_bess_E);

out.grid_dispatch_profile_MW = sum(pgrid_mat, 2);
out.grid_dispatch_MWh = sum(out.grid_dispatch_profile_MW);

out.site_curt_MWh_by_pkg = sum(site_curt_mat, 1)';
out.site_curt_MWh = sum(out.site_curt_MWh_by_pkg);
```

旧字段可兼容：

```matlab
out.project_output_profile_MW = fixed_profile + out.grid_dispatch_profile_MW;
out.project_curt_MWh = state.fixed_project_curt_MWh + out.site_curt_MWh;
out.project_bess_P_add_MW = sum(out.site_bess_P_add_MW);
out.project_bess_E_add_MWh = sum(out.site_bess_E_add_MWh);
```

### 7.3 修改资产递推 / 状态更新函数

如果项目有类似：

```matlab
rev04_update_asset_state
```

或其他年度递推函数，需要同步修改。

原逻辑可能使用：

```matlab
P.profile_MW * out.x
P.project_curt_MWh' * out.x
P.project_bess_P_MW' * out.x
P.project_bess_E_MWh' * out.x
```

重构后应使用主 LP 优化结果：

```matlab
sum(out.pgrid_MW, 2)
sum(out.site_curt_MW, "all")
sum(out.site_bess_P_add_MW)
sum(out.site_bess_E_add_MWh)
```

即：

```text
新增资产固定出力 profile：来自本年优化得到的 pgrid_MW；
新增项目侧弃风：来自本年优化得到的 site_curt_MW；
新增项目侧储能容量：来自本年优化得到的 site_bess_P / site_bess_E。
```

如果原模型在后续年份把已建资产作为 fixed_profile 处理，则继续保持这种递推方式；只需要把固定 profile 的来源从 `P.profile_MW*x` 改为 `sum_i pgrid(i,t)`。

---

## 8. 稀疏矩阵实现要求

本次新增变量与约束很多，必须使用稀疏矩阵 triplet 或 block sparse 方式构造。

禁止使用：

```matlab
for i = 1:P.n
    for t = 1:T
        A = [A; row];
    end
end
```

应使用：

```matlab
sparse(row_index, col_index, value, nrow, nvar)
```

或分块构造后一次性 append。

---

## 9. 验收测试

### 9.1 小规模测试

先设置：

```matlab
cfg.screen.max_packages_per_province_year = 10 或 20;
cfg.run.verbose = true;
cfg.solver.output_flag = 1;
```

运行一个省、一个年份、一个情景。

### 9.2 必须通过的检查

#### 检查 1：不再调用子 LP

运行过程中不应再调用：

```matlab
rev04_smooth_project_profile_ramp_lp
```

#### 检查 2：模型仍为 LP

Gurobi 模型不应包含 binary、integer 或 quadratic objective。

#### 检查 3：格点侧能量平衡

检查：

```text
pgrid + site_ch + site_curt - site_dis - raw_profile*x
```

最大绝对残差应接近 0。

#### 检查 4：格点侧 SOC

检查每个格点 SOC 递推残差接近 0。

#### 检查 5：格点侧储能容量

检查：

```text
site_ch <= PsiteBESS
site_dis <= PsiteBESS
site_soc <= EsiteBESS
```

最大违反量接近 0。

#### 检查 6：格点并网 ramp

检查：

```text
abs(diff(pgrid(:,i))) <= ramp_i * Cap_i * x_i
```

最大违反量接近 0。

#### 检查 7：格点并网容量

若采用 `pgrid <= Cap*x`，检查其最大违反量接近 0。

#### 检查 8：主系统小时平衡

检查主平衡残差接近 0。

#### 检查 9：年度弃电核算

检查：

```text
TotalCurt =
fixed_project_curt
+ sum(system_curt)
+ sum(site_curt)
```

且满足：

```text
TotalCurt <= gamma * TotalRaw
```

#### 检查 10：原有 shaped-delivery 约束

年度、月度、小时带约束仍应满足。

---

## 10. 最终完成标准

修改完成后，项目应满足：

1. 主流程不再执行 `rev04_smooth_project_profile_ramp_lp`；
2. 主 LP 新增格点侧 `pgrid/ch/dis/soc/curt/PsiteBESS/EsiteBESS` 变量；
3. 主 LP 中显式表达格点侧风电-储能-弃风-并网能量平衡；
4. 主 LP 中显式表达格点侧 BESS SOC；
5. 主 LP 中显式表达格点侧并网 ramp 约束；
6. 主 LP 中显式表达格点侧 BESS 容量成本；
7. 主系统平衡使用 `sum_i pgrid(i,t)`，不再使用 `P.profile_MW*x`；
8. 年度弃电约束使用显式 `site_curt`；
9. 原有省级系统储能、delivery band、frontier、learning、site 互斥逻辑保持不变；
10. 模型仍为 LP。

---

## 11. 一句话任务定义

请将 Rev04 当前“两阶段：项目级 ramp smoothing 子 LP + 主 LP 选择固定 profile”的结构，重构为“统一主 LP：主 LP 同时优化候选格点风电开发比例、格点侧储能容量、格点侧储能 8760 小时运行、格点并网出力、省级系统储能和 shaped delivery”的容量扩展 + 小时调度 LP。除该迁移外，不改变原有模型的主要研究逻辑。
