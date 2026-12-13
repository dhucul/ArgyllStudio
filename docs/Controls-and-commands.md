# Argyll Studio controls and commands

Command flags are case sensitive and belong to individual tools. A flag in one tool can mean something completely different in another.

## White point and brightness

**White point → Direct USB** opens by default. To compare white with and without video calibration, set the neutral patch to 100%, take a reading, then select **Bypass display calibration curves** and repeat. The White point checkbox starts off and affects only Direct USB spot readings and greyscale sequences in White point. The monitor’s hardware preset and selected meter corrections stay active.

With bypass on, Argyll Studio checks the display response with the meter, verifies linear video curves before and after the measurement, and restores the previous calibration even if you stop the reading. Studio Display XDR uses temporary copies of the active ColorSync profile during the optical check, even when the starting curves are linear. If verification or restoration fails, the app reports the problem and discards the sample. History and CSV mark these readings **Curves bypassed**, and `spectra.json` records `calibrationCurvesBypassed`.

**White point → Native display → Measure display** runs `dispcal -R -v` with the selected instrument, monitor, and test-window options. Argyll creates the measurement patches, performs the monitor report, and exits. White brightness (cd/m²), x/y chromaticity, and classic correlated colour temperature (CCT) populate the result cards and reading history. Black level, gamma, contrast, daylight temperatures, and visual temperatures remain in the complete output.

| Method or command | Effect |
| --- | --- |
| Native display: `dispcal -R -v` | Measure the native response, requesting bypass of the current video calibration. If Argyll cannot bypass calibration, the app explicitly labels the available as-is response as unconfirmed native. |
| Current calibration: `dispcal -r -v` | Measure with the currently loaded calibration applied. |
| Spot measurement: `spotread -v -e -x -T` | Repeated absolute emissive spot measurements, optionally with a static `dispwin` white patch. Explicitly selected rather than the default method. |
| `dispwin -r -v` | Test video-LUT loading and beeps. This does not take instrument measurements or report monitor white point. It can visibly darken/lighten the display during its test. |
| `dispwin -R` | Not an available option in ArgyllCMS 3.5.0. Use `dispcal -R` for a native monitor report. |

Do not confuse lowercase `-v` (verbose text) with uppercase `-V` in `dispwin` (verify loaded calibration curves). Likewise `-R` in `spotread` means a reference spectrum file, not a monitor report.

### SpectroKit spot readings

In **White point → Direct USB**, select **Calibrite Display Plus HL** and enable **Use SpectroKit for spots and comparisons** before starting a session. Quit other meter apps and connect just one HL. Swing its diffuser away from the lens. Select the display, start the session and check the **SpectroKit EDR** name. Center the meter over the crosshair and choose **Take reading**. Use **Show patch** to repeat.

**Studio Display XDR** uses `typeA.edr`. The selected display’s hardware IDs determine this choice. On macOS 27.2.1 (26B131), Pro Display Calibrator build 214.3.3 maps Apple vendor `0x0610` and product IDs `0xAE40–0xAE43` to project J427. Its Calibrite path calls `connectedDevicesWithDisplayType:` with `typeA`. The tested XDR reported `0xAE42`.

SpectroKit labels custom corrections `CustomEDR`. Argyll Studio checks the active EDR descriptor for `typeA` when the session starts and before each measurement. If it cannot confirm the correction, it stops without saving a reading. On the tested Mac, all four loaded spectra matched the 381 samples per spectrum in SpectroKit’s `Resources/custom/typeA.edr`. Older RG Phosphor readings keep their original labels. Other display families continue to use the framework default, which may not match their backlight.

SpectroKit reports luminance and CIE 1931 2° x/y. The app calculates XYZ and records the EDR in history, CSV and `spectra.json`. Each reading checks the meter serial and EDR against the start of the session. The selected CCMX, alternate observer, greyscale sequence and curve bypass are inactive for these spots. Their settings are preserved. Calibration, profiling, CCMX capture and i1Pro 3 Plus measurements keep their native readers.

SpectroKit is a private macOS framework. Availability and results can change with system updates. If it is unavailable or a reading fails, turn off the option and start a native session.

### Paired meter comparison

In **White point → Direct USB**, select **Calibrite Display Plus HL**, enable **Use SpectroKit for spots and comparisons**, and select **Studio Display XDR**. Finish any active spot session first. Under **Paired comparison**, choose **Quick** or **Full**.

- **Quick** measures 12 patches in order. White, 75%, 50%, 25% and 10% grey, red, green, blue, cyan, magenta, yellow, then white again.
- **Full** uses the 43-patch correlation chart, including repeated whites, several intensities of the primaries and secondaries, mixed colours and repeated 4–10% greys.

Use **i1Pro reference** to choose the initial calculation. **Direct USB** uses the measured XYZ. **i1Profiler model** uses the same spectral calculation as **Show i1Profiler comparison** for spots. Argyll Studio calculates both from one i1Pro pass. Switch between them in the results to update the white point, group analysis and patch details. The HL readings and `typeA.edr` stay fixed. The modeled values are calculated locally from the measured spectra and do not require i1Profiler.

1. Set patch area and settling time. Automatic uses 25% area and five seconds per patch on Studio Display XDR. Choose **Start paired comparison**. Keep the brightness, room lighting and display preset fixed throughout.
2. Connect the i1Pro 3 Plus. Fit its standard aperture, remove the diffuser, seat it on its matching white tile and open the slider. Click **Calibrate on tile**. Center its aperture on the crosshair and choose **Measure i1Pro 3 Plus chart**.
3. When the chart closes, remove the spectrometer and connect the Display Plus HL. Choose **Show Display Plus HL placement patch**. Swing the diffuser away and center the sensor flush against the same mark. Click **Measure Display Plus HL chart**. The app verifies `typeA.edr` and the HL serial throughout this pass.
4. Keep Argyll Studio in the foreground during each pass. Press Esc during measurement or **Stop capture** to cancel. If SpectroKit returns invalid luminance or chromaticity, the app retries that patch up to twice without advancing the chart. A device error, changed meter, wrong correction or changed display setup stops the pass. If the HL pass fails and the display setup is still valid, retry the HL chart without repeating the reference pass.

