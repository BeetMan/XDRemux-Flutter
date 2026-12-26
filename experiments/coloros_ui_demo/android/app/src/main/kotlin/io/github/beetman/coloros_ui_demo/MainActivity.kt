package io.github.beetman.coloros_ui_demo

import android.content.Context
import android.graphics.Insets
import android.os.Build
import android.os.Bundle
import android.view.View
import android.view.WindowInsets
import androidx.core.view.OneShotPreDrawListener
import androidx.core.view.WindowCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterSurfaceView
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    // A navigation-mode overlay can recreate the Activity even without rotation.
    // Keep the engine for its replacement and release it when the task closes.
    private class RetainedUi(val engine: FlutterEngine, val handlesBack: Boolean)

    private val retainedUi get() = lastNonConfigurationInstance as? RetainedUi
    private var refreshButtons = false

    override fun onRetainNonConfigurationInstance(): Any? =
        flutterEngine?.let { RetainedUi(it, backCallbackState) }

    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        retainedUi?.engine

    override fun shouldDestroyEngineWithHost(): Boolean = !isChangingConfigurations

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        retainedUi?.let { setFrameworkHandlesBack(it.handlesBack) }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && refreshButtons) window.decorView.requestApplyInsets()
    }

    override fun onPostResume() {
        super.onPostResume()
        // Each new window needs edge-to-edge even when Dart main() only ran once.
        WindowCompat.setDecorFitsSystemWindows(window, false)
    }

    override fun onFlutterSurfaceViewCreated(flutterSurfaceView: FlutterSurfaceView) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM) {
            flutterSurfaceView.requestedFrameRate = View.REQUESTED_FRAME_RATE_CATEGORY_HIGH
        }
        if (Build.VERSION.SDK_INT == Build.VERSION_CODES.BAKLAVA && retainedUi != null) {
            refreshButtons = true
            // The button insets can arrive after the replacement window gains focus.
            flutterSurfaceView.setOnApplyWindowInsetsListener { view, insets ->
                val buttons = Insets.min(
                    insets.getInsets(WindowInsets.Type.navigationBars()),
                    insets.getInsets(WindowInsets.Type.tappableElement()),
                )
                if (view.hasWindowFocus() && buttons != Insets.NONE) {
                    refreshButtons = false
                    view.setOnApplyWindowInsetsListener(null)
                    view.post { refreshNavigationIcons() }
                }
                insets
            }
        }
    }

    // Android 16 can keep the light-bar flag while the new buttons still draw in white.
    private fun refreshNavigationIcons() {
        val decor = window.decorView
        val bars = WindowCompat.getInsetsController(window, decor)
        if (bars.isAppearanceLightNavigationBars) {
            bars.isAppearanceLightNavigationBars = false
            OneShotPreDrawListener.add(decor) { bars.isAppearanceLightNavigationBars = true }
        }
    }
}
