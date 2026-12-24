package com.macmirroring.android

import android.Manifest
import android.app.*
import android.content.*
import android.content.res.Configuration
import android.content.pm.PackageManager
import android.graphics.*
import android.media.AudioManager
import android.os.*
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.text.InputType
import android.view.*
import android.view.inputmethod.*
import android.widget.*
import androidx.core.content.ContextCompat
import org.json.JSONObject
import androidx.window.layout.FoldingFeature
import androidx.window.layout.WindowInfoTracker
import androidx.window.java.layout.WindowInfoTrackerCallbackAdapter
import java.nio.ByteBuffer
import kotlin.math.*

class MainActivity:Activity(),SurfaceHolder.Callback {
    private val ui=Handler(Looper.getMainLooper())
    private lateinit var store:CredentialStore
    private lateinit var root:FrameLayout
    private var surface:SurfaceView?=null
    private var engine:MediaEngine?=null
    @Volatile private var control:RemoteTransport?=null
    @Volatile private var audioLane:RemoteTransport?=null
    @Volatile private var generation=0
    private var active=false
    private var host="";private var secret=""
    /** Local-network routes from a just-scanned QR code, kept until the Mac is saved. */
    private var pendingRoutes: Triple<String, String?, String?>? = null
    private var addressField:EditText?=null;private var codeField:EditText?=null
    private var status:TextView?=null
    private var latestFormat:ByteArray?=null
    private var encodedWidth=2208;private var encodedHeight=1840
    private var sourceWidth=2208;private var sourceHeight=1840
    private var cursorX=0.5;private var cursorY=0.5
    private var cursor:CursorOverlay?=null
    private data class RemoteCursor(val bitmap: Bitmap, val bounds: RectF)
    private var remoteCursor: RemoteCursor? = null
    private var directTouch = false
    private var mouseInUse = false
    private var sessionMenu: PopupWindow? = null

    private fun pointerSource(mouse: Boolean) {
        if (mouseInUse == mouse) return
        mouseInUse = mouse
        cursor?.invalidate()
    }

    private fun roundedSurface(color: Int, radius: Int) =
        android.graphics.drawable.GradientDrawable().apply {
            setColor(color)
            cornerRadius = dp(radius).toFloat()
        }

    private fun hudButton(label: String, description: String = label, action: (View) -> Unit) =
        TextView(this).apply {
            text = label
            textSize = if (label == "⋮") 25f else 14f
            gravity = Gravity.CENTER
            minWidth = dp(48)
            setPadding(dp(12), 0, dp(12), 0)
            setTextColor(Color.WHITE)
            contentDescription = description
            val style = android.util.TypedValue()
            theme.resolveAttribute(android.R.attr.selectableItemBackgroundBorderless, style, true)
            if (style.resourceId != 0) setBackgroundResource(style.resourceId)
            isFocusable = true
            setOnClickListener { action(this) }
        }
    private var locked=false
    private var frameID:ByteArray?=null
    private var keyboard:KeyboardSink?=null
    private var lastViewport=""
    private val phoneClipboard by lazy { getSystemService(ClipboardManager::class.java) }
    private var supportsImageClipboard = false
    private var autoShareImages: Boolean
        get() = inputSettings.getBoolean("share_clipboard_images", false)
        set(value) { inputSettings.edit().putBoolean("share_clipboard_images", value).apply() }
    private var lastClipboardImage: Pair<Long, android.net.Uri>? = null
    private var imageClipboardRead = false
    private val clipboardListener = ClipboardManager.OnPrimaryClipChangedListener {
        if (autoShareImages) sharePhoneClipboard(automatic = true)
    }

    private fun sharePhoneClipboard(automatic: Boolean = false) {
        if (!active || !hasWindowFocus() || backgroundDeadline != 0L || imageClipboardRead) return
        val clip = runCatching { phoneClipboard.primaryClip }.getOrNull() ?: return
        if (clip.itemCount != 1) return
        val item = clip.getItemAt(0)
        val uri = item.uri
        if (uri?.scheme == "content" && clip.description.hasMimeType("image/*")) {
            if (!supportsImageClipboard) {
                if (!automatic) notice("Update the Mac host to share images.")
                return
            }
            val identity = clip.description.timestamp to uri
            if (automatic && identity == lastClipboardImage) return
            lastClipboardImage = identity
            imageClipboardRead = true
            val token = generation
            Thread({
                val data = runCatching {
                    contentResolver.openInputStream(uri)?.use { input ->
                        val maximum = 12 * 1024 * 1024
                        val bytes = java.io.ByteArrayOutputStream()
                        val chunk = ByteArray(64 * 1024)
                        while (true) {
                            val count = input.read(chunk)
                            if (count < 0) break
                            if (bytes.size() + count > maximum) return@use null
                            bytes.write(chunk, 0, count)
                        }
                        bytes.toByteArray().takeIf { it.isNotEmpty() }
                    }
                }.getOrNull()
                ui.post {
                    if (generation != token) return@post
                    imageClipboardRead = false
                    if (!active || backgroundDeadline != 0L) return@post
                    if (data != null && (!automatic || autoShareImages)) send(117, data)
                    else if (data == null) notice("Couldn’t share this image. Try an image under 12 MB.")
                }
            }, "MacMirroring-clipboard-image").start()
            return
        }
        if (!automatic) {
            val text = item.text?.toString()?.toByteArray()
            if (text != null && text.size <= 1_048_576) {
                send(10, text)
                notice("Sent clipboard to Mac")
            } else notice("Copy text or an image first.")
        }
    }

    private var pendingClipboard=false
    private var supportsTouchProbe = false
    private var supportsLiveSpaces = false
    private var supportsDirectClick = false
    private var probeId = 0
    private var grabHint: Boolean? = null
    /** Where the Mac says the window edge really is, when the touch landed near it (normalized). */
    private var grabSnap: Pair<Double, Double>? = null
    private val inputSettings by lazy { getSharedPreferences("input_settings", MODE_PRIVATE) }
    private var autoKeyboard: Boolean
        get() = inputSettings.getBoolean("auto_keyboard", true)
        set(value) { inputSettings.edit().putBoolean("auto_keyboard", value).apply() }
    private var floatingKeyboard: Boolean
        get() = inputSettings.getBoolean("floating_keyboard", false)
        set(value) { inputSettings.edit().putBoolean("floating_keyboard", value).apply() }
    private var pinchZoom: Boolean
        get() = inputSettings.getBoolean("pinch_zoom", true)
        set(value) { inputSettings.edit().putBoolean("pinch_zoom", value).apply() }
    /** "screen" zooms the picture; "app" sends Command-Plus/Minus to the Mac app under the pointer. */
    private var pinchMode: String
        get() = inputSettings.getString("pinch_mode", "screen") ?: "screen"
        set(value) { inputSettings.edit().putString("pinch_mode", value).apply() }
    private var optimized: Boolean
        get() = inputSettings.getBoolean("optimized_video", true)
        set(value) { inputSettings.edit().putBoolean("optimized_video", value).apply() }
    private var privacy: Boolean
        get() = inputSettings.getBoolean("turn_display_black", true)
        set(value) { inputSettings.edit().putBoolean("turn_display_black", value).apply() }
    private var audioEnabled: Boolean
        get() = inputSettings.getBoolean("play_mac_audio", true)
        set(value) { inputSettings.edit().putBoolean("play_mac_audio", value).apply(); engine?.muted = !value }
    private var shareMacClipboard: Boolean
        get() = inputSettings.getBoolean("share_clipboard", true)
        set(value) { inputSettings.edit().putBoolean("share_clipboard", value).apply() }
    private var inertialScrolling: Boolean
        get() = inputSettings.getBoolean("inertial_scrolling", true)
        set(value) { inputSettings.edit().putBoolean("inertial_scrolling", value).apply() }
    private var reverseTrackpad: Boolean
        get() = inputSettings.getBoolean("reverse_trackpad", false)
        set(value) { inputSettings.edit().putBoolean("reverse_trackpad", value).apply() }
    private var reverseMouse: Boolean
        get() = inputSettings.getBoolean("reverse_mouse", false)
        set(value) { inputSettings.edit().putBoolean("reverse_mouse", value).apply() }
    /** Settings > Mouse & Trackpad > Pointer Speed. 1x matches the iPad and iPhone client. */
    private var pointerSpeed: Float
        get() = inputSettings.getFloat("pointer_speed", 1f)
        set(value) { inputSettings.edit().putFloat("pointer_speed", value).apply() }
    private val touchTrackpadGain get() = pointerSpeed.toDouble()
    private val trackpadDirection get() = if (reverseTrackpad) -1.0 else 1.0
    private val mouseDirection get() = if (reverseMouse) -1.0 else 1.0
    /** Settings > Orientation > Lock Orientation: "", "portrait" or "landscape". */
    private var orientationLock: String
        get() = inputSettings.getString("orientation_lock", "") ?: ""
        set(value) { inputSettings.edit().putString("orientation_lock", value).apply() }

