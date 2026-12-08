#!/usr/bin/env bash
# Release-build R8 smoke: the minified, resource-shrunk, signed release APK must
# run every representative path without a class-loading or crash failure.
# Positive assertions (not just boot liveness):
#  1. Boot: MainActivity comes up and STAYS up (Application + Compose first frame,
#     CredStore/EncryptedSharedPreferences session read, StatusScreen update check
#     over OkHttp once per open).
#  2. Playlist share is REJECTED: no notification, process alive (VideoUrl
#     validation failure branch).
#  3. Valid share produces the sign-in nudge notification. On a fresh install that
#     notification only exists if the WHOLE chain ran on the R8 build: share
#     validation (VideoUrl.cleanSharedUrl) -> durable queue write (org.json
#     serialize + commit) -> WorkManager enqueue -> ShareWorker actually ran ->
#     queue read back (deserialize) -> CredStore/Tink init + session read ->
#     Notifier posted. notifySignInOnce has no other caller on this path.
#  4. Logcat verdict: no crash, class-loading, or security-crypto failure.
# A release build is not debuggable: proof is notification state + process
# liveness + a clean logcat (file inspection is what scripts/share-smoke.sh does
# on debug).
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
APK=$(ls ListenLater-v*.apk | grep -v debug | head -1)
[ -n "$APK" ] || { echo "RELEASE SMOKE FAIL: no release APK artifact"; exit 1; }
adb install -r "$APK" || { echo "RELEASE SMOKE FAIL: install failed"; exit 1; }
# POST_NOTIFICATIONS is a runtime permission on API 33+; grant it so the sign-in
# nudge can actually post and serve as the end-to-end assertion.
adb shell pm grant com.listenlater android.permission.POST_NOTIFICATIONS

adb logcat -c

# 1. Boot: MainActivity must come up and STAY up.
adb shell am start -n com.listenlater/.MainActivity 2>&1 | tee /tmp/rsmoke-start.log
if grep -qi "error" /tmp/rsmoke-start.log; then echo "RELEASE SMOKE FAIL: launch error"; exit 1; fi
sleep 12
PID=$(adb shell pidof com.listenlater | tr -d '\r\n')
[ -n "$PID" ] || { echo "RELEASE SMOKE FAIL: app died after launch"; exit 1; }

# 2. Playlist share must be REJECTED (validation failure branch, no queue write).
adb shell am start -a android.intent.action.SEND -t text/plain \
  --es android.intent.extra.TEXT "https://www.youtube.com/playlist?list=PLrsm0k3rj3ct" \
  --es android.intent.extra.SUBJECT "smoke" -n com.listenlater/.ShareActivity 2>&1 | tee /tmp/rsmoke-pl.log
sleep 8
adb shell pidof com.listenlater >/dev/null 2>&1 || { echo "RELEASE SMOKE FAIL: app died on playlist rejection"; exit 1; }
# AppSettings in the dump always names the package (the channel is created at
# boot); only a NotificationRecord is a real posted notification.
adb shell dumpsys notification > /tmp/rsmoke-notif-pl.txt
if grep "NotificationRecord" /tmp/rsmoke-notif-pl.txt | grep -q "pkg=com.listenlater"; then
  echo "RELEASE SMOKE FAIL: notification posted for a rejected playlist share"; exit 1
fi

# 3. Valid share must run the full chain and post the sign-in nudge.
SMOKE_ID="rsm$(date +%s%N | tail -c 9)"
adb shell am start -a android.intent.action.SEND -t text/plain \
  --es android.intent.extra.TEXT "https://www.youtube.com/watch?v=$SMOKE_ID" \
  --es android.intent.extra.SUBJECT "smoke" -n com.listenlater/.ShareActivity 2>&1 | tee /tmp/rsmoke-share.log
if grep -qi "error" /tmp/rsmoke-share.log; then echo "RELEASE SMOKE FAIL: share launch error"; exit 1; fi
sleep 15
adb shell pidof com.listenlater >/dev/null 2>&1 || { echo "RELEASE SMOKE FAIL: app died during share intake"; exit 1; }
adb shell dumpsys notification > /tmp/rsmoke-notif.txt
REC=$(grep "NotificationRecord" /tmp/rsmoke-notif.txt | grep "pkg=com.listenlater")
if [ -z "$REC" ]; then
  echo "RELEASE SMOKE FAIL: sign-in nudge never posted - share->queue->worker->credstore->notifier chain broken"; exit 1
fi
# NoticeIds.SIGNIN == 1; the id sits in the record header, unlike the extras
# text which dumpsys may truncate. Keep the matched record in the log.
echo "$REC"
echo "$REC" | grep -q "id=1 " || echo "$REC" | grep -q "id=1$" || {
  echo "RELEASE SMOKE FAIL: posted notification is not the sign-in nudge (id 1)"; exit 1; }

# 4. Logcat verdict, OUR process only: the shared buffer carries system-app
# noise (e.g. Settings' SliceDataConverter ClassNotFoundException warnings)
# that has nothing to do with the build under test. Re-capture the PID: if the
# process restarted during the share (a crash + relaunch), the boot PID alone
# would miss the new process's crash - dump both when they differ.
PID2=$(adb shell pidof com.listenlater | tr -d '\r\n')
if [ -n "$PID2" ] && [ "$PID2" != "$PID" ]; then
  { adb logcat -d --pid="$PID"; adb logcat -d --pid="$PID2"; } > /tmp/rsmoke-logcat.txt
else
  adb logcat -d --pid="$PID" > /tmp/rsmoke-logcat.txt
fi
if grep -E "FATAL EXCEPTION|NoClassDefFoundError|ClassNotFoundException|NoSuchMethodError|NoSuchFieldError|VerifyError|ExceptionInInitializerError|GeneralSecurityException|KeyStoreException" /tmp/rsmoke-logcat.txt; then
  echo "RELEASE SMOKE FAIL: crash/class-loading/security failure in logcat"; exit 1
fi
echo "RELEASE SMOKE TEST PASS"
