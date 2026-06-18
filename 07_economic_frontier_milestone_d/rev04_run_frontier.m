function out = rev04_run_frontier(cfg, I, path_out, provinces, thresholds, cases, years)
% Dynamic greenfield economic boundary using the shared core LP.

if nargin<1 || isempty(cfg), cfg=rev04_default_config(); end
if nargin<2 || isempty(I), [cfg,~,I]=rev04_initialize(cfg); end
if nargin<3, path_out=[]; end
if nargin<4 || isempty(provinces), provinces=I.prov_names; end
if nargin<5 || isempty(thresholds), thresholds=cfg.frontier.thresholds_USD_per_MWh; end
if nargin<6 || isempty(cases), cases=cfg.frontier.cases; end
if nargin<7 || isempty(years), years=cfg.frontier.years; end
provinces=string(provinces); thresholds=double(thresholds); cases=string(cases); years=double(years);
summary=table(); selected_sites=table();

for yi=1:numel(years)
    year=years(yi);
    for ci=1:numel(cases)
        sc=upper(string(cases(ci))); ccase=cfg;
        ccase.storage.h2.enabled=false; ccase.p2h.enabled=(sc=="S4");
        learn=rev04_init_learning_state(ccase);
        if any(sc==["S2","S4"]) && ~isempty(path_out) && isfield(path_out.cases,'S2')
            pi=find(path_out.cases.S2.years==year,1);
            learn=path_out.cases.S2.learning_states_start{pi};
        end
        [cost,~]=rev04_cost_snapshot(ccase,year,sc,learn);
        for p=1:numel(provinces)
            prior=-inf; prior_result=[];
            for ti=1:numel(thresholds)
                r=rev04_solve_core_lp(I,ccase,provinces(p),year,cost,rev04_empty_asset_state(I),"frontier",thresholds(ti));
                assert(r.feasible,'Frontier solver failed despite the feasible zero-contract solution: %s %s %d %.0f.', ...
                    sc,provinces(p),year,thresholds(ti));
                if r.Econtract_MWh<prior
                    numerical_tol_MWh=max(100,1e-6*prior);
                    assert(prior-r.Econtract_MWh<=numerical_tol_MWh, ...
                        'Frontier nonmonotonic beyond numerical tolerance: %s %s %d threshold %.0f.',sc,provinces(p),year,thresholds(ti));
                    r=prior_result;
                end
                prior=r.Econtract_MWh; prior_result=r;
                rr=rev04_result_row(r,sc); rr.Threshold_USD_per_MWh=thresholds(ti);
                summary=[summary;rr]; %#ok<AGROW>
                if isfield(r,'x')
                    take=find(r.x>1e-7);
                    if ~isempty(take)
                        ss=table(repmat(sc,numel(take),1),repmat(string(provinces(p)),numel(take),1), ...
                            repmat(year,numel(take),1),repmat(thresholds(ti),numel(take),1), ...
                            r.packages.site_idx(take),r.packages.rdu_id(take),r.packages.turbine_idx(take),r.packages.package_idx(take), ...
                            r.x(take),r.packages.area_dev_km2(take).*r.x(take),r.packages.density_MW_per_km2(take), ...
                            r.packages.cap_MW(take).*r.x(take), ...
                            'VariableNames',{'Scenario','Province','Year','Threshold_USD_per_MWh','RDUIndex','RDUId', ...
                            'TurbineIndex','PackageIndex','DevelopedFraction','DevelopedArea_km2', ...
                            'Density_MW_per_km2','DevelopedCapacity_MW'});
                        selected_sites=[selected_sites;ss]; %#ok<AGROW>
                    end
                end
            end
        end
    end
end
out=struct('summary',summary,'selected_sites',selected_sites);
if cfg.run.save_results
    od=fullfile(cfg.output_root,'frontier'); if ~isfolder(od), mkdir(od); end
    writetable(summary,fullfile(od,'frontier_dynamic_summary.csv'));
    writetable(selected_sites,fullfile(od,'frontier_dynamic_selected_rdu.csv'));
end
end
