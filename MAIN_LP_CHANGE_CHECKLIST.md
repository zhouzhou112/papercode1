# 主 LP 模型改动核对稿

## 1. 当前主 LP 的核心问题

当前主 LP 中，新建风电进入系统平衡的方式是：

```text
Σ_i P.profile_MW(t,i) * x_i
```

其中 `P.profile_MW` 已经是每个候选格点提前经过 `rev04_smooth_project_profile_ramp_lp` 处理后的固定曲线。

因此当前主 LP 并没有真正优化：

```text
每个格点每小时出多少；
每个格点自身储能建多少；
每个格点自身储能如何充放电；
每个格点如何通过储能满足 ramp。
```

本次改动应把这一套项目级逻辑迁入主 LP。

---

## 2. 主 LP 新增变量

假设候选包数为 `N = P.n`，小时数为 `T = 8760`。

### 2.1 原有变量保留

```text
x_i
Pdel_t
Pcredit_t
CurtSys_t
系统 BESS 变量
系统 VRB 变量
系统 H2 变量
P2H 变量
frontier 变量
slack 变量
tie-break 变量
```

### 2.2 新增格点侧变量

新增：

```text
pgrid_{i,t}
```

格点经过自身储能平滑后的并网出力。

```text
ch_site_{i,t}
```

格点侧储能充电。

```text
dis_site_{i,t}
```

格点侧储能放电。

```text
soc_site_{i,t}
```

格点侧储能 SOC。

```text
curt_site_{i,t}
```

格点侧弃风。

```text
PsiteBESS_i
```

格点侧储能功率容量。

```text
EsiteBESS_i
```

格点侧储能能量容量。

### 2.3 变量索引建议

在 `rev04_solve_core_lp.m` 中：

```matlab
idx.x = alloc(P.n);

idx.pgrid = alloc(P.n * T);
idx.site_ch = alloc(P.n * T);
idx.site_dis = alloc(P.n * T);
idx.site_soc = alloc(P.n * T);
idx.site_curt = alloc(P.n * T);

idx.site_bess_P = alloc(P.n);
idx.site_bess_E = alloc(P.n);
```

展开方式统一为：

```matlab
pgrid_mat = reshape(z(idx.pgrid), T, P.n);
```

即每个候选包连续存放 8760 小时。

---

## 3. 目标函数改动

### 3.1 原有风电成本

保留：

```text
Σ_i Cwind_i * x_i
```

但此时：

```text
Cwind_i = 纯风电年度化成本
```

不再包含项目级 BESS 预优化成本。

### 3.2 新增格点侧 BESS 成本

新增：

```text
Σ_i CsiteP * PsiteBESS_i
+ Σ_i CsiteE * EsiteBESS_i
+ Σ_i Σ_t CsiteVOM * dis_site_{i,t}
```

对应代码：

```matlab
f(idx.site_bess_P) = CsiteP;
f(idx.site_bess_E) = CsiteE;
f(idx.site_dis) = CsiteVOM;
```

### 3.3 系统层成本不变

以下成本保留：

```text
系统 BESS 成本
系统 VRB 成本
系统 H2 成本
P2H 成本或收益
dispatch tie-break 成本
diagnostic slack 成本
```

### 3.4 frontier 模式

如果 frontier 模式把工程成本放进成本阈值约束，则该成本表达式中也必须加入：

```text
CsiteP * PsiteBESS
CsiteE * EsiteBESS
CsiteVOM * dis_site
```

---

## 4. 主系统小时平衡改动

### 4.1 删除旧写法

旧系统平衡中应删除：

```matlab
Aeq(:, idx.x) = -P.profile_MW
```

或任何等价的：

```text
Σ_i P.profile_MW(t,i) * x_i
```

### 4.2 替换为新写法

新系统平衡使用：

```text
Σ_i pgrid_{i,t}
```

完整形式为：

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

如果原矩阵中供给项是负号，则 `pgrid` 也用负号，保持与旧 `P.profile_MW*x` 完全一致的符号。

---

## 5. 新增格点侧能量平衡

这是最重要的新增等式。

对每个 `i,t`：

```text
pgrid_{i,t}
+ ch_site_{i,t}
+ curt_site_{i,t}
- dis_site_{i,t}
= RawProfile_{i,t} * x_i
```

矩阵形式：

