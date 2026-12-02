package com.klrotech.krdesk.session

private const val MAX_COMMITTED_TEXT_BYTES = 900

internal fun committedTextChunks(text: String): Sequence<String> = sequence {
    var start = 0
    var offset = 0
    var bytes = 0
    while (offset < text.length) {
        val codePoint = text.codePointAt(offset)
        val width = when (codePoint) {
            in 0..0x7f -> 1
            in 0x80..0x7ff -> 2
            in 0x800..0xffff -> 3
            else -> 4
        }
        if (bytes + width > MAX_COMMITTED_TEXT_BYTES) {
            yield(text.substring(start, offset))
            start = offset
            bytes = 0
        }
        bytes += width
        offset += Character.charCount(codePoint)
    }
    if (start < offset) yield(text.substring(start, offset))
}
