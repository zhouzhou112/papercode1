function status = rev04_run_frontier_province_batch(cfg, I, path_out, province)
% Run one province's full dynamic frontier: 3 years x 3 scenarios x 6 thresholds.
% Results are written incrementally and can be resumed safely.

if nargin<1 || isempty(cfg), cfg=rev04_default_config(); end
if nargin<2 || isempty(I), [cfg,~,I]=rev04_initialize(cfg); end
if nargin<3, path_out=[]; end
province=string(province);
assert(any(I.prov_names==province),'Unknown province: %s',province);

od=fullfile(cfg.output_root,'frontier','by_province');
if ~isfolder(od), mkdir(od); end
safe=regexprep(char(province),'[^A-Za-z0-9]+','_');
summary_file=fullfile(od,sprintf('frontier_%s_summary.csv',safe));
rdu_file=fullfile(od,sprintf('frontier_%s_selected_rdu.csv',safe));

done=table();
if isfile(summary_file)
    done=readtable(summary_file,'TextType','string');
end
new_rows=0; skipped_rows=0;

for year=reshape(cfg.frontier.years,1,[])
    for sc=reshape(string(cfg.frontier.cases),1,[])
        sc=upper(sc);
        ccase=cfg; ccase.storage.h2.enabled=false; ccase.p2h.enabled=(sc=="S4");
        learn=rev04_init_learning_state(ccase);
        if any(sc==["S2","S4"]) && ~isempty(path_out) && isfield(path_out.cases,'S2')
            yi=find(path_out.cases.S2.years==year,1);
            learn=path_out.cases.S2.learning_states_start{yi};
        end
        [cost,~]=rev04_cost_snapshot(ccase,year,sc,learn);
        prior=-inf; prior_result=[];
        for th=reshape(cfg.frontier.thresholds_USD_per_MWh,1,[])
            if is_done(done,sc,province,year,th)
                skipped_rows=skipped_rows+1;
                prior=max(prior, existing_contract(done,sc,province,year,th));
                continue
            end
            r=rev04_solve_core_lp(I,ccase,province,year,cost,rev04_empty_asset_state(I),"frontier",th);
            if ~r.feasible
                rr=unsolved_row(sc,province,year,th,r.solver.status);
                append_table(summary_file,rr);
                new_rows=new_rows+1;
                fprintf('province frontier unresolved %s %s %d %.0f status=%s\n', ...
                    sc,province,year,th,r.solver.status);
                continue
            end
            if r.Econtract_MWh<prior
                numerical_tol_MWh=max(100,1e-6*prior);
                assert(prior-r.Econtract_MWh<=numerical_tol_MWh, ...
                    'Frontier nonmonotonic beyond numerical tolerance: %s %s %d %.0f.',sc,province,year,th);
                if ~isempty(prior_result)
                    r=prior_result;
                end
            end
            prior=r.Econtract_MWh; prior_result=r;
            rr=rev04_result_row(r,sc);
            rr.Threshold_USD_per_MWh=th;
            append_table(summary_file,rr);
            new_rows=new_rows+1;
            append_selected_rdu(rdu_file,r,sc,province,year,th);
            fprintf('province frontier done %s %s %d %.0f contract=%.3f TWh\n', ...
                sc,province,year,th,r.Econtract_MWh/1e6);
        end
    end
end

function rr=unsolved_row(sc,province,year,threshold,status)
c=struct('wind',NaN,'project_bess',NaN,'system_bess',NaN,'vrb',NaN,'h2',NaN,'operation',NaN, ...
    'gross_total',NaN,'p2h_revenue',NaN,'net_total',NaN,'identity_residual',NaN);
r=struct('province',string(province),'year',year,'mode',"frontier",'Econtract_MWh',NaN,'delivery_MWh',NaN, ...
    'wind_cap_add_MW',NaN,'wind_cap_total_MW',NaN,'project_bess_P_add_MW',NaN, ...
    'bess',struct('P_total_MW',NaN,'E_total_MWh',NaN),'vrb',struct('P_total_MW',NaN,'E_total_MWh',NaN), ...
    'h2',struct('el_P_add_MW',NaN,'store_add_MWh',NaN),'p2h',struct('P_add_MW',NaN), ...
    'shape_coverage',NaN,'curtailment_rate',NaN,'engineering_LCOE_USD_per_MWh',NaN, ...
    'cost',c,'max_eq_residual',NaN,'max_ineq_residual',NaN,'solver',struct('status',string(status)));
rr=rev04_result_row(r,sc); rr.Threshold_USD_per_MWh=threshold;
end

status=struct('province',province,'new_rows',new_rows,'skipped_rows',skipped_rows, ...
    'summary_file',summary_file,'rdu_file',rdu_file);
end

function tf=is_done(done,sc,province,year,threshold)
tf=false;
if isempty(done), return; end
tf=any(done.Scenario==sc & done.Province==province & done.Year==year & ...
    abs(done.Threshold_USD_per_MWh-threshold)<1e-9);
end

function val=existing_contract(done,sc,province,year,threshold)
row=done(done.Scenario==sc & done.Province==province & done.Year==year & ...
    abs(done.Threshold_USD_per_MWh-threshold)<1e-9,:);
if isempty(row), val=-inf; else, val=row.Contract_TWh(1)*1e6; end
end

function append_selected_rdu(file,r,sc,province,year,threshold)
take=find(r.x>1e-7);
if isempty(take), return; end
ss=table(repmat(sc,numel(take),1),repmat(string(province),numel(take),1), ...
    repmat(year,numel(take),1),repmat(threshold,numel(take),1), ...
    r.packages.site_idx(take),r.packages.rdu_id(take),r.packages.turbine_idx(take),r.packages.package_idx(take), ...
    r.x(take),r.packages.area_dev_km2(take).*r.x(take),r.packages.density_MW_per_km2(take), ...
    r.packages.cap_MW(take).*r.x(take), ...
    'VariableNames',{'Scenario','Province','Year','Threshold_USD_per_MWh','RDUIndex','RDUId', ...
    'TurbineIndex','PackageIndex','DevelopedFraction','DevelopedArea_km2', ...
    'Density_MW_per_km2','DevelopedCapacity_MW'});
append_table(file,ss);
end

function append_table(file,T)
if isfile(file)
    writetable(T,file,'WriteMode','append','WriteVariableNames',false);
else
    writetable(T,file);
end
end
