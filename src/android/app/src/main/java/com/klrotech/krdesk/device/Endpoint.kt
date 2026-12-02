package com.klrotech.krdesk.device

internal data class Endpoint(val host: String, val port: Int) {
    val label get() = if (':' in host) "[$host]:$port" else "$host:$port"
    val key get() = "${host.lowercase()}|$port"

    companion object {
        fun parse(host: String, port: String): Endpoint? {
            val address = host.trim().removeSurrounding("[", "]")
            val number = port.toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
            return address.takeIf { it.isNotEmpty() && it.length <= 253 && it.none { char ->
                char.isWhitespace() || char in "/?#@" || char.isISOControl()
            } }?.let { Endpoint(it, number) }
        }
    }
}
