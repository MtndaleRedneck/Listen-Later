#!/usr/bin/env bash
# Upgrade acceptance. The real verdict exists only on a main publish run, where the new APK
# carries the REAL release signature. A non-main dispatch with upgrade_proof=true runs the same
# harness in NEGATIVE SIGNATURE PROOF mode (UPGRADE_PROOF=1): it proves the harness and that
# signature enforcement refuses a throwaway-signed APK, and is NOT an upgrade test pass.
# Two baselines, each a real in-place upgrade over a PUBLISHED
# release: the CURRENT latest release (read from the releases API at run time;
# a published tag such as v1.8.0 / vc15) and the older v1.6.4 (vc13), which keeps
# the earlier migration path covered. For each baseline: install the published
# APK, queue a share with no session, show that the queue exists on the OLD
# version, force-stop, upgrade in place to the new minified build, and prove the
# queue and the encrypted credential store survive.
# Proof points: `adb install -r` succeeds only when signatures match; the
# sign-in screen's waiting copy ("1 video is waiting") renders only when the
# queue row survived; a Tink/Keystore break on the upgraded install would
# crash or drop the app before that screen.
# Failure output separates the app's own state from system windows: every
# failure prints the on-screen packages and texts, the full ui.xml, and the
# logcat evidence, and says which window was on top.
set -x
# Launcher ANR guard (CI, same root fix as LauncherAnrGuardTest and run 48018103511): launching
# the app backgrounds the emulator's Pixel Launcher; under host load it ANRs and its real system
# "isn't responding" dialog then covers the app (publish run 48021738753: 7 launcher ANRs in one
# baseline loop). Force-stop both launcher packages up front so no launcher ANR is ever queued;
# nothing in this script needs the launcher or presses HOME.
stop_launcher() {
  adb shell am force-stop com.google.android.apps.nexuslauncher >/dev/null 2>&1 || true
  adb shell am force-stop com.android.launcher3 >/dev/null 2>&1 || true
  # Belt and braces on the disposable CI emulator: never show background-app ANR dialogs at all.
  # anr_show_background lives in Settings.Secure, not Global; log the pre-write value too (a 1 on
  # the image is what lets the launcher dialogs appear).
  echo "anr_show_background before write: $(adb shell settings get secure anr_show_background 2>/dev/null | tr -d '\r')"
  adb shell settings put secure anr_show_background 0 >/dev/null 2>&1 || true
  echo "anr_show_background read back as: $(adb shell settings get secure anr_show_background 2>/dev/null | tr -d '')"
}
# Answer the Pixel Launcher ANR dialog's Wait button and stop the hung launcher. Title-scoped
# to the launcher dialog only; the app's own ANR dialog never matches and is never dismissed.
dismiss_anr() {
  adb shell rm -f /sdcard/anr.xml >/dev/null 2>&1
  adb shell uiautomator dump /sdcard/anr.xml >/dev/null 2>&1 || return 0
  A=$(adb shell cat /sdcard/anr.xml 2>/dev/null)
  # Title-scoped: ONLY the Pixel Launcher's own ANR dialog is answered here, so an ANR of the
  # app under test (or any other app) is never tapped away by this helper.
  case "$A" in *"Pixel Launcher isn't responding"*"aerr_wait"*) ;; *) return 0;; esac
  echo "Pixel Launcher 'isn't responding' window on top: answering Wait and stopping the launcher"
  B=$(echo "$A" | grep -o 'aerr_wait"[^>]*bounds="\[[0-9]*,[0-9]*\]\[[0-9]*,[0-9]*\]"' | grep -o '[0-9]\+,[0-9]\+\]\[[0-9]\+,[0-9]\+' | head -1)
  N=$(echo "$B" | sed 's/[^0-9]/ /g'); set -- $N
  [ -n "$4" ] && adb shell input tap $(( ($1 + $3) / 2 )) $(( ($2 + $4) / 2 ))
  stop_launcher
}
stop_launcher
PKG=com.listenlater
NEW_APK=$(ls ListenLater-v*.apk | grep -v debug | head -1)
[ -n "$NEW_APK" ] || { echo "UPGRADE SMOKE FAIL: no new release APK artifact"; exit 1; }