Both passes use the same RGB sequence, patch geometry, delay, current display calibration and CIE 1931 2° observer. The reference uses standard 10 nm Direct USB readings and standard exposure without slit correction. The comparison does not create or apply a CCMX, bypass curves, or install a profile.

**Reading the report.** ΔY is HL luminance minus the selected reference, in cd/m². ΔY % divides that gap by the selected reference Y and multiplies by 100. A positive bias means the HL reads brighter on average. Bias can hide opposite errors, so the table also averages the absolute gaps in percent and cd/m². A small absolute gap can look large as a percentage near black. Δu′v′ measures chromaticity distance independently of brightness.

**Meter agreement.** Both references use identical patches for each metric. Luminance includes every in-range patch with a usable Y comparison for both references. Chromaticity separately includes patches with usable Δu′v′ for both references. The panel shows how many patches were excluded for each metric. The other rows split the selected reference into white, greys above 10%, greys up to 10% and colours. Grey groups use RGB drive level. Counts show usable Y and chromaticity pairs separately. Each occurrence of a repeated patch counts once. The closest-reference summary uses the same mean absolute percentage and mean Δu′v′ shown in the top two rows. The group averages and largest gaps follow the same inclusion rules. A smaller gap indicates closer agreement with the HL. Establishing absolute accuracy requires an independent reference.

Direct USB readings outside 0.2–5,000 cd/m² retain raw XYZ and are excluded from both calculations. The model uses the measured luminance to check that range. If a saturated colour has a slightly negative X or Z after spectral integration, its positive Y can still count toward luminance. The affected calculation leaves x, y and Δu′v′ blank. Patch details keep any available individual differences, including values omitted from the shared scores.

**White repeatability.** Each meter’s white readings must stay within 3% luminance and 0.0008 Δu′v′ of its own mean. If either pass is unstable or lacks usable white readings, the app hides the mean white comparison and identifies the affected meter. Individual readings remain in the table. White rows in the CSV include warnings in **Status**. The JSON records `referenceWhite` and `hlWhite` for each calculation as `stable`, `unstable` or `unavailable`.

**Saved files.** Under the working folder, **Meter Comparisons** contains one folder per session. The first pass saves `reference.json`. A completed pair adds `comparison.csv` with RGB, both XYZ and x/y results, differences and range flags, and `comparison.json` with the original measurements, reference spectra, serial numbers and display setup. The CSV keeps the original Direct USB columns and appends the i1Profiler model values, differences, group, initial reference and **Included in Y** and **Included in colour** flags. The JSON includes both summaries and the shared-patch comparison. Use **Reveal comparison CSV** or **Open session folder** in the result panel.

**Clear and reopen.** **Clear chart** removes the displayed comparison while keeping its files. Under **White point → Measurement method**, choose **Open paired comparison…** and select a saved `comparison.json` to recalculate both references, including for older sessions. Keep this file if you want to revisit the chart. It contains both meters’ data and the spectra. **Export both references…** creates a separate folder for updated results.

If `reference.json` cannot be saved, the app keeps the i1Pro spectra in memory and pauses before the meter swap. Choose **Retry saving reference** or **Save in another folder…**. A new folder receives the reference, session log and subsequent comparison files. Keep the display settings unchanged. After saving, continue with the HL. Discarding the unsaved reference ends the capture.

If the final JSON or CSV export fails, the result panel keeps the full report in memory. Choose **Retry export** to save both files in the session folder or **Save in another folder…** to create a new folder containing the CSV and JSON. Save the pending report before starting another comparison, or choose **Clear chart** and confirm **Discard**. Discarding leaves any files already written on disk.

## Shared monitor and instrument controls

| Control | Generated argument | Where it applies |
| --- | --- | --- |
| Monitor | `-dN` | `dispcal`, `dispread`, and the optional `dispwin` spot patch. `spotread` itself has no monitor-selection `-d`; its `-d` is a density report. The monitor selector is disabled for spot measurements with the patch switched off. |
| Instrument port | `-cN` | `dispcal`, `dispread`, and `spotread`; numbering comes from Argyll's discovered device list. |
| Observer / CMF | `-Q observer` or `-Q /path/observer.cmf` | Instrument colour calculations in `dispcal`, `dispread`, and `spotread`. Defaults to `1931_2`. Imported file paths stay a single argument, including when they contain spaces. |
| Display mode | `-y code` | Instrument-specific display mode. Blank omits the flag and uses Argyll's default. Check installed tool help for the connected instrument's codes. |
| High resolution spectrum | `-H` | Requests high-resolution spectra from a compatible instrument. |
| Colorimeter correction | `-X path` | `.ccmx` or `.ccss` correction. None is normally appropriate for an i1Pro3 Plus spectrometer. |
| Patch scale | `-P 0.5,0.5,scale` | Centres and scales the test window for `dispcal`, `dispread`, or the spot patch's `dispwin`. |
| Black background | `-F` | Black surround behind the patch. |
| Video signal range | `-E` | Limited-range patch encoding (16–235). Leave off for normal full-range RGB desktop output. A video tone curve and a limited signal range are separate choices. |
| Drift compensation | Omit `-I`, or `-Iw`, `-Ib`, `-Ibw` | No compensation, white, black, or both; used by `dispcal` reports/calibration and `dispread`. Not a `spotread` setting. |

Controls on the Calibration and White point screens share these instrument/window settings. Each screen displays the exact command it will run. Only the options supported by the selected tool are included.

Manual port selection follows the installed 3.5.0 tool limits: `dispcal` and `dispread` accept 1–50; `spotread` accepts 1–40. An out-of-range selection is explained before starting the guided command.

## CIE observers

