function out = rev04_run_milestone_a(cfg)
% Milestone A: Guangxi/Guangdong 2025/2050 static 8760-hour acceptance.

if nargin < 1 || isempty(cfg), cfg=rev04_default_config(); end
cfg.storage.h2.enabled=false; cfg.p2h.enabled=false; cfg.delivery.diagnostic_slack=false;
[cfg,load_data,I]=rev04_initialize(cfg);
learn=rev04_init_learning_state(cfg);
summary=table(); qa_rows=struct([]);
results=cell(numel(cfg.run.acceptance_provinces),numel(cfg.run.acceptance_years));
k=0;
for p=1:numel(cfg.run.acceptance_provinces)
    for y=1:numel(cfg.run.acceptance_years)
        year=cfg.run.acceptance_years(y);
        [cost,~]=rev04_cost_snapshot(cfg,year,"S0",learn);
        r=rev04_solve_core_lp(I,cfg,cfg.run.acceptance_provinces(p),year,cost,rev04_empty_asset_state(I),"fixed_target",NaN);
        assert(r.feasible,'Milestone A infeasible: %s %d',cfg.run.acceptance_provinces(p),year);
        q=rev04_validate_result(r,cfg);
        assert(q.pass,'Milestone A acceptance failed: %s %d',cfg.run.acceptance_provinces(p),year);
        summary=[summary;rev04_result_row(r,"A_S0")]; %#ok<AGROW>
        q.Province=cfg.run.acceptance_provinces(p); q.Year=year;
        k=k+1;
        if k==1, qa_rows=q; else, qa_rows(k)=orderfields(q,qa_rows(1)); end %#ok<AGROW>
        results{p,y}=r;
    end
end
out=struct('summary',summary,'qa',struct2table(qa_rows),'load_qa',load_data.qa,'results',{results});
if cfg.run.save_results
    od=fullfile(cfg.output_root,'milestone_a'); if ~isfolder(od), mkdir(od); end
    writetable(summary,fullfile(od,'milestone_a_summary.csv'));
    writetable(out.qa,fullfile(od,'milestone_a_acceptance_qa.csv'));
    writetable(load_data.qa.sheets,fullfile(od,'load_sheet_qa.csv'));
    writetable(load_data.qa.shape,fullfile(od,'load_shape_qa.csv'));
    writetable(load_data.qa.trend,fullfile(od,'load_trend_qa.csv'));
end
end
