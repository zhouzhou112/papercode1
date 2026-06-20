function cfg = rev04_configure_gurobi(cfg, opts)
%REV04_CONFIGURE_GUROBI Configure MATLAB/Gurobi paths for Rev04 runs.

if nargin < 2 || isempty(opts)
    opts = struct();
end
if ~isfield(cfg, 'solver') || ~isfield(cfg.solver, 'name') || ~strcmpi(cfg.solver.name, 'gurobi')
    return
end

preferred_home = 'D:\sloftware\gurobi1302\gurobi1302\win64';
legacy_home = 'D:\sloftware\groubi\win64';
home = string(get_opt_local(opts, 'gurobi_home', ""));
if strlength(home) == 0 && isfolder(preferred_home)
    home = string(preferred_home);
elseif strlength(home) == 0
    env_home = string(getenv('GUROBI_HOME'));
    if strlength(env_home) > 0 && isfolder(env_home)
        home = env_home;
    elseif isfolder(legacy_home)
        home = string(legacy_home);
    end
end

if strlength(home) > 0 && isfolder(home)
    cfg.solver.gurobi_home = char(home);
    setenv('GUROBI_HOME', char(home));
    matlab_dir = fullfile(char(home), 'matlab');
    bin_dir = fullfile(char(home), 'bin');
    if isfolder(matlab_dir)
        addpath(matlab_dir);
    end
    if isfolder(bin_dir)
        setenv('PATH', [bin_dir ';' getenv('PATH')]);
    end
end

license_file = string(get_opt_local(opts, 'gurobi_license_file', getenv('GRB_LICENSE_FILE')));
if strlength(license_file) == 0 && isfile('C:\gurobi\gurobi.lic')
    license_file = "C:\gurobi\gurobi.lic";
end
if strlength(license_file) > 0
    cfg.solver.gurobi_license_file = char(license_file);
    setenv('GRB_LICENSE_FILE', char(license_file));
end
end

function val = get_opt_local(opts, name, default_val)
if isstruct(opts) && isfield(opts, name) && ~isempty(opts.(name))
    val = opts.(name);
else
    val = default_val;
end
end
