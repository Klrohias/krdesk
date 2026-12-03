package com.klrotech.krdesk.device

import java.util.UUID

internal sealed interface RemoteTarget {
    data class Direct(val endpoint: Endpoint) : RemoteTarget

    data class DeviceId(val number: String) : RemoteTarget {
        companion object {
            fun parse(input: String): DeviceId? =
                input.takeIf { it.length == 9 && it[0] != '0' && it.all { digit -> digit in '0'..'9' } }?.let(::DeviceId)
        }
    }

    data class AccountDevice(val id: UUID) : RemoteTarget
}
