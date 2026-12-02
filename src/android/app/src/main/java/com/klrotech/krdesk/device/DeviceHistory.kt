package com.klrotech.krdesk.device

internal object DeviceHistory {
    private const val PREFIX = "connected:"
    fun key(endpoint: Endpoint): String = PREFIX + endpoint.key

    fun read(entries: Map<String, *>): List<Endpoint> = entries.asSequence().mapNotNull { (key, value) ->
        if (!key.startsWith(PREFIX) || value !is Long) return@mapNotNull null
        val address = key.removePrefix(PREFIX)
        val portSeparator = address.lastIndexOf('|')
        if (portSeparator < 0) return@mapNotNull null
        Endpoint.parse(address.substring(0, portSeparator), address.substring(portSeparator + 1))?.let { it to value }
    }.sortedWith(compareByDescending<Pair<Endpoint, Long>> { it.second }.thenBy { it.first.label })
        .map { it.first }
        .toList()
}
