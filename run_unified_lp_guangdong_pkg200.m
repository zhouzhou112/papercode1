function run_unified_lp_guangdong_pkg200()
%RUN_UNIFIED_LP_GUANGDONG_PKG200 Full Guangdong unified-LP path smoke run.
% Runs S0/S2 across all configured milestone years with 200 packages retained
% in every province-year screen. Outputs are written under cfg.output_root.

repo_root = fileparts(mfilename('fullpath'));
cd(repo_root);
addpath(genpath(repo_root));
try
    maxNumCompThreads('automatic');
catch
end

preferred_gurobi_home = 'D:\sloftware\gurobi1302\gurobi1302\win64';
legacy_gurobi_home = 'D:\sloftware\groubi\win64';
gurobi_home = getenv('GUROBI_HOME');
if isfolder(preferred_gurobi_home)
    gurobi_home = preferred_gurobi_home;
elseif strlength(string(gurobi_home)) == 0 && isfolder(legacy_gurobi_home)
    gurobi_home = legacy_gurobi_home;
end
setenv('GUROBI_HOME', gurobi_home);
addpath(fullfile(gurobi_home, 'matlab'));
setenv('PATH', [fullfile(gurobi_home, 'bin') ';' getenv('PATH')]);
if strlength(string(getenv('GRB_LICENSE_FILE'))) == 0
    setenv('GRB_LICENSE_FILE', 'C:\gurobi\gurobi.lic');
end

years = [2025 2030 2035 2040 2045 2050];
opts = struct();
opts.run_label = 'unified_lp_guangdong_pkg200';
opts.max_packages_per_province_year = 200;
opts.max_packages_years = years;
opts.resume_completed_lp = true;
opts.dispatch_tiebreak_enable = true;
opts.solver_time_limit_s = inf;
solver_threads = str2double(getenv('NUMBER_OF_PROCESSORS'));
if ~isfinite(solver_threads) || solver_threads < 1
    solver_threads = maxNumCompThreads;
end
opts.solver_threads = max(1, floor(solver_threads));
opts.run_started_at = char(datetime('now', 'Format', 'yyyy-MM-dd HH:mm:ss'));

fprintf('[RunStart] Guangdong unified LP package cap 200 at %s\n', opts.run_started_at);
fprintf('[RunConfig] years=%s cases=S0,S2 max_packages_per_province_year=%d solver_threads=%d\n', ...
    mat2str(years), opts.max_packages_per_province_year, opts.solver_threads);
out = rev04_run_monthlyband_experiment("Guangdong", ["S0","S2"], years, opts);
fprintf('[RunComplete] output_dir=%s\n', out.output_dir);
end
