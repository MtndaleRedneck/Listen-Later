package com.listenlater

import android.app.Dialog
import android.content.Intent
import android.graphics.Bitmap
import android.view.Gravity
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import android.os.ParcelFileDescriptor
import org.junit.BeforeClass
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.atomic.AtomicInteger

/**
 * Controlled proof for LauncherAnrGuard against a REAL window on a real emulator: the test shows its own dialog
 * (title text + a "Wait" button that counts clicks and does not dismiss) and runs the guard's branches:
 * dismiss-with-Wait, 4-click limit, other-app ANR title fails, no dialog = no click. It proves window
 * enumeration plus the handler branches, not that the emulator's launcher produces the same view tree.
 *
 * Real-dialog interference (Dec 4-8 runs 47430298491, 47596769704, 47997475585): on loaded CI hosts the emulator's
 * Pixel Launcher ANRs for real and the system dialog REAPPEARS after the pre-clear, mid-test. The guard then clicks
 * the real dialog's Wait too, and the guard's own click count no longer matches the test dialog's counter. The
 * assertions on the app's own behavior stay strict; an attempt where the two counts diverge (or a scan throws on a
 * dialog that is not ours) is interference, so the attempt is discarded and retried on a freshly cleared stage, up
 * to 6 attempts with a 2 s backoff so the launcher can settle between them. Only a stage where the real
 * dialog keeps coming back through every attempt fails the test. (3 attempts proved too few under sustained
 * launcher ANRs: Dec 8 runs 48007537184 and 48010970471 each burned all 3 attempts on real dialogs.)
 */
@RunWith(AndroidJUnit4::class)
class LauncherAnrGuardTest {
    private val inst = InstrumentationRegistry.getInstrumentation()
    private val guardDiag: (String, Bitmap?) -> Unit = { n, _ -> android.util.Log.i("LauncherAnr", "diagnose($n)") }

    /** A real system ANR dialog touched this attempt; retry on a freshly cleared stage. */
    private class RealDialogInterference(msg: String) : Exception(msg)

    /**
     * Root cause of the Dec 8 CI failures (runs 48010970471 and 48013713856): every attempt lost exactly
     * one guard click at t2, right after the activity launch. Launching the test activity backgrounds the
     * emulator's Pixel Launcher, the already-loaded launcher ANRs, and its real system dialog appears
     * mid-test and takes the guard's second Wait click. A stopped launcher cannot ANR and is not restarted
     * until something asks for the home screen, so stop it before the class and again before each attempt:
     * this removes the source of the interference instead of tolerating it. Pre-clear stays as the safety
     * net for anything already showing.
     */
    private fun stopLauncher() {
        for (pkg in listOf("com.google.android.apps.nexuslauncher", "com.android.launcher3")) {
            runCatching { inst.uiAutomation.executeShellCommand("am force-stop $pkg").close() }
        }
    }

    companion object {
        private val classInst = InstrumentationRegistry.getInstrumentation()

        @JvmStatic
        @BeforeClass
        fun stopLauncherBeforeClass() {
            for (pkg in listOf("com.google.android.apps.nexuslauncher", "com.android.launcher3")) {
                runCatching { classInst.uiAutomation.executeShellCommand("am force-stop $pkg").close() }
            }
            // Hard stop for the same interference class (run 48030187739 flaked once on the force-stop
            // fix alone: the system can re-bind the launcher between attempts, and it ANRs again under
            // load). anr_show_background=0 (secure namespace) suppresses background-app ANR dialogs system-wide
            // on this disposable CI emulator, so no launcher ANR dialog can ever appear mid-test. Test-only,
            // CI emulator only; every assertion below is untouched. The read-back is logged so the run
            // output proves the setting took effect on this emulator image.
            // anr_show_background lives in Settings.Secure (AOSP Settings.java), not Global: a
            // "global" put writes a dead key. Log the pre-write value too: if it reads 1 on this
            // image, that is what let the launcher dialogs appear at all.
            runCatching {
                val pfd0 = classInst.uiAutomation.executeShellCommand("settings get secure anr_show_background")
                val before = ParcelFileDescriptor.AutoCloseInputStream(pfd0).use { it.readBytes() }.toString(Charsets.UTF_8).trim()
                android.util.Log.i("LauncherAnrGuardTest", "anr_show_background before write: $before")
            }
            runCatching { classInst.uiAutomation.executeShellCommand("settings put secure anr_show_background 0").close() }
            runCatching {
                val pfd = classInst.uiAutomation.executeShellCommand("settings get secure anr_show_background")
                val v = ParcelFileDescriptor.AutoCloseInputStream(pfd).use { it.readBytes() }.toString(Charsets.UTF_8).trim()
                android.util.Log.i("LauncherAnrGuardTest", "anr_show_background read back as: $v")
            }
        }
    }

