package com.klrotech.krdesk.device

import java.net.InetAddress

internal data class Endpoint(val host: String, val port: Int) {
    val label get() = if (':' in host) "[$host]:$port" else "$host:$port"
    val key get() = "${host.lowercase()}|$port"

    companion object {
        const val DEFAULT_PORT = 47321

        fun parse(input: String): Endpoint? {
            val address = input.trim()
            if (address.startsWith('[')) {
                val end = address.indexOf(']')
                if (end == -1) return null
                val host = address.substring(1, end)
                val suffix = address.substring(end + 1)
                if (':' !in host || (suffix.isNotEmpty() && !suffix.startsWith(':'))) return null
                return parse(host, if (suffix.isEmpty()) DEFAULT_PORT.toString() else suffix.drop(1))
            }
            return if (address.count { it == ':' } == 1) {
                parse(address.substringBefore(':'), address.substringAfter(':'))
            } else {
                parse(address, DEFAULT_PORT.toString())
            }
        }

        fun parse(host: String, port: String): Endpoint? {
            val address = host.trim().removeSurrounding("[", "]")
            val number = port.toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
            if (address.isEmpty() || address.length > 253 || address.any {
                it.isWhitespace() || it in "/?#@[]\\" || it.isISOControl()
            }) return null
            // A colon can only occur in a numeric IPv6 host. No DNS lookup is needed.
            if (':' in address && runCatching { InetAddress.getByName(address) }.isFailure) return null
            return Endpoint(address, number)
        }
    }
}