LATEST_TAG=$(curl -fsSL https://api.github.com/repos/MtndaleRedneck/Listen-Later/releases/latest | jq -r .tag_name)
[ -n "$LATEST_TAG" ] && [ "$LATEST_TAG" != null ] || { echo "UPGRADE SMOKE FAIL: could not read the latest published release"; exit 1; }
BASELINES="$LATEST_TAG"
[ "$LATEST_TAG" = v1.6.4 ] || BASELINES="$LATEST_TAG v1.6.4"
echo "upgrade-smoke baselines: $BASELINES"

EVID=usmoke-evidence
mkdir -p "$EVID"
# Test-only evidence for the run's one-day private-ish artifact: PNG screenshots and text. Never an APK.
shot() { # name
  adb exec-out screencap -p > "$EVID/$1.png" 2>/dev/null
  if dump_ui; then echo "$UI" > "$EVID/$1-ui.txt"; else echo "ui dump failed" > "$EVID/$1-ui.txt"; fi
}

vcode() { adb shell dumpsys package $PKG | grep -m1 -o 'versionCode=[0-9]*' | cut -d= -f2; }

# Fresh, verified dump: the old file is removed first so a failed dump can never be read as the last
# good one. Sets UI and returns 0 only for a successful, non-empty, well-formed dump; otherwise UI is empty.
dump_ui() {
  adb shell rm -f /sdcard/ui.xml >/dev/null 2>&1
  OUT=$(adb shell uiautomator dump /sdcard/ui.xml 2>&1)
  UI=
  echo "$OUT" | grep -q "dumped to" || { echo "ui dump failed: $OUT"; return 1; }
  CAND=$(adb shell cat /sdcard/ui.xml 2>/dev/null)
  case "$CAND" in "<?xml"*"<hierarchy"*) UI="$CAND"; return 0;; esac
  echo "ui dump unreadable"; return 1
}

# The queue proof: a node whose text is the waiting copy AND belongs to the app's package, in a
# fresh dump, with the app's window focused. Text from a system window or a stale file does not count.
waiting_proof() {
  [ "$1" = reuse ] || dump_ui || return 1   # "reuse": judge the dump already in $UI (no second dump)
  echo "$UI" | grep -o '<node[^>]*text="[^"]*1 video is waiting[^"]*"[^>]*>' | grep -qF "package=\"$PKG\"" || return 1
  # A system "isn't responding" window in the same dump is not the app's screen.
  case "$UI" in *'android:id/aerr_wait'*) return 1;; esac   # case, not a pipe: no SIGPIPE/pipefail dependence
  # dumpsys window prints mCurrentFocus more than once and a system overlay window
  # (ImmersiveModeConfirmation) can be the FIRST line while the app is the focused app window on a later
  # line (real run 45560246803), so any mCurrentFocus line naming the app counts, not only the first.
  adb shell dumpsys window | grep mCurrentFocus | grep -qF "u0 $PKG/" || return 1   # exact package, not a substring or .debug
  return 0
}

# An EXTERNAL "isn't responding" window (a launcher ANR) is environment, not app state: answer
# its Wait button (nothing is killed) from the current $UI. The app's own ANR/crash is never
# passed to this helper: callers test for it first and stop.
answer_external_anr() {
  echo "a system 'isn't responding' window is on top (not the app): answering Wait"
  echo "$UI" | grep -o ' text="[^"]*isn[^"]*"' | head -2
  ANRB=$(echo "$UI" | grep -o 'aerr_wait[^/]*' | grep -o 'bounds="[^"]*"' | head -1)
  if [ -n "$ANRB" ]; then
    N=$(echo "$ANRB" | sed 's/[^0-9]/ /g')
    set -- $N
    [ -n "$4" ] && adb shell input tap $(( ($1 + $3) / 2 )) $(( ($2 + $4) / 2 ))
  fi
  # The emulator's launcher can stay hung so the same dialog returns after every Wait (real runs
  # 45659190054 and 45663287071: all 15 tries covered). Only when the dialog names the LAUNCHER,
  # stop that process (never the app under test) and leave it stopped; the caller relaunches the app.
  if echo "$UI" | grep -q "Pixel Launcher isn't responding"; then
    # Diagnostic only: the launcher ANR reason as logcat recorded it (host-side filter, read-only).
    echo "LAUNCHER-ANR-LOG:"; adb logcat -d | grep -E "ANR in com.google.android.apps.nexuslauncher|Reason: " | tail -4
    echo "stopping the hung system launcher (not the app) so the dialog does not return"
    # Stop BOTH launcher packages and do NOT restart the launcher: the KEYCODE_HOME this used to
    # send restarted it straight back into the same wedge under CI load (publish run 48021738753:
    # 7 launcher ANRs in one baseline loop, the dialog covering every dump). The caller relaunches
    # the app itself with am start right after this; the launcher is not needed again this run.
    adb shell am force-stop com.google.android.apps.nexuslauncher
    adb shell am force-stop com.android.launcher3
    sleep 3
  fi
  return 0   # answering (or finding nothing to answer) is normal, never a failure
}

