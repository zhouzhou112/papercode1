try
    run_unified_lp_guangdong_pkg200();
catch ME
    fprintf(2, '%s\n', getReport(ME, 'extended', 'hyperlinks', 'off'));
    exit(1);
end
exit(0);