An observer is a mathematical model of human colour matching. The i1Pro3 Plus measures a spectrum; the selected observer converts it into XYZ and chromaticity values. Changing observers can change reported white point, colour temperature, and Y for the same light. It also changes the colour values used during calibration. The year identifies the model, not an accuracy or quality setting.

Use **CIE 1931 2°** for ordinary monitor calibration, conventional ICC profiles, and standard cd/m² brightness measurements. Ordinary ICC colour management assumes this observer. Argyll notes that alternate observers use a different Y weighting, so their Y values are not exact standard cd/m² even if tool output uses that label. Compare results obtained using the same observer. For Studio Display XDR, also match the observer to the selected display preset as described below.

The 2° and 10° refer to the visual field used to model colour matching. Two degrees represents a small central field; ten degrees represents a larger field. They do not configure the instrument aperture or measuring angle, and monitor size alone is not a reason to change observers.

| App choice | `-Q` value | Meaning |
| --- | --- | --- |
| CIE 1931 · 2° (standard) | `1931_2` | Conventional standard and Argyll default. Recommended for normal use. |
| CIE 1964 · 10° | `1964_10` | Standard model for a larger visual field; use when a measurement specification requires it. |
| CIE 2015 · 2° | `2015_2` | Modern cone-based small-field model; useful for studying visual matches with spectra. |
| CIE 2015 · 10° | `2015_10` | Modern cone-based larger-field model. |
| Stiles–Burch 1955 · 2° | `1955_2` | Alternative historical colour-matching data. |
| Shaw–Fairchild 1997 · 2° | `shaw` | Alternative research observer. |
| Judd–Vos 1978 · 2° | `1978_2` | Modified 1931 functions, addressing short-wavelength response. |
| CIE 1964 · corrected 10° | `1964_10c` | Argyll's matrix-adjusted 1964 observer, brought closer to 1931 results. In 3.5.0 use it with dispcal or dispread. The spotread and ccxxmake workflows do not support it. |

Command lab also accepts a custom `.cmf` observer file, for example `-Q '/path/My observer.cmf'`. The Stiles–Burch and Judd–Vos names are display labels; the executable receives only `1955_2` or `1978_2`. Saved selections from older app versions are corrected automatically.

