try
    run_guangdong_pkg200_2025_fullcheck();
catch ME
    fprintf(2, '%s\n', getReport(ME, 'extended', 'hyperlinks', 'off'));
    exit(1);
end
exit(0);
