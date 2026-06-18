function status = rev04_run_frontier_batch(cfg, I, path_out, years, cases, provinces, thresholds)
% Incremental/resumable dynamic economic-boundary runner.

if nargin<1 || isempty(cfg), cfg=rev04_default_config(); end
if nargin<2 || isempty(I), [cfg,~,I]=rev04_initialize(cfg); end
if nargin<3, path_out=[]; end
if nargin<4 || isempty(years), years=cfg.frontier.years; end
if nargin<5 || isempty(cases), cases=cfg.frontier.cases; end
if nargin<6 || isempty(provinces), provinces=I.prov_names; end
if nargin<7 || isempty(thresholds), thresholds=cfg.frontier.thresholds_USD_per_MWh; end
years=double(years); cases=string(cases); provinces=string(provinces); thresholds=double(thresholds);

od=fullfile(cfg.output_root,'frontier');
if ~isfolder(od), mkdir(od); end
summary_file=fullfile(od,'frontier_dynamic_summary.csv');
rdu_file=fullfile(od,'frontier_dynamic_selected_rdu.csv');

done=table();
if isfile(summary_file)
    done=readtable(summary_file,'TextType','string');
end
rows_done=0; rows_skip=0;
for yi=1:numel(years)
    year=years(yi);
    for ci=1:numel(cases)
        sc=upper(string(cases(ci)));
        ccase=cfg; ccase.storage.h2.enabled=false; ccase.p2h.enabled=(sc=="S4");
        learn=rev04_init_learning_state(ccase);
        if any(sc==["S2","S4"]) && ~isempty(path_out) && isfield(path_out.cases,'S2')
            pi=find(path_out.cases.S2.years==year,1);
            learn=path_out.cases.S2.learning_states_start{pi};
        end
        [cost,~]=rev04_cost_snapshot(ccase,year,sc,learn);
        for p=1:numel(provinces)
            prior=-inf; prior_result=[];
            if ~isempty(done)
                prev=done(done.Scenario==sc & done.Province==provinces(p) & done.Year==year,:);
                if ~isempty(prev)
                    [~,ord]=sort(prev.Threshold_USD_per_MWh); prev=prev(ord,:);
                    prior=prev.Contract_TWh(end)*1e6;
                end
            end
            for ti=1:numel(thresholds)
                th=thresholds(ti);
                if is_done(done,sc,provinces(p),year,th)
                    rows_skip=rows_skip+1; continue
                end
                r=rev04_solve_core_lp(I,ccase,provinces(p),year,cost,rev04_empty_asset_state(I),"frontier",th);
                assert(r.feasible,'Frontier solver failed despite feasible zero-contract solution: %s %s %d %.0f.',sc,provinces(p),year,th);
                if r.Econtract_MWh<prior
                    numerical_tol_MWh=max(100,1e-6*prior);
                    assert(prior-r.Econtract_MWh<=numerical_tol_MWh, ...
                        'Frontier nonmonotonic beyond numerical tolerance: %s %s %d %.0f.',sc,provinces(p),year,th);
                    r=prior_result;
                end
                prior=r.Econtract_MWh; prior_result=r;
                rr=rev04_result_row(r,sc); rr.Threshold_USD_per_MWh=th;
                append_table(summary_file,rr);
                rows_done=rows_done+1;
                take=find(r.x>1e-7);
                if ~isempty(take)
                    ss=table(repmat(sc,numel(take),1),repmat(string(provinces(p)),numel(take),1), ...
                        repmat(year,numel(take),1),repmat(th,numel(take),1), ...
                        r.packages.site_idx(take),r.packages.rdu_id(take),r.packages.turbine_idx(take),r.packages.package_idx(take), ...
                        r.x(take),r.packages.area_dev_km2(take).*r.x(take),r.packages.density_MW_per_km2(take), ...
                        r.packages.cap_MW(take).*r.x(take), ...
                        'VariableNames',{'Scenario','Province','Year','Threshold_USD_per_MWh','RDUIndex','RDUId', ...
                        'TurbineIndex','PackageIndex','DevelopedFraction','DevelopedArea_km2', ...
                        'Density_MW_per_km2','DevelopedCapacity_MW'});
                    append_table(rdu_file,ss);
                end
                fprintf('frontier done %s %s %d %.0f contract=%.3f TWh\n',sc,provinces(p),year,th,r.Econtract_MWh/1e6);
            end
        end
    end
end
status=struct('new_rows',rows_done,'skipped_rows',rows_skip,'summary_file',summary_file,'rdu_file',rdu_file);
end

function tf=is_done(done,sc,province,year,threshold)
tf=false;
if isempty(done), return; end
tf=any(done.Scenario==sc & done.Province==province & done.Year==year & abs(done.Threshold_USD_per_MWh-threshold)<1e-9);
end

function append_table(file,T)
if isfile(file)
    writetable(T,file,'WriteMode','append','WriteVariableNames',false);
else
    writetable(T,file);
end
end
