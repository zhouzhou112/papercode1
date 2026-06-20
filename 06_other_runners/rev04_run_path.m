function out = rev04_run_path(cfg, I, cases, provinces, years)
% Recursive provincial expansion path. Each year shares one technology cost snapshot.

if nargin < 1 || isempty(cfg), cfg=rev04_default_config(); end
if nargin < 2 || isempty(I), [cfg,~,I]=rev04_initialize(cfg); end
if nargin < 3 || isempty(cases), cases=["S0","S1","S2","S3"]; end
if nargin < 4 || isempty(provinces), provinces=I.prov_names; end
if nargin < 5 || isempty(years), years=I.years; end
cases=string(cases); provinces=string(provinces); years=double(years);

summary=table(); case_outputs=struct();
for ci=1:numel(cases)
    sc=upper(string(cases(ci)));
    ccase=cfg; ccase.learning.case=sc; ccase.p2h.enabled=false;
    ccase.storage.h2.enabled=true;
    learn=rev04_init_learning_state(ccase);
    assets=cell(numel(provinces),1);
    for p=1:numel(provinces), assets{p}=rev04_empty_asset_state(I); end
    cost_diags=cell(numel(years),1);
    learning_states_start=cell(numel(years),1);
    for yi=1:numel(years)
        year=years(yi);
        learning_states_start{yi}=learn;
        [cost,cost_diags{yi}]=rev04_cost_snapshot(ccase,year,sc,learn);
        annual_add=zero_additions();
        for p=1:numel(provinces)
            [assets{p},replace_add]=rev04_apply_replacements(assets{p},cost,year,ccase);
            annual_add=sum_additions(annual_add,replace_add);
            r=rev04_solve_core_lp(I,ccase,provinces(p),year,cost,assets{p},"fixed_target",NaN);
            assert(r.feasible,'Path infeasible: %s %s %d',sc,provinces(p),year);
            summary=[summary;rev04_result_row(r,sc)]; %#ok<AGROW>
            [assets{p},add]=rev04_advance_asset_state(assets{p},r,cost,year);
            annual_add=sum_additions(annual_add,add);
        end
        learn=rev04_update_learning_state(learn,annual_add,year);
    end
    case_outputs.(char(sc))=struct('learning_state',learn,'learning_states_start',{learning_states_start}, ...
        'years',years,'assets',{assets},'cost_diags',{cost_diags});
end
rdu_development=rev04_path_rdu_table(case_outputs,provinces);
out=struct('summary',summary,'rdu_development',rdu_development,'cases',case_outputs);
if cfg.run.save_results
    od=fullfile(cfg.output_root,'path'); if ~isfolder(od), mkdir(od); end
    writetable(summary,fullfile(od,'path_summary.csv'));
    writetable(rdu_development,fullfile(od,'path_rdu_development.csv'));
    save(fullfile(od,'path_states.mat'),'case_outputs','-v7.3');
end
end

function a=zero_additions()
n={'BESS_power_MW','BESS_energy_MWh','VRB_power_MW','VRB_energy_MWh','H2_el_MW','H2_storage_MWh','H2_gen_MW'};
for i=1:numel(n), a.(n{i})=0; end
end
function a=sum_additions(a,b)
n=fieldnames(a);
for i=1:numel(n), a.(n{i})=a.(n{i})+b.(n{i}); end
end
