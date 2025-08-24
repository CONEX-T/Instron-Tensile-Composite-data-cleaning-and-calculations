%% ASTM_D3039_MAT54_Postprocess.m
% Professional composite tensile post-processor and MAT_54 helper
% Author: Revised for user (engineering-quality MATLAB)
% Date:   2025-08-24 (final integrated version)
%
% Assumptions (based on your CSV):
%  - CSV is semicolon-delimited
%  - Column 1: displacement (mm)  [ignored for stress/strain since col3 is microstrain]
%  - Column 2: force (kN or N)
%  - Column 3: microstrain (µε)
%  - Column 4: time (s)
%  - Specimen geometry fixed (ASTM-common): width = 25 mm, thickness = 2.0 mm, gauge length = 150 mm
%
% Outputs:
%  - Plot: stress-strain with chord-fit annotation
%  - Text report: summary + MAT_54 snippet saved to working directory
%  - MAT_54 text file for manual copy into LS-DYNA input deck
%
% Notes:
%  - Some MAT_54 parameters require off-axis or transverse tests (Poisson's ratio, E2/E3, G12).
%    These are left as NaN or clearly labelled so you can fill them from other tests or handbook values.

clearvars; close all; clc;

fprintf('=============================================================\n');
fprintf('  ASTM D3039 — Composite Tensile Post-Processor & MAT_54 Aid\n');
fprintf('=============================================================\n\n');

%% ------------------------  User & fixed specimen inputs  ------------------------
material_name = input('Enter material name (press Enter for "Unnamed_Material"): ', 's');
if isempty(material_name), material_name = 'Unnamed_Material'; end

% Fixed specimen geometry (ASTM-common defaults)
SPECIMEN_WIDTH_MM      = 25.0;   % mm
SPECIMEN_THICKNESS_MM  = 2.0;    % mm (change only if you know actual thickness)
GAUGE_LENGTH_MM        = 150.0;  % mm (for extension->strain conversion if needed)

specimen_area_mm2 = SPECIMEN_WIDTH_MM * SPECIMEN_THICKNESS_MM;
fprintf('Using specimen geometry: w=%.2f mm, t=%.2f mm, A=%.2f mm^2, L0=%.1f mm\n\n', ...
    SPECIMEN_WIDTH_MM, SPECIMEN_THICKNESS_MM, specimen_area_mm2, GAUGE_LENGTH_MM);

% Density for MAT_54: accept input in common units and try to auto-convert
rho_input = input('Enter material density (enter numeric, e.g. 1600 for kg/m^3 or 0.0016 for g/mm^3). Press Enter to skip: ');
rho_g_per_mm3 = NaN;
if ~isempty(rho_input) && isnumeric(rho_input)
    % Heuristics:
    % - If input > 1000 assume user entered kg/m^3 (typical 1000..2000)
    % - If input < 1 assume user entered g/mm^3 (typical 0.001..0.002)
    if rho_input > 1000
        rho_g_per_mm3 = rho_input / 1e6; % kg/m^3 -> g/mm^3 (kg/m^3 * 1e-6 = g/mm^3)
        rho_units = 'kg/m^3 (converted)';
    else
        rho_g_per_mm3 = rho_input; % assume g/mm^3
        rho_units = 'g/mm^3';
    end
    fprintf('Density recorded: %g %s -> %g g/mm^3\n', rho_input, rho_units, rho_g_per_mm3);
else
    fprintf('Density not provided. MAT_54 RO will be NaN in output file. You can edit later.\n');
end

%% ------------------------ File selection & robust import ------------------------
[file, path] = uigetfile({'*.csv;*.txt','CSV or text file (*.csv,*.txt)'; '*.*','All files'}, 'Select your CSV file (semicolon delimited)');
if isequal(file, 0)
    error('File selection cancelled. Exiting.');
end
fullFileName = fullfile(path, file);
fprintf('\nReading file: %s\n', fullFileName);

% Read raw text (we handle odd decimal formatting). Use readcell with semicolon delimiter then clean.
opts = detectImportOptions(fullFileName, 'Delimiter', ';');
opts = setvaropts(opts, opts.VariableNames, 'WhitespaceRule', 'preserve');
% Try to read as cells (text + numeric) to make cleaning robust
rawcell = readcell(fullFileName, opts);

% Fallback: sometimes detectImportOptions may fail; guard for that
if isempty(rawcell)
    rawcell = readcell(fullFileName, 'Delimiter', ';');
end

% Convert to numeric matrix with cleaning
nrows = size(rawcell,1);
ncols = size(rawcell,2);
raw = NaN(nrows, ncols);

for i = 1:nrows
    for j = 1:ncols
        val = rawcell{i,j};
        if isnumeric(val)
            raw(i,j) = val;
        elseif ischar(val) || isstring(val)
            s = strtrim(char(val));
            % --- CLEANING patch for your specific CSV bug ---
            % Replace 'space + dot' => '.'  e.g. "0 .029334" -> "0.029334"
            s = regexprep(s, '\s+\.', '.');    % remove space before dot
            s = strrep(s, ' ,', ',');         % remove space before comma (if any)
            s = strrep(s, ',', '.');          % comma decimal -> dot
            s = regexprep(s, '\s+', '');      % remove any residual internal spaces
            % --- Attempt numeric conversion ---
            v = str2double(s);
            if ~isnan(v)
                raw(i,j) = v;
            end
        end
    end
end

% Validate columns
if size(raw,2) < 3
    error('Data format error: file must contain at least 3 columns (displ, force, microstrain).');
end

% According to your confirmed layout:
% col1 = displacement (mm) [we won't use for stress/strain]
% col2 = force (kN or N)
% col3 = microstrain (µε)
% col4 = time (s) [optional/ignored]
force_col_raw  = raw(:,2);
microstrain_col = raw(:,3);

% Remove rows where both are NaN
validRows = ~(isnan(force_col_raw) & isnan(microstrain_col));
force_col_raw  = force_col_raw(validRows);
microstrain_col = microstrain_col(validRows);

if isempty(force_col_raw) || isempty(microstrain_col)
    error('After cleaning, no numeric data found in force or microstrain columns.');
end

%% ------------------------ Units conversion (force & strain) ------------------------
% Force heuristic: if typical magnitude < 500 assume kN; else assume N
if max(abs(force_col_raw)) < 500
    force_N = force_col_raw * 1000; % kN -> N
    force_units_detected = 'kN (converted to N)';
else
    force_N = force_col_raw;
    force_units_detected = 'N';
end

% Strain: microstrain -> engineering strain
% If values look like microstrain (large), convert; otherwise if small assume unitless
if max(abs(microstrain_col)) > 1e3
    strain = microstrain_col ./ 1e6; % µε -> unitless engineering strain
    strain_source = 'microstrain (converted to engineering strain)';
else
    % Strange but safe fallback
    strain = microstrain_col;
    strain_source = 'assumed engineering strain (unitless)';
end

fprintf('Detected: force units = %s. Strain source = %s.\n', force_units_detected, strain_source);

%% ------------------------ Trim preload / zeroing / sorting ------------------------
% Remove initial noise: choose first index with force > 1% peak
force_peak = max(force_N);
threshold = max(1e-6, 0.01 * force_peak);
start_idx = find(force_N > threshold, 1, 'first');
if isempty(start_idx), start_idx = 1; end

force_N = force_N(start_idx:end);
strain  = strain(start_idx:end);

% Zero offsets
force_N = force_N - force_N(1);
strain  = strain - strain(1);

% Ensure monotonic strain ordering (some data are not strictly sorted)
[strain, sidx] = sort(strain);
force_N = force_N(sidx);

% Compute stress
stress_MPa = force_N ./ specimen_area_mm2; % N / mm^2 = MPa

%% ------------------------ Primary results (UTS, idx_UTS, toughness) ------------------------
[UTS_MPa, idx_UTS] = max(stress_MPa);
strain_at_UTS = strain(idx_UTS);

% For reporting a meaningful "failure" value use UTS point (not last row which may be unloading)
% Also find first point where stress drops below, e.g., 90% of UTS after UTS (if available) to estimate failure
postUTS_idx = find(strain > strain_at_UTS & stress_MPa < 0.9*UTS_MPa, 1, 'first');
if isempty(postUTS_idx)
    % no clear post-peak drop; use last point but warn
    failure_idx = length(stress_MPa);
else
    failure_idx = postUTS_idx;
end
stress_at_failure_MPa = stress_MPa(failure_idx);
strain_at_failure = strain(failure_idx);

% Toughness: area under full stress-strain curve up to failure_idx
toughness_MPa = trapz(strain(1:failure_idx), stress_MPa(1:failure_idx));
toughness_MJ_per_m3 = toughness_MPa; % numeric equivalence

%% ------------------------ Chord modulus (1000 - 3000 µε) via least-squares ------------------------
desired_start = 0.001; % 1000 µε
desired_end   = 0.003; % 3000 µε

idxWindow = find(strain >= desired_start & strain <= desired_end);

fallback_note = '';
if numel(idxWindow) >= 3
    s_fit = strain(idxWindow);
    y_fit = stress_MPa(idxWindow);
else
    % Fallback region: use early linear zone up to 20% UTS
    idx_lin = find(stress_MPa <= 0.20 * UTS_MPa);
    if numel(idx_lin) >= 5
        s_fit = strain(idx_lin);
        y_fit = stress_MPa(idx_lin);
        fallback_note = 'ASTM chord window (1000-3000 µε) not present — used region <=20% UTS for modulus fit.';
    else
        % Last fallback: first N points
        Nfit = min(max(5, round(0.02 * length(strain))), length(strain));
        s_fit = strain(1:Nfit);
        y_fit = stress_MPa(1:Nfit);
        fallback_note = 'Insufficient ASTM-window data — used first few points for modulus estimate.';
    end
end

% Linear least-squares fit
p = polyfit(s_fit, y_fit, 1);  % p(1) = slope (MPa)
chord_modulus_MPa = p(1);
chord_modulus_GPa = chord_modulus_MPa / 1000;

% R^2 for fit
y_pred = polyval(p, s_fit);
SSE = sum((y_fit - y_pred).^2);
SST = sum((y_fit - mean(y_fit)).^2);
if SST == 0
    Rsq = NaN;
else
    Rsq = 1 - SSE/SST;
end

% Secant modulus between 0 and 0.002 strain as an additional metric (if data reach 0.002)
secant_modulus_MPa = NaN;
idx_sec = find(strain >= 0.002, 1, 'first');
if ~isempty(idx_sec)
    secant_modulus_MPa = stress_MPa(idx_sec) / strain(idx_sec);
end

%% ------------------------ Additional descriptors ------------------------
% Percent linearity of fit region
linearity_pct = Rsq * 100;

% Energy to UTS (area up to idx_UTS)
energy_to_UTS_MPa = trapz(strain(1:idx_UTS), stress_MPa(1:idx_UTS));

%% ------------------------ Plotting ------------------------
fig = figure('Name','Stress-Strain (ASTM D3039)','Color','w','Units','normalized','Position',[0.15 0.15 0.6 0.6]);
plot(strain, stress_MPa, '-', 'LineWidth', 2, 'DisplayName', 'Stress–Strain');
hold on;
plot(strain(idx_UTS), UTS_MPa, 'rp', 'MarkerSize', 10, 'MarkerFaceColor', 'r', 'DisplayName', 'UTS');
if exist('s_fit','var')
    plot(s_fit, polyval(p, s_fit), '--', 'LineWidth', 2, 'DisplayName', 'Chord fit region');
end
title(sprintf('Tensile Test — %s', material_name), 'FontSize', 14, 'FontWeight', 'bold');
xlabel('Strain (unitless)', 'FontSize', 12);
ylabel('Stress (MPa)', 'FontSize', 12);
grid on; box on; legend('Location','best');
ax = gca; ax.FontSize = 12;
xlim([0, min(max(strain)*1.05, 0.1)]);
ylim([min(0, min(stress_MPa)*0.05), max(UTS_MPa*1.1, max(stress_MPa)*1.05)]);

% Annotation
annotation_text = {
    sprintf('Chord E = %.3f GPa (%.1f MPa), R^2=%.4f', chord_modulus_GPa, chord_modulus_MPa, Rsq);
    sprintf('UTS = %.2f MPa @ strain = %.4f', UTS_MPa, strain_at_UTS);
    sprintf('Toughness = %.3f MJ/m^3', toughness_MJ_per_m3);
    };
xpos = 0.55 * max(strain);
ypos = 0.7 * max(stress_MPa);
text(xpos, ypos, annotation_text, 'BackgroundColor','w', 'EdgeColor',[0.5 0.5 0.5], 'FontSize', 10);

hold off;

%% ------------------------ MAT_54 parameter block creation ------------------------
% MAT_54 expects a number of parameters; we'll fill what we can from tensile test:
% Important: MAT_54 is an orthotropic composite model — many params (E2,E3,PR12,G12,...) require other tests.
% We'll create a human-editable text snippet with the filled and blank entries and clear comments.

% Prepare MAT_54 fields we can fill:
% RO (density) in g/mm^3
RO = rho_g_per_mm3; % may be NaN if not provided

% EA = E_longitudinal (Young's modulus along fibers) -> use chord_modulus_MPa
EA = chord_modulus_MPa; % MPa

% For transverse E, Poisson's, shear moduli, etc. we set NaN and include instruction comments
E2 = NaN;
E3 = NaN;
PR12 = NaN;
PR13 = NaN;
PR23 = NaN;
G12 = NaN;
G13 = NaN;
G23 = NaN;

% Create MAT_54 snippet (text) - formatted for human insertion into LS-DYNA deck
mat54_filename = sprintf('%s_MAT54_snippet_%s.txt', regexprep(material_name,'\s+','_'), datestr(now,'yyyymmdd_HHMMSS'));
fid = fopen(mat54_filename, 'w');
if fid == -1
    warning('Could not create MAT_54 file in current directory.');
else
    fprintf(fid, '*MAT_054 # MAT_54 placeholder block (edit values manually)\n');
    fprintf(fid, '$ Generated by ASTM_D3039_MAT54_Postprocess.m on %s\n', datestr(now));
    fprintf(fid, '$ Values with NaN must be filled from transverse/shear tests or handbook\n');
    fprintf(fid, '$ Units: stress/Young''s in MPa, density in g/mm^3\n');
    fprintf(fid, '*MAT_054\n');
    fprintf(fid, 'RO=%g, EA=%g, E2=%g, E3=%g, PR12=%g, PR13=%g, PR23=%g, G12=%g, G13=%g, G23=%g\n', ...
        RO, EA, E2, E3, PR12, PR13, PR23, G12, G13, G23);
    fprintf(fid, '$ Notes:\n');
    fprintf(fid, '$ - EA set from chord modulus (ASTM window or fallback). Replace E2/E3/G/PR with values from transverse/shear tests.\n');
    fprintf(fid, '$ - Density (RO) left as NaN if user did not provide a density. Recommended units: g/mm^3 (e.g. 1.6e-6 for 1600 kg/m^3)\n');
    fclose(fid);
    fprintf('MAT_54 snippet saved to: %s\n', fullfile(pwd, mat54_filename));
end

%% ------------------------ Report generation ------------------------
report_filename = sprintf('%s_ASTMD3039_Report_%s.txt', regexprep(material_name,'\s+','_'), datestr(now,'yyyymmdd_HHMMSS'));
fidr = fopen(report_filename,'w');
if fidr == -1
    warning('Could not create report file; printing to console only.');
end

report_lines = {
    '============================================================';
    '              ASTM D3039 Tensile Test REPORT';
    '============================================================';
    sprintf('Generated:                     %s', datestr(now));
    sprintf('Material name:                 %s', material_name);
    sprintf('Source file:                   %s', file);
    '';
    'SPECIMEN GEOMETRY (fixed):';
    sprintf('  - Width (w):                  %.2f mm', SPECIMEN_WIDTH_MM);
    sprintf('  - Thickness (t):              %.2f mm', SPECIMEN_THICKNESS_MM);
    sprintf('  - Cross-section area (A):     %.2f mm^2', specimen_area_mm2);
    sprintf('  - Gauge length (L0):          %.2f mm', GAUGE_LENGTH_MM);
    '';
    'MEASURED / COMPUTED RESULTS:';
    sprintf('  - Chord Modulus (E_chord):    %.3f GPa (%.1f MPa)', chord_modulus_GPa, chord_modulus_MPa);
    sprintf('    (Fit R^2):                  %.4f', Rsq);
    sprintf('  - Secant Modulus @ 0.002:     %s', num2str(secant_modulus_MPa));
    sprintf('  - Ultimate Tensile Strength:  %.2f MPa', UTS_MPa);
    sprintf('  - Strain at UTS:              %.6f', strain_at_UTS);
    sprintf('  - Stress at failure (reported): %.2f MPa', stress_at_failure_MPa);
    sprintf('  - Strain at failure (reported): %.6f', strain_at_failure);
    sprintf('  - Toughness (to failure):     %.4f MPa (%.4f MJ/m^3)', toughness_MPa, toughness_MJ_per_m3);
    sprintf('  - Energy to UTS:              %.4f MPa', energy_to_UTS_MPa);
    '';
    'MAT_54 helper values (auto-filled):';
    sprintf('  - RO (density) [g/mm^3]:      %g', RO);
    sprintf('  - EA (E_longitudinal) [MPa]:  %.3f', EA);
    sprintf('  - E2, E3, PRij, Gij:          NA (need additional tests)');
    '';
    'DATA HANDLING & UNITS:';
    sprintf('  - Force units auto-detected:  %s', force_units_detected);
    sprintf('  - Strain source detected:     %s', strain_source);
    sprintf('  - Import cleaning applied:    space-before-dot fixed, commas->dots, whitespace removed');
    '';
    'NOTES:';
    '  - Script uses UTS (peak stress) as primary "failure" metric to avoid mis-reporting unloading negative stresses.';
    '  - To fully populate MAT_54 you must provide transverse (90°) tensile tests (E2), shear tests (G12), and Poisson measurements (PR12).';
    '  - If values seem unrealistic (e.g. strain@UTS >> 0.02), check column mapping and units.';
    '============================================================'
    };

% Print to console and file
for k=1:numel(report_lines)
    disp(report_lines{k});
    if fidr ~= -1
        fprintf(fidr, '%s\n', report_lines{k});
    end
end

if fidr ~= -1
    fclose(fidr);
    fprintf('\nReport saved to: %s\n', fullfile(pwd, report_filename));
end

if ~isempty(fallback_note)
    fprintf('\n*** NOTE: %s\n\n', fallback_note);
end

fprintf('\nAnalysis complete.\n');