References: [Argyll observer options and Y caveat](https://www.argyllcms.com/doc/dispcal.html#Q), [CIE standard observers and visual fields](https://www.cie.co.at/publications/colorimetry-part-1-cie-standard-colorimetric-observers-0), [ICC colorimetry assumptions](https://registry.color.org/colorimetry-data/), and [ICC recommendations on tristimulus calculation](https://color.org/technotes/ICC_TN-06-2025_Recommendations_on_calculation_of_tristimulus_values.pdf).

## Calibration curve bypass (Direct USB)

Each **Bypass display calibration curves** checkbox starts off and works independently. Studio Display XDR keeps its hardware preset throughout the measurement. The app checks the display curves during capture and restores the original calibration after each pass, including when you cancel.

Before a spot reading, a greyscale sequence, a profiling run, or each CCMX pass, the meter reads a 50% gray patch three times. The app starts with linear curves, scales them to 80%, then returns to linear curves. The middle reading must be at least 8% dimmer than both linear readings. The last must be within 8% of the first. Keep the meter in place until the requested measurement finishes. The three checks are excluded from your results.

Argyll Studio samples ICC calibration formulas at the selected display’s gamma table size. Existing sampled ICC tables keep their original samples. On Core Graphics displays, the app checks whether a single hardware precision explains rounding across all three channels. It uses the confirmed readback to detect later changes.

If XDR recovery is pending, select the original preset and choose **Refresh devices** to retry recovery. If another app changes the curves on a Core Graphics display or the app cannot confirm which curves are loaded, Argyll Studio stops and reports the location of the saved original curves. It leaves unrecognized curves in place.

| Location | With bypass selected |
| --- | --- |
| White point | Uses linear curves for a single reading. You can change the setting between readings. |
| Calibration → Profile current response | Measures the profiling chart and independent patches with linear curves. Checks the ICC for matching linear curves before saving. Installing that ICC loads linear curves. |
| Corrections → CCMX | Uses linear curves for the spectrometer chart, all three independent white samples, and the colorimeter chart. Restores the original calibration between passes and locks the selection until capture ends. |

The profile report and independent white report record `calibrationCurvesBypassed`. Both .ti3 charts and the saved CCMX record `ARGYLLSTUDIO_CALIBRATION_CURVES_BYPASSED`. The native fitter accepts two older charts without this field or two charts with the same setting. Keep the display preset and brightness fixed between meter passes.

**Calibrate only** and **Calibrate + profile** manage the curves automatically. **Profiles** checks the installed calibration regardless of these options.

## Automatic greyscale (Direct USB)

**ArgyllCMS spot measurements.** When the automatic white patch is enabled, Studio waits for `dispwin` to report full white and lets it settle for 300 ms before starting `spotread`, including one-shot mode. If no confirmation arrives within 15 seconds the session stops. For a separately prepared white, turn off the automatic patch.

**Automatic greyscale sequence.** In **White point → Direct USB**, tick **Automatic greyscale sequence**. In **Calibration → Direct USB**, choose **Automatic greyscale sequence** under **Workflow**. Start a session and calibrate on the tile if prompted. Align the meter on the white crossbar, click **Measure greyscale**, and leave it in place through all ten neutral signal levels.

**100% → 75% → 50% → 25% → 10% → 5% → 3% → 2% → 1% → 0%**

The summary shows the 100% white patch. The table and CSV keep all ten measurements in capture order. Below 0.2 cd/m², i1Pro3 Plus readings carry a **Below range** flag. Y remains a raw estimate and can be negative near black. The app leaves x, y and CCT blank in the CSV for those patches. Extended exposure does not change this limit.

When reopening earlier history, the app groups ten consecutive matching levels into a sequence. Incomplete older runs remain in history as individual readings. Deleting a newer spot reading restores the preceding sequence if it is the latest remaining result. If you delete the white row, the summary shows the last remaining patch and its range warning when applicable.

**i1Pro3 Plus tile calibration.** Fully open the cover of the matching white tile and seat the meter firmly. Direct USB checks each of the three LED exposures against the factory reference after fitting the wavelength offset. The app rejects a calibration if even one normalized root mean square (RMS) error exceeds 3%, if the three offsets span more than 0.12 detector samples, or if a factory width or drift check fails. The 3% shape limit is a Studio setting evaluated with archived captures from one meter. A genuine positive or negative shift can pass. If the app rejects a calibration, check the aperture and tile, reseat the meter and retry. A failed attempt clears the previous calibration. Repeated rejection warrants a check with the manufacturer's diagnostics.

**Calibration records.** Each Direct USB wavelength and dark calibration attempt that reaches capture writes a separate `tile-calibration-<UUID>.json` in the session folder. This covers display, ambient, printed swatches and CCMX reference checks. The file records the meter serial, reference data, raw dark and LED packets, timing and available fit results. Each burst stores its frames as Base64, with 268 bytes per complete frame. An accepted wavelength fit has an `acceptedShift`. A rejected attempt records the failure and retains available packets. The file describes the wavelength and dark step only. Further reflective white and display checks can still fail. A write error prevents use of the new calibration. Match the UUID to the calibration ID in the session log or in the spectrometer acquisition details in `spectra.json`.

**Repeating a white check.** Use a neutral 100% patch. Direct USB checks the display, preset, ICC profile and readable video curves during the session. Restart if the setup changes. The result card compares consecutive recorded full whites when the meter, display, observer, processing and curve settings match. It flags a change above 0.0008 Δu′v′ or 3% in luminance and identifies a fresh tile calibration. When both records contain a wavelength offset, the card shows the previous and current offsets in detector samples. Older records without setup details are skipped. Raw exposure details and the corresponding reading ID are in `spectra.json`.

**Repeated chart whites.** Calibration and CCMX reject individual whites farther than 0.0008 Δu′v′ or 3% in Y from their group mean. Shadow refinement and installed D65 verification use 0.00075 and 0.5%. These are application checks. They do not certify meter accuracy.

**Switching settings during a White point session.** Change between a single patch and automatic greyscale, or adjust the patch level, colour, exposure, grid or curve bypass. The current result clears immediately. Choose **Show patch** if the patch is closed, then take the next measurement. The meter stays calibrated. Earlier readings remain in **Reading history**. The Calibration tab also clears its greyscale result when you change the meter, display, exposure or grid, even when White point uses a different measurement method.

**Export last greyscale CSV** saves the latest sequence in history. If a run stopped early, you deleted levels or the 100-reading limit removed levels, **Export partial greyscale CSV** shows how many levels remain and suggests the filename `greyscale-partial.csv`.

The black patch blends into the surround. Press Esc to stop early. The results table shows each measured level and offers **Export greyscale CSV**. A dash means colour data is unavailable. The session also saves the readings in history and the patch RGB values in **spectra.json**. Turn off the White point checkbox to return to your previous manual level and colour. The Calibration workflow measures the current display without changing curves or creating an ICC. The sequence stops if the display, preset or active ICC changes unexpectedly. Restore the original setup and start a new sequence to get a complete set.

With an emissive slit profile loaded, **White point** and **Calibration** both report the corrected value within the meter’s usable range. White point also shows the uncorrected baseline. Earlier history marked **Slit baseline** contains uncorrected values. Both workflows keep both spectra in **spectra.json**. If the readings archive fails to save, choose **Retry saving readings**. The measured rows remain in history and the greyscale export during recovery.

The i1Pro3 Plus **Extended dark patches** setting increases detector sampling to about six seconds when the preview indicates a dim patch. It works independently of the sequence. With normal curves, each completed patch is saved before the next. With **Bypass display calibration curves** in White point, the three optical checks run once and the sequence is saved only after successful restoration.

## Display patches (Direct USB)

**Patch area and settling time.** For new Direct USB white point, greyscale, calibration, profile and CCMX captures, Automatic uses 25% area and a 5-second wait on Studio Display XDR. Other displays default to 10% and 300 ms. You can select 10%, 25%, 50% or full screen and wait 300 ms, 2, 5, 10 or 60 seconds. Manual choices persist across displays and sessions. Select Automatic to follow the display again.

The compact crosshair is for placement. During measurement it disappears and the centered patch covers the chosen area, with black outside it. A 25% area window fills half the width and half the height. Leave the white signal at 100% to measure white. The wait applies before every reading, including each greyscale level and curve bypass probe. Press Esc to stop. A long delay can add several minutes to a sequence.

Give the screen and meter time to stabilize. The delay does not guarantee a steady first reading. Compare repeated readings with the same area, wait and display settings. History, CSV exports and session data record area and settling time. Older readings show those settings only when the recorded protocol identifies them.

Each chart keeps one area and delay for all ramps, probes and verification patches. Both CCMX charts and the independent reference white check share these settings. The app records them in the session report or paired TI3 charts and the resulting CCMX. Choose a shorter wait if the chart delays alone would consume the spectrometer’s 30-minute tile calibration.

When a selected CCMX records a different area or delay, the Direct USB measurement and calibration panels show both settings. The app keeps your selection. For a closer comparison, match the settings or capture a new CCMX. Files without recognizable patch settings cannot be compared.

Installed-profile verification reuses the settings recorded during calibration, including 10% and 300 ms for earlier tagged profiles. When the original settings are missing or unsupported, the app can install the profile but skips the optical check and explains why.

On Studio Display XDR, optical verification of a calibrated D65 ICC uses the i1Pro 3 Plus, even for profiles created with a colorimeter. A full check can take up to 70 readings. A 60-second delay can exhaust the 30-minute tile calibration. Studio warns before capture and offers **Cancel** or **Install without verification** before changing the display. To run the full check, create a new profile with a shorter delay. Automatic uses five seconds on this display. Meter acquisition and placement add time to each run.

The pointer is hidden during presentation and restored when it ends. The app discards interrupted captures if the patch becomes hidden, the active Space changes, or Argyll Studio loses focus. CCMX fitting requires matching patch protocol tags when either chart declares one. Older ICCs can still be installed. Optical verification requires a calibration recorded with the current patch protocol.

## Slit-function comparison (Direct USB)

Load a measured profile before starting a Direct USB session. The connected meter must match the profile's serial number. The emissive profile selection is shared across **White point**, **Calibration**, and **Corrections → CCMX → Direct USB**.

| Workflow | How it uses the profile |
| --- | --- |
| White point | Saves paired baseline and corrected readings from one exposure on the 3.33 nm grid. Choose a neutral, primary, or secondary patch. |
| Calibration | Uses corrected spectra for native calibration, profiling, and measurement of validation patches. The session report records the profile fingerprint. |
| CCMX | Uses corrected spectra for the reference chart and its independent white check. The reference chart and fitted CCMX record the profile fingerprint. |
| Profiles | The optical ICC check reuses the exact emissive profile recorded by Calibration or its CCMX reference. Keep the session's `slit-function.json` beside the ICC or load the matching profile in Calibration. |
| Ambient light | Uses a diffuser-specific profile at 3.33 nm before calculating illuminance and colour. |
| Printed swatches | Uses a profile for the current M0–M3 condition on the 10 nm normalized reflectance spectrum before calculating D50 XYZ and Lab. |

The comparison and corrections use the selected observer. Remove the slit profile in the relevant tab with **Clear slit function**.

Use the following fields in the JSON profile.

| Field | Value |
| --- | --- |
| `version` | `1` |
| `meterSerial` | Numeric serial number reported by the driver |
| `mode` | `emissive`, `ambient`, `M0`, `M1`, `M2`, or `M3`. Existing files with this field omitted are emissive profiles. |
| `offsetStepNanometers` | `3.3333333333333335` for emissive or ambient. Use `10` for M0–M3. |
| `lines` | Array in ascending order of true source wavelength, spanning at least 380–730 nm |
| `lines[].wavelengthNanometers` | Known central wavelength of the narrow-line calibration source |
| `lines[].response` | Finite, nonnegative samples with positive area. Use the same odd length for every line. Use 3–105 samples for emissive or ambient and 3–35 for M0–M3. The middle sample corresponds to zero offset from the true source wavelength. |

Characterize the effective response at independently known wavelengths for the intended optical setup and processing stage. For emissive and ambient, use the calibrated fine-grid reconstruction and include the diffuser in ambient mode. For swatches, characterize the response of the normalized reflectance result in the selected condition. Sample each response at the listed offset spacing around the known line wavelength. Include its tails and use enough calibration lines to capture changes in shape across the visible range. The nominal optical resolution alone does not specify this response. [CIE guidance on bandpass and measurement interval](https://www.cie.co.at/publications/effect-instrumental-bandpass-function-and-measurement-interval-spectral-quantities)

The solver interpolates unit-area responses between the measured lines and applies nonnegative regularized least squares before XYZ integration. It models spectral support over 380–730 nm. Treat spectra with significant energy near the limits cautiously. White point's `spectra.json` stores device RGB, display identity information when available, both spectra and XYZ triples, the observer, algorithm version, and the profile SHA-256. Ambient and swatch readings record the applied profile fingerprint. Sessions archive loaded profiles, and CCMX copies carry a fingerprint-named companion JSON when the profile is available.

Slit correction retains the baseline spectrum and XYZ for emissive readings below 0.2 cd/m², and the baseline spectrum and lux reading for ambient readings below 1 lx. The CCMX reference chart records whether correction was applied to each patch. Swatch deconvolution preserves wavelength-independent reflectance across the measured range, including the first and last bands. Optical verification requires the original profile and slit-correction algorithm revision to match.

For Studio Display XDR verification, select a CIE 1931 reference preset such as **Photography (P3-D65)**. Keep the preset, brightness, patch size, screen position and surround fixed. Repeat white, RGB, CMY and several neutral levels with the i1Pro 3 Plus and an independent reference spectroradiometer set to CIE 1931. The comparison uses the app's SDR device-RGB patches. Apple's general-use XDR presets use Apple CMF 2026 and require that observer for a preset-accuracy assessment. [Apple display measurement guidance](https://support.apple.com/en-ca/105101)

Compare each paired exposure to the matching reference patch. Use absolute Y error in cd/m² and chromaticity error in CIE 1976 Δu′v′. For XYZ let `D = X + 15Y + 3Z`, `u′ = 4X/D` and `v′ = 9Y/D`. Score chromaticity only when both branches and the reference are in range and the baseline is at least 0.2 cd/m². Compare per-patch bias and repeatability as well as average and worst errors, and account for the reference's uncertainty before treating an improvement as real.

## Direct USB observers

**Observer / CMF** is shared by White point, Calibration, Corrections, Ambient light, and Printed swatches. Select a bundled **CIE 1931 2°**, **CIE 2015 2°**, or **CIE 2015 10°** observer, or import **Apple CMF 2026** or a custom table. On Profiles, optical verification restores the original calibration observer and checks the table fingerprint. The CIE 2015 data use the cone-fundamental-based XYZ tables from CIE 170-2:2015. [CIE 2° data](https://doi.org/10.25039/CIE.DS.548rw69q) · [CIE 10° data](https://doi.org/10.25039/CIE.DS.dm6qiig7)

The i1Pro 3 Plus applies the selected sensitivities to its measured spectrum after any slit correction. White point shows both CIE 1960 `(u,v)` and primed `(u′,v′)` coordinates, the distance from the selected observer's D65 in primed coordinates, and a separately labelled McCamy estimate. The normal CCT readout uses the selected observer's Planckian locus. Ambient light uses the selection for chromaticity and CCT and keeps CIE 1931 photometry for lux. Printed swatches use the selected observer with D50 to calculate Lab.

Native calibration uses the selected observer for white-point and tone targets. An alternate observer's Y uses the selected CMF weighting. The i1Pro 3 Plus also records CIE 1931 XYZ from the same spectra for ICC profiling and standard photometric thresholds. A colorimeter can use an alternate observer through a matching Direct USB CCMX. Fit one in Corrections with the i1Pro 3 Plus as reference. Creating an ICC with an alternate observer selected requires the i1Pro 3 Plus. Alternate-observer CCMX files store a separate photometric Y fit for low-light checks and validation in cd/m². Older alternate-observer CCMX files can be refitted from the original reference and colorimeter .ti3 charts. Corrections labels raw chromaticity error in CIE 1931 and corrected chromaticity error in the reference observer.

## Apple CMF 2026 and imported observers

Apple CMF 2026 requires imported X/Y/Z sensitivity curves from Apple or a vendor. [Apple CMF 2026 technology overview](https://www.apple.com/iphone/pdf/Display_Color_Calibration_with_Apple_CMF_Tech_Overview_SEPT_2026.pdf)

Apple says Studio Display XDR's **Apple XDR Display (P3-2000 nits)** and **Apple XDR Display (P3 + Adobe RGB-2000 nits)** general-use presets use Apple CMF 2026. Reference presets, including **Photography (P3-D65)** and **Internet and Web (sRGB)**, use CIE 1931. The measurement CMF must match the display preset. The observer setting does not switch the display preset. See [Apple's measurement guidance](https://support.apple.com/105101) and [Studio Display XDR technology overview](https://www.apple.com/studio-display-xdr/pdf/Studio_Display_XDR_Technology_Overview_White_Paper.pdf).

To use Apple CMF 2026, obtain its actual spectral sensitivity curves from Apple or a vendor that supplies them. On White point or Calibration, select **Observer / CMF → Apple CMF 2026 · import required**, then **Import CMF or CSV…**. Import an Argyll `.cmf` file or CSV containing wavelength in nanometres followed by X, Y and Z sensitivities. The optional CSV header is `wavelength_nm,x_bar,y_bar,z_bar`. A CSV of white-point coordinates, an ICC profile, a CCSS display correction, or a screenshot of a graph is not an observer file.

Accepted data has 4–601 uniformly spaced spectral bands, increasing at intervals of at least 1 nm, and three finite, nonzero response curves. For Direct USB, imported tables must cover 380–730 nm to match the meter’s wavelength range. Signed sensitivities are preserved. Native `.cmf` normalization is preserved; CSV uses normalization 1. No fitting, resampling, white-point offset, or curve normalization is performed. Other vendor formats require a documented conversion to this format first. X, Y and Z curve order and absolute scaling must be correct in the supplied data.

The app checks the format, copies the converted `.cmf` into `~/Library/Application Support/ArgyllStudio/Observers`, and records the original filename, import date, wavelength range and SHA-256 fingerprints. Imported data survives moving the source file and app updates. Missing or changed managed files block measurement until reimported. Format checks and hashes do not authenticate that a file was published by Apple; use a trusted source. The Apple label identifies the slot chosen by the user. **Custom CMF file…** imports other observers through the same mechanism.

Direct USB uses Apple's published D65 coordinates **x = 0.3144, y = 0.3302** for the D65 target when the Apple observer is selected. It calculates readings from the imported sensitivities. Full calibration accuracy under Apple CMF 2026 requires verification with genuine curves and reference measurements. [Apple CMF 2026 reference coordinates](https://www.apple.com/iphone/pdf/Display_Color_Calibration_with_Apple_CMF_Tech_Overview_SEPT_2026.pdf)

The ArgyllCMS paths `dispcal -R`, `dispcal -r`, and `spotread` pass the imported file using `-Q`. ArgyllCMS calibration and detailed patch readings pass it through the same way as other observers. Use CIE 1931 for conventional ICC profiles created through ArgyllCMS.

Saved readings retain the observer name/selection and imported data fingerprint. The CSV export includes those fields and the Y unit. CIE 1931 readings use `cd/m²`; alternate observers are labelled `Y · selected CMF` to distinguish their weighting. Historical readings made before observer tracking show **Observer not recorded**. Compare white point and Y only with matching observers, data versions, display presets and measurement conditions.

## Calibration and profiling controls

| Control | Generated argument / behaviour |
| --- | --- |
| Target white point | `-t6500`, `-t5000`, `-t5500`, or a custom daylight temperature. Native omits `-t`. |
| Target brightness | `-bvalue`, in cd/m². Blank omits the brightness target. This is a calibration target, not the measured brightness. |
| Gamma 2.2 / 2.4 | `-g2.2` / `-g2.4`. |
| sRGB / L* / Rec.709 | `-gs` / `-gl` / `-g709`. Ambient-viewing adjustments for Rec.709 can be supplied through additional `dispcal` options; they are not inferred from the preset. |
| BT.1886 | `-G2.4 -f0`. |
| Quality | Low / medium / high map to `-ql` / `-qm` / `-qh`. Applied to `dispcal`, and to `colprof` in a detailed profile. |
| Profile name | `dispcal -O description` for a quick profile; `colprof -D description` for a detailed profile. Guided output basenames remain `monitor`. |
| Adjust monitor controls first | Checked: omit `-m`, showing Argyll's adjustment menu. Unchecked: send `-m` to skip adjustment and start calibration. |
| Save spectra | `dispread -s`. Enabled only for Detailed profile, which actually runs `dispread`. |
| Total patches | `targen -fN`, including fixed greyscale/white/black points; the guided target also sets `-d3 -g16` for video RGB and greyscale steps. |
| ICC profile type | `colprof -as`, `-aS`, `-aX`, `-al`, or `-ag`, matching the selected shaper/matrix or LUT algorithm. Detailed profile only. |

Quick profile runs `dispcal` with `-o monitor.icc`. Detailed profile runs `dispcal`, `targen`, `dispread -k monitor.cal`, then `colprof`. Calibration only runs `dispcal` without `-o`. Every guided calibration creates a new session folder.

Calibration target brightness, white point, tone response, quality, and profile settings do not apply to a monitor measurement report. The `dispcal -R/-r` report commands omit those calibration targets.

Additional flags on guided screens add options without named controls. Managed flags are rejected with an explanation instead of silently overriding a visible control. Command lab keeps unrestricted flag, filename, and ordering access, including custom white x/y coordinates, black-body targets, update/verification workflows, and every other option in the installed tool help.

## Profiles

| Action | Command |
| --- | --- |
| Install | `dispwin -v -dN -Su -I profile.icc`: assign the profile to the selected monitor for the current macOS user. |
| Load curves | `dispwin -v -dN profile.icc`: load the profile's calibration curves. |
| Verify loaded curves | `dispwin -v -dN -V profile.icc`: compare current video curves with the profile; a mismatch is reported even when Argyll exits with zero. This is not an instrument colour-accuracy test. |
| Reload installed calibration | `dispwin -v -dN -L`: restore curves from the currently installed profile. |

Opening a profile adds its original file to the library; it does not install it. Imported paths survive refreshes and app relaunches. Missing video-LUT access and failed verification results are surfaced explicitly.

## Create and read correction files

**Corrections → CCMX → Direct USB** captures both meters and fits the correction in the app. Select the display and colorimeter, then click **Start Direct USB capture**. Calibrate the i1Pro3 Plus on its tile and click **Measure reference chart** after placing it on the center mark. The patch closes when the reference chart is saved. Return the i1Pro3 Plus to the white tile and click **Calibrate for white check**. Move it back to the center mark and click **Verify reference white**. Click **Show colorimeter placement patch**, switch meters, move the colorimeter diffuser away from the lens, and click **Measure colorimeter chart**. Keep the display preset and brightness fixed.

The app checks both the chart reference and the corrected colorimeter white against three readings taken after the independent tile calibration. It saves a matrix when each comparison is within 0.0008 Δu′v′ and its mean white luminance is within 3% of the independent reference mean. The chart folder includes `reference-white-check.json` with the independent readings. **Open captured charts** opens `reference.ti3`, `colorimeter.ti3`, and the validation CSV. The default location is **Documents → ArgyllStudio → Corrections → Measurement Charts**. Both files contain all 43 readings and preserve the patch roles for refitting. The reference file contains the spectrometer spectra. White and near-black readings are held out for validation. Corrections fitted to Direct USB readings require Direct USB for guided measurements.

The **ArgyllCMS** source runs `ccxxmake`. Choose **CCSS** to measure display spectra with your i1Pro3 Plus alone, for use with a compatible colorimeter. A CCMX is specific to the measured display, colorimeter and base display mode. The i1Pro3 Plus uses its own calibration.

These files describe a display/colorimeter correction. They do not supply Apple's CMF 2026 observer sensitivity functions. CCSS creation saves spectra without an observer choice. CCMX uses the shared observer; the corrected `1964_10c` observer is unavailable in this tool. CIE 1931 uses Argyll's default without `-o`, allowing reference measurements that contain XYZ without spectra. Other observer choices require reference spectra. Imported Apple/custom observer files are passed as `-o 1931_2 -o /path/observer.cmf`: the first option enables spectral conversion in Argyll 3.5.0, and the second selects the requested curves. This applies to both measurement and file conversion modes, and appears in the command preview.

| Creation control | ccxxmake argument and scope |
| --- | --- |
| CCSS / CCMX | CCSS adds `-S`; CCMX omits it. The output extension is `.ccss` / `.ccmx`. |
| Description | `-E description`. This is file metadata, separate from other tools' video-range flags. |
| Display make/model | `-I displayname`. Blank uses the monitor name discovered by the app. |
| Display technology | Required `-t code`. Generic LCD is `l`; other installed codes are listed by `ccxxmake -??`. This is a technology code, not a white-point temperature. |
| Output filename | Final positional argument; a new session folder protects existing files. |
| Monitor and initial instrument | `-dN` and `-cN`. The initial port accepts 1–40 in 3.5.0. Instruments can be switched through ccxxmake's menu. Shared monitor/instrument selectors are used. |
| Patch combination steps | `-sN`, 1–16, default 3. Measurement mode only. |
| Patch scale and background | Centred `-P 0.5,0.5,scale` and optional `-F`. Measurement mode only. |
| High-resolution spectrum | `-H`, if supported by the instrument. Measurement mode only. |
| Spectrometer mode | `-z code`; blank uses the default. Measurement mode only. |
| Colorimeter base mode | `-y code`, CCMX measurement mode only. Apply the resulting CCMX with that same base mode. |
| Observer | CCMX only: CIE 1931 omits `-o`; other built-ins use `-o observer`; imported files use `-o 1931_2 -o observer.cmf`. CCSS preserves spectra and does not use it. |
| Refresh mode | `-Y r` or `-Y n`; Automatic omits the flag. Available for measurements and existing files. In file mode it supplies missing refresh metadata; recorded metadata takes precedence. |
| Refresh rate override | `-Y R:Hz` with 5–150 Hz. Measurement mode only. |
| Non-adaptive integration | `-Y A`. Measurement mode only. |
| Existing measurements | `-f reference.ti3` for CCSS; `-f reference.ti3,colorimeter.ti3` for CCMX. Inputs are copied into the session under those names before execution, preserving source files and handling source paths containing commas. |

For **ArgyllCMS → CCMX**, use **two meters in this order**:

1. **i1Pro3 Plus first (reference spectrometer).** Start creation, choose **Select meter**, and choose the i1Pro3 from the meter buttons. Choose **Measure patches**. Follow the white-reference and screen-placement prompts using **Continue (Space)**, then wait for all patches to finish.
2. **i1Display Pro second (target colorimeter).** When the guide says the reference readings are complete, choose **Select meter** again and choose the i1Display Pro (or the other colorimeter you are correcting). Place it over the same display's test window and choose **Measure patches**. Keep the display preset, brightness and other settings unchanged. Selecting a meter does not measure patches; it must be followed by **Measure patches**.
3. **Save, then finish.** Save remains unavailable after the reference readings alone. Once both sets are complete, choose **Save correction**, then **Finish / Exit**. The app checks and opens the resulting `.ccmx` file.

The guide above the settings and beside the live console shows which readings are complete, the selected meter, and what to do next. Meter buttons appear only at Argyll's instrument-selection prompt and send a single device-selection key without Return. Device numbers can change; choose by meter name. The underlying menu keys remain **1** select, **2** measure, **3** save, **4** exit. Continue is for calibration and placement prompts and is unavailable at these menus. Save is enabled only when Argyll reports that the required readings are present.

For **CCSS**, use only the reference spectrometer: measure with the i1Pro3 Plus, save, then finish. Do not repeat with the colorimeter.

Keep both ArgyllCMS CCMX readings in the same creation session. Save the correction before closing the interactive session. Exit before saving invokes Argyll's confirmation. Stop cancels the command.

For **Existing .ti3 files**, choose spectral reference data for CCSS (for example `dispread -s` output), or matching reference and colorimeter measurements of the same RGB patches for CCMX. A standard-observer CCMX can use XYZ-only reference data. Leave **Missing refresh metadata (-Y)** on Automatic when the files record their refresh mode; otherwise select Refresh or Non-refresh for the measured display. This setting supplies missing metadata rather than replacing a recorded value. The command runs without instrument interaction. Patch/window, refresh-rate and integration controls are omitted in this mode. Argyll validates the measurement data while converting it. Commands, settings, copied inputs and the complete output log are saved in the new session.

After creation, the app validates and displays the file. To use it for readings, select it under **Corrections → Measurement correction → Choose correction…**. Use **Clear** there to remove the active selection. Select the corrected colorimeter in White point or Calibration.

New correction files appear in the **Corrections** folder inside the output folder set in Settings. **Last saved correction** shows the exact filename and location. Use **Show in Finder**, **Copy path**, or **Save a copy…** to access the file. The last saved location is restored when the app reopens.

The reader shows description, display, technology, instrument/reference, base mode, refresh information and creation date when supplied. It displays a CCMX's 3×3 matrix or a CCSS's spectral sample count, band count and wavelength range, plus the complete selectable file text. Reading validates structure and finite numeric values, not measurement accuracy or instrument suitability. The last inspected file and creation settings survive app relaunches.

If the previous saved correction is missing or invalid, opening a recovered correction immediately restores the location panel and its file actions. A valid, independently saved copy retains its own location when another file is inspected. **Save a copy…** also appends the destination to the completed session's on-disk log; **Export log** includes these entries even after **Clear output**.

Additional options such as `-N`, `-W`, `-U`, `-C`, `-M`, telephoto and ambient modes remain available in the extra-arguments field or unrestricted Command lab. Named controls retain priority and conflicting extra flags are rejected. **Installed help & technology codes** loads the installed tool's extended `-??` reference. [Argyll's ccxxmake documentation](https://www.argyllcms.com/doc/ccxxmake.html) describes the complete workflow and requirements.

## Keyboard and output controls

| Control | Meaning |
| --- | --- |
| Type in the output area | Sends actual keyboard characters to the running terminal process. The console takes focus when a command starts. |
| “Hit any key” prompt | Outside an editable text field, a normal key is forwarded while Argyll is waiting. For reference calibration, first place the instrument on the reflective white tile whose serial number is in the prompt. |
| Continue (Space) | Send one Space, without Return. |
| Return | Send a newline. |
| Esc | Send Escape; its meaning is determined by the current Argyll prompt. Q can also abort/exit where the prompt says so. |
| Text or menu choice + Send keys | Send exactly those characters, without Return; suitable for a numeric adjustment-menu choice. |
| Send line / Return in the text field | Send text followed by a newline; suitable for a line of values or a filename. |
| Keyboard menu | Send Ctrl+C (interrupt), Ctrl+D (end input), or Tab. Direct terminal input also supports these keys and arrow/navigation sequences. |
| Stop | Terminate the process group and cancel remaining workflow steps. |
| Follow output | Keep the latest output and prompts visible in normal chronological order, including after resizing. Turn off to read earlier text; turn on to jump immediately to the latest output. |
| Clear output | Clear displayed text only. Command parsing, readings, and the complete on-disk session log are retained. |
| Export log | Export the full session log, including cleared text. |
| Export readings | CSV with time, measurement method, observer, observer data SHA-256, absolute Y, Y unit, x/y, and CCT. |

Text fields keep their normal editing behaviour. Command+C copies selected output instead of sending Ctrl+C. Read the current prompt before sending a key: different tools and phases use different menus.

## Command lab

Choose a tool, enter arguments only (without the executable name), and choose its working folder. Only those arguments are passed; settings from the other screens are not automatically appended. Quotes group paths containing spaces. There is no shell expansion of `~`, `$variables`, pipes, redirection, or wildcards. Tool options that themselves invoke shell commands retain Argyll's own behaviour.

**Load installed help (-?)** reads the installed tool's full options, including instrument-specific modes. **Run command** also accepts explicit help requests without treating Argyll's normal usage exit code as a session failure. **Open official tool documentation** links to that tool's reference. These are the full option references for every included tool.

Sources: [dispcal](https://www.argyllcms.com/doc/dispcal.html), [dispread](https://www.argyllcms.com/doc/dispread.html), [dispwin](https://www.argyllcms.com/doc/dispwin.html), [spotread](https://www.argyllcms.com/doc/spotread.html), [targen](https://www.argyllcms.com/doc/targen.html), [colprof](https://www.argyllcms.com/doc/colprof.html), and installed ArgyllCMS 3.5.0 help/source.
