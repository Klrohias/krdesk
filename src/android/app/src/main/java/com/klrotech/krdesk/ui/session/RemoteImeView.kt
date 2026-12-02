package com.klrotech.krdesk.ui.session

import android.content.Context
import android.text.Editable
import android.text.InputType
import android.text.Selection
import android.text.SpannableStringBuilder
import android.view.KeyEvent
import android.view.View
import android.view.WindowInsets
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import com.klrotech.krdesk.input.hidUsage

/** Focusable editor for the system IME. The composing buffer is local to the input method. */
internal class RemoteImeView(context: Context) : View(context) {
    var onCommit: (String) -> Unit = {}
    var onKey: (Int, Boolean) -> Unit = { _, _ -> }
    var onStroke: (Int) -> Unit = {}
    private val inputMethod = context.getSystemService(InputMethodManager::class.java)
    private var editing = false

    init {
        isFocusable = true
        isFocusableInTouchMode = true
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }

    fun open() {
        editing = true
        requestFocus()
        post { if (editing && hasFocus()) inputMethod.showSoftInput(this, InputMethodManager.SHOW_IMPLICIT) }
    }

    fun close() {
        if (!editing) return
        editing = false
        windowInsetsController?.hide(WindowInsets.Type.ime())
        windowToken?.let { inputMethod.hideSoftInputFromWindow(it, 0) }
        clearFocus()
    }

    override fun onCheckIsTextEditor() = true

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection {
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
        outAttrs.imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_FLAG_NO_FULLSCREEN or
            EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING or EditorInfo.IME_ACTION_NONE
        outAttrs.initialSelStart = 1
        outAttrs.initialSelEnd = 1
        return RemoteInputConnection()
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean = forwardKey(keyCode, true) || super.onKeyDown(keyCode, event)
    override fun onKeyUp(keyCode: Int, event: KeyEvent): Boolean = forwardKey(keyCode, false) || super.onKeyUp(keyCode, event)

    private fun forwardKey(keyCode: Int, down: Boolean): Boolean {
        val usage = hidUsage(keyCode) ?: return false
        if (!editing) return false
        onKey(usage, down)
        return true
    }

    private inner class RemoteInputConnection : BaseInputConnection(this@RemoteImeView, true) {
        // A sentinel gives the IME a character before the cursor even between commits.
        private val buffer = SpannableStringBuilder("\u200B").also { Selection.setSelection(it, 1) }
        override fun getEditable(): Editable = buffer

        private fun reset() {
            removeComposingSpans(buffer)
            buffer.replace(0, buffer.length, "\u200B")
            Selection.setSelection(buffer, 1)
            inputMethod.updateSelection(this@RemoteImeView, 1, 1, -1, -1)
        }

        override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean {
            if (editing && text.isNotEmpty()) onCommit(text.toString())
            reset()
            return true
        }

        override fun finishComposingText(): Boolean {
            val start = getComposingSpanStart(buffer)
            val end = getComposingSpanEnd(buffer)
            if (editing && start >= 0 && end > start) onCommit(buffer.substring(start, end))
            reset()
            return true
        }

        override fun setComposingText(text: CharSequence, newCursorPosition: Int): Boolean {
            if (!editing) return false
            val result = super.setComposingText(text, newCursorPosition)
            inputMethod.updateSelection(this@RemoteImeView, Selection.getSelectionStart(buffer), Selection.getSelectionEnd(buffer),
                getComposingSpanStart(buffer), getComposingSpanEnd(buffer))
            return result
        }

        override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean =
            if (getComposingSpanStart(buffer) >= 0) super.deleteSurroundingText(beforeLength, afterLength)
            else deleteRemote(beforeLength, afterLength)

        override fun deleteSurroundingTextInCodePoints(beforeLength: Int, afterLength: Int): Boolean =
            if (getComposingSpanStart(buffer) >= 0) super.deleteSurroundingTextInCodePoints(beforeLength, afterLength)
            else deleteRemote(beforeLength, afterLength)

        private fun deleteRemote(before: Int, after: Int): Boolean {
            if (editing) {
                repeat(before.coerceIn(0, 16)) { onStroke(42) }
                repeat(after.coerceIn(0, 16)) { onStroke(76) }
            }
            reset()
            return true
        }

        override fun sendKeyEvent(event: KeyEvent): Boolean =
            forwardKey(event.keyCode, event.action == KeyEvent.ACTION_DOWN) || super.sendKeyEvent(event)

        override fun performEditorAction(actionCode: Int): Boolean {
            if (editing) onStroke(40)
            return true
        }
    }
}