    /**
     * The emulator can show a REAL "Pixel Launcher isn't responding" dialog at any time. Dismiss it with a throwaway
     * guard first so these tests count only their own dialog; the guard under test then starts from zero clicks.
     * The launcher can hang again right after a Wait click, so clear repeatedly until a scan finds nothing to click
     * (dialog gone) or the attempts run out. Failures are ignored here on purpose: this only clears the stage, the
     * assertions below stay unchanged.
     */
    private fun clearRealLauncherDialog() {
        repeat(6) {
            val clearer = LauncherAnrGuard(diagnose = guardDiag)
            runCatching { clearer.waitOut("pre-clear") }
            if (clearer.clicks == 0) return
            Thread.sleep(1500)
        }
    }

    /**
     * Shows the test's own dialog and runs [body] with a fresh guard. Any attempt where the guard's clicks do not
     * match the dialog's own counter (a real dialog took some) or where a scan throws on a dialog that is not ours
     * is retried on a freshly cleared stage, up to 6 attempts. The body's own assertions stay strict on every
     * attempt.
     */
    private fun withDialog(title: String, maxClicks: Int = 4, body: (guard: LauncherAnrGuard, waitClicks: AtomicInteger) -> Unit) {
        val ctx = inst.targetContext
        runCatching { inst.uiAutomation.grantRuntimePermission(ctx.packageName, "android.permission.POST_NOTIFICATIONS") }
        var lastInterference: RealDialogInterference? = null
        var attempt = 0
        while (attempt < 6) {
            attempt++
            if (lastInterference != null) Thread.sleep(2000)
            stopLauncher()
            clearRealLauncherDialog()
            val clicks = AtomicInteger()
            try {
                ActivityScenario.launch<MainActivity>(Intent(ctx, MainActivity::class.java).putExtra("demo", true)).use { sc ->
                    var dlg: Dialog? = null
                    sc.onActivity { a ->
                        val col = LinearLayout(a).apply { orientation = LinearLayout.VERTICAL; gravity = Gravity.CENTER; setPadding(60, 60, 60, 60) }
                        col.addView(TextView(a).apply { text = title; textSize = 20f })
                        col.addView(Button(a).apply { text = "Wait"; setOnClickListener { clicks.incrementAndGet() } })
                        dlg = Dialog(a).apply { setContentView(col); show() }
                    }
                    inst.waitForIdleSync()
                    val g = LauncherAnrGuard(maxClicks = maxClicks, diagnose = guardDiag)
                    try {
                        body(g, clicks)
                        if (g.clicks != clicks.get()) throw RealDialogInterference("guard clicked ${g.clicks} Waits but our dialog received ${clicks.get()} (attempt $attempt)")
                        return
                    } catch (e: RealDialogInterference) {
                        lastInterference = e
                    } finally {
                        sc.onActivity { dlg?.dismiss() }
                    }
                }
            } catch (e: RealDialogInterference) {
                lastInterference = e
            }
        }
        throw AssertionError("real launcher ANR dialog kept interfering through 6 attempts", lastInterference)
    }

    /** Interference check for between guard calls: the guard's clicks must equal our dialog's received clicks. */
    private fun noInterference(g: LauncherAnrGuard, clicks: AtomicInteger, step: String) {
        if (g.clicks != clicks.get()) throw RealDialogInterference("$step: guard clicked ${g.clicks}, our dialog received ${clicks.get()}")
    }

