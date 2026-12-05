# Hardware verification runbook

Use this runbook to verify ColorSync rollback on a non-XDR display, ArgyllCMS Quick Calibration, and native Studio Display XDR installation with optical verification. Copy it for each test run. Record the observed state after each operation settles. Use **Inconclusive** if timing or hardware prevents an observation. Leave unexecuted steps unmarked.

| Run detail | Value |
| --- | --- |
| Tester and date | |
| App build or Git revision and macOS version | |
| ArgyllCMS version | |
| Displays, identifiers, presets, brightness | |
| Meters, serial numbers, observer, spectral grid, slit correction | |
| Session folders and evidence location | |

## Bench setup

### S1. Identify the build and baseline

Launch the fixed Argyll Studio build. Identify the target in macOS, ArgyllStudio, and ArgyllCMS. Record the active profile, preset, and brightness for each display. Give each session a unique name.

**Expected.** The target display can be identified consistently and its starting state can be restored.

**Failure.** The build, target display, or original assignment is ambiguous. Resolve this before changing the display.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### S2. Stabilize the optical setup

Warm up the display and select an SDR preset. Keep brightness, meter position, and room lighting fixed during measurements. Disable Night Shift, True Tone, HDR, and automatic brightness where available. Record the original settings for cleanup.

**Expected.** Patch measurements are taken under consistent conditions.

**Failure.** The preset, brightness, lighting, or meter placement changes during a comparison. Repeat the affected measurement.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### S3. Establish curve readback

Where supported, replace N with the confirmed Argyll display number and run `dispwin -dN -s before.cal` to save the current video LUT. Run `dispwin -dN -V before.cal` and retain the printed match or discrepancy. Use separate filenames for each display.

**Expected.** The baseline curves verify against the intended display. Record the active ICC separately.

**Failure.** The readback differs from the baseline. If the driver cannot expose the LUT, mark curve verification inconclusive and record the limitation.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

## 1. ColorSync rollback on a non-XDR display

Use three valid, distinguishable RGB monitor profiles for the same display. **A** is the starting profile, **B** is the install candidate, and **C** is the independent user selection. Choose profiles with distinct embedded curves.

**Race timing.** The first poll can finish after only 250 ms. For R4, use a debug build and break immediately after the successful assignment in `installWithCoreGraphics`. While ArgyllStudio is paused, select C in macOS, disable the breakpoint, and resume. For R3, a disposable debug build with a longer first polling delay lets you press Stop while the app is responsive. Record any timing change and the observed order of events. If installation completed before the intervention, mark the attempt inconclusive and repeat. [Installation and rollback code](../Sources/ArgyllStudio/NativeProfileAssignment.swift)

### R1. Establish A and C

Select C in macOS, confirm its active assignment, and save its loaded curves as `C.cal`. Repeat for A using `A.cal`. Leave A active and keep the same preset.

**Expected.** The active assignment is A. Both reference curves are available and distinguishable.

**Failure.** The assignments or curves cannot be distinguished. Resolve the baseline before scoring rollback.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### R2. Verify a normal installation

Select the non-XDR display under **Calibration → Direct USB**. In **Profiles**, select standalone B, click **Install ICC**, then choose B’s **Actions → Verify active profile**. Restore A and verify its curves before continuing.

**Expected.** B becomes active on the intended display and verifies. After restoring A, its loaded curves match A.cal.

**Failure.** The wrong display changes, B fails verification, or B’s curves persist after restoring A.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### R3. Cancel while B is active

Start from A. Install B again and press **Stop** after B is assigned and before installation completes. After settling, check the active ICC and run `dispwin -dN -V A.cal`.

**Expected.** The assignment returns to A and the loaded curves match A.cal. The operation is recorded as stopped.

**Failure.** B remains active, A returns with different curves, or the interrupted installation is reported as successful.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### R4. Change the assignment during installation

Start from A and install B. At the race window described above, independently select C on the same display and preset. After the operation settles, confirm the active ICC and run `dispwin -dN -V C.cal`.

**Expected.** C remains active, its curves match C.cal, and ArgyllStudio reports that B’s installation did not complete.

**Failure.** Rollback replaces C with A, B remains active, C acquires A’s or B’s curves, or ArgyllStudio claims a successful B installation.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

## 2. Quick Calibration with ArgyllCMS

### Q1. Configure Quick profile

Open **Calibration → ArgyllCMS**, select the physical display and connected meter, choose **Quick profile**, and give the run a unique name. The **General** preset is suitable if the display can reach 120 cd/m².

**Expected.** The command preview targets the intended display and instrument and includes `dispcal` with `-o monitor.icc`.

**Failure.** The preview selects the wrong device or omits ICC generation.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### Q2. Measure

