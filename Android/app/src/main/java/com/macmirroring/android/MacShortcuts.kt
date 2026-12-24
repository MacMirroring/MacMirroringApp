package com.macmirroring.android

/**
 * Touch Bar style shortcuts: key chords sent as ordinary Mac key events. The general set is always the same and
 * stays on the left; the front Mac app's own buttons follow on the right. Mirrors the iOS MacShortcut sets.
 */
internal class MacShortcut(val id: String, val label: String, val modifiers: IntArray, val key: Int, val contextual: Boolean = false) {
    companion object {
        const val CTRL = 224; const val SHIFT = 225; const val OPT = 226; const val CMD = 227
        val BITS = mapOf(CTRL to (1 shl 18), SHIFT to (1 shl 17), OPT to (1 shl 19), CMD to (1 shl 20))
        private fun app(id: String, label: String, mods: IntArray, key: Int) = MacShortcut(id, label, mods, key, true)
        private val cmd = intArrayOf(CMD)
        private val shiftCmd = intArrayOf(SHIFT, CMD)
        private val optCmd = intArrayOf(OPT, CMD)
        private val ctrl = intArrayOf(CTRL)

        val general = listOf(
            MacShortcut("Mission Control", "Mission", ctrl, 82),
            MacShortcut("Previous Desktop", "◀ Desk", ctrl, 80),
            MacShortcut("Next Desktop", "Desk ▶", ctrl, 79),
            MacShortcut("Spotlight", "Search", cmd, 44),
            MacShortcut("Switch App", "Apps", cmd, 43),
            MacShortcut("Emoji", "Emoji", intArrayOf(CTRL, CMD), 44),
            MacShortcut("Undo", "Undo", cmd, 29),
            MacShortcut("Redo", "Redo", shiftCmd, 29),
            MacShortcut("Cut", "Cut", cmd, 27),
            MacShortcut("Copy", "Copy", cmd, 6),
            MacShortcut("Paste", "Paste", cmd, 25),
            MacShortcut("Select All", "All", cmd, 4),
            MacShortcut("Screenshot Options", "Shot", shiftCmd, 34))

        fun setName(bundle: String?): String = when (bundle) {
            "com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser", "org.mozilla.firefox",
            "com.brave.Browser", "com.microsoft.edgemac" -> "browser"
            "com.apple.finder" -> "finder"
            "com.apple.mail" -> "mail"
            "com.apple.MobileSMS" -> "messages"
            "com.apple.Notes" -> "notes"
            "com.apple.Terminal", "com.googlecode.iterm2" -> "terminal"
            "com.apple.dt.Xcode" -> "xcode"
            else -> "general"
        }

        fun contextual(bundle: String?): List<MacShortcut> = when (setName(bundle)) {
            "browser" -> listOf(app("Back", "Back", cmd, 47), app("Forward", "Forward", cmd, 48),
                app("New Tab", "New Tab", cmd, 23), app("Close Tab", "Close", cmd, 26),
                app("Reopen Closed Tab", "Reopen", shiftCmd, 23), app("Reload", "Reload", cmd, 21),
                app("Address Bar", "Address", cmd, 15))
            "finder" -> listOf(app("New Folder", "New Folder", shiftCmd, 17), app("Get Info", "Info", cmd, 12),
                app("Quick Look", "Look", intArrayOf(), 44), app("Duplicate", "Duplicate", cmd, 7),
                app("Go to Folder", "Go to", shiftCmd, 10), app("Show Hidden Files", "Hidden", shiftCmd, 55),
                app("Move to Trash", "Trash", cmd, 42))
            "mail" -> listOf(app("New Message", "New", cmd, 17), app("Reply", "Reply", cmd, 21),
                app("Reply All", "Reply All", shiftCmd, 21), app("Forward", "Forward", shiftCmd, 9),
                app("Archive", "Archive", intArrayOf(CTRL, CMD), 4), app("Delete", "Delete", cmd, 42),
                app("Get Mail", "Get Mail", shiftCmd, 17))
            "messages" -> listOf(app("New Message", "New", cmd, 17), app("Search", "Search", cmd, 9),
                app("Details", "Details", cmd, 12), app("Previous Conversation", "Prev", intArrayOf(CTRL, SHIFT), 43),
                app("Next Conversation", "Next", ctrl, 43))
            "notes" -> listOf(app("New Note", "New", cmd, 17), app("Checklist", "Checklist", shiftCmd, 15),
                app("Bold", "Bold", cmd, 5), app("Italic", "Italic", cmd, 12),
                app("Table", "Table", optCmd, 23), app("Search Notes", "Search", optCmd, 9))
            "terminal" -> listOf(app("Tab Key", "Tab", intArrayOf(), 43), app("Escape", "Esc", intArrayOf(), 41),
                app("Interrupt", "Ctrl-C", ctrl, 6), app("Clear", "Clear", cmd, 14),
                app("New Tab", "New Tab", cmd, 23), app("Close Tab", "Close", cmd, 26),
                app("Previous Tab", "◀ Tab", shiftCmd, 47), app("Next Tab", "Tab ▶", shiftCmd, 48))
            "xcode" -> listOf(app("Build", "Build", cmd, 5), app("Run", "Run", cmd, 21), app("Stop", "Stop", cmd, 55),
                app("Test", "Test", cmd, 24), app("Open Quickly", "Open", shiftCmd, 18),
                app("Navigator", "Sidebar", cmd, 39), app("Debug Area", "Debug", shiftCmd, 28))
            else -> emptyList()
        }
    }
}