    @Test fun launcherDialogIsFoundAndWaitIsClickedExactlyOncePerScan_thenFailsAtTheLimit() {
        withDialog("Pixel Launcher isn't responding", maxClicks = 2) { g, clicks ->
            g.waitOut("t1")
            // Window enumeration can lag a freshly shown dialog on a loaded emulator (the guard's own
            // doc records this from run 45770391929): settle once and scan again before asserting.
            if (clicks.get() == 0 && g.clicks == 0) { Thread.sleep(1500); g.waitOut("t1-settle") }
            noInterference(g, clicks, "t1")
            assertEquals("own dialog clicked once", 1, clicks.get())
            g.waitOut("t2")
            noInterference(g, clicks, "t2")
            assertEquals("own dialog clicked twice", 2, clicks.get())
            try {
                g.waitOut("t3")
                fail("expected the click limit to fail")
            } catch (e: AssertionError) {
                if (e.message == null || !e.message!!.contains("still present after 2 Wait clicks")) {
                    if (g.clicks != clicks.get()) throw RealDialogInterference("t3: guard threw '${e.message}' after clicking ${g.clicks}, our dialog received ${clicks.get()}")
                    throw e
                }
            }
            noInterference(g, clicks, "t3")
            assertEquals("no click beyond the limit", 2, clicks.get())
        }
    }

    @Test fun typographicApostropheLauncherTitleIsAlsoHandled() {
        withDialog("Pixel Launcher isn\u2019t responding") { g, clicks ->
            g.waitOut("t")
            if (clicks.get() == 0 && g.clicks == 0) { Thread.sleep(1500); g.waitOut("t-settle") }
            noInterference(g, clicks, "t")
            assertEquals(1, clicks.get())
        }
    }

    @Test fun anotherAppsAnrDialogFailsImmediatelyWithItsTitle_andNoWaitIsClicked() {
        withDialog("Listen Later isn't responding") { g, clicks ->
            try {
                g.waitOut("t")
                // Same enumeration lag the first test settles for: a freshly shown dialog can be invisible
                // to the first scan on a loaded emulator, so settle once and scan again before failing.
                Thread.sleep(1500)
                g.waitOut("t-settle")
                fail("expected an unexpected-dialog failure")
            } catch (e: AssertionError) {
                val expected = "unexpected ANR dialog (not the launcher): 'Listen Later isn't responding'"
                if (e.message == null || !e.message!!.contains(expected)) {
                    // A real system dialog with a different title can make the guard throw first; retry clean.
                    if (e.message != null && e.message!!.contains("unexpected ANR dialog")) throw RealDialogInterference("t: guard threw on a real dialog: '${e.message}'")
                    // A real launcher dialog during the settle scan takes the guard's clicks instead.
                    if (g.clicks != clicks.get()) throw RealDialogInterference("t: guard threw '${e.message}' after clicking ${g.clicks}, our dialog received ${clicks.get()}")
                    throw e
                }
            }
            noInterference(g, clicks, "t")
            assertEquals(0, clicks.get())
            assertEquals(0, g.clicks)
        }
    }

    @Test fun noDialogMeansNoClickAndNoFailure() {
        val ctx = inst.targetContext
        // A real "Pixel Launcher isn't responding" dialog can appear at any moment on the emulator, and a
        // guard click can ONLY mean that exact system dialog was present (any other title throws inside
        // the scan; no dialog clicks nothing). So clear the stage and assert no clicks, letting a real
        // dialog interrupt up to twice before calling the environment broken. The assertion on the app's
        // own behavior - no dialog of ours, no click - stays strict on every attempt.
        var attempts = 0
        var clean = false
        while (!clean && attempts < 3) {
            attempts++
            clearRealLauncherDialog()
            val g = LauncherAnrGuard(diagnose = guardDiag)
            ActivityScenario.launch<MainActivity>(Intent(ctx, MainActivity::class.java).putExtra("demo", true)).use {
                g.waitOut("none")
            }
            clean = g.clicks == 0
        }
        assertTrue("real launcher ANR dialog kept reappearing through $attempts clears", clean)
    }
}