# Positive focus readiness (test script only; no assertion changes). Polls WITHOUT injecting any input until the
# window manager reports a real focused window that is not a system "Application Not Responding" window. Run
# 45774584463 ended with mCurrentFocus=null / mFocusedApp=NexusLauncherActivity and then the launcher's ANR window.
# Host-side grep only (the pipe is outside adb, which does not run a shell). Logs the focus lines every round.
# Always returns 0 after the cap: a cap hit is logged and the existing checks below still decide; it never passes anything.
# $1 = label, $2 = cap in seconds. Sets FOCUS_READY=1 when a valid focused window was seen.
wait_for_focus() {
  local LABEL=$1 CAP=$2 T=0 F
  FOCUS_READY=0
  while [ "$T" -lt "$CAP" ]; do
    F=$(adb shell dumpsys window 2>&1 | grep -m3 -E "mCurrentFocus|mFocusedApp")
    echo "FOCUS[$LABEL t=${T}s]: $(echo "$F" | tr -s ' ' | tr '\n' ' ')"
    case "$F" in
      *"mCurrentFocus=Window{"*"Application Not Responding"*) ;;
      *"mCurrentFocus=Window{"*) FOCUS_READY=1; return 0;;
    esac
    sleep 2; T=$((T + 2))
  done
  echo "FOCUS NOT READY ($LABEL) after ${CAP}s: continuing into the existing checks"
  return 0
}

# Own-app failure evidence by process and logcat (not by dialog language). Sets APP_FAIL to the
# reason and returns 0 when found. $1 = the pid seen first (empty = none yet).
app_failure_evidence() {
  APP_FAIL=""
  local CURP LCX
  CURP=$(adb shell pidof $PKG | tr -d '\r\n')
  if [ -n "$1" ] && [ "$CURP" != "$1" ]; then
    APP_FAIL="app process changed ($1 -> ${CURP:-none}) - restart/crash"; return 0
  fi
  LCX=$(adb logcat -d)
  if echo "$LCX" | grep -q "ANR in com.listenlater" \
     || echo "$LCX" | grep -A8 "FATAL EXCEPTION" | grep -q "Process: com.listenlater" \
     || echo "$LCX" | grep "Fatal signal" | grep -q "com.listenlater"; then
    APP_FAIL="app ANR/crash evidence in logcat - not dismissible"; return 0
  fi
  return 1
}

# Print what is on screen: which packages own windows and the texts, so a launcher ANR
# or other system window is told apart from the app's own state.
show_screen() {
  dump_ui || echo "NO VERDICT from this screen: the ui dump failed"
  echo "--- on-screen packages ---"
  echo "$UI" | grep -o 'package="[^"]*"' | sort | uniq -c
  echo "--- on-screen texts ---"
  echo "$UI" | grep -o ' text="[^"]\+"' | head -40
  echo "--- focused window ---"
  adb shell dumpsys window | grep -m3 "mCurrentFocus\|mFocusedApp"
}

fail_diagnostics() {
  echo "--- full ui.xml ---"
  echo "$UI" | fold -w 200
  echo "--- app process now: $(adb shell pidof $PKG | tr -d '\r\n') (was: $PID) ---"
  echo "--- ANR/crash lines for the app and for others since relaunch ---"
  adb logcat -d | grep -E "ANR in |FATAL EXCEPTION|Fatal signal|am_anr|am_crash" | tail -20
  echo "--- app logcat since relaunch (unfiltered tail) ---"
  adb logcat -d | tail -80
}