```text
+1 * pgrid
+1 * ch_site
+1 * curt_site
-1 * dis_site
-RawProfile(t,i) * x_i
= 0
```

解释：

```text
原始风电可发出力 + 储能放电
= 并网出力 + 储能充电 + 弃风
```

这个约束替代旧的项目级子 LP 中的风电-储能-弃风平衡。

---

## 6. 新增格点侧 SOC 约束

对每个 `i,t`：

```text
soc_site_{i,t}
=
soc_site_{i,t-1}
+ η_ch_site * ch_site_{i,t}
- dis_site_{i,t} / η_dis_site
```

等价矩阵形式：

```text
soc_site_{i,t}
- soc_site_{i,t-1}
- η_ch_site * ch_site_{i,t}
+ dis_site_{i,t} / η_dis_site
= 0
```

SOC closure 应复现原 `rev04_smooth_project_profile_ramp_lp.m`。

如果原子 LP 年度循环，则：

```text
soc_site_{i,1} 使用 soc_site_{i,T} 作为上一时刻
```

如果原子 LP 使用固定初值，则照搬固定初值逻辑。

---

## 7. 新增格点侧储能容量约束

### 7.1 功率约束

```text
ch_site_{i,t} <= PsiteBESS_i
```

```text
dis_site_{i,t} <= PsiteBESS_i
```

### 7.2 能量约束

```text
soc_site_{i,t} <= EsiteBESS_i
```

### 7.3 时长约束

固定时长：

```text
EsiteBESS_i = duration_site * PsiteBESS_i
```

或时长区间：

```text
duration_min_site * PsiteBESS_i <= EsiteBESS_i
```

```text
EsiteBESS_i <= duration_max_site * PsiteBESS_i
```

### 7.4 与风电开发容量联动

```text
PsiteBESS_i <= max_power_ratio_site * Cap_i * x_i
```

```text
EsiteBESS_i <= max_energy_ratio_site * Cap_i * x_i
```

这保证 `x_i=0` 时不会建设格点侧储能。

---

## 8. 新增格点并网 ramp 约束

对每个 `i,t=2,...,T`：

```text
pgrid_{i,t} - pgrid_{i,t-1}
<= r_i * Cap_i * x_i
```

```text
pgrid_{i,t-1} - pgrid_{i,t}
<= r_i * Cap_i * x_i
```

即：

```text
|pgrid_{i,t} - pgrid_{i,t-1}| <= r_i * Cap_i * x_i
```

注意：

```text
ramp 约束作用于 pgrid，不是 raw wind。
```

因为 `pgrid` 已经是格点侧储能平滑后的并网出力。

---

## 9. 新增格点并网容量约束

如果原子 LP 限制输出不超过风电开发容量，则加入：

```text
pgrid_{i,t} <= Cap_i * x_i
```

这是推荐默认做法。

如果原子 LP 允许储能叠加送出，则改为：

```text
pgrid_{i,t} <= Cap_i * x_i + PsiteBESS_i
```

你需要重点检查原 `rev04_smooth_project_profile_ramp_lp.m` 对 output 的上界设置。

---

## 10. 年度弃电约束改动

### 10.1 旧逻辑

旧逻辑使用预先计算的：

```text
P.project_curt_MWh
```

### 10.2 新逻辑

现在弃风是主 LP 的显式变量：

```text
curt_site_{i,t}
```

年度弃电为：

```text
FixedCurtMWh
+ Σ_t CurtSys_t
+ Σ_i Σ_t curt_site_{i,t}
```

年度原始可发电量为：

```text
FixedRawMWh
+ Σ_i RawMWh_i * x_i
```

弃电比例约束：

```text
FixedCurtMWh
+ Σ_t CurtSys_t
+ Σ_i Σ_t curt_site_{i,t}
<=
γ * (FixedRawMWh + Σ_i RawMWh_i * x_i)
```

整理后：

```text
Σ_t CurtSys_t
+ Σ_i Σ_t curt_site_{i,t}
- γ * Σ_i RawMWh_i * x_i
<=
γ * FixedRawMWh - FixedCurtMWh
```

注意：这里不能用 `RawProfile*x - pgrid` 算弃风，因为 `pgrid` 受储能放电影响。

---

## 11. `rev04_build_site_packages.m` 应如何改

该文件不再负责求项目级 BESS。

### 11.1 删除

