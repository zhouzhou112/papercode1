function [state, replace_add] = rev04_apply_replacements(state, cost, year, cfg)
% Keep wind RDU vintages active through 2050; replace storage at lifetime.

% A wind-retirement switch is retained for post-2050 extensions, but the
% current 2025-2050 planning horizon does not release or redevelop RDU shares.
replace_add = zero_replacement_additions();
keep=true(1,numel(state.wind_cohorts));
for i=1:numel(state.wind_cohorts)
    q=state.wind_cohorts(i);
    if cfg.wind.retire_within_horizon && year-q.build_year>=cfg.wind.life_year
        keep(i)=false;
    elseif year-q.project_bess_replace_year>=cfg.storage.bess.life_year
        state.wind_cohorts(i).project_bess_replace_year=year;
        state.wind_cohorts(i).project_bess_annual_cost_USDyr= ...
            q.project_bess_P_MW*cost.bess.power_annual_USD_per_MWyr+q.project_bess_E_MWh*cost.bess.energy_annual_USD_per_MWhyr;
        replace_add.BESS_power_MW = replace_add.BESS_power_MW + q.project_bess_P_MW;
        replace_add.BESS_energy_MWh = replace_add.BESS_energy_MWh + q.project_bess_E_MWh;
    end
end
state.wind_cohorts=state.wind_cohorts(keep);
state=rev04_refresh_rdu_state(state);

[state.bess.cohorts,state.bess.annual_cost_USDyr,bess_add]=renew_pe(state.bess.cohorts,cost.bess,year,cfg.storage.bess.life_year, ...
    'BESS_power_MW','BESS_energy_MWh');
[state.vrb.cohorts,state.vrb.annual_cost_USDyr,vrb_add]=renew_pe(state.vrb.cohorts,cost.vrb,year,cfg.storage.vrb.life_year, ...
    'VRB_power_MW','VRB_energy_MWh');
replace_add=sum_replacement_additions(replace_add,bess_add);
replace_add=sum_replacement_additions(replace_add,vrb_add);
total=0;
for i=1:numel(state.h2.cohorts)
    if year-state.h2.cohorts(i).build_year>=cfg.storage.h2.life_year
        state.h2.cohorts(i).build_year=year; q=state.h2.cohorts(i);
        state.h2.cohorts(i).annual_cost_USDyr=q.el_P_MW*cost.h2.electrolyzer_annual_USD_per_MWyr+ ...
            q.gen_P_MW*cost.h2.generator_annual_USD_per_MWyr+q.store_MWh*cost.h2.storage_annual_USD_per_MWhyr;
        replace_add.H2_el_MW = replace_add.H2_el_MW + q.el_P_MW;
        replace_add.H2_storage_MWh = replace_add.H2_storage_MWh + q.store_MWh;
        replace_add.H2_gen_MW = replace_add.H2_gen_MW + q.gen_P_MW;
    end
    total=total+state.h2.cohorts(i).annual_cost_USDyr;
end
state.h2.annual_cost_USDyr=total;
end

function [cohorts,total,add]=renew_pe(cohorts,cost,year,life,power_field,energy_field)
total=0;
add=zero_replacement_additions();
for i=1:numel(cohorts)
    if year-cohorts(i).build_year>=life
        cohorts(i).build_year=year;
        cohorts(i).annual_cost_USDyr=cohorts(i).P_MW*cost.power_annual_USD_per_MWyr+cohorts(i).E_MWh*cost.energy_annual_USD_per_MWhyr;
        add.(power_field)=add.(power_field)+cohorts(i).P_MW;
        add.(energy_field)=add.(energy_field)+cohorts(i).E_MWh;
    end
    total=total+cohorts(i).annual_cost_USDyr;
end
end

function a=zero_replacement_additions()
n={'BESS_power_MW','BESS_energy_MWh','VRB_power_MW','VRB_energy_MWh','H2_el_MW','H2_storage_MWh','H2_gen_MW'};
for i=1:numel(n), a.(n{i})=0; end
end

function a=sum_replacement_additions(a,b)
n=fieldnames(a);
for i=1:numel(n)
    if isfield(b,n{i}), a.(n{i})=a.(n{i})+b.(n{i}); end
end
end
