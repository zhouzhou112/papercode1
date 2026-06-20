try
    run_gurobi13_pkg50_benchmark();
catch ME
    fprintf(2, '%s\n', getReport(ME, 'extended', 'hyperlinks', 'off'));
    exit(1);
end
exit(0);
