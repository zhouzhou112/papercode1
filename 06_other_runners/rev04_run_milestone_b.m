function out = rev04_run_milestone_b(cfg)
% Full-coastal RQ1 runs plus 2050 delivery-quality and curtailment sensitivities.

if nargin<1 || isempty(cfg), cfg=rev04_default_config(); end
cfg.storage.h2.enabled=false; cfg.p2h.enabled=false; cfg.delivery.diagnostic_slack=false;
[cfg,~,I]=rev04_initialize(cfg);
learn=rev04_init_learning_state(cfg); summary=table(); diagnostics=table();

for y=[2025 2050]
    [cost,~]=rev04_cost_snapshot(cfg,y,"S0",learn);
    for p=reshape(I.prov_names,1,[])
        [summary,diagnostics]=one_run(summary,diagnostics,I,cfg,p,y,cost,"B_MAIN");
    end
end
for cap=cfg.sensitivity.curtailment_caps
    cs=cfg; cs.delivery.max_curtailment_frac=cap;
    [cost,~]=rev04_cost_snapshot(cs,cs.sensitivity.year,"S0",learn);
    for p=reshape(I.prov_names,1,[])
        [summary,diagnostics]=one_run(summary,diagnostics,I,cs,p,cs.sensitivity.year,cost,"B_CURT_"+string(round(100*cap)));
    end
end
for cov=cfg.sensitivity.shape_coverage
    cs=cfg; cs.delivery.min_shape_coverage=cov;
    [cost,~]=rev04_cost_snapshot(cs,cs.sensitivity.year,"S0",learn);
    for p=reshape(I.prov_names,1,[])
        [summary,diagnostics]=one_run(summary,diagnostics,I,cs,p,cs.sensitivity.year,cost,"B_SHAPE_"+string(round(100*cov)));
    end
end
out=struct('summary',summary,'diagnostics',diagnostics);
if cfg.run.save_results
    od=fullfile(cfg.output_root,'milestone_b'); if ~isfolder(od), mkdir(od); end
    writetable(summary,fullfile(od,'milestone_b_summary.csv'));
    writetable(diagnostics,fullfile(od,'milestone_b_infeasibility_diagnostics.csv'));
end
end

function [summary,diagnostics]=one_run(summary,diagnostics,I,cfg,p,y,cost,label)
st=rev04_empty_asset_state(I);
r=rev04_solve_core_lp(I,cfg,p,y,cost,st,"fixed_target",NaN);
if r.feasible
    rr=rev04_result_row(r,label); rr.CurtailmentCap=cfg.delivery.max_curtailment_frac; rr.ShapeRequirement=cfg.delivery.min_shape_coverage;
    summary=[summary;rr];
else
    d=rev04_diagnose_infeasibility(I,cfg,p,y,cost,st);
    x=d.diagnostic_slack_MWh;
    diagnostics=[diagnostics;table(string(label),string(p),y,x.delivery,x.credit,x.excess,x.curtailment, ...
        'VariableNames',{'Scenario','Province','Year','DeliverySlack_MWh','CreditSlack_MWh','ExcessSlack_MWh','CurtailmentSlack_MWh'})];
end
end