Click **Start calibration**. Follow the instrument prompts and center the aperture on the patches. Save the session console output.

**Expected.** Patches appear on the intended display, prompts respond, and dispcal exits successfully.

**Failure.** Patches appear elsewhere, a prompt stalls, or the app reports Complete after an instrument error.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### Q3. Inspect the output

Open the new session folder and inspect `monitor.cal`, `monitor.icc`, `commands.txt`, and the session log. Open the ICC in ColorSync Utility.

**Expected.** The CAL contains a completed RGB curve table. The ICC opens as a display profile. Both files are nonempty, belong to this session, and the app reports Complete.

**Failure.** A required artifact is missing, empty, invalid, or from a previous session and the app still reports success.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### Q4. Reject an invalid artifact

In a disposable debug run, break in the command completion handler after dispcal exits and before output validation. Move the newly generated monitor.icc aside and create an empty file at the same path. Resume. Repeat in a fresh session with monitor.cal and record both outcomes.

**Expected.** Each run reports Failed, identifies the invalid output, and leaves the failed profile unpublished as a successful result.

**Failure.** Either run reports Complete or publishes the invalid artifact as its successful result. An early instrument failure leaves this check inconclusive.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

## 3. Studio Display XDR optical verification

Select the display identified by ArgyllStudio as **Studio Display XDR**. Use the **i1Pro3 Plus** and its matching white calibration tile. For the first pass, choose **CIE 1931 2°**. Keep the observer, grid, slit correction, and display preset consistent.

### X1. Check the minimum target

Choose **Calibration → Direct USB**, the XDR, **Calibrate + profile**, and **D65**. Enter `1` for **Target Y** and click **Start native session**.

**Expected.** The app rejects the target before opening a meter session, measuring a chart, or changing the display.

**Failure.** The meter or display workflow starts before the value is rejected.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### X2. Generate a calibrated D65 profile

Choose an achievable target Y greater than 1. Click **Start native session → Calibrate meter on tile**, center the meter on the alignment mark, then click **Measure chart**. In the resulting folder, run `shasum -a 256 monitor.icc`.

**Expected.** monitor-report.json identifies the XDR and D65, records calibrated as true, and its profileSHA256 equals the ICC digest. The display returns to its pre-run state.

**Failure.** The digest differs, the report identifies another display, or trial curves remain active. A profile-only fallback leaves the calibrated-D65 installation check inconclusive.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### X3. Reject a mismatched ICC and report

Copy monitor.icc and monitor-report.json together to a disposable folder. Replace only the copied ICC with a different valid RGB ICC, retaining its filename. Select that copy in **Profiles** and click **Install ICC**.

**Expected.** The app reports a fingerprint mismatch before metering or assignment. The original active ICC and curves remain in place.

**Failure.** Meter verification begins, the display changes, or the mismatched pair is accepted.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### X4. Interrupt an active optical trial

Record the current assignment and curves. Select the genuine ICC from its original session, click **Install ICC**, calibrate the i1Pro3 Plus on its tile, center it on the display, and click **Start ICC verification**. Once the temporary profile is active and optical measurements are underway, press **Esc**.

**Expected.** The session stops and restores the assignment and curves recorded immediately before this installation.

**Failure.** A temporary profile persists, the curves differ from baseline, or the interrupted run is marked verified. A stop before trial assignment leaves rollback untested.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

### X5. Complete optical verification

Repeat X4 without interrupting. Keep the meter centered through the final 6% gray and D65 white checks. Inspect post-activation-shadow.json in the verification session folder and record the trial outcome, optical result, and final assignment.

**Expected.** On a pass, verification.passed is true and the final check contains seven gray readings and three white readings. The verified ICC remains active. If a shadow correction was retained, the SHA-256 of monitor-shadow-refined.icc equals measuredSession.profileSHA256. An already-neutral result can legitimately retain the base ICC.

**Failure.** Success is reported without passing final measurements, a rejected trial remains active, or the refined ICC digest differs from the report. If the display misses an optical tolerance, record the optical miss separately: correct software behavior is to report it and restore the previous profile and curves. Record a below-range 6% patch separately from a measured tolerance miss.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |

## Closeout

### C1. Restore the bench and retain evidence

After each workflow, restore the original profile, preset, brightness, and automatic settings. Verify the original curves where readable. Retain session folders, profile identifiers or digests, LUT verification output, and the step number for each incident.

**Expected.** Each display returns to its recorded baseline. Evidence identifies the build, session, and disposition of every executed step.

**Failure.** A display retains a test assignment or curve, or a claimed pass cannot be linked to its observations.

| Actual result | Verdict (Pass / Fail / Inconclusive) | Evidence (file, log line, screenshot, or reading) |
| --- | --- | --- |
|  |  |  |