```text
rev04_smooth_project_profile_ramp_lp
ramp smoothing cache
sm.output_pu
sm.curt_pu
sm.P_bess_pu
sm.E_bess_puh
```

### 11.2 保留

```text
raw_pu
cap_MW
raw_profile_MW
raw_MWh
wind_annual_cost
ramp_limit_pu_per_h
site metadata
turbine metadata
screening logic
```

### 11.3 字段设置

```text
P.raw_profile_MW = cap * raw_pu
P.profile_MW = P.raw_profile_MW 仅为兼容旧字段
P.annual_cost_USDyr = P.wind_annual_cost_USDyr
P.project_curt_MWh = 0
P.project_bess_P_MW = 0
P.project_bess_E_MWh = 0
P.project_bess_annual_cost_USDyr = 0
P.smooth_status = "unified_lp"
```

---

## 12. 结果输出应增加什么

新增输出：

```text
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
out.grid_ramp_violation_max_MW
```

旧字段兼容：

```text
out.project_output_profile_MW = fixed_profile + sum_i pgrid(i,t)
out.project_curt_MWh = fixed_project_curt + sum_i,t curt_site(i,t)
out.project_bess_P_add_MW = sum_i PsiteBESS_i
out.project_bess_E_add_MWh = sum_i EsiteBESS_i
```

---

## 13. 年度递推 / fixed asset 状态更新要检查

如果路径模型中后续年份使用前一年新增资产作为 fixed asset，则原逻辑可能使用：

```text
P.profile_MW * x
P.project_curt_MWh * x
P.project_bess_P_MW * x
P.project_bess_E_MWh * x
```

重构后应改成：

```text
sum_i out.pgrid_MW(:,i)
sum_i,t out.site_curt_MW
sum_i out.site_bess_P_add_MW
sum_i out.site_bess_E_add_MWh
```

即新建项目的固定出力、弃风和项目侧储能容量来自主 LP 优化结果，而不是来自预平滑 profile。

---

## 14. 最小正确版本必须满足

你检查 Codex 修改时，至少确认以下十点：

1. 主流程不再调用 `rev04_smooth_project_profile_ramp_lp`；
2. `rev04_build_site_packages` 只返回 raw profile 和候选包元数据；
3. `rev04_solve_core_lp` 新增 `pgrid/site_ch/site_dis/site_soc/site_curt/site_bess_P/site_bess_E`；
4. 主系统平衡使用 `sum_i pgrid(i,t)`；
5. 新增格点风电-储能-弃风-并网平衡；
6. 新增格点侧 SOC 约束；
7. 新增格点侧储能容量约束；
8. 新增格点并网 ramp 约束；
9. 年度弃电约束使用 `site_curt`；
10. 目标函数中加入格点侧 BESS 容量和运行成本。

---

## 15. 你要重点防止的错误版本

### 错误版本 1：只加 `pgrid <= raw*x`

这是错误的，因为它只能靠弃风限 ramp，不能表达格点自身储能。

### 错误版本 2：仍然提前生成平滑 profile

这也是错误的，因为主 LP 仍然没有优化格点侧储能运行。

### 错误版本 3：把格点储能合并到省级系统储能

这也是错误的，因为原模型中的项目侧 BESS 是为了平滑单个格点并网出力；省级系统储能是为了系统 shaped delivery，二者不是同一层。

### 错误版本 4：目标函数忘记加格点侧 BESS 成本

这会导致模型免费建设格点侧储能，结果无意义。

### 错误版本 5：弃电还用 `raw*x - pgrid`

这在有储能放电时不成立，必须使用显式 `site_curt`。

---

## 16. 主 LP 改动一句话总结

主 LP 应从：

```text
选择固定的 ramp-limited profile：
Fixed_t + Σ_i Pprofile_{i,t} * x_i
```

改成：

```text
同时优化格点风电、格点侧储能和格点并网出力：
Fixed_t + Σ_i pgrid_{i,t}
```

并用以下约束定义 `pgrid`：

```text
pgrid + ch_site + curt_site - dis_site = RawProfile * x
soc_site(t) = soc_site(t-1) + η_ch * ch_site - dis_site / η_dis
ch_site <= PsiteBESS
dis_site <= PsiteBESS
soc_site <= EsiteBESS
|pgrid(t)-pgrid(t-1)| <= r * Cap * x
```
