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
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.atomic.AtomicInteger

/**
 * Controlled proof for LauncherAnrGuard against a REAL window on a real emulator: the test shows its own dialog
 * (title text + a "Wait" button that counts clicks and does not dismiss) and runs the guard's branches:
 * dismiss-with-Wait, 4-click limit, other-app ANR title fails, no dialog = no click. It proves window
 * enumeration plus the handler branches, not that the emulator's launcher produces the same view tree.
 */
@RunWith(AndroidJUnit4::class)
class LauncherAnrGuardTest {
    private val inst = InstrumentationRegistry.getInstrumentation()
    private val guardDiag: (String, Bitmap?) -> Unit = { n, _ -> android.util.Log.i("LauncherAnr", "diagnose($n)") }

    /**
     * The emulator can show a REAL "Pixel Launcher isn't responding" dialog at any time. Dismiss it with a throwaway
     * guard first so these tests count only their own dialog; the guard under test then starts from zero clicks.
     * Failures are ignored here on purpose: this only clears the stage, the assertions below stay unchanged.
     */
    private fun clearRealLauncherDialog() {
        runCatching { LauncherAnrGuard(diagnose = guardDiag).waitOut("pre-clear") }
    }

    private fun withDialog(title: String, body: (waitClicks: AtomicInteger) -> Unit) {
        val ctx = inst.targetContext
        clearRealLauncherDialog()
        runCatching { inst.uiAutomation.grantRuntimePermission(ctx.packageName, "android.permission.POST_NOTIFICATIONS") }
        val clicks = AtomicInteger()
        ActivityScenario.launch<MainActivity>(Intent(ctx, MainActivity::class.java).putExtra("demo", true)).use { sc ->
            var dlg: Dialog? = null
            sc.onActivity { a ->
                val col = LinearLayout(a).apply { orientation = LinearLayout.VERTICAL; gravity = Gravity.CENTER; setPadding(60, 60, 60, 60) }
                col.addView(TextView(a).apply { text = title; textSize = 20f })
                col.addView(Button(a).apply { text = "Wait"; setOnClickListener { clicks.incrementAndGet() } })
                dlg = Dialog(a).apply { setContentView(col); show() }
            }
            inst.waitForIdleSync()
            try { body(clicks) } finally { sc.onActivity { dlg?.dismiss() } }
        }
    }

    @Test fun launcherDialogIsFoundAndWaitIsClickedExactlyOncePerScan_thenFailsAtTheLimit() {
        withDialog("Pixel Launcher isn't responding") { clicks ->
            val g = LauncherAnrGuard(maxClicks = 2, diagnose = guardDiag)
            g.waitOut("t1")
            // Window enumeration can lag a freshly shown dialog on a loaded emulator (the guard's own
            // doc records this from run 45770391929): settle once and scan again before asserting.
            if (clicks.get() == 0) { Thread.sleep(1500); g.waitOut("t1-settle") }
            assertEquals("own dialog clicked once", 1, clicks.get())
            g.waitOut("t2"); assertEquals("own dialog clicked twice", 2, clicks.get())
            try { g.waitOut("t3"); fail("expected the click limit to fail") }
            catch (e: AssertionError) { assertTrue(e.message, e.message!!.contains("still present after 2 Wait clicks")) }
            assertEquals("no click beyond the limit", 2, clicks.get())
        }
    }

    @Test fun typographicApostropheLauncherTitleIsAlsoHandled() {
        withDialog("Pixel Launcher isn\u2019t responding") { clicks ->
            val g = LauncherAnrGuard(diagnose = guardDiag)
            g.waitOut("t"); assertEquals(1, clicks.get())
        }
    }

    @Test fun anotherAppsAnrDialogFailsImmediatelyWithItsTitle_andNoWaitIsClicked() {
        withDialog("Listen Later isn't responding") { clicks ->
            val g = LauncherAnrGuard(diagnose = guardDiag)
            try { g.waitOut("t"); fail("expected an unexpected-dialog failure") }
            catch (e: AssertionError) { assertTrue(e.message, e.message!!.contains("unexpected ANR dialog (not the launcher): 'Listen Later isn't responding'")) }
            assertEquals(0, clicks.get()); assertEquals(0, g.clicks)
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