    private fun applyOrientationLock() {
        requestedOrientation = when (orientationLock) {
            "portrait" -> android.content.pm.ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
            "landscape" -> android.content.pm.ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
            else -> android.content.pm.ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        }
    }
    private fun tap(view: View) { view.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK) }

    private var remoteField: String? = null
    private var remoteFieldBounds: RectF? = null
    private var keyboardInset = 0
    private var imeVisible = false
    private var floatingKeyboardButton: ImageButton? = null
    private var floatingMenuVisible = false
    private var floatingKeyboardX = 0f
    private var floatingKeyboardY = 0f
    private var floatingKeyboardInsets = android.graphics.Insets.NONE
    private var hudKeyboardButton: View? = null
    private var macKeyboard: MacKeyboardPanel? = null
    private var voiceRecognizer: SpeechRecognizer? = null
    private var voicePermissionSession: Int? = null
    private var voiceActive = false
    private var voiceFinishing = false
    private var voiceHasInserted = false
    private var voicePreview: TextView? = null
    private val nextVoicePhrase = Runnable { listenForVoicePhrase() }
    private val voiceTimeout = Runnable {
        stopVoiceTyping()
        if (active && macKeyboard != null) notice("Voice typing stopped responding.")
    }
    private var lastTextTapY: Float? = null
    private var manualKeyboardAnchorY: Float? = null
    private var pendingAutoKeyboard = false
    private var keyboardOpenedAutomatically = false

    private fun showSessionKeyboard(automatic: Boolean) {
        val editor = keyboard ?: return
        if (laptop != null) return
        if (!automatic) closeMacKeyboard()
        if (!active || isInPictureInPictureMode) return
        if (!editor.requestFocus()) return
        manualKeyboardAnchorY = if (automatic) null else lastTextTapY ?: cursorY.toFloat()
        updateKeyboardAvoidance()
        if (!automatic) {
            pendingAutoKeyboard = false
            keyboardOpenedAutomatically = false
        }
        val shown = (getSystemService(INPUT_METHOD_SERVICE) as InputMethodManager)
            .showSoftInput(editor, InputMethodManager.SHOW_IMPLICIT)
        if (!shown) editor.windowInsetsController?.show(WindowInsets.Type.ime())
        if (automatic && (shown || editor.windowInsetsController != null)) {
            pendingAutoKeyboard = false
            keyboardOpenedAutomatically = true
        }
    }

    private fun toggleSessionKeyboard() {
        if (!active || isInPictureInPictureMode) return
        laptop?.let { it.toggleKeyboard(); return }
        if (macKeyboard != null) { closeMacKeyboard(); return }
        if (imeVisible) {
            keyboard?.windowInsetsController?.hide(WindowInsets.Type.ime())
            pendingAutoKeyboard = false
            keyboardOpenedAutomatically = false
        } else {
            showSessionKeyboard(automatic = false)
        }
    }

    /** True once the bar has auto-hidden (or a three-finger double-tap hid it); the round buttons then take over. */
    private var hudAutoHidden = false
    private var textFocusReported = false
    private var floatingVoiceButton: ImageButton? = null
    private val hudAutoHide = Runnable {
        if (active && !floatingKeyboard && !immersive) { hudAutoHidden = true; updateFloatingKeyboardButton() }
    }

    private fun updateFloatingKeyboardButton() {
        val showFloats = laptop == null && active && !isInPictureInPictureMode && (floatingKeyboard || (hudAutoHidden && !immersive))
        hud?.visibility = if (immersive || isInPictureInPictureMode || hudAutoHidden ||
            (floatingKeyboard && !floatingMenuVisible)) View.GONE else View.VISIBLE
        hudKeyboardButton?.visibility = if (floatingKeyboard || laptop != null) View.GONE else View.VISIBLE
        floatingKeyboardButton?.apply {
            visibility = if (showFloats) View.VISIBLE else View.GONE
            contentDescription = if (imeVisible) "Hide keyboard" else "Show keyboard"
            imageAlpha = if (imeVisible) 255 else 210
        }
        floatingDropButton?.visibility = if (showFloats && (uploadsAvailable || downloadsAvailable)) View.VISIBLE else View.GONE
        floatingVoiceButton?.visibility = if (showFloats) View.VISIBLE else View.GONE
        positionFloatingKeyboard()
    }

    /** Shows or hides the session controls (three-finger double-tap). */
    private fun toggleSessionControls() {
        if (floatingKeyboard) {
            floatingMenuVisible = immersive || !floatingMenuVisible
            if (immersive) setSessionImmersive(false) else updateFloatingKeyboardButton()
        } else if (immersive) setSessionImmersive(false)
        else {
            ui.removeCallbacks(hudAutoHide)
            hudAutoHidden = !hudAutoHidden
            updateFloatingKeyboardButton()
        }
    }

    private fun scheduleHudAutoHide() {
        ui.removeCallbacks(hudAutoHide)
        if (resources.configuration.smallestScreenWidthDp < 600) ui.postDelayed(hudAutoHide, 4_000)
    }

    private fun applyFloatingKeyboardMode(enabled: Boolean) {
        floatingKeyboard = enabled
        floatingMenuVisible = false
        pendingAutoKeyboard = false
        keyboardOpenedAutomatically = false
        updateFloatingKeyboardButton()
    }

    private fun tryAutomaticKeyboard() {
        val config = resources.configuration
        val hardwareKeyboard = config.keyboard == Configuration.KEYBOARD_QWERTY &&
            config.hardKeyboardHidden == Configuration.HARDKEYBOARDHIDDEN_NO
        if (laptop == null && !immersive && !floatingKeyboard && macKeyboard == null && autoKeyboard && pendingAutoKeyboard && remoteField != null &&
            hasWindowFocus() && !choosingFile && sessionMenu == null && !hardwareKeyboard) {
            showSessionKeyboard(automatic = true)
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            updateSessionSystemBars()
            tryAutomaticKeyboard()
            if (autoShareImages) sharePhoneClipboard(automatic = true)
        }
    }

    private fun updateSessionSystemBars() {
        val controller = window.insetsController ?: return
        if (active && !isInPictureInPictureMode) {
            controller.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controller.hide(WindowInsets.Type.systemBars())
        } else {
            controller.systemBarsBehavior = WindowInsetsController.BEHAVIOR_DEFAULT
            controller.show(WindowInsets.Type.systemBars())
        }
    }

    private fun reopenKeyboardForFieldTap() {
        lastTextTapY = cursorY.toFloat()
        if (keyboardInset > 0 && manualKeyboardAnchorY != null) {
            manualKeyboardAnchorY = lastTextTapY
            updateKeyboardAvoidance()
        }
        if (remoteFieldBounds?.contains(cursorX.toFloat(), cursorY.toFloat()) != true) return
        pendingAutoKeyboard = true
        tryAutomaticKeyboard()
    }

    private fun receiveTextFocus(field: String?, bounds: RectF?) {
        remoteFieldBounds = bounds
        val changed = field != remoteField
        remoteField = field
        laptop?.fieldFocused = field != null
        updateKeyboardAvoidance()
        if (!changed) return
        keyboard?.resetBuffer()
        pendingAutoKeyboard = field != null
        if (field == null && keyboardOpenedAutomatically) {
            keyboard?.windowToken?.let {
                (getSystemService(INPUT_METHOD_SERVICE) as InputMethodManager).hideSoftInputFromWindow(it, 0)
            }
            keyboardOpenedAutomatically = false
        }
        tryAutomaticKeyboard()
    }

    private var keepConnectedInBackground: Boolean
        get() = inputSettings.getBoolean("keep_connected_background", false)
        set(value) { inputSettings.edit().putBoolean("keep_connected_background", value).apply() }
    private var supportsBackgroundPause = false
    private var backgroundServiceStarted = false
    @Volatile private var backgroundDeadline = 0L
    private val backgroundReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (active && intent.getIntExtra(BackgroundSessionService.TOKEN, -1) == generation) disconnect()
        }
    }

    private fun selectBackgroundOption() {
        if (keepConnectedInBackground) {
            keepConnectedInBackground = false
            stopBackgroundService()
            return
        }
        if (!supportsBackgroundPause) {
            notice("Update the Mac host to pause video in the background.")
            return
        }
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 713)
            return
        }
        enableBackgroundOption()
    }

    private fun enableBackgroundOption() {
        if (!active || !supportsBackgroundPause) return
        if (!getSystemService(NotificationManager::class.java).areNotificationsEnabled()) {
            notice("Enable notifications to use background sessions.")
            return
        }
        keepConnectedInBackground = updateBackgroundService(0)
    }

    private fun updateBackgroundService(deadline: Long): Boolean {
        val service = Intent(this, BackgroundSessionService::class.java)
            .putExtra(BackgroundSessionService.TOKEN, generation)
            .putExtra(BackgroundSessionService.DEADLINE, deadline)
        return try {
            if (backgroundServiceStarted) startService(service) else startForegroundService(service)
            backgroundServiceStarted = true
            true
        } catch (_: IllegalStateException) {
            false
        } catch (_: SecurityException) {
            false
        }
    }

    private fun stopBackgroundService() {
        if (backgroundServiceStarted) stopService(Intent(this, BackgroundSessionService::class.java))
        backgroundServiceStarted = false
        backgroundDeadline = 0
    }

    override fun onStart() {
        super.onStart()
        startFoldTracking()
        foreground = true
        startMacStatusPolling()
        val deadline = backgroundDeadline
        if (deadline == 0L) return
        if (SystemClock.elapsedRealtime() >= deadline) { disconnect(); return }
        backgroundDeadline = 0
        send(116, byteArrayOf(0))
        send(93, byteArrayOf(1))
        send(81)
        scheduleViewport()
        updateBackgroundService(0)
    }

    private var automaticPip: Boolean
        get() = inputSettings.getBoolean("automatic_pip", true)
        set(value) { inputSettings.edit().putBoolean("automatic_pip", value).apply() }

    private fun enterSessionPip() {
        closeMacKeyboard()
        if (!active || !packageManager.hasSystemFeature("android.software.picture_in_picture")) return
        val ratio = (sourceWidth.toDouble() / sourceHeight.coerceAtLeast(1)).coerceIn(0.43, 2.32)
        val params = PictureInPictureParams.Builder()
            .setAspectRatio(android.util.Rational((ratio * 1000).roundToInt(), 1000))
            .build()
        if (runCatching { enterPictureInPictureMode(params) }.getOrDefault(false)) {
            stopGlide()
            event("release")
            surface?.releasePointerCapture()
            locked = false
            hud?.visibility = View.GONE
        } else notice("Picture in Picture is unavailable. Check Android app settings.")
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (automaticPip && !(keepConnectedInBackground && backgroundServiceStarted) && !choosingFile && sessionMenu == null) enterSessionPip()
    }

    override fun onPictureInPictureModeChanged(inPip: Boolean, config: Configuration) {
        super.onPictureInPictureModeChanged(inPip, config)
        updateLaptopLayout()
        updateKeyboardAvoidance()
        updateSessionSystemBars()
        updateFloatingKeyboardButton()
        if (active) {
            // Same reports as the iOS client: state text for the Mac log, and preview refresh while the small
            // window is showing. Mode 2 asks the host to rely on this client holding the last frame.
            send(87, (if (inPip) "Android PiP active" else "Android PiP closed").toByteArray())
            send(88, byteArrayOf(if (!inPip) 0 else if (hostPipFrameHold) 2 else 1))
        }
        if (!inPip && active) { scheduleViewport(); tryAutomaticKeyboard() }
    }

    private var hud: View? = null
    private var immersive = false

    private fun setSessionImmersive(enabled: Boolean) {
        immersive = enabled
        if (enabled && floatingKeyboard) floatingMenuVisible = false
        if (enabled) {
            closeMacKeyboard()
            if (!floatingKeyboard) keyboard?.windowInsetsController?.hide(WindowInsets.Type.ime())
        }
        updateFloatingKeyboardButton()
        updateSessionSystemBars()
    }
    private var desktopZoom = 1f
    private var appZoomAccum = 0.0

    private fun switchSpace(direction: Int) {
        val control = 1 shl 18
        val arrow = if (direction > 0) 80 else 79
        event("key",code=224,down=true,modifiers=control)
        event("key",code=arrow,down=true,modifiers=control or (1 shl 21) or (1 shl 23))
        event("key",code=arrow,modifiers=control or (1 shl 21) or (1 shl 23))
        event("key",code=224)
    }

    private var choosingFile = false
    private var uploadsAvailable = false
    private var dropPasteAvailable = false
    private var dropPasteSelected = false
    private var cameraFile: java.io.File? = null
    private var downloadsAvailable = false
    private var finderSendAvailable = false
    private var floatingDropButton: ImageButton? = null
    @Volatile private var inbox: DropInbox? = null
    @Volatile private var upload: DropUpload? = null
    override fun onCreate(state:Bundle?) { super.onCreate(state);ContextCompat.registerReceiver(this,backgroundReceiver,IntentFilter(BackgroundSessionService.SESSION_ENDED),ContextCompat.RECEIVER_NOT_EXPORTED);phoneClipboard.addPrimaryClipChangedListener(clipboardListener);store=CredentialStore(this);applyOrientationLock();window.statusBarColor=Color.BLACK;window.navigationBarColor=Color.BLACK;home("Ready");if(Build.VERSION.SDK_INT>=33)onBackInvokedDispatcher.registerOnBackInvokedCallback(android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT){if(immersive)setSessionImmersive(false)else if(macKeyboard != null)closeMacKeyboard()else if(active)disconnect()else finish()} }
    private fun dp(value:Int)=(value*resources.displayMetrics.density).roundToInt()
    private fun button(text:String,action:()->Unit)=Button(this).apply {this.text=text;setOnClickListener{action()} }
    private fun page(title: String): LinearLayout {
        stopMacStatusPolling()
        homeMacs = emptyList()
        macStatusViews.clear()
        val scroll = ScrollView(this).apply { isFillViewport = true }
        val body = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(24),dp(24),dp(24),dp(24))
        }
        scroll.addView(body)
        root = FrameLayout(this).apply {
            setBackgroundColor(if (title == "Mac Mirroring") Color.BLACK else Color.rgb(16,17,20))
            addView(scroll)
        }
        setContentView(root)
        root.setOnApplyWindowInsetsListener { view, insets ->
            val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
            view.setPadding(bars.left,bars.top,bars.right,bars.bottom)
            insets
        }
        val header = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL }
        header.addView(TextView(this).apply {
            text = if (title == "Mac Mirroring") "Your Macs" else title
            textSize = if (title == "Mac Mirroring") 34f else 28f
            setTypeface(null, Typeface.BOLD)
            letterSpacing = -0.02f
            setTextColor(Color.WHITE)
            if (title == "Mac Mirroring") isFocusable = true
        }, LinearLayout.LayoutParams(0,-2,1f))
        body.addView(header)
        if (title == "Mac Mirroring") {
            header.addView(glassIconButton(com.macmirroring.android.R.drawable.ic_settings,"Settings") { tap(it); showSettings() },
                LinearLayout.LayoutParams(dp(52),dp(52)))
            header.addView(glassIconButton(com.macmirroring.android.R.drawable.ic_add,"Add Mac") { tap(it); addMac() },
                LinearLayout.LayoutParams(dp(52),dp(52)).apply { leftMargin = dp(12) })
            body.addView(TextView(this).apply {
                text = "Choose a Mac to connect."
                textSize = 17f
                setTextColor(Color.argb(184,255,255,255))
                setPadding(0,dp(4),0,dp(20))
            })
        } else {
            header.addView(hudButton("Cancel") { home("Ready") }, LinearLayout.LayoutParams(-2,dp(48)))
        }
        return body
    }

    /** Round frosted button with a vector icon, like the iOS toolbar buttons on the home screen. */
    private fun glassIconButton(icon: Int, description: String, action: (View) -> Unit) = ImageButton(this).apply {
        setImageResource(icon)
        scaleType = ImageView.ScaleType.CENTER_INSIDE
        setPadding(dp(13),dp(13),dp(13),dp(13))
        contentDescription = description
        background = android.graphics.drawable.RippleDrawable(
            android.content.res.ColorStateList.valueOf(Color.argb(60,255,255,255)),
            android.graphics.drawable.GradientDrawable().apply {
                shape = android.graphics.drawable.GradientDrawable.OVAL
                setColor(Color.argb(31,255,255,255))
                setStroke(dp(1), Color.argb(56,255,255,255))
            }, null)
        setOnClickListener(action)
    }

    private fun home(message: String) {
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val body = page("Mac Mirroring")
        updateSessionSystemBars()
        val saved = store.list()
        homeMacs = saved
        macStatuses.keys.retainAll(saved.map { it.host }.toSet())
        startMacStatusPolling()
        if (saved.isEmpty()) {
            body.addView(TextView(this).apply {
                text = "Add your Mac to get started"
                textSize = 20f
                gravity = Gravity.CENTER
                setTextColor(Color.LTGRAY)
                setPadding(0,dp(72),0,dp(12))
            })
            body.addView(button("Add Mac",::addMac), LinearLayout.LayoutParams(-2,-2).apply {
                gravity = Gravity.CENTER_HORIZONTAL
            })
        }
        val grid = GridLayout(this)
        body.addView(grid,LinearLayout.LayoutParams(-1,-2))
        fun renderCards(width: Int) {
            if (width <= 0) return
            grid.removeAllViews()
            macStatusViews.clear()
            // Unfolded or tablet-wide: smaller, fixed-size cards instead of stretching.
            val wide = width > dp(600)
            val cardWidth = if (wide) dp(300) else width
            val columns = if (wide) (width / (cardWidth + dp(20))).coerceIn(1,4) else 1
            grid.columnCount = columns
            saved.forEach { mac ->
                val card = FrameLayout(this).apply {
                    isFocusable = true
                    isClickable = true
                    contentDescription = "Connect to ${mac.name}"
                    setOnClickListener { tap(this); host = mac.host; secret = mac.code; connect() }
                    setOnLongClickListener { if (restartWorker == null) showMacOptions(this, mac); true }
                }
                val content = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    setPadding(dp(14),dp(14),dp(14),dp(20))
                }
                val preview = MacPreviewView(this).apply { if (wide) scale = 0.8f; importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO }
                content.addView(preview, LinearLayout.LayoutParams(-1, -2))
                val identity = LinearLayout(this).apply {
                    gravity = Gravity.CENTER_VERTICAL
                    setPadding(dp(4),dp(18),dp(52),0)
                }
                identity.addView(ImageView(this).apply {
                    setImageResource(com.macmirroring.android.R.drawable.mac_studio_device)
                    scaleType = ImageView.ScaleType.FIT_CENTER
                    importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
                }, LinearLayout.LayoutParams(dp(if (wide) 32 else 40), dp(if (wide) 24 else 30)).apply { rightMargin = dp(if (wide) 10 else 14) })
                val nameColumn = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
                identity.addView(nameColumn, LinearLayout.LayoutParams(0,-2,1f))
                nameColumn.addView(TextView(this).apply {
                    text = mac.name
                    textSize = if (wide) 17f else 22f
                    setTypeface(null,Typeface.BOLD)
                    setTextColor(Color.WHITE)
                    letterSpacing = -0.01f
                    maxLines = 1
                    ellipsize = android.text.TextUtils.TruncateAt.END
                })
                val statusRow = LinearLayout(this).apply {
                    gravity = Gravity.CENTER_VERTICAL
                    setPadding(0,dp(4),0,0)
                }
                val dot = View(this)
                statusRow.addView(dot, LinearLayout.LayoutParams(dp(9), dp(9)).apply { rightMargin = dp(8) })
                val statusText = TextView(this).apply {
                    textSize = 15f
                    setTextColor(Color.argb(184,255,255,255))
                    maxLines = 1
                    ellipsize = android.text.TextUtils.TruncateAt.END
                }
                statusRow.addView(statusText)
                nameColumn.addView(statusRow)
                content.addView(identity)
                card.addView(content, FrameLayout.LayoutParams(-1,-2))
                card.addView(TextView(this).apply {
                    text = "⋯"
                    textSize = 20f
                    setTypeface(null,Typeface.BOLD)
                    gravity = Gravity.CENTER
                    setTextColor(Color.WHITE)
                    contentDescription = "Options for ${mac.name}"
                    background = android.graphics.drawable.GradientDrawable().apply {
                        shape = android.graphics.drawable.GradientDrawable.OVAL
                        setColor(Color.argb(31,255,255,255))
                        setStroke(dp(1), Color.argb(56,255,255,255))
                    }
                    isFocusable = true
                    setOnClickListener { tap(this); showMacOptions(this, mac) }
                }, FrameLayout.LayoutParams(dp(44),dp(44),Gravity.BOTTOM or Gravity.END).apply { bottomMargin = dp(24); rightMargin = dp(22) })
                macStatusViews[mac.host] = { availability ->
                    val online = availability != MacAvailability.OFFLINE
                    preview.asleep = !online
                    card.background = android.graphics.drawable.GradientDrawable().apply {
                        setColor(Color.argb(if (online) 23 else 15,255,255,255))
                        cornerRadius = dp(38).toFloat()
                        setStroke(dp(1), Color.argb(if (online) 56 else 41,255,255,255))
                    }
                    dot.background = android.graphics.drawable.GradientDrawable().apply {
                        shape = android.graphics.drawable.GradientDrawable.OVAL
                        setColor(availability.color)
                    }
                    val line = availability.statusLine(mac.host)
                    statusText.text = line
                    card.contentDescription = "Connect to ${mac.name}. $line."
                }
                updateMacStatusView(mac.host)
                val slot = if (wide) cardWidth else width
                grid.addView(card, GridLayout.LayoutParams().apply {
                    this.width = slot
                    height = -2
                    bottomMargin = dp(20)
                    rightMargin = if (grid.childCount % columns < columns - 1) dp(20) else 0
                })
            }
        }
        grid.addOnLayoutChangeListener { _,left,_,right,_,oldLeft,_,oldRight,_ ->
            if (right-left != oldRight-oldLeft) grid.post { renderCards(grid.width) }
        }
        if (saved.isNotEmpty()) body.addView(TextView(this).apply {
            text = "Tap + to pair another Mac."
            textSize = 15f
            gravity = Gravity.CENTER
            setTextColor(Color.argb(158,255,255,255))
            setPadding(0,dp(24),0,0)
        }, LinearLayout.LayoutParams(-1,-2))
        status = homeStatus(body, message.takeUnless { it == "Ready" || it == "Disconnected" }.orEmpty())
    }

    /** Rename / Restart Helper / Forget, from the card's ⋯ button or a press and hold on the card. */
    private fun showMacOptions(anchor: View, mac: CredentialStore.Mac) {
        PopupMenu(this,anchor).apply {
            menu.add("Rename")
            menu.add("Restart Helper").isEnabled = restartWorker == null
            menu.add("Forget Mac")
            setOnMenuItemClickListener {
                if (it.title == "Rename") {
                    val name = EditText(this@MainActivity).apply { setText(mac.name); setSingleLine() }
                    AlertDialog.Builder(this@MainActivity).setTitle("Rename Mac").setView(name)
                        .setNegativeButton("Cancel",null).setPositiveButton("Save") { _,_ ->
                            if (name.text.isNotBlank()) store.rename(mac.host,name.text.toString())
                            home("Ready")
                        }.show()
                } else if (it.title == "Restart Helper") {
                    AlertDialog.Builder(this@MainActivity)
                        .setTitle("Restart Helper?")
                        .setMessage("This will end any active Mac Mirroring session on ${mac.name}.")
                        .setNegativeButton("Cancel", null)
                        .setPositiveButton("Restart") { _, _ -> restartHelper(mac) }.show()
                } else AlertDialog.Builder(this@MainActivity).setTitle("Forget ${mac.name}?")
                    .setNegativeButton("Cancel",null).setPositiveButton("Forget") { _,_ ->
                        store.forget(mac.host); home("Ready")
                    }.show()
                true
            }
            show()
        }
    }

    private enum class MacAvailability(val label: String, val color: Int) {
        CHECKING("Checking", 0xff9a9aa6.toInt()),
        ONLINE("Online", 0xff34d058.toInt()),
        OFFLINE("Offline or unreachable", 0xffff6b5e.toInt()),
        RESTARTING("Helper restarting", 0xffffab46.toInt()),
        BUSY("Another session is active", 0xffffab46.toInt());

        /** The line under the Mac's name on the home card; wording matches the iOS app. */
        fun statusLine(address: String) = when (this) {
            ONLINE -> "Available · ${if (address.startsWith("100.")) "Tailscale" else "Local network"}"
            OFFLINE -> "Unreachable · Check Tailscale"
            CHECKING -> "Checking…"
            RESTARTING -> "Restarting helper…"
            BUSY -> "In use · another session is active"
        }
    }

    private var homeMacs = emptyList<CredentialStore.Mac>()
    private val macStatuses = mutableMapOf<String, MacAvailability>()
    private val macStatusViews = mutableMapOf<String, (MacAvailability) -> Unit>()
    private var statusWorker: Thread? = null
    private var statusPollingGeneration = 0
    private var foreground = false
    private var restartingMacHost: String? = null
    private var restartWorker: Thread? = null

    private fun updateMacStatusView(host: String) {
        val availability = if (restartingMacHost == host) MacAvailability.RESTARTING
            else macStatuses[host] ?: MacAvailability.CHECKING
        macStatusViews[host]?.invoke(availability)
    }

    private fun startMacStatusPolling() {
        if (!foreground || statusWorker != null || homeMacs.isEmpty()) return
        val macs = homeMacs
        val generation = ++statusPollingGeneration
        statusWorker = Thread({
            try {
                while (!Thread.currentThread().isInterrupted) {
                    for (mac in macs) {
                        val reply = HelperManagement.request(mac.host, mac.code, restart = false)
                            ?: listOfNotNull(mac.local, mac.lan).firstNotNullOfOrNull { HelperManagement.request(it, mac.code, restart = false) }
                        val availability = when {
                            reply == null -> MacAvailability.OFFLINE
                            reply.restarting || reply.state == "busy" -> MacAvailability.RESTARTING
                            reply.sessionActive -> MacAvailability.BUSY
                            reply.state == "online" -> MacAvailability.ONLINE
                            else -> MacAvailability.OFFLINE
                        }
                        ui.post {
                            if (statusPollingGeneration == generation && restartingMacHost != mac.host) {
                                macStatuses[mac.host] = availability
                                updateMacStatusView(mac.host)
                            }
                        }
                    }
                    Thread.sleep(5_000)
                }
            } catch (_: InterruptedException) {
                // Home is no longer visible.
            }
        }, "MacMirroring-Status").also { it.start() }
    }

    private fun stopMacStatusPolling() {
        statusPollingGeneration++
        statusWorker?.interrupt()
        statusWorker = null
    }

    private fun restartHelper(mac: CredentialStore.Mac) {
        if (active || restartWorker != null) return
        restartingMacHost = mac.host
        updateMacStatusView(mac.host)
        status?.text = "Requesting helper restart…"
        restartWorker = Thread({
            try {
                val accepted = HelperManagement.request(mac.host, mac.code, restart = true)
                val result = when (accepted?.state) {
                    "accepted" -> {
                        ui.post { if (!isDestroyed) status?.text = "Waiting for the helper to return…" }
                        val deadline = SystemClock.elapsedRealtime() + 40_000
                        var restarted = false
                        while (SystemClock.elapsedRealtime() < deadline) {
                            Thread.sleep(2_000)
                            val online = HelperManagement.request(mac.host, mac.code, restart = false)
                            if (online?.state == "online" && !online.restarting && online.instance != accepted.instance) {
                                restarted = true
                                break
                            }
                        }
                        if (restarted) "Helper restarted. Tap your Mac to reconnect."
                        else "Restart requested, but the helper did not return. Check your Mac."
                    }
                    "busy" -> "The helper is already restarting. Try again shortly."
                    null -> "Could not reach the helper. Check Tailscale and that your Mac is awake."
                    else -> "The helper could not schedule a restart. Check your Mac."
                }
                ui.post {
                    restartWorker = null
                    restartingMacHost = null
                    if (!isDestroyed && !active) {
                        status?.text = result
                        macStatuses.remove(mac.host)
                        updateMacStatusView(mac.host)
                        stopMacStatusPolling()
                        startMacStatusPolling()
                    }
                }
            } catch (_: InterruptedException) {
                // The activity was closed while the request was in progress.
            }
        }, "MacMirroring-HelperRestart").also { it.start() }
    }

    private fun homeStatus(body: LinearLayout, message: String) = TextView(this).apply {
        text = message
        setTextColor(Color.LTGRAY)
        setPadding(0,dp(12),0,0)
        body.addView(this)
    }

    // ---- Settings (home and in-session) and Connection Details ----------------------------------------------

    private var settingsDialog: Dialog? = null
    private var detailsDialog: Dialog? = null

    /**
     * A clean card that slides up from the bottom, with a grabber, rounded top corners and a dimmed backdrop.
     * Tapping outside or pressing Back closes it. [heightFraction] null sizes it to its content.
     */
    private fun sheetDialog(content: View, heightFraction: Float? = 0.92f): Dialog {
        val dialog = Dialog(this, com.macmirroring.android.R.style.SheetDialog)
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = android.graphics.drawable.GradientDrawable().apply {
                setColor(Color.rgb(28,29,35))
                val r = dp(28).toFloat()
                cornerRadii = floatArrayOf(r,r,r,r,0f,0f,0f,0f)
            }
        }
        card.addView(View(this).apply {
            background = roundedSurface(Color.argb(90,255,255,255),3)
        }, LinearLayout.LayoutParams(dp(40),dp(5)).apply { gravity = Gravity.CENTER_HORIZONTAL; topMargin = dp(10) })
        card.addView(content, LinearLayout.LayoutParams(-1, if (heightFraction != null) 0 else -2, if (heightFraction != null) 1f else 0f))
        card.setOnApplyWindowInsetsListener { view, insets ->
            val bars = insets.getInsets(WindowInsets.Type.systemBars())
            view.setPadding(0,0,0,bars.bottom)
            insets
        }
        dialog.setContentView(card)
        dialog.window?.apply {
            val screen = resources.displayMetrics
            setGravity(Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL)
            setLayout(minOf(screen.widthPixels, dp(600)),
                if (heightFraction != null) (screen.heightPixels * heightFraction).toInt() else WindowManager.LayoutParams.WRAP_CONTENT)
            setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        }
        dialog.setCanceledOnTouchOutside(true)
        return dialog
    }

    private fun primaryButton(text: String, action: (View) -> Unit) = TextView(this).apply {
        this.text = text; textSize = 16f; setTypeface(null, Typeface.BOLD)
        gravity = Gravity.CENTER; setTextColor(Color.WHITE)
        background = roundedSurface(Color.rgb(64,96,168),16)
        minHeight = dp(52)
        isClickable = true; isFocusable = true
        setOnClickListener { tap(it); action(it) }
    }

    private fun sheetField(hintText: String, type: Int) = EditText(this).apply {
        hint = hintText; setSingleLine(); inputType = type
        textSize = 16f; setTextColor(Color.WHITE); setHintTextColor(Color.argb(128,255,255,255))
        background = roundedSurface(Color.rgb(44,46,54),16)
        setPadding(dp(16),0,dp(16),0)
        minHeight = dp(52)
    }

    private var settingsScroll: ScrollView? = null

    /** Rebuilds the sheet in place (no slide) after a toggle changes other rows, keeping the scroll position. */
    private fun reopenSettings() {
        val y = settingsScroll?.scrollY ?: 0
        settingsDialog?.window?.setWindowAnimations(0)
        settingsDialog?.dismiss()
        showSettings(animate = false, scrollY = y)
    }

    private fun showSettings(animate: Boolean = true, scrollY: Int = 0) {
        settingsDialog?.dismiss()
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20),dp(8),dp(20),dp(24))
        }
        val frame = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        val scroll = ScrollView(this).apply { addView(column) }
        settingsScroll = scroll
        val header = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL; setPadding(dp(20),dp(4),dp(8),0) }
        header.addView(TextView(this).apply {
            text = "Settings"; textSize = 26f; setTypeface(null, Typeface.BOLD); setTextColor(Color.WHITE)
        }, LinearLayout.LayoutParams(0,-2,1f))
        frame.addView(header)
        frame.addView(scroll, LinearLayout.LayoutParams(-1,0,1f))
        header.addView(hudButton("Done") { settingsDialog?.dismiss() }, LinearLayout.LayoutParams(-2,dp(48)))
        val dialog = sheetDialog(frame, 0.92f)

        fun section(title: String) = column.addView(TextView(this).apply {
            text = title.uppercase(); textSize = 12f; setTextColor(Color.rgb(173,197,244))
            setPadding(dp(4),dp(24),0,dp(6))
        })
        fun footer(text: String) = column.addView(TextView(this).apply {
            this.text = text; textSize = 13f; setTextColor(Color.argb(158,255,255,255))
            setPadding(dp(4),dp(6),dp(4),0)
        })
        fun group(vararg rows: (LinearLayout) -> Unit) {
            val box = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                background = roundedSurface(Color.rgb(33,35,42),16)
            }
            rows.forEach { it(box) }
            column.addView(box, LinearLayout.LayoutParams(-1,-2))
        }
        fun toggle(title: String, checked: () -> Boolean, change: (Boolean) -> Unit): (LinearLayout) -> Unit = { box ->
            box.addView(Switch(this).apply {
                text = title; textSize = 16f; setTextColor(Color.WHITE)
                isChecked = checked()
                minHeight = dp(56)
                setPadding(dp(16),0,dp(16),0)
                setOnCheckedChangeListener { v, on -> tap(v); change(on) }
            }, LinearLayout.LayoutParams(-1,-2))
        }
        fun action(title: String, enabled: Boolean = true, run: () -> Unit): (LinearLayout) -> Unit = { box ->
            box.addView(TextView(this).apply {
                text = title; textSize = 16f
                setTextColor(if (enabled) Color.rgb(173,197,244) else Color.GRAY)
                gravity = Gravity.CENTER_VERTICAL
                minHeight = dp(56)
                setPadding(dp(16),0,dp(16),0)
                isEnabled = enabled
                if (enabled) setOnClickListener { tap(it); run() }
            }, LinearLayout.LayoutParams(-1,-2))
        }
        fun speedSlider(): (LinearLayout) -> Unit = { box ->
            val label = TextView(this).apply { textSize = 16f; setTextColor(Color.WHITE) }
            fun show() { label.text = "Pointer Speed  ·  " + String.format("%.2f×", pointerSpeed).replace(".00×","×") }
            show()
            val bar = SeekBar(this).apply {
                max = 30  // 0.5x to 2x in 0.05 steps
                progress = ((pointerSpeed - 0.5f) / 0.05f).roundToInt().coerceIn(0, 30)
                setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                    override fun onProgressChanged(b: SeekBar?, value: Int, fromUser: Boolean) {
                        if (fromUser) { pointerSpeed = 0.5f + value * 0.05f; show() }
                    }
                    override fun onStartTrackingTouch(b: SeekBar?) {}
                    override fun onStopTrackingTouch(b: SeekBar?) {}
                })
            }
            val row = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(16),dp(12),dp(16),dp(8)) }
            row.addView(label)
            row.addView(bar, LinearLayout.LayoutParams(-1,-2))
            row.addView(action("Reset to Match iPad") { pointerSpeed = 1f; bar.progress = 10; show() }.let { make ->
                LinearLayout(this).also { make(it) }
            })
            box.addView(row)
        }
        fun segmented(options: List<Pair<String,String>>, current: () -> String, change: (String) -> Unit): (LinearLayout) -> Unit = { box ->
            val row = LinearLayout(this).apply { setPadding(dp(8),dp(8),dp(8),dp(8)) }
            fun paint() {
                for (i in 0 until row.childCount) {
                    val selected = options[i].first == current()
                    (row.getChildAt(i) as TextView).apply {
                        setTextColor(Color.WHITE)
                        background = roundedSurface(if (selected) Color.rgb(64,96,168) else Color.TRANSPARENT,12)
                    }
                }
            }
            options.forEach { (value, label) ->
                row.addView(TextView(this).apply {
                    text = label; textSize = 14f; gravity = Gravity.CENTER; minHeight = dp(44)
                    setOnClickListener { tap(it); change(value); paint() }
                }, LinearLayout.LayoutParams(0,-2,1f))
            }
            paint()
            box.addView(row)
        }

        section("Video")
        group(segmented(listOf("optimized" to "Adaptive","standard" to "Full Resolution"),
            { if (optimized) "optimized" else "standard" }) { value ->
            optimized = value == "optimized"
            if (active) send(84, byteArrayOf(if (optimized) 1 else 0))
        }, toggle("Turn Display Black", { privacy }) { on ->
            privacy = on
            if (active) send(120, byteArrayOf(if (on) 1 else 0))
        })
        footer("Adaptive lowers quality or resolution on a slow connection to keep motion smooth. Full Resolution never does, so it may stutter. Turn Display Black darkens the Mac’s physical monitor during mirroring when supported.")

        section("Audio")
        group(toggle("Play Mac audio", { audioEnabled }) { audioEnabled = it },
            action("Test Phone Sound") { testPhoneSound() },
            action("Test Mac Sound", enabled = active) { send(42) })
        footer("Audio plays through your phone’s current output. Adjust its volume with the phone volume buttons.")

        section("Keyboard")
        group(toggle("Open Keyboard for Text Fields", { autoKeyboard && !floatingKeyboard }) { on ->
            autoKeyboard = on
            if (on) applyFloatingKeyboardMode(false)
            reopenSettings()
        }, toggle("Floating Keyboard Button", { floatingKeyboard }) { on ->
            applyFloatingKeyboardMode(on)
            reopenSettings()
        })

        section("Mouse & Trackpad")
        group(speedSlider(), toggle("Inertial Trackpad Scrolling", { inertialScrolling }) { inertialScrolling = it },
            toggle("Reverse Trackpad Scrolling", { reverseTrackpad }) { reverseTrackpad = it },
            toggle("Reverse Mouse Scrolling", { reverseMouse }) { reverseMouse = it })
        footer("Pointer Speed sets how far the Mac pointer moves for each finger movement. 1× matches the iPad. Touch scrolling and a mouse wheel are set separately. Input switches automatically between touch, mouse and trackpad.")

        section("Pinch Zoom")
        group(segmented(listOf("off" to "Off","screen" to "Entire Screen","app" to "Inside Mac App"),
            { if (!pinchZoom) "off" else pinchMode }) { value ->
            pinchZoom = value != "off"
            if (value != "off") pinchMode = value
            resetScreenZoom()
        }, action("Reset Screen Zoom") { resetScreenZoom() })
        footer("Two fingers moving together scroll. Pinch apart or together to zoom. Inside Mac App sends Command–Plus and Command–Minus to apps that support these shortcuts.")

        section("Clipboard")
        group(toggle("Share Clipboard", { shareMacClipboard }) { on ->
            shareMacClipboard = on
            if (active) send(9, byteArrayOf(if (on) 1 else 0))
        }, toggle("Share clipboard images automatically", { autoShareImages }) { on ->
            if (supportsImageClipboard || !on) {
                autoShareImages = on
                if (on) ui.post { sharePhoneClipboard(automatic = true) }
            } else notice("Update the Mac host to share images.")
        }, action("Copy from Mac", enabled = active) { pendingClipboard = true; send(11) },
            action("Send phone clipboard", enabled = active) { sharePhoneClipboard() })
        footer("With Share Clipboard on, text you copy on the Mac is copied to this phone while connected.")

        section("Picture in Picture")
        group(toggle("Automatic PiP", { automaticPip }) { automaticPip = it })
        footer("Leaving the app during a session opens a small live window instead of disconnecting.")

        if (resources.configuration.smallestScreenWidthDp >= 480) {
            section("Half-Folded")
            group(toggle("Laptop Layout", { halfFoldLayout }) { halfFoldLayout = it })
            footer("Fold the phone halfway with the hinge across the middle: the Mac fills the top half and the bottom half becomes a trackpad with a keyboard button and Touch Bar style shortcuts.")
        }
        section("Orientation")
        group(toggle("Lock Orientation", { orientationLock.isNotEmpty() }) { on ->
            orientationLock = if (!on) "" else if (resources.configuration.orientation == Configuration.ORIENTATION_PORTRAIT) "portrait" else "landscape"
            applyOrientationLock()
            reopenSettings()
        })
        footer(if (orientationLock.isEmpty()) "Mac Mirroring turns with your phone. Turn this on to keep the orientation it’s in now."
            else "Locked to $orientationLock. Turn off to follow your phone. Some foldables and tablets ignore this while the app is in a resizable window.")

        if (active) {
            section("Session")
            group(toggle("Immersive Mode", { immersive }) { on ->
                settingsDialog?.dismiss()
                setSessionImmersive(on)
                if (on) Toast.makeText(this, "Double-tap with three fingers or use Back to restore controls.", Toast.LENGTH_SHORT).show()
            }, toggle("Lock Mouse Pointer", { locked }) { on ->
                locked = on
                if (on) { surface?.requestFocus(); surface?.requestPointerCapture() } else surface?.releasePointerCapture()
            }, action(if (keepConnectedInBackground) "Keep Connected in Background: On" else "Keep Connected in Background: Off") {
                settingsDialog?.dismiss(); selectBackgroundOption()
            })
            footer("Immersive mode hides the controls. Lock Mouse Pointer is for a connected mouse. Keep Connected in Background holds the session for up to five minutes while you use another app.")
            section("Connection")
            group(action("Connection Details") { settingsDialog?.dismiss(); showConnectionDetails() })
        }

        column.addView(GoldenGateView(this).apply { importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO },
            LinearLayout.LayoutParams(-2,-2).apply { gravity = Gravity.CENTER_HORIZONTAL; topMargin = dp(32) })
        column.addView(TextView(this).apply {
            text = "Made with ❤️ in San Francisco"
            textSize = 14f; setTypeface(null, Typeface.BOLD); gravity = Gravity.CENTER
            setTextColor(Color.argb(158,255,255,255))
            setPadding(0,dp(8),0,dp(24))
            contentDescription = "Made with love in San Francisco"
        }, LinearLayout.LayoutParams(-1,-2))

        dialog.setOnDismissListener { if (settingsDialog === dialog) { settingsDialog = null; settingsScroll = null } }
        settingsDialog = dialog
        if (!animate) dialog.window?.setWindowAnimations(0)
        dialog.show()
        if (scrollY > 0) scroll.post { scroll.scrollTo(0, scrollY) }
    }

    private fun resetScreenZoom() {
        desktopZoom = 1f
        surface?.apply { scaleX = 1f; scaleY = 1f }
        updateKeyboardAvoidance()
        cursor?.invalidate()
    }

    private fun testPhoneSound() {
        Thread({
            runCatching {
                val tone = android.media.ToneGenerator(android.media.AudioManager.STREAM_MUSIC, 80)
                tone.startTone(android.media.ToneGenerator.TONE_PROP_BEEP, 350)
                Thread.sleep(500)
                tone.release()
            }
        }, "MacMirroring-test-tone").start()
    }

    // Measurements shown in Connection Details. Round trip is an app-level echo (packet 50 -> 51), smoothed.
    private var sessionStartedAt = 0L
    private var roundTripMs: Double? = null
    private var inMbps: Double? = null
    private var outMbps: Double? = null
    private var receivedFps: Double? = null
    private var lastStatsAt = 0L
    private var lastBytesIn = 0L
    private var lastBytesOut = 0L
    private var lastFrames = 0L
    private var lastBattery = ""
    private var hostPipFrameHold = false
    private var heartbeatTicks = 0

    private fun totalBytesIn() = (control?.bytesIn ?: 0L) + (audioLane?.bytesIn ?: 0L)
    private fun totalBytesOut() = (control?.bytesOut ?: 0L) + (audioLane?.bytesOut ?: 0L)

    private fun updateStats() {
        val now = SystemClock.elapsedRealtime()
        val seconds = (now - lastStatsAt) / 1000.0
        val frames = engine?.videoFramesRendered ?: 0L
        if (lastStatsAt != 0L && seconds > 0.2) {
            inMbps = (totalBytesIn() - lastBytesIn) * 8 / seconds / 1e6
            outMbps = (totalBytesOut() - lastBytesOut) * 8 / seconds / 1e6
            receivedFps = (frames - lastFrames) / seconds
        }
        if (lastStatsAt == 0L || seconds > 0.2) {
            lastStatsAt = now; lastBytesIn = totalBytesIn(); lastBytesOut = totalBytesOut(); lastFrames = frames
        }
    }

    private fun audioRoute(): String {
        val outputs = getSystemService(AudioManager::class.java).getDevices(AudioManager.GET_DEVICES_OUTPUTS).map { it.type }
        return when {
            outputs.any { it == android.media.AudioDeviceInfo.TYPE_BLUETOOTH_A2DP } -> "Bluetooth"
            outputs.any { it == android.media.AudioDeviceInfo.TYPE_WIRED_HEADPHONES || it == android.media.AudioDeviceInfo.TYPE_WIRED_HEADSET || it == android.media.AudioDeviceInfo.TYPE_USB_HEADSET } -> "Headphones"
            else -> "Speaker"
        }
    }

    /** Packet 41, the same JSON the iPad reports; the Mac logs it. Sent every few seconds. */
    private fun sendAudioStatus() {
        val e = engine ?: return
        val manager = getSystemService(AudioManager::class.java)
        val volume = manager.getStreamVolume(AudioManager.STREAM_MUSIC).toDouble() / manager.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
        val state = if (!audioEnabled) "muted" else if (e.audioPackets == 0) "waiting" else "playing"
        send(41, JSONObject().put("packets", e.audioPackets).put("framesPlayed", e.audioFrames).put("peak", e.audioPeak.toDouble())
            .put("route", audioRoute()).put("volume", volume).put("state", state).put("source", "Android AudioTrack")
            .put("queuedMilliseconds", 0.0).put("outputMilliseconds", 0.0).put("ioMilliseconds", 0.0)
            .put("underruns", e.audioUnderruns).put("resets", 0).put("codec", "AAC / PCM 16-bit").toString().toByteArray())
    }

    /** Packet 104: percent and charge state, only when they change. */
    private fun sendBattery() {
        val intent = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) ?: return
        val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100)
        val state = when (intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)) {
            BatteryManager.BATTERY_STATUS_CHARGING -> "charging"
            BatteryManager.BATTERY_STATUS_FULL -> "full"
            BatteryManager.BATTERY_STATUS_DISCHARGING, BatteryManager.BATTERY_STATUS_NOT_CHARGING -> "unplugged"
            else -> "unknown"
        }
        val json = JSONObject().put("state", state)
        if (level >= 0 && scale > 0) json.put("percent", (level * 100f / scale).roundToInt().coerceIn(0, 100))
        val text = json.toString()
        if (text != lastBattery) { lastBattery = text; send(104, text.toByteArray()) }
    }

    private fun showConnectionDetails() {
        detailsDialog?.dismiss()
        val ms = { v: Double? -> if (v == null || !v.isFinite()) "Measuring…" else String.format("%.1f ms", v) }
        val rate = { v: Double?, unit: String -> if (v == null || !v.isFinite()) "Measuring…" else String.format("%.2f %s", v, unit) }
        val size = { b: Long -> android.text.format.Formatter.formatShortFileSize(this, b) }
        fun report(): String {
            val e = engine
            val seconds = if (sessionStartedAt == 0L) 0 else (SystemClock.elapsedRealtime() - sessionStartedAt) / 1000
            val lines = mutableListOf(
                "CONNECTION · MEASURED",
                "Session duration: %d:%02d:%02d".format(seconds / 3600, seconds / 60 % 60, seconds % 60),
                "Control round-trip: ${ms(roundTripMs)}",
                "Receiving: ${rate(inMbps, "Mb/s")}",
                "Sending: ${rate(outMbps, "Mb/s")}",
                "Received this session: ${size(totalBytesIn())}",
                "Sent this session: ${size(totalBytesOut())}",
                "Mac address: $host",
                "Encryption: TLS 1.2 · PSK · AES-128-GCM",
                "",
                "VIDEO",
                "Frames shown: ${if (receivedFps == null) "Measuring…" else String.format("%.1f fps", receivedFps)}",
                "Stream pixels: ${sourceWidth} × ${sourceHeight}",
                "Image codec: H.264 · hardware MediaCodec decoder",
                "Video profile: ${if (optimized) "Adaptive" else "Full Resolution"}",
                "",
                "AUDIO",
                "Play Mac audio: ${if (audioEnabled) "On" else "Off"}",
                "Output: ${audioRoute()}",
                "Packets played: ${e?.audioPackets ?: 0}",
                "Buffer underruns: ${e?.audioUnderruns ?: 0}",
                "Format: 48 kHz · stereo · AAC or PCM 16-bit",
                "",
                "PHONE",
                "Device: ${Build.MANUFACTURER} ${Build.MODEL}",
                "Android: ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})",
                "App version: ${runCatching { packageManager.getPackageInfo(packageName, 0).versionName }.getOrNull() ?: "?"}",
                "",
                "Round-trip is an app-level echo, smoothed over recent samples; it is not one-way or input-to-screen latency. Rates include app framing and exclude TLS/TCP/VPN overhead. No clipboard contents or pairing code are included."
            )
            return lines.joinToString("\n")
        }
        val body = TextView(this).apply { textSize = 14f; setTextColor(Color.WHITE); setTextIsSelectable(true); setPadding(dp(20),dp(8),dp(20),dp(24)) }
        val frame = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        val header = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL; setPadding(dp(20),dp(8),dp(8),0) }
        header.addView(TextView(this).apply { text = "Connection Details"; textSize = 24f; setTypeface(null, Typeface.BOLD); setTextColor(Color.WHITE) }, LinearLayout.LayoutParams(0,-2,1f))
        header.addView(hudButton("Copy") {
            (getSystemService(CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("Mac Mirroring diagnostics", "Mac Mirroring connection diagnostics\n" + report()))
            notice("Diagnostics copied")
        }, LinearLayout.LayoutParams(-2,dp(48)))
        header.addView(hudButton("Done") { detailsDialog?.dismiss() }, LinearLayout.LayoutParams(-2,dp(48)))
        frame.addView(header)
        frame.addView(ScrollView(this).apply { addView(body) }, LinearLayout.LayoutParams(-1,0,1f))
        val dialog = sheetDialog(frame, 0.92f)
        val refresh = object : Runnable {
            override fun run() { body.text = report(); body.postDelayed(this, 1000) }
        }
        dialog.setOnDismissListener { body.removeCallbacks(refresh); if (detailsDialog === dialog) detailsDialog = null }
        detailsDialog = dialog
        refresh.run()
        dialog.show()
    }

    private var addMacDialog: Dialog? = null

    private fun addMac() {
        addMacDialog?.dismiss()
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20),dp(4),dp(20),dp(24))
        }
        val header = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL }
        header.addView(TextView(this).apply {
            text = "Add Mac"; textSize = 26f; setTypeface(null, Typeface.BOLD); setTextColor(Color.WHITE)
        }, LinearLayout.LayoutParams(0,-2,1f))
        header.addView(hudButton("Cancel") { addMacDialog?.dismiss() }, LinearLayout.LayoutParams(-2,dp(48)))
        column.addView(header)
        column.addView(primaryButton("Scan to Add Mac") {
            val scanner = com.journeyapps.barcodescanner.ScanOptions()
                .setDesiredBarcodeFormats(com.journeyapps.barcodescanner.ScanOptions.QR_CODE)
                .setPrompt("Scan the pairing QR code in Mac Mirroring on your Mac.")
                .setBeepEnabled(false).setOrientationLocked(false)
            startActivityForResult(scanner.createScanIntent(this),710)
        }, LinearLayout.LayoutParams(-1,-2).apply { topMargin = dp(8) })
        column.addView(TextView(this).apply {
            text = "ENTER MANUALLY"; textSize = 12f; setTextColor(Color.rgb(173,197,244))
            setPadding(dp(4),dp(24),0,dp(8))
        })
        addressField = sheetField("Mac Tailscale address", InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI)
        codeField = sheetField("Pairing code", InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD)
        column.addView(addressField, LinearLayout.LayoutParams(-1,-2))
        column.addView(codeField, LinearLayout.LayoutParams(-1,-2).apply { topMargin = dp(10) })
        column.addView(primaryButton("Connect") {
            host = addressField!!.text.toString().trim()
            secret = codeField!!.text.toString().filterNot { it.isWhitespace() }
            connect()
        }, LinearLayout.LayoutParams(-1,-2).apply { topMargin = dp(16) })
        status = TextView(this).apply {
            setTextColor(Color.rgb(255,171,70)); textSize = 14f
            setPadding(dp(4),dp(12),dp(4),0)
        }
        column.addView(status)
        val dialog = sheetDialog(ScrollView(this).apply { addView(column) }, null)
        dialog.setOnDismissListener {
            if (addMacDialog === dialog) { addMacDialog = null; addressField = null; codeField = null }
        }
        addMacDialog = dialog
        dialog.show()
    }

    @Deprecated("Scanner result for the platform Activity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 711) {
            choosingFile = false
            if (resultCode == RESULT_OK && data != null) {
                val clip = data.clipData
                val uris = if (clip != null) (0 until clip.itemCount).map { clip.getItemAt(it).uri } else listOfNotNull(data.data)
                uploadFiles(uris, dropPasteSelected && dropPasteAvailable)
            }
            return
        }
        if (requestCode == 712) {
            choosingFile = false
            val file = cameraFile
            cameraFile = null
            if (resultCode == RESULT_OK && file != null && file.length() > 0) {
                val uri = androidx.core.content.FileProvider.getUriForFile(this, "$packageName.dropcamera", file)
                uploadFiles(listOf(uri), dropPasteSelected && dropPasteAvailable, file)
            } else file?.delete()
            return
        }
        if (requestCode != 710 || resultCode != RESULT_OK) return
        val scanned = data?.getStringExtra("SCAN_RESULT") ?: return
        val pairing = PairingQr.parse(scanned)
        if (pairing == null) {
            status?.text = "Scan the pairing QR code shown by Mac Mirroring."
            return
        }
        host = pairing.address
        secret = pairing.code
        pendingRoutes = if (pairing.local != null || pairing.lan != null) Triple(pairing.address, pairing.local, pairing.lan) else null
        addressField?.setText(host)
        codeField?.setText(secret)
        connect()
    }

    /** The first local route that completes a paired handshake within a moment, or null. */
    private fun firstReachable(routes: List<String>, code: String): String? {
        val winner = java.util.concurrent.atomic.AtomicReference<String?>(null)
        val done = java.util.concurrent.CountDownLatch(1)
        val pending = java.util.concurrent.atomic.AtomicInteger(routes.size)
        for (route in routes) {
            Thread({
                if (HelperManagement.request(route, code, restart = false) != null) { winner.compareAndSet(null, route); done.countDown() }
                else if (pending.decrementAndGet() == 0) done.countDown()
            }, "MacMirroring-Probe").start()
        }
        done.await(1600, java.util.concurrent.TimeUnit.MILLISECONDS)
        return winner.get()
    }

    private fun connect() {
        if (restartWorker != null) {
            notice("Wait for the helper restart to finish.")
            return
        }
        if(host.isBlank()||host.contains('/')||host.contains(':')) { status?.text="Enter a Mac hostname or IPv4 address, without a port.";return }
        try{Wire.key(secret)}catch(_:Exception){status?.text="Enter the 32-digit pairing code shown on the Mac.";return}
        addMacDialog?.dismiss()
        stopMacStatusPolling()
        homeMacs = emptyList()
        macStatusViews.clear()
        closeSession(false);val token=++generation;active=true;sessionStartedAt=SystemClock.elapsedRealtime();heartbeatTicks=0;sessionView()
        val link=RemoteTransport({type,data->if(generation==token)packet(type,data,token)}, {reason->ui.post{if(generation==token){closeSession(false);home(reason)}}})
        control=link
        inbox = DropInbox(contentResolver) { name ->
            ui.post { if (generation == token) notice("Saved $name in Downloads → Mac Mirroring") }
        }
        root.post {
            if (generation != token) return@post
            val (w,h) = Wire.viewport(root.width.coerceAtLeast(1),root.height.coerceAtLeast(1))
            val viewport = JSONObject().put("width",w).put("height",h).toString().toByteArray()
            val hello = byteArrayOf(if(optimized)1 else 0,2,if(privacy)1 else 0,1,if(root.height>root.width)1 else 0)
            val primary = host
            val code = secret
            val saved = store.list().firstOrNull { it.host == primary }
            val pending = pendingRoutes?.takeIf { it.first == primary }
            val routes = listOfNotNull(pending?.second ?: saved?.local, pending?.third ?: saved?.lan)
            Thread({
                // At home a local route answers in a moment. Away from home none does, so fall back to Tailscale.
                val endpoint = if (routes.isEmpty()) primary else firstReachable(routes, code) ?: primary
                root.post {
                    if (generation != token) return@post
                    link.connect(endpoint, code) {
                        if (generation == token) {
                            link.send(59, hello + viewport)
                            val name = android.provider.Settings.Global.getString(contentResolver, "device_name")
                                ?.takeIf { it.isNotBlank() } ?: Build.MODEL
                            link.send(119, name.take(64).toByteArray(Charsets.UTF_8))
                        }
                    }
                }
            }, "MacMirroring-Route").start()
        }
    }
    // ---- Half-folded "laptop" layout: display on the top half, trackpad + keyboard on the lower half ----
    private var laptop: LaptopLowerHalf? = null
    private var laptopCover: LaptopCover? = null
    private val dismissCoverWork = Runnable { dismissCover() }
    private var turnScheduled = false
    private var foldBounds: android.graphics.Rect? = null
    private var foldHorizontal = false
    private var foldHalf = false
    private var orientationForced = false
    private var frontApp: String? = null
    private var laptopDirectTouchSaved = false
    private var foldAdapter: WindowInfoTrackerCallbackAdapter? = null
    private val FLAT_EXIT_DEGREES = 172f
    private val turnPromptWork = Runnable { if (laptop == null && laptopCover != null && foldHalf && !foldHorizontal) laptopCover?.setMode(LaptopCover.Mode.TURN) }
    private var rawFoldState = 0 // 0 none, 1 half-open, 2 flat
    private var rawFoldBounds: android.graphics.Rect? = null
    private var rawFoldHorizontal = false
    private var hingeAngle = -1f
    private var foldLatched = false
    private val foldListener = androidx.core.util.Consumer<androidx.window.layout.WindowLayoutInfo> { info ->
        val fold = info.displayFeatures.filterIsInstance<FoldingFeature>().firstOrNull()
        rawFoldState = when { fold == null -> 0; fold.state == FoldingFeature.State.HALF_OPENED -> 1; else -> 2 }
        rawFoldBounds = fold?.bounds
        rawFoldHorizontal = fold?.orientation == FoldingFeature.Orientation.HORIZONTAL
        recomputeFold()
        ui.post { updateLaptopLayout() }
    }
    private val hingeSensorListener = object : android.hardware.SensorEventListener {
        override fun onSensorChanged(e: android.hardware.SensorEvent) {
            hingeAngle = e.values[0]
            val before = foldLatched
            recomputeFold()
            if (before != foldLatched) ui.post { updateLaptopLayout() }
        }
        override fun onAccuracyChanged(sensor: android.hardware.Sensor?, accuracy: Int) {}
    }

    /** Enters on a half-open hinge and stays until the phone is nearly flat, so a slight fold doesn't drop the layout. */
    private fun recomputeFold() {
        when (rawFoldState) {
            1 -> foldLatched = true
            2 -> if (!(foldLatched && hingeAngle in 0f..FLAT_EXIT_DEGREES)) foldLatched = false
            else -> foldLatched = false
        }
        if (hingeAngle >= FLAT_EXIT_DEGREES && rawFoldState != 1) foldLatched = false
        foldHalf = foldLatched
        foldBounds = if (foldLatched) rawFoldBounds else null
        foldHorizontal = foldLatched && rawFoldHorizontal && rawFoldBounds != null
    }

    private var halfFoldLayout: Boolean
        get() = inputSettings.getBoolean("half_fold_layout", true)
        set(value) { inputSettings.edit().putBoolean("half_fold_layout", value).apply(); updateLaptopLayout() }

    private fun startFoldTracking() {
        if (foldAdapter != null) return
        (getSystemService(SENSOR_SERVICE) as android.hardware.SensorManager).let { sm ->
            sm.getDefaultSensor(android.hardware.Sensor.TYPE_HINGE_ANGLE)?.let {
                sm.registerListener(hingeSensorListener, it, android.hardware.SensorManager.SENSOR_DELAY_NORMAL)
            }
        }
        foldAdapter = WindowInfoTrackerCallbackAdapter(WindowInfoTracker.getOrCreate(this)).also {
            it.addWindowLayoutInfoListener(this, ContextCompat.getMainExecutor(this), foldListener)
        }
    }

    private fun stopFoldTracking() {
        (getSystemService(SENSOR_SERVICE) as android.hardware.SensorManager).unregisterListener(hingeSensorListener)
        foldAdapter?.removeWindowLayoutInfoListener(foldListener)
        foldAdapter = null
    }

    private fun showCover(mode: LaptopCover.Mode, rightHalf: Boolean) {
        ui.removeCallbacks(dismissCoverWork)
        val existing = laptopCover
        if (existing != null) { existing.rightHalf = rightHalf; existing.setMode(mode); return }
        val cover = LaptopCover(this).also { it.rightHalf = rightHalf; it.setMode(mode) }
        // A new cover starts in its first message, not a fade from the default.
        laptopCover = cover
        root.addView(cover, FrameLayout.LayoutParams(-1, -1))
        cover.alpha = 0f; cover.animate().alpha(1f).setDuration(280).start()
    }

    private fun dismissCover(afterMs: Long = 0) {
        ui.removeCallbacks(dismissCoverWork); ui.removeCallbacks(turnPromptWork)
        if (afterMs > 0) { ui.postDelayed(dismissCoverWork, afterMs); return }
        val cover = laptopCover ?: return
        laptopCover = null
        cover.stop()
        cover.animate().alpha(0f).setDuration(280).withEndAction { root.removeView(cover) }.start()
    }

    /** Enters or leaves the laptop layout whenever the hinge, the setting or the session changes. */
    private fun updateLaptopLayout() {
        if (!::root.isInitialized) return
        // The inner screen is landscape, so a half-open hinge runs up and down in the window. Ask for portrait while
        // half-folded; the display then turns and the hinge runs across the middle.
        val forcing = active && halfFoldLayout && foldHalf && !isInPictureInPictureMode
        if (forcing && !foldHorizontal && !orientationForced) {
            orientationForced = true
            requestedOrientation = android.content.pm.ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
        } else if (!forcing && orientationForced) {
            orientationForced = false
            applyOrientationLock()
        }
        // Android may ignore the portrait request on a big screen: then ask the person to turn the phone.
        if (forcing && !foldHorizontal) {
            showCover(if (laptopCover?.mode == LaptopCover.Mode.TURN) LaptopCover.Mode.TURN else LaptopCover.Mode.PREPARING, rightHalf = root.width > root.height)
            if (!turnScheduled) { turnScheduled = true; ui.postDelayed({ turnScheduled = false; turnPromptWork.run() }, 900) }
        } else {
            turnScheduled = false; ui.removeCallbacks(turnPromptWork)
            if (!forcing && laptop == null && laptopCover?.mode != LaptopCover.Mode.RESTORING) dismissCover()
        }
        val bounds = foldBounds
        val wanted = active && halfFoldLayout && foldHorizontal && bounds != null && !isInPictureInPictureMode && root.height > 0
        val shown = laptop != null
        if (wanted && !shown) {
            closeMacKeyboard()
            keyboard?.windowToken?.let { (getSystemService(INPUT_METHOD_SERVICE) as InputMethodManager).hideSoftInputFromWindow(it, 0) }
            showCover(LaptopCover.Mode.PREPARING, rightHalf = false); dismissCover(900)
            laptopDirectTouchSaved = directTouch
            directTouch = false
            val half = LaptopLowerHalf(this, forwardTouch = { e -> surface?.dispatchTouchEvent(e) ?: false },
                sendKey = { code, down, modifiers -> keyboard?.resetBuffer(); event("key", code = code, down = down, modifiers = modifiers) },
                lockMac = { sendLockMac() }, onVoice = ::startVoiceTyping)
            half.frontApp = frontApp
            half.fieldFocused = remoteField != null
            laptop = half
            val top = bounds!!.bottom.coerceIn(root.height / 3, root.height * 2 / 3)
            root.addView(half, FrameLayout.LayoutParams(-1, root.height - top, Gravity.BOTTOM))
            fitVideo(); lastViewport = ""; ui.removeCallbacks(viewportWork); ui.post(viewportWork)
            updateFloatingKeyboardButton()
        } else if (!wanted && shown) {
            laptop?.let { root.removeView(it) }
            laptop = null
            if (active) { directTouch = laptopDirectTouchSaved; if (!forcing) { showCover(LaptopCover.Mode.RESTORING, rightHalf = false); dismissCover(900) } }
            fitVideo(); lastViewport = ""; ui.removeCallbacks(viewportWork); ui.post(viewportWork)
            updateFloatingKeyboardButton()
        } else if (wanted && shown) {
            val top = bounds!!.bottom.coerceIn(root.height / 3, root.height * 2 / 3)
            val lp = laptop!!.layoutParams as FrameLayout.LayoutParams
            if (lp.height != root.height - top) { lp.height = root.height - top; laptop!!.layoutParams = lp; fitVideo(); scheduleViewport() }
        }
    }

    private fun sendLockMac() {
        val flags = (1 shl 18) or (1 shl 20)
        for (code in intArrayOf(224, 227, 20)) event("key", code = code, down = true, modifiers = flags)
        event("key", code = 20, modifiers = flags)
        event("key", code = 227, modifiers = 1 shl 18)
        event("key", code = 224)
    }

    private fun sessionView() {
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        root=FrameLayout(this).apply {setBackgroundColor(Color.BLACK);clipChildren=true};setContentView(root)
        updateSessionSystemBars()
        keyboardInset = 0
        imeVisible = false
        floatingMenuVisible = false
        floatingKeyboardX = inputSettings.getFloat("floating_keyboard_x", 0f)
        floatingKeyboardY = inputSettings.getFloat("floating_keyboard_y", 0f)
        floatingKeyboardInsets = android.graphics.Insets.NONE
        lastTextTapY = null
        manualKeyboardAnchorY = null
        surface=SurfaceView(this).also{v->v.holder.addCallback(this);v.isFocusable=true;v.isFocusableInTouchMode=true;root.addView(v,FrameLayout.LayoutParams(-1,-1,Gravity.CENTER));installPointer(v)}
        surface?.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> updateKeyboardAvoidance() }
        cursor=CursorOverlay().also{root.addView(it,FrameLayout.LayoutParams(-1,-1))}
        keyboard=KeyboardSink().also{root.addView(it,FrameLayout.LayoutParams(1,1))}
        mouseInUse = false
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(dp(4),dp(2),dp(4),dp(2))
            background = roundedSurface(Color.rgb(34,36,42),26)
            elevation = dp(4).toFloat()
        }
        hudKeyboardButton = hudButton("Keyboard") { showSessionKeyboard(automatic = false) }.also {
            bar.addView(it, LinearLayout.LayoutParams(-2,-1))
        }
        bar.addView(ImageButton(this).apply {
            setImageResource(com.macmirroring.android.R.drawable.ic_more)
            scaleType = ImageView.ScaleType.CENTER_INSIDE
            setPadding(dp(12),dp(12),dp(12),dp(12))
            contentDescription = "Session options"
            background = android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(Color.argb(60,255,255,255)),
                null, roundedSurface(Color.WHITE,24))
            setOnClickListener { tap(it); showMenu(it) }
        }, LinearLayout.LayoutParams(dp(48),-1))
        immersive = false
        hud = bar
        desktopZoom = 1f
        root.addView(bar,FrameLayout.LayoutParams(-2,dp(52),Gravity.TOP or Gravity.END).apply{topMargin=dp(10);rightMargin=dp(10)})
        val keyboardButton = ImageButton(this).apply {
            setImageResource(R.drawable.ic_keyboard_toggle)
            scaleType = ImageView.ScaleType.CENTER
            background = android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x33ffffff),
                roundedSurface(Color.rgb(34,36,42),24), null
            )
            elevation = dp(4).toFloat()
            setOnClickListener { tap(it); toggleSessionKeyboard() }
        }
        floatingKeyboardButton = keyboardButton
        val dropButton = ImageButton(this).apply {
            setImageResource(R.drawable.ic_dropbox)
            scaleType = ImageView.ScaleType.CENTER
            contentDescription = "Drop Box"
            background = android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x33ffffff),
                roundedSurface(Color.rgb(34,36,42),24), null
            )
            elevation = dp(4).toFloat()
            visibility = View.GONE
            setOnClickListener { tap(it); showDropBox() }
        }
        floatingDropButton = dropButton
        root.addView(dropButton, FrameLayout.LayoutParams(dp(48),dp(48),Gravity.TOP or Gravity.LEFT))
        val voiceButton = ImageButton(this).apply {
            setImageResource(android.R.drawable.ic_btn_speak_now)
            setColorFilter(Color.WHITE)
            scaleType = ImageView.ScaleType.CENTER
            contentDescription = "Voice typing"
            background = android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x33ffffff),
                roundedSurface(Color.rgb(34,36,42),24), null
            )
            elevation = dp(4).toFloat()
            visibility = View.GONE
            setOnClickListener { tap(it); startVoiceTyping() }
        }
        floatingVoiceButton = voiceButton
        root.addView(voiceButton, FrameLayout.LayoutParams(dp(48),dp(48),Gravity.TOP or Gravity.LEFT))
        root.addView(keyboardButton, FrameLayout.LayoutParams(dp(48),dp(48),Gravity.TOP or Gravity.LEFT))
        keyboardButton.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> positionFloatingKeyboard() }
        installFloatingKeyboardDrag(keyboardButton)
        updateFloatingKeyboardButton()
        status=TextView(this).apply{text="Connecting…";setTextColor(Color.WHITE);setPadding(dp(10),dp(8),dp(10),dp(8));setBackgroundColor(0x99000000.toInt())};root.addView(status,FrameLayout.LayoutParams(-2,-2,Gravity.BOTTOM or Gravity.START))
        root.addOnLayoutChangeListener{_,_,_,_,_,_,_,_,_->updateLaptopLayout();scheduleViewport();fitVideo();positionFloatingKeyboard()}
        root.setOnApplyWindowInsetsListener { _, insets ->
            val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
            (bar.layoutParams as FrameLayout.LayoutParams).apply {
                topMargin = bars.top + dp(10)
                rightMargin = bars.right + dp(10)
            }
            bar.requestLayout()
            floatingKeyboardInsets = bars
            readKeyboardInset(insets)
            insets
        }
        root.setWindowInsetsAnimationCallback(object : WindowInsetsAnimation.Callback(DISPATCH_MODE_CONTINUE_ON_SUBTREE) {
            override fun onProgress(insets: WindowInsets, runningAnimations: MutableList<WindowInsetsAnimation>): WindowInsets {
                readKeyboardInset(insets)
                return insets
            }
        })
        root.requestApplyInsets()
        ui.postDelayed(heartbeat,1000)
    }
    private fun showMacKeyboard() {
        if (!active || isInPictureInPictureMode || macKeyboard != null) return
        keyboard?.windowToken?.let {
            (getSystemService(INPUT_METHOD_SERVICE) as InputMethodManager).hideSoftInputFromWindow(it, 0)
        }
        keyboardOpenedAutomatically = false
        manualKeyboardAnchorY = lastTextTapY ?: cursorY.toFloat()
        val panel = MacKeyboardPanel(this, onVoice = ::startVoiceTyping, send = { code, down, modifiers ->
            keyboard?.resetBuffer()
            event("key", code = code, down = down, modifiers = modifiers)
        }, lockMac = {
            // Native macOS Lock Screen shortcut: Control–Command–Q.
            val flags = (1 shl 18) or (1 shl 20)
            for (code in intArrayOf(224, 227, 20)) event("key", code = code, down = true, modifiers = flags)
            event("key", code = 20, modifiers = flags)
            event("key", code = 227, modifiers = 1 shl 18)
            event("key", code = 224)
        })
        macKeyboard = panel
        desktopZoom = 1f
        surface?.apply { scaleX = 1f; scaleY = 1f }
        updateKeyboardAvoidance()
        root.addView(panel, FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM))
        panel.addOnLayoutChangeListener { _, _, top, _, bottom, _, oldTop, _, oldBottom ->
            if (bottom - top != oldBottom - oldTop) {
                fitVideo()
                scheduleViewport()
                positionFloatingKeyboard()
            }
        }
    }

    private fun startVoiceTyping() {
        if (!active) return
        if (voiceActive) {
            voiceActive = false
            ui.removeCallbacks(nextVoicePhrase)
            setVoiceUi(false)
            val recognizer = voiceRecognizer
            if (recognizer == null) stopVoiceTyping()
            else {
                showVoicePreview("Finishing…")
                ui.removeCallbacks(voiceTimeout)
                ui.postDelayed(voiceTimeout, 3_000)
                if (!voiceFinishing) {
                    voiceFinishing = true
                    recognizer.stopListening()
                }
            }
            return
        }
        if (voiceRecognizer != null) return
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            if (voicePermissionSession == null) {
                voicePermissionSession = generation
                requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 712)
            }
            return
        }
        if (!SpeechRecognizer.isRecognitionAvailable(this)) {
            notice("Voice typing is unavailable on this device.")
            return
        }

        if (textFocusReported && remoteField == null) {
            notice("No text field selected on the Mac. Click one first.")
            return
        }
        voiceActive = true
        voiceHasInserted = false
        setVoiceUi(true)
        showVoicePreview("Listening…")
        listenForVoicePhrase()
    }

    private fun listenForVoicePhrase() {
        if (!voiceActive || !active || voiceRecognizer != null) return
        val token = generation
        val recognizer = SpeechRecognizer.createSpeechRecognizer(this)
        voiceRecognizer = recognizer
        voiceFinishing = false
        fun isCurrent() = active && generation == token && voiceRecognizer === recognizer
        recognizer.setRecognitionListener(object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() {
                if (isCurrent()) voiceFinishing = true
            }
            override fun onResults(results: Bundle?) {
                if (!isCurrent()) return
                val phrase = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()?.trim()
                val text = phrase?.takeIf { it.isNotEmpty() }?.let { if (voiceHasInserted) " " + it else it }
                if (text != null && text.toByteArray().size <= 4096 && !text.contains(0.toChar())) {
                    keyboard?.resetBuffer()
                    send(112, JSONObject().put("backspaces", 0).put("text", text).toString().toByteArray())
                    voiceHasInserted = true
                }
                finishVoicePhrase()
            }
            override fun onError(error: Int) {
                if (!isCurrent()) return
                if (error == SpeechRecognizer.ERROR_NO_MATCH || error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT) {
                    finishVoicePhrase()
                } else {
                    val wasActive = voiceActive
                    stopVoiceTyping()
                    if (wasActive) notice(if (error == SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS)
                        "Allow microphone access for voice typing." else "Voice typing failed. Tap the mic to try again.")
                }
            }
            override fun onPartialResults(partialResults: Bundle?) {
                if (!isCurrent()) return
                val text = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()
                if (!text.isNullOrBlank()) showVoicePreview(text)
            }
            override fun onEvent(eventType: Int, params: Bundle?) {}
        })
        ui.postDelayed(voiceTimeout, 45_000)
        recognizer.startListening(Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
            .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            .putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            .putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1))
    }

    private fun finishVoicePhrase() {
        releaseVoiceRecognizer()
        if (voiceActive) {
            showVoicePreview("Listening…")
            ui.postDelayed(nextVoicePhrase, 150)
        } else stopVoiceTyping()
    }

    private fun showVoicePreview(text: String) {
        val preview = voicePreview ?: TextView(this).apply {
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
            maxLines = 2
            ellipsize = android.text.TextUtils.TruncateAt.END
            setPadding(dp(12), dp(7), dp(12), dp(7))
            background = roundedSurface(Color.rgb(35, 37, 45), 12)
            voicePreview = this
            root.addView(this, FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM).apply {
                setMargins(dp(12), 0, dp(12), (macKeyboard?.height ?: maxOf(keyboardInset, floatingKeyboardInsets.bottom) + dp(64)) + dp(6))
            })
        }
        preview.text = text
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 713) {
            if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) enableBackgroundOption()
            else notice("Allow notifications to use background sessions.")
            return
        }
        if (requestCode != 712) return
        val token = voicePermissionSession
        voicePermissionSession = null
        if (!active || token != generation) return
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) startVoiceTyping()
        else notice("Allow microphone access to use voice typing.")
    }

    private fun releaseVoiceRecognizer() {
        ui.removeCallbacks(voiceTimeout)
        val recognizer = voiceRecognizer
        voiceRecognizer = null
        voiceFinishing = false
        recognizer?.destroy()
    }

    private fun setVoiceUi(listening: Boolean) {
        macKeyboard?.setVoiceListening(listening)
        floatingVoiceButton?.apply {
            contentDescription = if (listening) "Stop voice typing" else "Voice typing"
            background = android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x33ffffff),
                roundedSurface(if (listening) Color.rgb(173, 49, 62) else Color.rgb(34, 36, 42), 24), null
            )
        }
    }

    private fun stopVoiceTyping() {
        voiceActive = false
        ui.removeCallbacks(nextVoicePhrase)
        releaseVoiceRecognizer()
        setVoiceUi(false)
        voicePreview?.let(root::removeView)
        voicePreview = null
    }

    override fun onPause() {
        super.onPause()
        stopVoiceTyping()
    }

    private fun closeMacKeyboard() {
        // Voice typing can run without the panel (floating mic), so end it either way.
        voicePermissionSession = null
        stopVoiceTyping()
        val panel = macKeyboard ?: return
        macKeyboard = null
        root.removeView(panel)
        manualKeyboardAnchorY = null
        fitVideo()
        if (active) scheduleViewport()
        updateKeyboardAvoidance()
        positionFloatingKeyboard()
    }

    private fun floatingKeyboardBounds(button: View): RectF {
        val insets = floatingKeyboardInsets
        val left = (insets.left + dp(10)).toFloat()
        val top = (insets.top + dp(10)).toFloat()
        val right = root.width - insets.right - dp(10) - button.width
        val bottom = root.height - maxOf(insets.bottom, keyboardInset, macKeyboard?.height ?: 0) - dp(10) - button.height
        return RectF(left, top, maxOf(left, right.toFloat()), maxOf(top, bottom.toFloat()))
    }

    private fun positionFloatingKeyboard() {
        val button = floatingKeyboardButton ?: return
        if (button.width == 0 || root.width == 0) return
        val bounds = floatingKeyboardBounds(button)
        button.x = bounds.left + bounds.width() * floatingKeyboardX
        button.y = bounds.top + bounds.height() * floatingKeyboardY
        val extras = listOfNotNull(floatingDropButton, floatingVoiceButton).filter { it.visibility == View.VISIBLE }
        val gap = dp(56)
        val minX = floatingKeyboardInsets.left + dp(6)
        val maxX = root.width - floatingKeyboardInsets.right - dp(6) - button.width
        val slots = listOf(1, -1, 2, -2, 3, -3).map { button.x + it * gap }.filter { it in minX.toFloat()..maxX.toFloat() }
        extras.forEachIndexed { index, view ->
            view.x = slots.getOrElse(index) { button.x }
            view.y = button.y
        }
    }

    private fun installFloatingKeyboardDrag(button: ImageButton) {
        val slop = ViewConfiguration.get(this).scaledTouchSlop
        var downX = 0f
        var downY = 0f
        var originX = 0f
        var originY = 0f
        var dragging = false
        button.setOnTouchListener { _, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = event.rawX
                    downY = event.rawY
                    originX = button.x
                    originY = button.y
                    dragging = false
                    button.isPressed = true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = event.rawX - downX
                    val dy = event.rawY - downY
                    if (hypot(dx, dy) > slop) dragging = true
                    if (dragging) {
                        val bounds = floatingKeyboardBounds(button)
                        if (bounds.width() > 0) floatingKeyboardX = ((originX + dx - bounds.left) / bounds.width()).coerceIn(0f, 1f)
                        if (bounds.height() > 0) floatingKeyboardY = ((originY + dy - bounds.top) / bounds.height()).coerceIn(0f, 1f)
                        button.isPressed = false
                        positionFloatingKeyboard()
                    }
                }
                MotionEvent.ACTION_UP -> {
                    button.isPressed = false
                    if (dragging) inputSettings.edit().putFloat("floating_keyboard_x", floatingKeyboardX)
                        .putFloat("floating_keyboard_y", floatingKeyboardY).apply()
                    else button.performClick()
                }
                MotionEvent.ACTION_CANCEL -> button.isPressed = false
            }
            true
        }
    }

    private fun readKeyboardInset(insets: WindowInsets) {
        keyboardInset = insets.getInsets(WindowInsets.Type.ime()).bottom
        val visible = insets.isVisible(WindowInsets.Type.ime())
        if (imeVisible != visible) {
            imeVisible = visible
            updateFloatingKeyboardButton()
        }
        positionFloatingKeyboard()
        updateKeyboardAvoidance()
    }

    private fun updateKeyboardAvoidance() {
        val video = surface ?: return
        val detectedBottom = remoteFieldBounds?.bottom?.takeIf { it.isFinite() }?.coerceIn(0f, 1f)
        val fieldBottom = detectedBottom ?: manualKeyboardAnchorY
            ?: if (remoteField != null) cursorY.toFloat() else null
        val inputInset = if (macKeyboard == null) keyboardInset else 0
        val lift = if (active && !isInPictureInPictureMode && inputInset > 0 &&
            fieldBottom != null && root.height > 0 && video.height > 0) {
            val videoTop = video.top + video.pivotY * (1f - video.scaleY)
            val fieldY = videoTop + fieldBottom * video.height * video.scaleY
            val keyboardTop = (root.height - inputInset).coerceAtLeast(0)
            val clearance = dp(if (detectedBottom != null) 16 else 48)
            (fieldY + clearance - keyboardTop).coerceAtLeast(0f)
        } else 0f
        if (video.translationY != -lift) {
            video.translationY = -lift
            cursor?.invalidate()
        }
    }

    private val viewportWork=Runnable {
        val availableHeight = desktopAvailableHeight()
        if(!active||backgroundDeadline != 0L||isInPictureInPictureMode||root.width<1||availableHeight<1)return@Runnable
        val (w,h)=Wire.viewport(root.width,availableHeight);val keyboardWorkspace = macKeyboard != null
        val target="$w:$h:$keyboardWorkspace"
        if(target!=lastViewport){lastViewport=target;send(111,JSONObject().put("width",w).put("height",h).put("keyboardWorkspace",keyboardWorkspace).toString().toByteArray())}
    }
    private fun scheduleViewport(){ui.removeCallbacks(viewportWork);ui.postDelayed(viewportWork,700)}
    private val heartbeat=object:Runnable{override fun run(){if(!active)return;send(30);send(50,ByteBuffer.allocate(8).putLong(System.nanoTime()).array());updateStats();heartbeatTicks++;if(heartbeatTicks%5==0){sendAudioStatus();sendBattery()};ui.postDelayed(this,1000)}}
    private fun receiveCursor(data: ByteArray, token: Int) {
        if (data.size > 262_144) return
        val cursor = JSONObject(String(data, Charsets.UTF_8))
        val width = cursor.optDouble("width").toFloat()
        val height = cursor.optDouble("height").toFloat()
        val hotX = cursor.optDouble("hotX").toFloat()
        val hotY = cursor.optDouble("hotY").toFloat()
        if (!width.isFinite() || !height.isFinite() || width <= 0 || height <= 0 ||
            width > 128 || height > 128 || hotX !in 0f..width || hotY !in 0f..height) return

        val png = android.util.Base64.decode(cursor.getString("png"), android.util.Base64.DEFAULT)
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(png, 0, png.size, options)
        if (options.outMimeType != "image/png" ||
            options.outWidth !in 1..512 || options.outHeight !in 1..512) return
        val bitmap = BitmapFactory.decodeByteArray(png, 0, png.size) ?: return
        val shape = RemoteCursor(bitmap, RectF(-hotX, -hotY, width - hotX, height - hotY))
        ui.post {
            if (active && generation == token) {
                remoteCursor = shape
                this.cursor?.invalidate()
            }
        }
    }

    private fun packet(type:Int,data:ByteArray,token:Int) {
        try { when(type) {
            1->{latestFormat=data;if(backgroundDeadline == 0L)engine?.packet(type,data)}
            2->{if(backgroundDeadline == 0L)engine?.packet(type,data);frameID?.let{send(82,it);frameID=null}}
            7,70,71->if(backgroundDeadline == 0L)engine?.packet(type,data)
            8->{val hello=JSONObject(String(data));ui.post{if(generation==token){supportsImageClipboard = hello.optString("clipboardImage") == "v1"; supportsBackgroundPause = hello.optString("backgroundPause") == "v1"; if (keepConnectedInBackground && supportsBackgroundPause && getSystemService(NotificationManager::class.java).areNotificationsEnabled()) updateBackgroundService(0); supportsLiveSpaces = hello.optString("dockSwipe") == "v1"; supportsTouchProbe = hello.optString("touchProbe") == "v1"; supportsDirectClick = hello.optString("windowControls") == "v1"; downloadsAvailable = hello.optString("files") == "files-v1"; uploadsAvailable = hello.optString("fileUpload") == "v1"; finderSendAvailable = hello.optString("finderSend") == "v1"; updateFloatingKeyboardButton(); dropPasteAvailable = hello.optString("dropPaste") == "v1"; lastViewport = ""; hostPipFrameHold = hello.optString("clientPiPFrameHold") == "v1"; send(9,byteArrayOf(if(shareMacClipboard)1 else 0)); sendBattery(); runCatching{val routes=pendingRoutes?.takeIf{it.first==host};store.save(host,secret,hello.optString("name","Mac"),routes?.second,routes?.third);pendingRoutes=null};status?.visibility=View.GONE;scheduleHudAutoHide();send(93,byteArrayOf(1));scheduleViewport()}}
                val nonce=hello.optString("audioLaneNonce");if(nonce.isNotEmpty())startAudio(nonce,token)}
            12 -> receiveCursor(data, token)
            121 -> if (data.size <= 1024) {
                val bundle = runCatching { JSONObject(String(data, Charsets.UTF_8)).optString("bundle") }.getOrNull()
                ui.post { if (generation == token) { frontApp = bundle?.takeIf { it.isNotBlank() }; laptop?.frontApp = frontApp } }
            }
            90 -> if (data.size <= 1024) {
                val focus = JSONObject(String(data, Charsets.UTF_8))
                textFocusReported = true
                val field = if (focus.optBoolean("editable") && !focus.isNull("token"))
                    focus.optString("token").takeIf { it.isNotBlank() } else null
                val bounds = focus.optJSONObject("rect")?.let {
                    val x = it.optDouble("x"); val y = it.optDouble("y")
                    val w = it.optDouble("width"); val h = it.optDouble("height")
                    if (listOf(x,y,w,h).all(Double::isFinite) && w > 0 && h > 0)
                        RectF(x.toFloat(),y.toFloat(),(x+w).toFloat(),(y+h).toFloat()) else null
                }
                ui.post { if (active && generation == token) receiveTextFocus(field,bounds) }
            }
            97 -> {
                val answer = JSONObject(String(data))
                ui.post { if (generation == token && answer.optInt("id") == probeId) {
                    grabHint = answer.optBoolean("grab")
                    val sx = answer.optDouble("snapX", Double.NaN); val sy = answer.optDouble("snapY", Double.NaN)
                    grabSnap = if (grabHint == true && sx.isFinite() && sy.isFinite()) sx.coerceIn(0.0, 1.0) to sy.coerceIn(0.0, 1.0) else null
                } }
            }
            21, 22, 23, 25 -> inbox?.receive(type, data)?.let { reply ->
                if (generation == token) send(24, reply)
            }
            24 -> upload?.reply(data)
            44->{val config=JSONObject(String(data));encodedWidth=config.getInt("width");encodedHeight=config.getInt("height");engine?.let{it.width=encodedWidth;it.height=encodedHeight}}
            83->{require(data.size==8);frameID=data}
            94->{ui.post{if(generation==token){closeSession(false);home(String(data))}}}
            95->{val offer=String(data);ui.post{if(generation==token)AlertDialog.Builder(this).setTitle("Another session is active").setMessage("End that session and connect this Pixel Fold?").setNegativeButton("Cancel"){_,_->disconnect()}.setPositiveButton("Connect"){_,_->send(96,offer.toByteArray())}.setOnCancelListener{disconnect()}.show()}}
            10->{ui.post{if(generation==token){if(pendingClipboard){pendingClipboard=false;(getSystemService(CLIPBOARD_SERVICE) as android.content.ClipboardManager).setPrimaryClip(ClipData.newPlainText("Mac",String(data)));notice("Mac clipboard copied")}else if(shareMacClipboard&&active&&data.size<=1_048_576)runCatching{(getSystemService(CLIPBOARD_SERVICE) as android.content.ClipboardManager).setPrimaryClip(ClipData.newPlainText("Mac",String(data)))}}}}
            51->{if(data.size==8){val sent=ByteBuffer.wrap(data).long;val rtt=(System.nanoTime()-sent)/1e6;if(rtt>=0&&rtt<60_000)ui.post{if(generation==token)roundTripMs=roundTripMs?.let{it*0.8+rtt*0.2}?:rtt}}}
            113->{if(data.firstOrNull()==0.toByte())ui.post{notice("Enable remote control in the Mac helper")}}
            118->{ui.post{if(generation==token)notice(if(data.firstOrNull()==1.toByte())"Image ready to paste on your Mac" else "Mac couldn’t open this clipboard image")}}
            27->{if(data.size<=4096){val r=runCatching{JSONObject(String(data))}.getOrNull();val m=r?.optString("message").orEmpty();if(m.isNotBlank())ui.post{if(generation==token)notice(m)}}}
            115->{ui.post{notice(if(data.firstOrNull()==1.toByte())"Screenshot saved to Mac Desktop" else "Couldn’t capture that window")}}
        }}catch(_:Exception){ui.post{if(generation==token){closeSession(false);home("Invalid stream data; reconnect")}}}
    }
    private fun startAudio(nonce:String,token:Int) {
        val lane=RemoteTransport({type,data->if(generation==token&&backgroundDeadline == 0L&&type in listOf(7,70,71))engine?.packet(type,data)}, { ui.post{if(generation==token)notice("Audio lane interrupted; reconnect for sound")}})
        audioLane=lane;lane.connect(host,secret){if(generation==token)lane.send(60,nonce.toByteArray())}
    }
    private fun send(type:Int,bytes:ByteArray=byteArrayOf()){control?.send(type,bytes)}
    private fun event(kind:String,x:Double=0.0,y:Double=0.0,code:Int=0,down:Boolean=false,modifiers:Int=0){control?.send(3,JSONObject().put("kind",kind).put("x",x).put("y",y).put("code",code).put("down",down).put("modifiers",modifiers).toString().toByteArray(),coalesceMotion=kind=="move")}
    private fun move(x:Double,y:Double){cursorX=x.coerceIn(0.0,1.0);cursorY=y.coerceIn(0.0,1.0);event("move",cursorX,cursorY);cursor?.invalidate()}
    private fun click(button:Int=1,count:Int=1){keyboard?.resetBuffer();if(button==1){event("countedClick",cursorX,cursorY,count);reopenKeyboardForFieldTap()}else{event("button",code=button,down=true);event("button",code=button,down=false)}}
    private fun notice(text:String){Toast.makeText(this,text,Toast.LENGTH_SHORT).show()}
    /**
     * The session actions card, modeled on the iOS popover and kept short: quick actions, Touch Mode, the Mac
     * keyboard, then Settings, Connection Details and Disconnect. Everything else lives in Settings.
     */
    private fun showMenu(anchor: View) {
        sessionMenu?.dismiss()
        val surfaceColor = Color.rgb(37,39,48)
        val tonal = Color.rgb(54,58,74)
        val accent = Color.rgb(173,197,244)
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12),dp(12),dp(12),dp(8))
        }
        val popup = PopupWindow(ScrollView(this).apply { addView(column) },
            minOf(dp(320),root.width - dp(24)), -2, true).apply {
            setBackgroundDrawable(roundedSurface(surfaceColor,28))
            elevation = dp(12).toFloat()
            isOutsideTouchable = true
        }
        fun rippleBackground(radius: Int, color: Int = Color.TRANSPARENT): android.graphics.drawable.Drawable =
            android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(Color.argb(40,255,255,255)),
                roundedSurface(color, radius), roundedSurface(Color.WHITE, radius))
        fun icon(res: Int, tint: Int) = ImageView(this).apply {
            setImageResource(res); setColorFilter(tint)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        fun divider() = column.addView(View(this).apply { setBackgroundColor(Color.argb(30,255,255,255)) },
            LinearLayout.LayoutParams(-1,dp(1)).apply { topMargin = dp(8); bottomMargin = dp(8); leftMargin = dp(8); rightMargin = dp(8) })
        fun tile(res: Int, label: String, enabled: Boolean = true, run: () -> Unit): View = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            background = rippleBackground(20, tonal)
            setPadding(dp(4),dp(14),dp(4),dp(12))
            alpha = if (enabled) 1f else 0.4f
            isEnabled = enabled
            contentDescription = if (label == "PiP") "Picture in Picture" else label
            addView(icon(res, Color.WHITE), LinearLayout.LayoutParams(dp(24),dp(24)))
            addView(TextView(context).apply {
                text = label; textSize = 12f; gravity = Gravity.CENTER; setTextColor(Color.WHITE)
                setPadding(0,dp(6),0,0); maxLines = 2
            })
            if (enabled) setOnClickListener { tap(it); popup.dismiss(); run() }
        }
        fun row(res: Int, title: String, tint: Int = Color.WHITE, textColor: Int = Color.WHITE, trailing: View? = null, run: (() -> Unit)? = null) {
            val row = LinearLayout(this).apply {
                gravity = Gravity.CENTER_VERTICAL
                background = rippleBackground(16)
                minimumHeight = dp(52)
                setPadding(dp(12),0,dp(12),0)
                addView(icon(res, tint), LinearLayout.LayoutParams(dp(24),dp(24)).apply { rightMargin = dp(16) })
                addView(TextView(context).apply { text = title; textSize = 16f; setTextColor(textColor) }, LinearLayout.LayoutParams(0,-2,1f))
                if (trailing != null) addView(trailing)
                isFocusable = true
                if (run != null) setOnClickListener { tap(it); run() }
            }
            column.addView(row, LinearLayout.LayoutParams(-1,-2))
        }
        fun mode(laptop: Boolean) {
            directTouch = laptop
            mouseInUse = false
            stopGlide()
            event("release")
            cursor?.invalidate()
        }

        // Quick actions.
        val tiles = LinearLayout(this)
        val gap = dp(8)
        fun addTile(v: View, last: Boolean = false) = tiles.addView(v, LinearLayout.LayoutParams(0,-2,1f).apply { if (!last) rightMargin = gap })
        addTile(tile(com.macmirroring.android.R.drawable.ic_pip, "PiP") { enterSessionPip() })
        addTile(tile(com.macmirroring.android.R.drawable.ic_screenshot, "Screenshot") {
            send(114,JSONObject().put("kind","windowScreenshot").put("x",cursorX).put("y",cursorY).toString().toByteArray())
        })
        addTile(tile(com.macmirroring.android.R.drawable.ic_dropbox, "Drop Box", enabled = uploadsAvailable || downloadsAvailable) { showDropBox() }, last = true)
        column.addView(tiles, LinearLayout.LayoutParams(-1,-2))

        // Touch Mode: an inline two-way control instead of a submenu.
        val segmented = LinearLayout(this).apply { background = roundedSurface(tonal,14); setPadding(dp(3),dp(3),dp(3),dp(3)) }
        fun paintSegments() {
            for (i in 0 until segmented.childCount) {
                val selected = (i == 1) == directTouch
                (segmented.getChildAt(i) as TextView).apply {
                    background = roundedSurface(if (selected) Color.rgb(64,96,168) else Color.TRANSPARENT,12)
                    setTextColor(Color.WHITE)
                }
            }
        }
        listOf("Trackpad" to false, "Laptop" to true).forEach { (label, laptop) ->
            segmented.addView(TextView(this).apply {
                text = label; textSize = 13f; gravity = Gravity.CENTER; minHeight = dp(34)
                setPadding(dp(10),0,dp(10),0)
                setOnClickListener { tap(it); mode(laptop); paintSegments() }
            })
        }
        paintSegments()
        divider()
        row(com.macmirroring.android.R.drawable.ic_touch, "Touch Mode", tint = accent, trailing = segmented)

        val video = LinearLayout(this).apply { background = roundedSurface(tonal,14); setPadding(dp(3),dp(3),dp(3),dp(3)) }
        fun paintVideo() {
            for (i in 0 until video.childCount) {
                val selected = (i == 0) == optimized
                (video.getChildAt(i) as TextView).apply {
                    background = roundedSurface(if (selected) Color.rgb(64,96,168) else Color.TRANSPARENT,12)
                    setTextColor(Color.WHITE)
                }
            }
        }
        listOf("Adaptive" to true, "Full" to false).forEach { (label, adaptive) ->
            video.addView(TextView(this).apply {
                text = label; textSize = 13f; gravity = Gravity.CENTER; minHeight = dp(34)
                setPadding(dp(10),0,dp(10),0)
                contentDescription = if (adaptive) "Adaptive video" else "Full resolution video"
                setOnClickListener {
                    tap(it); optimized = adaptive
                    if (active) send(84, byteArrayOf(if (adaptive) 1 else 0))
                    paintVideo()
                }
            })
        }
        paintVideo()
        row(com.macmirroring.android.R.drawable.ic_pip, "Video", tint = accent, trailing = video)

        val keyboardSwitch = Switch(this).apply {
            isChecked = macKeyboard != null
            isClickable = false
        }
        row(com.macmirroring.android.R.drawable.ic_keyboard, "Mac Keyboard", tint = accent, trailing = keyboardSwitch) {
            popup.dismiss()
            if (macKeyboard == null) showMacKeyboard() else closeMacKeyboard()
        }

        divider()
        row(com.macmirroring.android.R.drawable.ic_settings, "Settings", tint = accent) { popup.dismiss(); showSettings() }
        row(com.macmirroring.android.R.drawable.ic_info, "Connection Details", tint = accent) { popup.dismiss(); showConnectionDetails() }
        divider()
        val red = Color.rgb(255,138,128)
        row(com.macmirroring.android.R.drawable.ic_disconnect, "Disconnect", tint = red, textColor = red) { popup.dismiss(); disconnect() }

        val menuWidth = minOf(dp(320),root.width - dp(24))
        column.measure(View.MeasureSpec.makeMeasureSpec(menuWidth, View.MeasureSpec.EXACTLY), View.MeasureSpec.UNSPECIFIED)
        popup.height = minOf(column.measuredHeight, (root.height - dp(88)).coerceAtLeast(dp(96)))
        popup.setOnDismissListener { if (sessionMenu === popup) sessionMenu = null }
        sessionMenu = popup
        popup.showAsDropDown(anchor,0,dp(8),Gravity.END)
    }
    private var dropDialog: Dialog? = null
    private var dropStatus: TextView? = null

    private fun showDropBox() {
        dropDialog?.dismiss()
        val column = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(24),dp(16),dp(24),dp(24)) }
        column.addView(TextView(this).apply { text = "Drop Box"; textSize = 24f; setTypeface(null, Typeface.BOLD); setTextColor(Color.WHITE) })
        column.addView(TextView(this).apply { text = "Send to your Mac"; textSize = 14f; setTextColor(Color.argb(158,255,255,255)) })
        if (dropPasteAvailable) {
            column.addView(Switch(this).apply {
                text = "Paste in Mac App"; textSize = 16f; setTextColor(Color.WHITE)
                isChecked = dropPasteSelected; minHeight = dp(56)
                setOnCheckedChangeListener { v, on -> tap(v); dropPasteSelected = on }
            }, LinearLayout.LayoutParams(-1,-2).apply { topMargin = dp(8) })
            column.addView(TextView(this).apply {
                text = "Select the destination on the Mac before choosing an item."
                textSize = 13f; setTextColor(Color.argb(158,255,255,255))
            })
        }
        fun button(title: String, primary: Boolean, run: () -> Unit) {
            val b = primaryButton(title) { dropDialog?.dismiss(); run() }
            if (!primary) b.background = roundedSurface(Color.rgb(44,46,54),16)
            b.isEnabled = uploadsAvailable && upload == null
            b.alpha = if (b.isEnabled) 1f else 0.4f
            column.addView(b, LinearLayout.LayoutParams(-1,-2).apply { topMargin = dp(12) })
        }
        if (uploadsAvailable) {
            button("Choose Files", true) { chooseDropBoxFile(false) }
            button("Choose Photos", false) { chooseDropBoxFile(true) }
            if (packageManager.hasSystemFeature(android.content.pm.PackageManager.FEATURE_CAMERA_ANY))
                button("Camera", false) { takeDropBoxPhoto() }
            column.addView(TextView(this).apply {
                text = "Only the items you select are shared."; textSize = 13f
                setTextColor(Color.argb(158,255,255,255)); setPadding(0,dp(12),0,0)
            })
        } else {
            column.addView(TextView(this).apply {
                text = "Update your Mac helper to send files to it."; textSize = 15f
                setTextColor(Color.WHITE); setPadding(0,dp(16),0,0)
            })
        }
        val status = TextView(this).apply { textSize = 15f; setTextColor(Color.WHITE); setPadding(0,dp(16),0,0) }
        dropStatus = status
        val current = upload
        if (current != null) {
            status.text = "Sending to Mac…"
            column.addView(status)
            column.addView(primaryButton("Cancel Transfer") { current.cancel(); dropDialog?.dismiss() }.apply {
                background = roundedSurface(Color.rgb(120,40,48),16)
            }, LinearLayout.LayoutParams(-1,-2).apply { topMargin = dp(12) })
        }
        if (downloadsAvailable && finderSendAvailable) {
            val sendButton = primaryButton("Send to Phone") { dropDialog?.dismiss(); send(26); notice("Asking your Mac…") }
            column.addView(sendButton, LinearLayout.LayoutParams(-1,-2).apply { topMargin = dp(12) })
            column.addView(TextView(this).apply {
                text = "Sends the files selected in Finder on your Mac straight to your Downloads."
                textSize = 13f; setTextColor(Color.argb(158,255,255,255)); setPadding(0,dp(6),0,0)
            })
        }
        if (downloadsAvailable) {
            column.addView(TextView(this).apply {
                text = "Receive from Mac…"; textSize = 16f; setTextColor(Color.rgb(173,197,244))
                gravity = Gravity.CENTER; minHeight = dp(52)
                setOnClickListener { tap(it); dropDialog?.dismiss(); send(20); notice("Drag a file into the Drop Box on your Mac.") }
            }, LinearLayout.LayoutParams(-1,-2).apply { topMargin = dp(8) })
        }
        column.addView(TextView(this).apply {
            text = "Sent items are saved in Downloads → Mac Mirroring. Existing files aren’t replaced."
            textSize = 13f; setTextColor(Color.argb(158,255,255,255)); setPadding(0,dp(8),0,0)
        })
        val dialog = sheetDialog(ScrollView(this).apply { addView(column) }, null)
        dropDialog = dialog
        dialog.setOnDismissListener { if (dropDialog === dialog) dropDialog = null }
        dialog.show()
    }

    private fun chooseDropBoxFile(photos: Boolean) {
        choosingFile = true
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, !(dropPasteSelected && dropPasteAvailable))
            if (photos) intent.setType("*/*").putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "video/*")) else intent.setType("*/*")
            startActivityForResult(intent, 711)
        } catch (_: ActivityNotFoundException) {
            choosingFile = false
            notice("No file picker is available.")
        }
    }

    private fun takeDropBoxPhoto() {
        try {
            val directory = java.io.File(cacheDir, "drop_camera").apply { mkdirs() }
            directory.listFiles()?.forEach { it.delete() }
            val file = java.io.File(directory, "Photo-" + java.util.UUID.randomUUID().toString().take(8) + ".jpg")
            cameraFile = file
            val uri = androidx.core.content.FileProvider.getUriForFile(this, "$packageName.dropcamera", file)
            choosingFile = true
            startActivityForResult(Intent(android.provider.MediaStore.ACTION_IMAGE_CAPTURE)
                .putExtra(android.provider.MediaStore.EXTRA_OUTPUT, uri)
                .addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION), 712)
        } catch (_: Exception) {
            choosingFile = false
            notice("No camera app is available.")
        }
    }

    private fun uploadFiles(uris: List<android.net.Uri>, paste: Boolean, cleanup: java.io.File? = null) {
        val link = control ?: return
        val next = uris.firstOrNull()
        if (next == null) { cleanup?.delete(); return }
        if (!active || upload != null) return
        val token = generation
        val transfer = DropUpload(contentResolver, next, link, cacheDir, paste)
        upload = transfer
        notice(if (uris.size > 1) "Sending ${uris.size} items to Mac…" else "Sending to Mac…")
        transfer.start { result ->
            ui.post {
                if (generation == token && upload === transfer) {
                    upload = null
                    val failed = result.startsWith("Transfer cancelled") || result.startsWith("Mac ") || result.contains("declined") || result.contains("unavailable") || result.contains("failed")
                    if (!failed && uris.size > 1) uploadFiles(uris.drop(1), paste, cleanup)
                    else { cleanup?.delete(); notice(result) }
                } else cleanup?.delete()
            }
        }
    }

    override fun surfaceCreated(holder:SurfaceHolder){if(!active)return;engine?.close();engine=MediaEngine(holder.surface,{send(81)},{w,h->ui.post{if(active){sourceWidth=w;sourceHeight=h;fitVideo()}}},{message->ui.post{if(active)notice(message)}}).also{it.width=encodedWidth;it.height=encodedHeight;it.muted=!audioEnabled};latestFormat?.let{engine?.packet(1,it);send(81)}}
    override fun surfaceChanged(holder:SurfaceHolder,format:Int,width:Int,height:Int){scheduleViewport()}
    override fun surfaceDestroyed(holder:SurfaceHolder){engine?.close();engine=null}
    private fun desktopAvailableHeight() = root.height - (laptop?.height ?: macKeyboard?.baseLayoutHeight ?: 0)

    private fun fitVideo() {
        val video = surface ?: return
        val availableHeight = desktopAvailableHeight()
        if (root.width <= 0 || availableHeight <= 0) return
        val scale = min(root.width.toDouble() / sourceWidth, availableHeight.toDouble() / sourceHeight)
        val width = (sourceWidth * scale).roundToInt().coerceAtLeast(1)
        val height = (sourceHeight * scale).roundToInt().coerceAtLeast(1)
        val top = (availableHeight - height) / 2
        val params = video.layoutParams as FrameLayout.LayoutParams
        if (params.width != width || params.height != height ||
            params.topMargin != top || params.gravity != (Gravity.TOP or Gravity.CENTER_HORIZONTAL)) {
            video.layoutParams = FrameLayout.LayoutParams(width, height, Gravity.TOP or Gravity.CENTER_HORIZONTAL)
                .apply { topMargin = top }
        }
        updateKeyboardAvoidance()
        cursor?.invalidate()
    }
    private fun closeSession(showHome:Boolean=true){active=false;laptop=null;laptopCover=null;frontApp=null;remoteCursor=null;floatingKeyboardButton=null;floatingDropButton=null;floatingVoiceButton=null;hudAutoHidden=false;textFocusReported=false;ui.removeCallbacks(hudAutoHide);finderSendAvailable=false;hudKeyboardButton=null;supportsImageClipboard=false;lastClipboardImage=null;imageClipboardRead=false;stopBackgroundService();supportsBackgroundPause=false;immersive=false;closeMacKeyboard();supportsLiveSpaces=false;remoteField=null;remoteFieldBounds=null;pendingAutoKeyboard=false;keyboardOpenedAutomatically=false;sessionMenu?.dismiss();settingsDialog?.dismiss();detailsDialog?.dismiss();stopGlide();generation++;upload?.cancel(false);upload=null;val oldInbox=inbox;inbox=null;if(oldInbox!=null)Thread({oldInbox.close()},"MacMirroring-inbox-close").start();uploadsAvailable=false;dropPasteAvailable=false;downloadsAvailable=false;choosingFile=false;dropDialog?.dismiss();ui.removeCallbacks(heartbeat);ui.removeCallbacks(viewportWork);control?.close();audioLane?.close();control=null;audioLane=null;engine?.close();engine=null;surface?.releasePointerCapture();locked=false;latestFormat=null;frameID=null;lastViewport="";pendingClipboard=false;sessionStartedAt=0L;roundTripMs=null;inMbps=null;outMbps=null;receivedFps=null;lastStatsAt=0L;lastBattery="";hostPipFrameHold=false;window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);if(showHome)home("Disconnected")}
    private fun disconnect(){event("release");closeSession()}
    override fun onStop() {
        super.onStop()
        foreground = false
        stopMacStatusPolling()
        if (!active || choosingFile || isInPictureInPictureMode || backgroundDeadline != 0L) return
        if (!keepConnectedInBackground || !supportsBackgroundPause || !backgroundServiceStarted) { disconnect(); return }
        val deadline = SystemClock.elapsedRealtime() + BackgroundSessionService.GRACE_MILLIS
        if (!updateBackgroundService(deadline)) { disconnect(); return }
        stopGlide()
        event("release")
        surface?.releasePointerCapture()
        locked = false
        backgroundDeadline = deadline
        send(93, byteArrayOf(0))
        send(116, byteArrayOf(1))
    }
    override fun onDestroy(){stopFoldTracking();restartWorker?.interrupt();closeSession(false);phoneClipboard.removePrimaryClipChangedListener(clipboardListener);unregisterReceiver(backgroundReceiver);super.onDestroy()}
    override fun onConfigurationChanged(config:Configuration){super.onConfigurationChanged(config);if(active){lastViewport="";scheduleViewport();fitVideo()}}
    private fun flags(event:KeyEvent):Int=(if(event.isShiftPressed)1 shl 17 else 0)or(if(event.isCtrlPressed)1 shl 18 else 0)or(if(event.isAltPressed)1 shl 19 else 0)or(if(event.isMetaPressed)1 shl 20 else 0)
    private fun key(event:KeyEvent):Boolean {
        val code=when(event.keyCode){in KeyEvent.KEYCODE_A..KeyEvent.KEYCODE_Z->4+event.keyCode-KeyEvent.KEYCODE_A;in KeyEvent.KEYCODE_1..KeyEvent.KEYCODE_9->30+event.keyCode-KeyEvent.KEYCODE_1;KeyEvent.KEYCODE_0->39;KeyEvent.KEYCODE_ENTER->40;KeyEvent.KEYCODE_ESCAPE->41;KeyEvent.KEYCODE_DEL->42;KeyEvent.KEYCODE_TAB->43;KeyEvent.KEYCODE_SPACE->44;KeyEvent.KEYCODE_MINUS->45;KeyEvent.KEYCODE_EQUALS->46;KeyEvent.KEYCODE_LEFT_BRACKET->47;KeyEvent.KEYCODE_RIGHT_BRACKET->48;KeyEvent.KEYCODE_BACKSLASH->49;KeyEvent.KEYCODE_SEMICOLON->51;KeyEvent.KEYCODE_APOSTROPHE->52;KeyEvent.KEYCODE_GRAVE->53;KeyEvent.KEYCODE_COMMA->54;KeyEvent.KEYCODE_PERIOD->55;KeyEvent.KEYCODE_SLASH->56;KeyEvent.KEYCODE_CAPS_LOCK->57;in KeyEvent.KEYCODE_F1..KeyEvent.KEYCODE_F12->58+event.keyCode-KeyEvent.KEYCODE_F1;KeyEvent.KEYCODE_FORWARD_DEL->76;KeyEvent.KEYCODE_DPAD_RIGHT->79;KeyEvent.KEYCODE_DPAD_LEFT->80;KeyEvent.KEYCODE_DPAD_DOWN->81;KeyEvent.KEYCODE_DPAD_UP->82;KeyEvent.KEYCODE_CTRL_LEFT->224;KeyEvent.KEYCODE_SHIFT_LEFT->225;KeyEvent.KEYCODE_ALT_LEFT->226;KeyEvent.KEYCODE_META_LEFT->227;KeyEvent.KEYCODE_SHIFT_RIGHT->229;KeyEvent.KEYCODE_ALT_RIGHT->230;KeyEvent.KEYCODE_META_RIGHT->231;else->return false}
        if(event.repeatCount==0 || event.action==KeyEvent.ACTION_UP)event("key",code=code,down=event.action==KeyEvent.ACTION_DOWN,modifiers=flags(event))
        return true
    }
    override fun dispatchKeyEvent(event:KeyEvent):Boolean {if(active&&event.keyCode!=KeyEvent.KEYCODE_BACK&&event.deviceId!=KeyCharacterMap.VIRTUAL_KEYBOARD&&key(event))return true;return super.dispatchKeyEvent(event)}
    private inner class KeyboardSink : EditText(this@MainActivity) {
        private var clearing = false

        init {
            isFocusableInTouchMode = true
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
            imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_FLAG_NO_FULLSCREEN
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            addTextChangedListener(object : android.text.TextWatcher {
                private var previous = ""
                override fun beforeTextChanged(text: CharSequence?, start: Int, count: Int, after: Int) {
                    previous = text?.toString().orEmpty()
                }
                override fun onTextChanged(text: CharSequence?, start: Int, before: Int, count: Int) {}
                override fun afterTextChanged(text: android.text.Editable?) {
                    if (!clearing && active) forwardEdit(previous, text?.toString().orEmpty())
                }
            })
        }

        private fun forwardEdit(before: String, after: String) {
            if (before == after) return
            val beforeBreaks = android.icu.text.BreakIterator.getCharacterInstance().apply { setText(before) }
            val afterBreaks = android.icu.text.BreakIterator.getCharacterInstance().apply { setText(after) }
            var shared = before.commonPrefixWith(after).length
            while (!beforeBreaks.isBoundary(shared) || !afterBreaks.isBoundary(shared)) shared--
            var backspaces = 0
            beforeBreaks.last()
            while (beforeBreaks.current() > shared) {
                backspaces++
                beforeBreaks.previous()
            }
            val insertion = after.substring(shared)
            if (backspaces > 128 || insertion.toByteArray().size > 4096 || '\u0000' in insertion) {
                notice("Edit is too large. Use Send phone clipboard instead.")
                resetBuffer()
                return
            }
            send(112, JSONObject().put("backspaces",backspaces).put("text",insertion).toString().toByteArray())
            if ('\n' in insertion || after.length > 2048) resetBuffer()
        }

        fun resetBuffer() {
            clearing = true
            try { text?.clear() } finally { clearing = false }
        }

        override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection? {
            val connection = super.onCreateInputConnection(outAttrs) ?: return null
            return object : InputConnectionWrapper(connection, false) {
                private fun forwardDelete(before: Int, after: Int, applyLocally: () -> Boolean): Boolean {
                    if (!active || (before <= 0 && after <= 0)) return applyLocally()
                    val previous = text?.toString().orEmpty()
                    val handled = applyLocally()
                    if (previous != text?.toString().orEmpty()) return handled
                    if (before > 0) {
                        send(112, JSONObject().put("backspaces", before.coerceAtMost(128))
                            .put("text", "").toString().toByteArray())
                    }
                    repeat(after.coerceIn(0, 128)) {
                        event("key", code = 76, down = true)
                        event("key", code = 76)
                    }
                    return true
                }

                override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean =
                    forwardDelete(beforeLength, afterLength) {
                        super.deleteSurroundingText(beforeLength, afterLength)
                    }

                override fun deleteSurroundingTextInCodePoints(beforeLength: Int, afterLength: Int): Boolean =
                    forwardDelete(beforeLength, afterLength) {
                        super.deleteSurroundingTextInCodePoints(beforeLength, afterLength)
                    }

                override fun sendKeyEvent(event: KeyEvent): Boolean {
                    if (active && event.keyCode in listOf(KeyEvent.KEYCODE_DEL, KeyEvent.KEYCODE_FORWARD_DEL)) {
                        if (event.action == KeyEvent.ACTION_DOWN) {
                            forwardDelete(
                                if (event.keyCode == KeyEvent.KEYCODE_DEL) 1 else 0,
                                if (event.keyCode == KeyEvent.KEYCODE_FORWARD_DEL) 1 else 0
                            ) {
                                onKeyDown(event.keyCode, event)
                            }
                        }
                        return true
                    }
                    return super.sendKeyEvent(event)
                }
            }
        }
    }
    private inner class CursorOverlay : View(this@MainActivity) {
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        private val arrow = Path().apply {
            moveTo(0f, 0f); lineTo(0f, 18f); lineTo(5f, 13f)
            lineTo(9f, 21f); lineTo(12f, 19f); lineTo(8f, 12f); lineTo(15f, 12f); close()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            if (directTouch && !mouseInUse) return
            val video = surface ?: return
            val x = video.x + video.pivotX * (1 - video.scaleX) + cursorX.toFloat() * video.width * video.scaleX
            val y = video.y + video.pivotY * (1 - video.scaleY) + cursorY.toFloat() * video.height * video.scaleY
            val scale = (min(video.width, video.height) / 980f).coerceIn(0.8f, 1.7f)
            canvas.save()
            canvas.translate(x, y)
            canvas.scale(scale, scale)
            val shape = remoteCursor
            if (shape != null) {
                canvas.drawBitmap(shape.bitmap, null, shape.bounds, paint)
            } else {
                paint.style = Paint.Style.FILL
                paint.color = Color.BLACK
                canvas.drawPath(arrow, paint)
                paint.style = Paint.Style.STROKE
                paint.strokeWidth = 1f
                paint.color = Color.WHITE
                canvas.drawPath(arrow, paint)
            }
            canvas.restore()
        }
    }
    private var glide: Runnable? = null

    private fun stopGlide() {
        glide?.let(ui::removeCallbacks)
        glide = null
    }

    private fun startGlide(vx: Double, vy: Double) {
        stopGlide()
        val speed = hypot(vx, vy)
        if (speed < 0.4) return
        val gain = minOf(1.0, 3.0 / speed)
        var x = vx * gain
        var y = vy * gain
        var previous = SystemClock.uptimeMillis()
        val end = previous + 260
        val step = object : Runnable {
            override fun run() {
                val now = SystemClock.uptimeMillis()
                if (!active || now >= end || hypot(x,y) < 0.08) {
                    stopGlide()
                    return
                }
                val seconds = (now - previous).coerceIn(0,32) / 1000.0
                previous = now
                val decay = exp(-seconds / 0.075)
                move(cursorX + x * 0.075 * (1 - decay), cursorY + y * 0.075 * (1 - decay))
                x *= decay
                y *= decay
                ui.postDelayed(this,16)
            }
        }
        glide = step
        ui.postDelayed(step,16)
    }

    private fun installPointer(v:SurfaceView) {
        var lastX=0f;var lastY=0f;var downX=0f;var downY=0f;var moved=false;var drag=false;var second=false;var downAt=0L;var lastTap=0L;var twoMode=0;var startSpan=0f;var span=0f;var centerX=0f;var centerY=0f
        fun buttons(e:MotionEvent,down:Boolean){val bit=e.actionButton;val code=when(bit){MotionEvent.BUTTON_PRIMARY->1;MotionEvent.BUTTON_SECONDARY->2;MotionEvent.BUTTON_TERTIARY->3;MotionEvent.BUTTON_BACK->4;MotionEvent.BUTTON_FORWARD->5;else->0};if(code>0)event("button",code=code,down=down)}
        v.pointerIcon = PointerIcon.getSystemIcon(this,PointerIcon.TYPE_NULL)
        v.setOnGenericMotionListener{_,e->
            if(e.isFromSource(InputDevice.SOURCE_MOUSE) || e.isFromSource(InputDevice.SOURCE_TOUCHPAD))pointerSource(true)
            stopGlide();when(e.actionMasked){MotionEvent.ACTION_HOVER_MOVE->{move((e.x/v.width).toDouble(),(e.y/v.height).toDouble());true};MotionEvent.ACTION_SCROLL->{event("scroll",x=e.getAxisValue(MotionEvent.AXIS_HSCROLL)*24.0*mouseDirection,y=e.getAxisValue(MotionEvent.AXIS_VSCROLL)*24.0*mouseDirection);true};MotionEvent.ACTION_BUTTON_PRESS->{buttons(e,true);true};MotionEvent.ACTION_BUTTON_RELEASE->{buttons(e,false);true};else->false}}
        v.setOnCapturedPointerListener{_,e->pointerSource(true);stopGlide();if(e.actionMasked==MotionEvent.ACTION_MOVE){move(cursorX+e.x/v.width,cursorY+e.y/v.height)}else if(e.actionMasked==MotionEvent.ACTION_BUTTON_PRESS)buttons(e,true)else if(e.actionMasked==MotionEvent.ACTION_BUTTON_RELEASE)buttons(e,false)else if(e.actionMasked==MotionEvent.ACTION_SCROLL)event("scroll",x=e.getAxisValue(MotionEvent.AXIS_HSCROLL)*24.0*mouseDirection,y=e.getAxisValue(MotionEvent.AXIS_VSCROLL)*24.0*mouseDirection);true}
        var vx = 0.0
        var vy = 0.0
        var lastMotion = 0L
        var scrollAt = 0L
        var scrollVX = 0.0
        var scrollVY = 0.0
        fun finishTwoFingerScroll(time: Long) {
            event("trackpadScroll",code=3)
            if (inertialScrolling && time - scrollAt < 100 && hypot(scrollVX,scrollVY) > 50) {
                event("trackpadFling",x=scrollVX.coerceIn(-6000.0,6000.0)*trackpadDirection,
                    y=scrollVY.coerceIn(-6000.0,6000.0)*trackpadDirection)
            }
            twoMode = 3
        }
        var fingers = 0
        var multiMoved = false
        var threeX = 0f
        var threeY = 0f
        var spaceSwiped = false
        val threeOrigins = FloatArray(3)
        var liveSpaceTravel: Double? = null
        fun finishLiveSpace(phase: Int) {
            val travel = liveSpaceTravel ?: return
            liveSpaceTravel = null
            event("dockSwipe", x = travel, code = phase)
        }
        var singleTaps = 0
        var lastSingleTap = 0L
        var singleTapX = 0f
        var singleTapY = 0f
        var threeTaps = 0
        var lastThreeTap = 0L
        val threeTapWork = Runnable { threeTaps = 0; toggleSessionControls() }
        var directScroll = false
        var hold: Runnable? = null
        var holdConsumed = false
        fun cancelHold() { hold?.let(ui::removeCallbacks); hold = null }
        var mouseTouchButton=1
        v.setOnTouchListener{_,e->
            if(e.isFromSource(android.view.InputDevice.SOURCE_MOUSE)){pointerSource(true);stopGlide();if(e.actionMasked==MotionEvent.ACTION_DOWN||e.actionMasked==MotionEvent.ACTION_UP){move((e.x/v.width).toDouble(),(e.y/v.height).toDouble());if(e.actionMasked==MotionEvent.ACTION_DOWN)mouseTouchButton=when{e.buttonState and MotionEvent.BUTTON_SECONDARY!=0->2;e.buttonState and MotionEvent.BUTTON_TERTIARY!=0->3;else->1};event("button",code=mouseTouchButton,down=e.actionMasked==MotionEvent.ACTION_DOWN)};return@setOnTouchListener true}
            val density=resources.displayMetrics.density
            if (holdConsumed && e.actionMasked != MotionEvent.ACTION_DOWN) {
                if (e.actionMasked == MotionEvent.ACTION_UP || e.actionMasked == MotionEvent.ACTION_CANCEL) cancelHold()
                return@setOnTouchListener true
            }
            when(e.actionMasked){
                MotionEvent.ACTION_DOWN->{finishLiveSpace(8);pointerSource(false);stopGlide();fingers=1;multiMoved=false;spaceSwiped=false;vx=0.0;vy=0.0;lastMotion=e.eventTime;if(keyboard?.hasFocus()!=true)v.requestFocus();lastX=e.x;lastY=e.y;downX=e.x;downY=e.y;moved=false;drag=false;twoMode=0;downAt=e.eventTime;second=e.eventTime-lastTap<300;cancelHold();holdConsumed=false;directScroll=false;grabHint=null;grabSnap=null
                    if(directTouch){
                        move((e.x/v.width).toDouble(),(e.y/v.height).toDouble())
                        val id = ++probeId
                        if(supportsTouchProbe)event("touchProbe",cursorX,cursorY,id)
                        val session = generation
                        hold = Runnable {
                            if (active && generation == session && directTouch && fingers == 1 && !moved && !drag) {
                                holdConsumed = true
                                singleTaps = 0
                                lastTap = 0L
                                click(2)
                            }
                        }.also { ui.postDelayed(it, ViewConfiguration.getLongPressTimeout().toLong()) }
                    }
                }
                MotionEvent.ACTION_POINTER_DOWN->{
                    singleTaps = 0
                    cancelHold()
                    if(directScroll){event("trackpadScroll",code=3);directScroll=false}
                    fingers=maxOf(fingers,e.pointerCount)
                    if(e.pointerCount>3)finishLiveSpace(8)
                    if(e.pointerCount==3){
                        for(i in threeOrigins.indices)threeOrigins[i]=e.getX(i)
                        if(twoMode==1)event("trackpadScroll",code=3)
                        twoMode=0
                        threeX=(0..2).map(e::getX).average().toFloat()
                        threeY=(0..2).map(e::getY).average().toFloat()
                    }
                    vx=0.0;vy=0.0;if(drag){event("button",code=1,down=false);drag=false};if(e.pointerCount==2){startSpan=hypot(e.getX(1)-e.getX(0),e.getY(1)-e.getY(0));span=startSpan;scrollAt=e.eventTime;scrollVX=0.0;scrollVY=0.0;centerX=(e.getX(0)+e.getX(1))/2;centerY=(e.getY(0)+e.getY(1))/2;twoMode=0};moved=true}
                MotionEvent.ACTION_MOVE->{
                    if(e.pointerCount==3 && fingers==3){
                        val dx=(0..2).map(e::getX).average()-threeX
                        val dy=(0..2).map(e::getY).average()-threeY
                        if(hypot(dx,dy)>12*density)multiMoved=true
                        val travel = dx / v.width.coerceAtLeast(1)
                        when {
                            liveSpaceTravel != null -> {
                                if (travel != liveSpaceTravel) {
                                    liveSpaceTravel = travel
                                    event("dockSwipe", x = travel, code = 2)
                                }
                            }
                            supportsLiveSpaces && !spaceSwiped && abs(dx) >= 15 * density &&
                                abs(dx) > abs(dy) * 1.3 &&
                                threeOrigins.indices.all { (e.getX(it) - threeOrigins[it]) * sign(dx) >= 8 * density } -> {
                                liveSpaceTravel = travel
                                spaceSwiped = true
                                multiMoved = true
                                event("dockSwipe", x = travel, code = 1)
                            }
                            !supportsLiveSpaces && !spaceSwiped && abs(dx) > 55 * density && abs(dx) > abs(dy) * 1.4 -> {
                                switchSpace(if (dx > 0) 1 else -1)
                                spaceSwiped = true
                            }
                        }
                    } else if(e.pointerCount==2 && fingers==2){val cx=(e.getX(0)+e.getX(1))/2;val cy=(e.getY(0)+e.getY(1))/2;val next=hypot(e.getX(1)-e.getX(0),e.getY(1)-e.getY(0));if (twoMode == 0) {
                        val pinching = abs(next - startSpan) > maxOf(12 * density, startSpan * 0.08f)
                        if (pinching) multiMoved = true
                        if (pinchZoom && pinching) { twoMode = 2; appZoomAccum = 0.0 }
                        else if (hypot(cx - centerX, cy - centerY) > 12 * density) {
                            twoMode = 1
                            event("trackpadScroll", code = 1)
                        }
                    }
                    if(twoMode==1){
                        val dx=(cx-centerX)/density.toDouble()
                        val dy=(cy-centerY)/density.toDouble()
                        val dt=(e.eventTime-scrollAt).coerceAtLeast(1)
                        if(dx!=0.0 || dy!=0.0){
                            scrollVX=(if(dt>100)0.0 else scrollVX*0.35)+dx*650/dt
                            scrollVY=(if(dt>100)0.0 else scrollVY*0.35)+dy*650/dt
                            scrollAt=e.eventTime
                            event("trackpadScroll",x=dx*trackpadDirection,y=dy*trackpadDirection,code=2)
                        }
                        centerX=cx;centerY=cy
                    }else if(twoMode==2 && next>0 && span>0 && pinchMode=="app"){
                        // Inside Mac App: every ~12% of pinch sends one Command-Plus or Command-Minus.
                        appZoomAccum += ln((next/span).toDouble())
                        while (abs(appZoomAccum) >= 0.12) {
                            val code = if (appZoomAccum > 0) 46 else 45
                            event("key",code=code,down=true,modifiers=1 shl 20)
                            event("key",code=code,down=false,modifiers=1 shl 20)
                            appZoomAccum -= sign(appZoomAccum) * 0.12
                        }
                        span=next
                    }else if(twoMode==2 && next>0 && span>0){
                        desktopZoom=(desktopZoom*next/span).coerceIn(1f,4f)
                        v.scaleX=desktopZoom
                        v.scaleY=desktopZoom
                        updateKeyboardAvoidance()
                        cursor?.invalidate()
                        span=next
                    }}
                    else if(e.pointerCount==1&&fingers==1&&twoMode==0){val dx=e.x-lastX;val dy=e.y-lastY;if(hypot(e.x-downX,e.y-downY)>8*density)moved=true;if(directTouch){
                        if(moved){
                            cancelHold()
                            if(!drag && !directScroll){
                                if(supportsTouchProbe && grabHint==null && !second && e.eventTime-downAt<100) return@setOnTouchListener true
                                if(second || grabHint==true){
                                    grabSnap?.takeIf { grabHint == true }?.let { (sx, sy) -> move(sx, sy) }
                                    keyboard?.resetBuffer()
                                    event("button",code=1,down=true)
                                    drag=true
                                } else {
                                    directScroll=true
                                    event("trackpadScroll",x=(e.x-downX)*v.scaleX/density.toDouble()*trackpadDirection,y=(e.y-downY)*v.scaleY/density.toDouble()*trackpadDirection,code=1)
                                    lastX=e.x;lastY=e.y
                                }
                            }
                            if(directScroll)event("trackpadScroll",x=(e.x-lastX)*v.scaleX/density.toDouble()*trackpadDirection,y=(e.y-lastY)*v.scaleY/density.toDouble()*trackpadDirection,code=2)
                        }
                        if(drag)move((e.x/v.width).toDouble(),(e.y/v.height).toDouble())
                    } else {
                        if(second && moved && !drag){event("button",code=1,down=true);drag=true}
                        val elapsed = (e.eventTime-lastMotion).coerceAtLeast(1)
                        val nx = dx*touchTrackpadGain/(v.width*v.scaleX)
                        val ny = dy*touchTrackpadGain/(v.height*v.scaleY)
                        vx = if(elapsed > 75) 0.0 else vx*0.35 + nx*650/elapsed
                        vy = if(elapsed > 75) 0.0 else vy*0.35 + ny*650/elapsed
                        lastMotion = e.eventTime
                        move(cursorX+nx,cursorY+ny)
                    };lastX=e.x;lastY=e.y}}
                MotionEvent.ACTION_POINTER_UP -> {
                    finishLiveSpace(4)
                    if(fingers==2 && twoMode==1) finishTwoFingerScroll(e.eventTime)
                }
                MotionEvent.ACTION_UP->{
                    finishLiveSpace(4)
                    cancelHold()
                    if(directScroll){event("trackpadScroll",code=3);directScroll=false}
                    if(fingers==2 && twoMode==0 && !multiMoved && e.eventTime-downAt<300)click(2)
                    if(fingers==3 && !multiMoved && e.eventTime-downAt<300){
                        threeTaps=if(e.eventTime-lastThreeTap<450)threeTaps+1 else 1
                        lastThreeTap=e.eventTime
                        ui.removeCallbacks(threeTapWork)
                        if(threeTaps==2){
                            ui.postDelayed(threeTapWork,400)
                        } else if(threeTaps>=3){
                            send(114,JSONObject().put("kind","windowScreenshot").put("x",cursorX).put("y",cursorY).toString().toByteArray())
                            threeTaps=0
                        }
                    } else if(fingers!=3 || multiMoved)threeTaps=0
                    if (fingers == 1 && !moved && !drag && e.eventTime - downAt < 300) {
                        val nearby = hypot(e.x - singleTapX, e.y - singleTapY) <= 32 * density
                        singleTaps = if (nearby && e.eventTime - lastSingleTap < 300) singleTaps + 1 else 1
                        lastSingleTap = e.eventTime
                        singleTapX = e.x
                        singleTapY = e.y
                        if (singleTaps == 3) {
                            singleTaps = 0
                            lastTap = 0L
                            keyboard?.resetBuffer()
                            event("key", code = 4, down = true, modifiers = 1 shl 20)
                            event("key", code = 4)
                            return@setOnTouchListener true
                        }
                    } else {
                        singleTaps = 0
                    }
                    if(twoMode==1)finishTwoFingerScroll(e.eventTime);if(drag)event("button",code=1,down=false)else if(!moved){if(directTouch && supportsDirectClick){
                        keyboard?.resetBuffer()
                        event("directClick",cursorX,cursorY,if(second)2 else 1)
                        reopenKeyboardForFieldTap()
                    }else click(if(e.eventTime-downAt>500)2 else 1,if(second)2 else 1)
                    lastTap=e.eventTime}else if(fingers==1 && !directTouch && twoMode==0 && !second && e.eventTime-lastMotion<60){startGlide(vx,vy)};twoMode=0}
                MotionEvent.ACTION_CANCEL->{singleTaps=0;threeTaps=0;finishLiveSpace(8);cancelHold();if(directScroll)event("trackpadScroll",code=4);directScroll=false;event("release");drag=false;twoMode=0}
            };true
        }
    }
}
