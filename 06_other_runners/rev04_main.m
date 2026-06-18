function out = rev04_main(mode)
% Rev04 entry point: milestone_a, path, frontier, or all.

if nargin<1, mode="milestone_a"; end
cfg=rev04_default_config(); mode=lower(string(mode)); out=struct();
switch mode
    case "milestone_a"
        out.milestone_a=rev04_run_milestone_a(cfg);
    case "path"
        [cfg,out.load,I]=rev04_initialize(cfg);
        out.path=rev04_run_path(cfg,I,["S0","S1","S2","S3"],I.prov_names,I.years);
    case "frontier"
        [cfg,out.load,I]=rev04_initialize(cfg);
        out.path=rev04_run_path(cfg,I,"S2",I.prov_names,I.years);
        out.frontier=rev04_run_frontier(cfg,I,out.path,I.prov_names,cfg.frontier.thresholds_USD_per_MWh,cfg.frontier.cases,cfg.frontier.years);
    case "all"
        out.milestone_a=rev04_run_milestone_a(cfg);
        [cfg,out.load,I]=rev04_initialize(cfg);
        out.path=rev04_run_path(cfg,I,["S0","S1","S2","S3"],I.prov_names,I.years);
        out.frontier=rev04_run_frontier(cfg,I,out.path,I.prov_names,cfg.frontier.thresholds_USD_per_MWh,cfg.frontier.cases,cfg.frontier.years);
    otherwise
        error('Unknown Rev04 mode: %s',mode);
end
end