run_one() {
  OLD_TAG=$1
  OLD_APK=/tmp/old-$OLD_TAG.apk
  echo "=== upgrade from published $OLD_TAG ==="
  adb uninstall $PKG >/dev/null 2>&1
  curl -fsSL -o "$OLD_APK" "https://github.com/MtndaleRedneck/Listen-Later/releases/download/$OLD_TAG/ListenLater-$OLD_TAG.apk"
  [ -s "$OLD_APK" ] || { echo "UPGRADE SMOKE FAIL: could not fetch published $OLD_TAG"; return 1; }
  adb install "$OLD_APK" || { echo "UPGRADE SMOKE FAIL: $OLD_TAG install failed"; return 1; }
  OLD_VC=$(vcode)
  echo "installed baseline $OLD_TAG versionCode=$OLD_VC"
  case "$OLD_VC" in ''|*[!0-9]*) echo "UPGRADE SMOKE SETUP FAIL ($OLD_TAG): could not read a numeric old versionCode (got '$OLD_VC'), so no upgrade verdict is possible"; return 1;; esac

  # Grant up front: MainActivity asks for POST_NOTIFICATIONS on its first-ever launch, and a
  # system permission dialog would cover the sign-in screen. A real upgrading user granted it
  # long ago, and grants survive install -r.
  adb shell pm grant $PKG android.permission.POST_NOTIFICATIONS

  stop_launcher
  wait_for_focus before-seed-$OLD_TAG 90
  adb logcat -c
  # Queue a share on the old version with no session (unique valid-shaped id).
  SMOKE_ID="upg$(date +%s%N | tail -c 9)"
  adb shell am start -a android.intent.action.SEND -t text/plain \
    --es android.intent.extra.TEXT "https://www.youtube.com/watch?v=$SMOKE_ID" \
    --es android.intent.extra.SUBJECT "upgrade" -n $PKG/.ShareActivity 2>&1 | tee /tmp/usmoke-share.log
  if grep -qi "error" /tmp/usmoke-share.log; then echo "UPGRADE SMOKE FAIL: share launch error on $OLD_TAG"; return 1; fi
  sleep 12

  # BEFORE evidence: the queue exists on the OLD version (its sign-in screen shows the waiting copy).
  adb shell am start -n $PKG/.MainActivity >/dev/null 2>&1
  BEFORE=0
  BEFORE_REASON=""
  BPID=""
  # 15 tries (was 10), each with a 4s sleep: the sleep floor grows from 40s to 60s. Each try also
  # runs pidof, logcat and a ui dump with no adb timeouts, so total time is not bounded here;
  # the upgrade-smoke job's timeout-minutes in build.yml is the hang bound.
  for i in $(seq 1 15); do
    sleep 4
    [ -z "$BPID" ] && BPID=$(adb shell pidof $PKG | tr -d '\r\n')
    # ONE dump per try: the own-app title check, the waiting check and the external-dialog
    # decision all read this same $UI, so they cannot disagree about what was on screen.
    DUMP_OK=1; dump_ui || DUMP_OK=0
    # The app's own failure is a defect, never dismissed into a pass: by process/logcat first
    # (not English-only), then the dialog title as an extra net (label "Listen Later" in v1.6.4,
    # v1.8.0 and 1.9.0 manifests).
    if app_failure_evidence "$BPID"; then BEFORE_REASON="$APP_FAIL"; break; fi
    if [ "$DUMP_OK" = 1 ] && echo "$UI" | grep -q "Listen Later isn't responding\|Listen Later keeps stopping"; then
      BEFORE_REASON="the APP's own ANR/crash dialog on the OLD version - not dismissible"; break
    fi
    if [ "$DUMP_OK" = 1 ] && waiting_proof reuse; then BEFORE=1; break; fi
    # Answer ONLY an external "isn't responding" window with Wait. The pid/logcat guards are
    # re-run immediately before the tap so an app ANR that appeared since the dump is not tapped.
    if [ "$DUMP_OK" = 1 ] && echo "$UI" | grep -q "isn't responding"; then
      if app_failure_evidence "$BPID"; then BEFORE_REASON="$APP_FAIL"; break; fi
      echo "before-attempt $i:"; answer_external_anr
      # The dialog can come back within the next 4s sleep (real run: every dump during the loop was the dialog,
      # the first dump right after Wait + relaunch was the app with the waiting copy). Judge that first frame
      # now, with the same guards (pid/logcat evidence and the app's own dialog title), instead of only after another sleep.
      adb shell am start -n $PKG/.MainActivity >/dev/null 2>&1
      if app_failure_evidence "$BPID"; then BEFORE_REASON="$APP_FAIL"; break; fi
      if dump_ui; then
        if echo "$UI" | grep -q "Listen Later isn't responding\|Listen Later keeps stopping"; then
          BEFORE_REASON="the APP's own ANR/crash dialog on the OLD version - not dismissible"; break
        fi
        if waiting_proof reuse; then BEFORE=1; break; fi
      fi
      continue
    fi
    adb shell am start -n $PKG/.MainActivity >/dev/null 2>&1
  done
  echo "BEFORE upgrade ($OLD_TAG vc$OLD_VC): waiting copy shown on the old version = $BEFORE"
  shot "before-$OLD_TAG-vc$OLD_VC"
  if [ "$BEFORE" != 1 ]; then
    # SETUP failure, not an upgrade verdict: without the seeded queue confirmed on the old
    # version the after-upgrade check cannot say anything about queue survival.
    if [ -n "$BEFORE_REASON" ]; then
      echo "UPGRADE SMOKE FAIL ($OLD_TAG vc$OLD_VC): app-side failure before the upgrade: $BEFORE_REASON"
    else
      echo "UPGRADE SMOKE SETUP FAIL ($OLD_TAG vc$OLD_VC): the seeded queued share was NOT confirmed on the old version before the upgrade, so no upgrade verdict is possible for this baseline"
    fi
    show_screen
    return 1
  fi
  adb shell am force-stop $PKG

  # NON-PUBLISH PROOF (UPGRADE_PROOF=1, set only on a non-main dispatch where the APK carries the
  # throwaway CI key): everything above (install of the published APK, queued share, ANR handling,
  # BEFORE proof) has run for real. install -r over a published release MUST be refused here for a
  # signature mismatch; that refusal is the only expected outcome. It proves the harness and that
  # signature enforcement is live. It is NOT an upgrade, signer-continuity or queue-survival verdict.
  if [ "${UPGRADE_PROOF:-}" = 1 ]; then
    adb install -r "$NEW_APK" > /tmp/usmoke-proof-install.log 2>&1 && {
      echo "UPGRADE PROOF FAIL ($OLD_TAG): install -r over the published release SUCCEEDED with a throwaway-signed APK; signature enforcement is not what we assumed"; return 1; }
    cat /tmp/usmoke-proof-install.log
    grep -q "INSTALL_FAILED_UPDATE_INCOMPATIBLE\|signatures do not match" /tmp/usmoke-proof-install.log || {
      echo "UPGRADE PROOF FAIL ($OLD_TAG): install -r was refused for a reason other than a signature mismatch"; return 1; }
    echo "UPGRADE PROOF OK ($OLD_TAG vc$OLD_VC): BEFORE proof confirmed, install -r refused for signature mismatch as expected. NO upgrade/queue-survival verdict."
    return 0
  fi

  # In-place upgrade to the new minified build: signature continuity proven here.
  adb install -r "$NEW_APK" || { echo "UPGRADE SMOKE FAIL: in-place upgrade from $OLD_TAG refused (signature or version problem)"; return 1; }
  NEW_VC=$(vcode)
  echo "versionCode old=$OLD_VC new=$NEW_VC"
  case "$NEW_VC" in ''|*[!0-9]*) echo "UPGRADE SMOKE FAIL ($OLD_TAG): could not read a numeric new versionCode after the upgrade (got '$NEW_VC')"; return 1;; esac
  [ "$NEW_VC" -gt "$OLD_VC" ] || { echo "UPGRADE SMOKE FAIL: versionCode did not increase ($OLD_VC -> $NEW_VC)"; return 1; }

  adb logcat -c
  adb shell am start -n $PKG/.MainActivity 2>&1 | tee /tmp/usmoke-relaunch.log
  if grep -qi "error" /tmp/usmoke-relaunch.log; then echo "UPGRADE SMOKE FAIL: relaunch error after upgrade"; return 1; fi
  # Give the worker its pass: it marks the session missing, which is what shows
  # the waiting copy on the sign-in screen.
  sleep 18
  PID=$(adb shell pidof $PKG | tr -d '\r\n')
  [ -n "$PID" ] || { echo "UPGRADE SMOKE FAIL: app died after upgrade from $OLD_TAG"; return 1; }

  # Assert with dialog dismissal + retry: the emulator can throw SYSTEM windows over the app
  # (a launcher ANR "isn't responding" dialog has covered it). Those are environment, not queue
  # state, so dismiss them, re-focus the app, and re-read. An external ANR is answered with its
  # "Wait" button so nothing is killed. The app's OWN failure is a defect and is never dismissed
  # into a pass: all app-failure detection runs BEFORE the waiting-text check (app ANR or crash
  # dialog, process restart, app ANR/native-crash evidence in logcat since relaunch).
  PASS=0
  UI=
  REASON=""
  DUMP_OK=1
  for i in $(seq 1 15); do
    DUMP_OK=1; dump_ui || DUMP_OK=0
    if echo "$UI" | grep -q "Listen Later isn't responding\|Listen Later keeps stopping"; then
      REASON="the APP itself ANR'd/crashed during the assert - not dismissible"; break
    fi
    CUR=$(adb shell pidof $PKG | tr -d '\r\n')
    if [ "$CUR" != "$PID" ]; then
      REASON="app process changed ($PID -> ${CUR:-none}) during the assert - restart"; break
    fi
    LC=$(adb logcat -d)
    if echo "$LC" | grep -q "ANR in com.listenlater" \
       || echo "$LC" | grep -A8 "FATAL EXCEPTION" | grep -q "Process: com.listenlater" \
       || echo "$LC" | grep "Fatal signal" | grep -q "com.listenlater"; then
      REASON="app ANR/crash evidence in logcat during the assert"; break
    fi
    if [ "$DUMP_OK" = 1 ] && waiting_proof reuse; then PASS=1; break; fi   # same dump as the guards above
    if [ "$DUMP_OK" = 0 ]; then
      echo "attempt $i: no successful ui dump; no verdict from this attempt"
    elif echo "$UI" | grep -q "isn't responding"; then
      # Re-run the pid/logcat guards immediately before the tap (same rule as the before loop).
      if app_failure_evidence "$PID"; then REASON="$APP_FAIL"; break; fi
      echo "attempt $i:"; answer_external_anr
    else
      adb shell input keyevent 4
    fi
    adb shell am start -n $PKG/.MainActivity >/dev/null 2>&1
    sleep 8
  done
  if [ "$PASS" != 1 ] && [ -z "$REASON" ] && [ "$DUMP_OK" = 0 ]; then
    REASON="the final attempt had no successful ui dump, so there is no verdict (failing closed, not a queue-loss finding)"
  fi
  shot "after-$OLD_TAG-vc$OLD_VC-to-vc$NEW_VC-pass$PASS"
  adb logcat -d | tail -300 > "$EVID/after-$OLD_TAG-logcat.txt"
  if [ "$PASS" != 1 ]; then
    if [ -n "$REASON" ]; then
      echo "UPGRADE SMOKE FAIL ($OLD_TAG vc$OLD_VC -> vc$NEW_VC): app-side failure: $REASON"
    else
      echo "UPGRADE SMOKE FAIL ($OLD_TAG vc$OLD_VC -> vc$NEW_VC): the waiting copy never appeared in 15 tries and no app ANR/crash/restart was detected (the seeded queue WAS confirmed on the old version before the upgrade). Read the on-screen packages/texts below: if a system window covered the app this is not queue-loss proof, if the app's own sign-in screen showed without the waiting copy the queue was lost."
    fi
    show_screen
    fail_diagnostics
    return 1
  fi

  adb logcat -d --pid="$PID" > /tmp/usmoke-logcat.txt
  if grep -E "FATAL EXCEPTION|NoClassDefFoundError|ClassNotFoundException|NoSuchMethodError|NoSuchFieldError|VerifyError|ExceptionInInitializerError|GeneralSecurityException|KeyStoreException" /tmp/usmoke-logcat.txt; then
    echo "UPGRADE SMOKE FAIL: crash/class-loading/security failure after upgrade from $OLD_TAG"; return 1
  fi
  echo "UPGRADE PASS from $OLD_TAG (vc$OLD_VC -> vc$NEW_VC)"
  return 0
}

FAILED=""
for BASE in $BASELINES; do
  # Run every baseline (no fail-fast) so a current-release failure and an older-release failure are told apart.
  run_one "$BASE" || FAILED="$FAILED $BASE"
done
if [ -n "$FAILED" ]; then
  echo "UPGRADE SMOKE FAIL: baselines failed:$FAILED (of: $BASELINES)"
  exit 1
fi
if [ "${UPGRADE_PROOF:-}" = 1 ]; then
  [ -z "$GITHUB_STEP_SUMMARY" ] || echo "NEGATIVE SIGNATURE PROOF ONLY - this green upgrade-smoke job is NOT an upgrade test pass (no upgrade, signer-continuity or queue-survival verdict)." >> "$GITHUB_STEP_SUMMARY"
  echo "NEGATIVE SIGNATURE PROOF ONLY ($BASELINES): harness ran, install -r refused a throwaway-signed APK. This is NOT an UPGRADE SMOKE TEST PASS; no upgrade, signer-continuity or queue-survival verdict."
else
  echo "UPGRADE SMOKE TEST PASS ($BASELINES)"
fi
