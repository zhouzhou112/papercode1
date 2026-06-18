function out = rev04_merge_frontier_provinces(cfg)
% Merge completed per-province frontier batches into formal dynamic outputs.

if nargin<1 || isempty(cfg), cfg=rev04_default_config(); end
od=fullfile(cfg.output_root,'frontier','by_province');
summary_files=dir(fullfile(od,'frontier_*_summary.csv'));
rdu_files=dir(fullfile(od,'frontier_*_selected_rdu.csv'));
summary=table(); selected_rdu=table();
for i=1:numel(summary_files)
    summary=[summary;readtable(fullfile(summary_files(i).folder,summary_files(i).name),'TextType','string')]; %#ok<AGROW>
end
for i=1:numel(rdu_files)
    selected_rdu=[selected_rdu;readtable(fullfile(rdu_files(i).folder,rdu_files(i).name),'TextType','string')]; %#ok<AGROW>
end
if ~isempty(summary)
    summary=sortrows(summary,{'Province','Year','Scenario','Threshold_USD_per_MWh'});
end
if ~isempty(selected_rdu)
    selected_rdu=sortrows(selected_rdu,{'Province','Year','Scenario','Threshold_USD_per_MWh','RDUIndex'});
end

expected=numel(cfg.provinces)*numel(cfg.frontier.years)*numel(cfg.frontier.cases)*numel(cfg.frontier.thresholds_USD_per_MWh);
out=struct('summary',summary,'selected_rdu',selected_rdu,'expected_rows',expected,'actual_rows',height(summary), ...
    'complete',height(summary)==expected);

frontier_dir=fullfile(cfg.output_root,'frontier');
if ~isfolder(frontier_dir), mkdir(frontier_dir); end
writetable(summary,fullfile(frontier_dir,'frontier_dynamic_summary.csv'));
writetable(selected_rdu,fullfile(frontier_dir,'frontier_dynamic_selected_rdu.csv'));
end
