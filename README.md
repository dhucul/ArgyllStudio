# Argyll Studio

A macOS monitor measurement, calibration, and ICC profiling app built with SwiftUI and AppKit. Direct USB supports the X-Rite **i1Pro3 Plus**, X-Rite **i1Display Pro**, and **Calibrite Display Plus HL**. The optional [ArgyllCMS](https://www.argyllcms.com) workflow supports other instruments and command-line options.

## Build and open

Requires macOS 14 or later. Building from source requires Swift 6 and the Xcode command-line tools. The build uses the source tree and the bundled observer data.

**Direct USB monitor readings.** In **White point → Direct USB**, choose the meter and display, then start a session. When prompted, fit the standard aperture, remove the ambient diffuser and open the slider on the white tile that matches the i1Pro3 Plus serial number. Keep the meter seated until calibration finishes. If calibration fails, check that the tile is clean, reseat the meter and retry. Align the meter’s aperture with the patch’s center crossbar and take a reading. Adjust the neutral patch between readings to sample different levels. The session records absolute XYZ, and the spectrometer records its spectrum. The colorimeter uses its own factory sensor sensitivities in non-refresh mode. The Display Plus HL shares the i1Display Pro’s USB identity, so connect one of these colorimeters at a time and select the physical model in the Meter picker. Native calibration accepts a CCMX identified for the selected model and display.

**Experimental SpectroKit spot readings.** In **White point → Direct USB**, select **Calibrite Display Plus HL**, enable **Use SpectroKit for spots and comparisons**, then start a session. Swing the diffuser away, align the meter with the patch and click **Take reading**. On Studio Display XDR (J427), the app requests Apple’s `typeA.edr` correction and verifies it before every reading. Other displays retain the SpectroKit default. Each reading records the active EDR. Check it against the i1Pro 3 Plus on the same patch before relying on it. [Limitations and comparison steps](docs/Controls-and-commands.md#spectrokit-spot-readings)

**Paired meter comparison.** In **White point → Direct USB**, select **Calibrite Display Plus HL**, enable SpectroKit and select **Studio Display XDR**. Scroll to **Paired comparison** and click **Start paired comparison**. The i1Pro 3 Plus measures first. Swap meters when prompted. SpectroKit repeats the same 12 or 43 patches with `typeA.edr`. Switch between Direct USB and the i1Profiler model on the same spectra. Review brightness bias, chromaticity gaps and the largest differences by patch. Clear the chart or reopen a saved `comparison.json` anytime. [Instructions and output files](docs/Controls-and-commands.md#paired-meter-comparison)

**i1Profiler comparison.** In **White point → Direct USB**, enable **Show i1Profiler comparison**. Take an in-range i1Pro 3 Plus reading at **Standard · 10 nm** with slit correction cleared. The table shows **Patch luminance** in cd/m², XYZ, x/y, and CCT for Direct USB and the i1Profiler model in CIE 1931 2°. The model applies Sprague weighting and Robertson CCT to the captured Direct USB spectrum. Its luminance is an estimate that can be checked against a paired i1Profiler reading. When the spectrum comparison is unavailable, the panel can calculate Robertson CCT from a usable CIE 1931 x/y reading. [Sprague interpolation](https://colour.readthedocs.io/en/latest/_modules/colour/algebra/interpolation.html) · [Robertson CCT](https://doi.org/10.1364/JOSA.58.001528)

Use **Import i1Profiler measurements** in that panel or in **Calibration → Direct USB** to compare against a saved i1Profiler Display Measurements (`.dmxf`) file. Capture both sets with the same meter, display preset, and patch setup. The app pairs matching RGB patches at 8-bit precision and reports CIE 1931 XYZ, luminance differences, and Δu′v′ where chromaticity is usable. Calibration compares the profiled and verification patches.

**ArgyllCMS spot measurements.** When the automatic white patch is enabled, Studio waits for `dispwin` to report full white and lets it settle for 300 ms before starting `spotread`, including one-shot mode. If no confirmation arrives within 15 seconds the session stops. For a separately prepared white, turn off the automatic patch.

**Automatic greyscale sequence.** In **White point → Direct USB**, tick **Automatic greyscale sequence**. In **Calibration → Direct USB**, choose **Automatic greyscale sequence** under **Workflow**. Start a session and calibrate on the tile if prompted. Align the meter on the white crossbar, click **Measure greyscale**, and leave it in place through all ten neutral signal levels.

**100% → 75% → 50% → 25% → 10% → 5% → 3% → 2% → 1% → 0%**

The summary shows the 100% white patch. The table and CSV keep all ten measurements in capture order. Below 0.2 cd/m², i1Pro3 Plus readings carry a **Below range** flag. Y remains a raw estimate and can be negative near black. The app leaves x, y and CCT blank in the CSV for those patches. Extended exposure does not change this limit. Spot-only CSV exports also include **Below range** when a reading falls below the meter’s minimum.

**Repeating a white check.** Use a neutral 100% patch. Direct USB checks the display, preset, ICC profile and readable video curves during the session. Restart if the setup changes. The result card compares consecutive recorded full whites when the meter, display, observer, processing and curve settings match. It flags a change above 0.0008 Δu′v′ or 3% in luminance and identifies a fresh tile calibration. Older records without setup details are skipped. Raw exposure details and the corresponding reading ID are in `spectra.json`.

**Repeated chart whites.** Calibration and CCMX reject individual whites farther than 0.0008 Δu′v′ or 3% in Y from their group mean. Shadow refinement and installed D65 verification use 0.00075 and 0.5%. These are application checks. They do not certify meter accuracy.

**Switching settings during a White point session.** Change between a single patch and automatic greyscale, or adjust the patch level, colour, exposure, grid or curve bypass. The current result clears immediately. Choose **Show patch** if the patch is closed, then take the next measurement. The meter stays calibrated. Earlier readings remain in **Reading history**. The Calibration tab also clears its greyscale result when you change the meter, display, exposure or grid, even when White point uses a different measurement method.

**Export last greyscale CSV** saves the latest sequence in history. If a run stopped early, you deleted levels or the 100-reading limit removed levels, **Export partial greyscale CSV** shows how many levels remain and suggests the filename `greyscale-partial.csv`.

The black patch blends into the surround. Press Esc to stop early. The results table shows each measured level and offers **Export greyscale CSV**. A dash means colour data is unavailable. The session also saves the readings in history and the patch RGB values in **spectra.json**. Turn off the White point checkbox to return to your previous manual level and colour. The Calibration workflow measures the current display without changing curves or creating an ICC. The sequence stops if the display, preset or active ICC changes unexpectedly. Restore the original setup and start a new sequence to get a complete set.

With an emissive slit profile loaded, **White point** and **Calibration** both report the corrected value within the meter’s usable range. White point also shows the uncorrected baseline. Earlier history marked **Slit baseline** contains uncorrected values. Both workflows keep both spectra in **spectra.json**. If the readings archive fails to save, choose **Retry saving readings**. The measured rows remain in history and the greyscale export during recovery.

In **White point** or **Calibration**, select **i1Profiler-inspired · Extended dark patches** from the i1Pro 3 Plus exposure menu to collect about six seconds of detector data when the meter preview indicates a dim patch. Standard exposure is the default. The exposure choice is saved with Direct USB spot readings, greyscale levels and calibration reports.

**Native SDR calibration and profiling.** Open **Calibration → Direct USB**, choose a meter, display, workflow and targets, then measure the chart. For calibration, the app uses the meter to confirm that changing the macOS gamma table changes measured light. It measures RGB ramps, computes monotonic calibration curves, and measures fresh ramps and independent patches with the curves applied. Choose **Profile current response** for ICC characterization of the existing display state. A display that ignores gamma changes can still be profiled. The session saves its measurements and validation metrics alongside the matrix/shaper ICC profile and applicable calibration curves. The app restores the original gamma table after the run and applies a new table or profile when you choose the corresponding action.

The unmodified CIE 1931 standard observer table is bundled under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). CIE 2019, *Colour-matching functions of CIE 1931 standard colorimetric observer*, International Commission on Illumination, Vienna. [CIE dataset](https://doi.org/10.25039/CIE.DS.xvudnb9b)

```sh
git clone https://github.com/dhucul/ArgyllStudio.git
cd ArgyllStudio
bash scripts/build.sh
bash scripts/run.sh
```

The build creates `dist/Argyll Studio.app`, signed locally with an ad-hoc signature. Open it from Finder or with `scripts/run.sh`. This is a local development build, not a notarized distribution. The package can also be opened in Xcode via `Package.swift`.

Settings detects ArgyllCMS in `/opt/homebrew/bin`, `/usr/local/bin`, or PATH. Select a different `bin` folder if necessary. The installation on the development computer was ArgyllCMS **3.5.0**.

## macOS installer

The current release is **1.3.55** (build 61) for macOS 14 or later. It preserves the original display curves when calibration falls back to profiling, checks for changes to session archives and validates spectral data in Direct USB charts. Both Refresh devices controls check for interrupted ColorSync sessions. Greyscale exports follow the readings retained in history. Profile discovery and paired comparison loading run in the background, and requesting quit during a fullscreen measurement interrupts the patch before showing the confirmation.

Build the installer from the repository root for the architecture of your Mac.

```sh
bash scripts/build-installer.sh
```

On Apple Silicon, verify the package using the checksum generated alongside it. Run this command from the repository root.

```sh
(cd installer && shasum -a 256 -c ArgyllStudio-1.3.55-arm64.pkg.sha256)
```

If the result is `ArgyllStudio-1.3.55-arm64.pkg: OK`, quit Argyll Studio and open `installer/ArgyllStudio-1.3.55-arm64.pkg`. The installer updates `/Applications/Argyll Studio.app`. The app is signed locally. The installer has no Developer ID Installer signature or Apple notarization.

Version 1.3.54 checks saved readings before updating them, validates measurement imports more strictly and checks for missing ArgyllCMS tools before calibration. It also improves display curve restoration, ColorSync preset verification and progress reporting.

Version 1.3.53 updated the installer while retaining the calibration and verification behaviour of 1.3.52.

Version 1.3.52 checks the time needed for optical ICC verification before changing the display. It warns when a selected CCMX uses different patch settings and identifies a damaged factory wavelength reference when the i1Pro 3 Plus connects.

Version 1.3.51 applies the shared patch settings to native calibration, profiling and CCMX capture. Installed-profile checks use the recorded area and delay. Interrupted measurements promptly end the settling wait. A failed spectrometer reconnect during the CCMX white check can be retried without repeating the chart. The tile check accepts the exact six-step wavelength limit, rejects invalid factory data and distinguishes storage failures from a poor reference signal.

Version 1.3.50 adds patch area and settling time to Direct USB white point and greyscale readings. Automatic uses 25% and 5 seconds on Studio Display XDR. Reading history and CSV exports retain the measured settings. The white repeat check flags changes to either setting.

Version 1.3.49 checks each i1Pro3 Plus wavelength reference against the factory curve. If any of the three normalized RMS errors exceeds 3%, reseat the meter and calibrate again. The session folder retains the raw dark and LED captures for diagnosis. The 3% cutoff is an application quality check based on replay tests with one meter. Accuracy across other meters and accessories still needs optical validation.

Version 1.3.48 compares consecutive Direct USB white readings and flags changes in measurement settings, profiles and available display curves. Calibration and reference checks reject unstable groups of whites. White point and Calibration use the same in-range slit correction. The ArgyllCMS spot workflow waits for the white patch to settle before starting the meter.

Version 1.3.47 clears the current result when you switch between a single patch and automatic greyscale or change measurement settings. You can keep the session open and retain previous readings in history. Partial greyscale exports show the number of levels available.

Version 1.3.46 keeps 100% white in the greyscale summary and flags below-range i1Pro3 Plus readings in the table and CSV. It restores complete matching runs from earlier history and updates the summary and warnings when readings are deleted. A CCMX can still limit colour reporting without changing the measuring instrument’s range.

Version 1.3.45 checks each i1Pro3 Plus dark frame and detector channel before averaging. It also checks the width of the wavelength reference against the meter’s factory calibration and verifies the adapter position again after display readings.

Version 1.3.43 checks the display setup throughout greyscale measurements, applies slit correction to Calibration greyscale results, and keeps history and CSV rows in sync during archive retries. Spot measurements ignore reference luminance and colour temperature fields.

Version 1.3.41 warns before discarding unsaved reading archives, preserves previously measured patches when resuming strip scans, and filters reference values out of spot measurements. It also improves i1Profiler comparisons and repeated colour temperature calculations.

The Direct USB **Spectrum grid** setting is shared by **White point**, **Calibration**, and **Corrections → CCMX → Direct USB**. Choose **Standard · 10 nm** or **Fine grid · 3.33 nm** with the i1Pro3 Plus. Calibration and Direct USB reference captures hold the selected grid for the whole session. A new CCMX records its reference grid and keeps the fitted matrix when you change the setting.

The fine grid reports wavelength samples every 3.33 nm. X-Rite specifies 10 nm optical resolution and a luminance range of 0.2–5,000 cd/m² on a typical LCD. In **White point → Direct USB**, the app withholds i1Pro 3 Plus chromaticity and CCT outside this range and flags readings above the maximum. The flag stays with the reading in history and in the CSV’s **Over range** column. A blank cell indicates that range status is unavailable. [X-Rite i1Pro 3 Plus specification](https://www.caldera.com/wp-content/uploads/2023/10/X-Rite_i1Pro3_Plus.pdf)

**Patch area and settling time.** For new Direct USB white point, greyscale, calibration, profile and CCMX captures, Automatic uses 25% area and a 5-second wait on Studio Display XDR. Other displays default to 10% and 300 ms. You can select 10%, 25%, 50% or full screen and wait 300 ms, 2, 5, 10 or 60 seconds. Manual choices persist across displays and sessions. Select Automatic to follow the display again.

The compact crosshair is for placement. During measurement it disappears and the centered patch covers the chosen area, with black outside it. A 25% area window fills half the width and half the height. Leave the white signal at 100% to measure white. The wait applies before every reading, including each greyscale level and curve bypass probe. Press Esc to stop. A long delay can add several minutes to a sequence.

Give the screen and meter time to stabilize. The delay does not guarantee a steady first reading. Compare repeated readings with the same area, wait and display settings. History, CSV exports and session data record area and settling time. Older readings show those settings only when the recorded protocol identifies them.

Each chart keeps one area and delay for all ramps, probes and verification patches. Both CCMX charts and the independent reference white check share these settings. The app records them in the session report or paired TI3 charts and the resulting CCMX. Choose a shorter wait if the chart delays alone would consume the spectrometer’s 30-minute tile calibration.

When a selected CCMX records a different area or delay, the Direct USB measurement and calibration panels show both settings. The app keeps your selection. For a closer comparison, match the settings or capture a new CCMX. Files without recognizable patch settings cannot be compared.

Installed-profile verification reuses the settings recorded during calibration, including 10% and 300 ms for earlier tagged profiles. When the original settings are missing or unsupported, the app can install the profile but skips the optical check and explains why.

On Studio Display XDR, optical verification of a calibrated D65 ICC uses the i1Pro 3 Plus, even for profiles created with a colorimeter. A full check can take up to 70 readings. A 60-second delay can exhaust the 30-minute tile calibration. Studio warns before capture and offers **Cancel** or **Install without verification** before changing the display. To run the full check, create a new profile with a shorter delay. Automatic uses five seconds on this display. Meter acquisition and placement add time to each run.

**Experimental slit correction.** Load a measured slit profile for your i1Pro 3 Plus in **White point**, **Calibration**, or **Corrections → CCMX → Direct USB**. White point saves paired readings from one exposure. Calibration and CCMX captures with Direct USB reference colorimetry use corrected readings, and optical ICC verification uses the original profile. **Ambient light** and **Printed swatches** accept profiles measured for their own modes. See [profile format and Studio Display XDR verification](docs/Controls-and-commands.md#slit-function-comparison-direct-usb).

In **White point → Direct USB**, leave **Bypass display calibration curves** off to measure the current calibration. Turn it on and set the neutral patch to 100% to check white with linear video curves. The meter first checks that a gray patch dims and returns to its starting brightness as the app changes the curves. Argyll Studio uses temporary ColorSync profiles on Studio Display XDR, including when the starting curves are linear. The hardware preset stays active. The requested reading uses any selected meter correction. The app restores the original calibration before saving.

Argyll Studio reads both sampled calibration curves and the RGB formulas used by Studio Display XDR factory profiles. It checks the starting curves against the active profile before a temporary ColorSync change.

The three **Bypass display calibration curves** checkboxes are independent and start off. Each bypassed spot reading, greyscale sequence, profiling run, and CCMX pass includes three extra gray measurements. If the optical check fails, the app stops without saving that pass. In **Calibration → Direct USB → Profile current response**, bypass measures the profiling and verification patches with linear curves and embeds those curves in the new ICC. Installing that ICC later loads linear curves. Calibrate only, Calibrate + profile, and installed profile verification keep their own curve handling.

In **Corrections → CCMX → Direct USB**, bypass applies to the reference chart, independent white check, and colorimeter chart. The app restores the original curves after each pass. Both chart files and the CCMX record the selection.

In **White point → Direct USB**, the patch hides after a reading is saved. Use **Show patch** for another reading or **Finish session** to release the meter. While the patch is visible, use **Close patch** or press Esc. The sidebar shows **Native monitor tools** in native workflows and reads the Homebrew ArgyllCMS version for workflows that use it.
Choose or clear the measurement correction in **Corrections → Measurement correction**. Direct USB uses a CCMX fitted for the selected observer. An alternate observer requires an exact match to the table fingerprint recorded by Direct USB correlation. If an older file has no observer, confirm its CIE 1931 setup when binding it to the meter, display, and preset. Argyll Studio uses ColorSync factory preset information when available and uses the active profile as a fallback. If that identity changes, the app stops applying the correction. Results show **CCMX applied**, and spot session JSON retains the uncorrected XYZ.
To activate a monitor profile, select it in **Profiles** and click **Install ICC**. A native ICC with its original session report installs on the display recorded in the report, regardless of the Calibration engine selected. Optical verification of a calibrated D65 profile on the Studio Display XDR uses the i1Pro3 Plus directly. It uses the grid and exposure recorded during spectrometer calibration. For colorimeter calibration, it uses the CCMX reference grid when available. Verification defaults to 10 nm and Standard exposure when the report omits those settings.

In **Corrections → CCMX → Direct USB**, select the display and colorimeter and click **Start Direct USB capture**. Calibrate the i1Pro3 Plus on its tile, then measure the reference chart. The **Reference meter (used first)** row identifies it above the **Colorimeter** picker. After the chart patch closes, return the i1Pro3 Plus to its tile and click **Calibrate for white check**. Put it back at the center mark and click **Verify reference white**. Then click **Show colorimeter placement patch**, center the colorimeter in the same spot, and measure its chart. The app saves the CCMX if the corrected white agrees with the independent spectrometer reading. **Open captured charts** opens both full 43-reading `.ti3` files and the validation CSV in **Documents → ArgyllStudio → Corrections → Measurement Charts** by default. The `.ti3` files record which patches were used for the fit. Guided ArgyllCMS measurements require an Argyll-compatible correction. Direct USB checks the connected meter’s serial for native corrections.

In **Corrections → ArgyllCMS**, align the meter on the center crossbar when the app requests screen placement, then click **Continue (Space)**. The crossbar clears before ArgyllCMS starts reading.
To fit a matrix using the same model as the **White point** comparison, set **Reference colorimetry → i1Profiler model** in **Corrections → CCMX → Direct USB**. The reference capture uses **Standard · 10 nm**, CIE 1931 2°, and spectra captured without slit correction. The fit uses all three modeled XYZ channels, so the resulting CCMX can change luminance as well as chromaticity. The meter’s measured luminance still determines which reference readings are above its low-light limit. The charts and CCMX record the model choice, and optical ICC verification uses it for profiles calibrated with that matrix. **Direct USB** is the default reference colorimetry.

After each pass, the patch is hidden and Studio brings back the correction controls. Choose **Select meter** to switch instruments in the same CCMX session, or **Save correction** when both passes are complete.
New correction files are available in **Documents → ArgyllStudio → Corrections** by default, or inside the output folder set in Settings. Use **Open Corrections folder** to open it directly. A separate numbered filename preserves earlier corrections with the same name.

### Calibration and verification in 1.3.8

- The app checks embedded gamma curves before assigning an ICC. Studio Display XDR curve changes use ColorSync, including the manual load and restore controls.
- For native calibrated D65 profiles on Studio Display XDR, **Install ICC** prepares the i1Pro 3 Plus first. The app temporarily assigns the profile for optical measurement, checks 6% gray luminance and chromaticity along with D65 white, and keeps the profile after verification passes. If a check fails, the app restores the previous profile and gamma.
- The app saves enough information to recover interrupted ColorSync changes when it next opens and the matching display and preset are available.
- ICC holdout errors use the ColorSync transform from the exported profile. Profiles with a retained shadow correction are characterized again with the final curves active.
- Native calibration verifies the connected colorimeter’s serial against the CCMX. For older files without a serial, confirm the physical meter once to bind that file to it.

ArgyllCMS is optional. The app discovers compatible Homebrew installs for the ArgyllCMS workflow. In Settings you can select the `bin` folder for a custom installation.

Installer resources, dependency rules and preinstall source are in `installer/`. The packaging scripts are in `scripts/`.

Test the installer checks without installing anything:

```sh
python3 installer/tests/test_installer.py
```

Node.js is used only to test Installer's JavaScript; end users do not need Python or Node to run the package.

## Printed swatches

Open **Printed swatches → Start swatch session** to use the i1Pro 3 Plus over Direct USB. Choose M0 (legacy UV included), M1 (D50 UV included), M2 (UV cut, the default), or M3 (polarized UV cut). Fit the standard aperture for M0–M2 or the polarizing insert for M3. The app displays the detected aperture and checks it before capture. Seat the instrument on its matching white tile and click **Calibrate on tile**. Move the instrument onto a printed swatch that covers its opening and click **Measure swatch**. M0–M2 share a calibration. Changing between M3 and a standard condition requires a new tile calibration.

The app displays D50 Lab with the selected observer. **Show saved spectra** opens the session’s `swatches.json` with the selected condition for each reading, Lab, relative XYZ (white Y = 100), and reflectance fractions from 380–730 nm at 10 nm intervals. The app uses the instrument’s factory white reference and fluorescence calibration tables for the native conditions. The native results have yet to be independently validated for ISO 13655 conformity. CIE 2022, *CIE standard illuminant D50*, is bundled unmodified under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). [CIE dataset](https://doi.org/10.25039/CIE.DS.etgmuqt5)

Expand **i1Profiler print tools** to see Status T cyan, magenta, and yellow density estimates and visual density. Measure an unprinted part of the same sheet and click **Use latest as paper reference**. Later readings taken with the same M condition and slit correction show paper-relative densities. The reference swatch ID is saved in `swatches.json`. [ANSI/ISO 5-3 spectral products](https://law.resource.org/pub/us/cfr/ibr/001/aimm.it2.18.1996.pdf)

The same section offers **Printed chart strip scan**. Choose the matching Argyll `.ti2` layout for a printed target or generate a US Letter or A4 target and print its TIFF at actual size. Start the scan and follow the ArgyllCMS console prompts. The app checks generated layouts before marking a chart ready and includes padded slots when checking strip lengths. It saves XYZ and spectra in `strip.ti3` and counts the measurable patches in the layout.

After saving a partial result through the console, choose **Resume last scan** in the same app session. ArgyllStudio checks the original meter’s factory serial and reuses the original M0–M3 condition. You can reconnect that meter to a different USB port. The resumed measurements are saved in a new session folder. [ArgyllCMS chartread](https://www.argyllcms.com/doc/chartread.html)

## Ambient light

Open **Ambient light → Start ambient session** with an i1Pro 3 Plus. Calibrate on the matching white tile with the standard aperture and the round diffuser removed. Lift the instrument off the tile, pause until the app prompts you to attach the diffuser, then fit and lock the matching ambient-light diffuser. Click **Confirm diffuser attached**. The instrument’s sensor reports the same value for the standard tile and the attached diffuser, so the app uses the lift and your confirmation to distinguish them.

Hold the diffuser at the measurement location and orient it toward the light you want to check. Click **Measure ambient light** to read standard illuminance in lux and the chromaticity and correlated colour temperature for the selected observer. **Show saved readings** opens `ambient.json` with the irradiance spectrum and observer identity. The workflow uses Direct USB and the instrument’s factory ambient calibration. [X-Rite ambient measurement instructions](https://www.xrite.com/-/media/xrite/files/manuals_and_userguides/i/1/i1pro-3/i1pro3plus_la_manual_qsg.pdf#page=14)

## White point and brightness, without profiling

Monitor profiling and on-screen patch measurement both measure the light emitted by the display. The i1Pro 3 Plus uses its matching tile to prepare the meter before display readings.

1. Connect the i1Pro3 Plus by USB and **Refresh devices**.
2. Open **White point** and select **Native display · -R** to run `dispcal -R -v` with your selected monitor and instrument. **Current calibration · -r** runs `dispcal -r -v` instead. Both use Argyll's monitor patches and return a report. The app opens this page in **Direct USB** mode by default.
3. Choose **Measure display**. If requested, place the instrument on the reflective white reference whose serial number matches the prompt, then press any key in the console or click **Continue (Space)**. Move the instrument onto Argyll's test window when instructed.
4. White brightness in **cd/m²**, **x/y** chromaticity, and classic **CCT** appear in the result cards. Black level, gamma, contrast, daylight temperatures, and the rest of the monitor report remain in the output. Repeat **Measure display** for another report.

`-R` requests native response with current calibration bypassed; `-r` measures with current calibration applied. If Argyll cannot bypass the video calibration, the app explicitly labels the available as-is response rather than claiming confirmed native measurements.

**Spot measurement** remains an explicit alternative using `spotread -v -e -x -T`, with an optional static `dispwin` white patch. It is not the default white-point report. Modes or formats that change absolute emissive Yxy readings stay in the console rather than being mislabeled as cd/m². The optional spot patch closes with its session; unexpected patch failure stops measurement.

`dispwin -r -v` tests video-LUT loading and beeps; it does not measure white point. Uppercase `dispwin -R` is not an option in the installed ArgyllCMS 3.5.0. Flags are case sensitive and tool specific.

Up to 100 absolute readings are retained, with the measurement method recorded. In **Recent absolute readings**, use **Show all readings** to find an older entry. Use the trash button for one reading or **Delete all…** for the full history. Confirm the selected reading or the number of readings to remove them from history and future CSV exports. The original session archive is saved separately as `readings.json`. **Clear output** clears the visible console while preserving readings, command state, and the full session log. **Export log** exports that complete log, including cleared text.

Use **Options guide** in the app toolbar for the offline reference. The same [Controls and commands](docs/Controls-and-commands.md) document lists every guided control's flag and scope, all measurement methods, profile actions, and keyboard controls.

## Calibration and profiling

The Calibration screen offers D65/D50/D55/native white point, custom temperature, native or numeric luminance, gamma 2.2/2.4, sRGB, L*, Rec.709, BT.1886, quality, observer, drift compensation, patch size, video levels, black background, instrument mode, high-resolution spectra, and optional colorimeter corrections.

Set **White target source** to **i1Profiler** to use one of the verified i1Profiler 3.8.8 reference targets with the selected calibration engine. Available targets are D50, D55, D65, D75, display white, and the sampled 5000–7500 K daylight targets in 500 K steps. The panel shows the calibration coordinates and, for named presets, the coordinates i1Profiler displays. Coordinate targets use CIE 1931 2°. ArgyllCMS receives them through `dispcal -w`. **ArgyllStudio** is the default target source. The target applies during calibration. A White point check reports the display output using the selected measurement method.

Direct USB includes **CIE 1931 2°**, **CIE 2015 2° and 10°**, **Apple CMF 2026**, and **Custom CMF** choices. The Apple and custom choices use imported Argyll `.cmf` or wavelength/X/Y/Z CSV tables. Readings and CSV exports retain observer identity and data hashes. See the [observer setup instructions](docs/Controls-and-commands.md#direct-usb-observers) for data requirements and Studio Display XDR preset matching.

Version 1.3 adds a **Corrections** section for creating CCSS/CCMX files with `ccxxmake`, interactively or from existing `.ti3` measurements. CCSS needs your reference spectrometer; CCMX also needs the target colorimeter. A file reader displays metadata, CCMX matrices, CCSS spectral summaries and the full file text. Created files are validated and opened after completion; applying one through `-X` is an explicit action. The console supplies guarded 1–4 menu buttons and retains ordinary key input at calibration prompts. The creation feature requires `ccxxmake` in the selected engine folder. Complete options and workflows are in the bundled guide.

Version 1.3.1 fixes custom observer conversion in Argyll 3.5.0, accepts XYZ-only CCMX references with the standard observer, and adds a refresh-mode setting for existing files with missing metadata. Numerical integration tests check all three cases with synthetic data when `ccxxmake` and `spec2cie` are installed; these tests do not use instruments.

Version 1.3.2 guides CCMX creation explicitly: **i1Pro3 Plus reference readings first → i1Display Pro colorimeter readings second → Save correction → Finish / Exit**. The guide stays visible beside the console, shows completed readings and the selected meter, and explains why Save is unavailable until both sets exist. Instrument-selection prompts offer meter-name buttons. CCSS has its own one-meter instructions. Saving a correction is separate from creating an ICC monitor profile in Calibration; select the corrected colorimeter when using the CCMX there.

Version 1.3.3 fixes completion tracking when menu choices are entered with Return or Send line, including clearing the saved status when patches are measured again. Changing the correction type or source clears the previous session's completion marks while retaining the inspected file and active correction.

**Last saved correction** shows the file path and gives you **Show in Finder**, **Copy path**, and **Save a copy…**. Saving immediately shows the location beside the live controls. The last saved location survives relaunches, including corrections created by earlier versions.

Version 1.3.5 restores the location and file actions immediately when a recovered correction replaces a missing saved file, without needing an app restart. Copy destinations are appended to the completed session's on-disk log, so Export log and Clear output preserve that history too.

Version 1.3.6 keeps the console in its normal chronological order and follows the latest output after text layout, prompt focus and window resizing settle. Re-enabling **Follow output** immediately jumps to the latest text, and new prompts return to the left edge after long output lines. Turn Follow output off to read earlier output without being moved.

An i1Pro3 Plus is a spectrometer; normally leave colorimeter corrections empty. Argyll handles instrument reference calibration and requests it when needed. The app does not silently skip this step.

**Native monitor correlation.** Direct USB can capture both meters and fit the matrix. The native chart uses 21 patches for fitting and reserves repeated white, near-black, and additional colors for validation. You can also fit a matrix from **Existing .ti3 files** with CIE 1931 2° and an empty additional-flags field. Supply matching absolute XYZ charts made with the same display preset and uncorrected colorimeter base mode. The fitter pairs measurements by RGB, averages repeats, and reserves 0–10% neutral patches for validation. Readings below the [i1Pro3 Plus’s specified 0.2 cd/m² lower limit](https://www.xrite.com/-/media/xrite/files/literature/l7/l7-700_l7-799/l7-701-i1pro3-plus-spec-sheet/l7-701-i1pro-3-plus-spec-sheet_en.pdf) are kept in the validation CSV and excluded from chromaticity scores. ArgyllCMS remains available for CCSS and spectral observer conversion.

Three workflows are available:

| Workflow | Commands | Output |
| --- | --- | --- |
| Quick profile | `dispcal -o monitor.icc` | Calibration and matrix/shaper ICC profile |
| Detailed profile | `dispcal` → `targen -d3` → `dispread -k monitor.cal` → `colprof` | Calibration, RGB target, measurements, and ICC profile |
| Calibration only | `dispcal` | Calibration curves |

The detailed workflow supports patch count and profile algorithm selection. It measures with the calibration loaded by `-k`, allowing Argyll to carry calibration information into the profile. The pipeline stops on a failed command or missing expected output. A new timestamped folder prevents guided sessions from overwriting previous results.

Warm up the display and disable Night Shift, True Tone, HDR, automatic brightness, and other changing display adjustments when doing an SDR calibration. Capability to load video LUTs depends on macOS, the display, and the GPU; Argyll’s reported errors and warnings are shown verbatim. This app does not claim HDR calibration or direct programming of a monitor’s internal hardware LUT.

## Profiles

The library finds ICC/ICM files in the output folder. You can open an existing profile from elsewhere, reveal it in Finder, install it for the selected monitor/current macOS user (`dispwin -Su -I`), load its calibration curves, or verify that those curves are loaded (`dispwin -V`). Externally opened profiles remain in the library after actions, refreshes, and app relaunches; their original files are not copied or moved. Installation only happens when you choose **Install**.

Verification explicitly reports a match or a failure. A `dispwin -V` mismatch is treated as a failed verification even when Argyll exits with status zero; a missing verification result also fails. Argyll warnings that calibration could not be loaded or installed because video-LUT access is unavailable are reported as failures. Verification of video calibration curves is not a colour-accuracy/Delta E verification. Use `profcheck`, measurement targets, and other commands in Command lab for the accuracy workflow you require.

## All command-line options

**Command lab** exposes the executable, an unrestricted argument field, a working directory, the installed version’s `-?` help, and a link to official documentation. Every argument supported by the chosen tool can be passed, in the same order as on the command line. Guided calibration additionally has separate extra-argument fields for `dispcal`, `targen`, `dispread`, and `colprof`. These add options without named controls; managed flags are rejected so they cannot silently contradict a visible control. Command lab remains unrestricted.

Included tools: `dispcal`, `dispread`, `dispwin`, `spotread`, `targen`, `colprof`, `ccxxmake`, `applycal`, `iccvcgt`, `collink`, `profcheck`, `invprofcheck`, `colverify`, `iccdump`, `iccgamut`, `viewgam`, `icclu`, `xicclu`, `extracticc`, `extractttag`, `synthcal`, `spec2cie`, `specplot`, and `oeminst`.

There are no printing workflows. Some general tools support printing-related flags in their own command-line interface; the argument field does not filter a tool’s capabilities.

Arguments are parsed with single/double quotes and backslash escapes, then passed directly as `argv`. There is **no shell evaluation**: `~`, `$variables`, glob patterns, pipes, redirects, and semicolons are literal arguments. Use absolute paths or paths relative to the working folder. Argyll options that explicitly invoke external commands, such as `-C` or `-M`, retain Argyll’s own behaviour.

For example:

```text
Tool: dispcal
Arguments: -v -r -d1 -c1

Tool: iccdump
Arguments: -v 2 "/absolute/path/to/my monitor.icc"
```

Single-key prompts are supported through a real pseudo-terminal with a controlling `/dev/tty`. The output area accepts physical keyboard input and takes focus at command startup. While Argyll waits for a key, keys outside editable text fields also work. The console offers **Continue (Space)**, **Return**, **Esc**, exact **Send keys**, newline-terminated **Send line**, and Ctrl+C/Ctrl+D/Tab through the keyboard menu. Command+C keeps its normal Copy behaviour. **Stop** terminates the process group and cancels remaining steps, escalating to SIGKILL if needed.

## Files and preferences

Guided session outputs default to `~/Documents/ArgyllStudio` (configurable). Settings and recent white readings use macOS UserDefaults for `local.argyllstudio.app`. Guided sessions retain their settings, exact command plan, measurement files, and a uniquely named complete log. Command lab writes a uniquely named log to its working folder. The app limits the live console to keep the UI responsive and writes the full session output to disk. Display reports, dispwin commands, help and discovery use a 1 MiB limit per complete output buffer. If a tool exceeds that limit, the app stops it and reports the error.

Calibration can change the loaded video curves while it runs, including if it is interrupted. **Profiles → Reload installed calibration** restores the curves from the currently installed profile. The app does not automatically install profiles or silently restore curves after a measurement.

## Tests

```sh
bash scripts/test.sh
```

The tests cover argument quoting, generated command plans, native targets, BT.1886, device discovery, white-point output parsing, a real controlling terminal, single-key input, cancellation, and generating an RGB target with the installed `targen`. Workflow regression tests use mock executables and memory-only preferences (no test `.plist` files are written to `~/Library/Preferences`) to check incompatible measurement modes, white-patch failure and cleanup, manual patch startup, zero-exit verification mismatches, and retention of imported profiles across actions and relaunches. They do not start a monitor calibration, take physical instrument readings, or install a profile. End-to-end measurement accuracy still requires a connected instrument and a real measurement session.

## Source layout

- `Sources/ArgyllCore`: argument parsing, command plans, discovery, measurement parsing, and terminal runner.
- `Sources/CArgyllPTY`: small macOS `forkpty`/`execv` bridge.
- `Sources/ArgyllStudio`: native interface and workflow orchestration.
- `Tests/ArgyllCoreTests`: core and process integration tests.
- `Tests/StudioModelTests`: GUI workflow regression tests with mock instruments and isolated preferences.
- `scripts`: local build, launch, test, and programmatic icon generation.

ArgyllCMS is separate software by Graeme W. Gill, licensed under AGPLv3. No ArgyllCMS source or executable is copied into this project. This project is an independent frontend and is not affiliated with X-Rite or ArgyllCMS.

Official references: [dispcal](https://www.argyllcms.com/doc/dispcal.html), [dispread](https://www.argyllcms.com/doc/dispread.html), [spotread](https://www.argyllcms.com/doc/spotread.html), [dispwin](https://www.argyllcms.com/doc/dispwin.html), [instrument operation](https://www.argyllcms.com/doc/instruments.html).
