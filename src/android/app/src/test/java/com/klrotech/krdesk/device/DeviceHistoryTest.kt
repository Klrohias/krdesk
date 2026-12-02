package com.klrotech.krdesk.device

import org.junit.Assert.assertEquals
import org.junit.Test

class DeviceHistoryTest {
    @Test fun showsOnlySuccessfulEntriesNewestFirst() {
        val older = Endpoint("desk.local", 47321)
        val newer = Endpoint("2001:db8::1", 47322)
        val entries = mapOf(
            DeviceHistory.key(older) to 10L,
            DeviceHistory.key(newer) to 20L,
            "trusted.local|47321" to "certificate-fingerprint",
            "host" to "trusted.local",
            "port" to "47321",
            "connected:bad-record" to 30L,
            "connected:host|99999" to 40L,
        )
        assertEquals(listOf(newer, older), DeviceHistory.read(entries))
        assertEquals("[2001:db8::1]:47322", newer.label)
    }

    @Test fun reconnectUpdatesOneEndpointWithoutMergingDifferentPorts() {
        val first = Endpoint("lab.local", 47321)
        val second = first.copy(port = 47322)
        val entries = mutableMapOf(DeviceHistory.key(first) to 10L, DeviceHistory.key(second) to 20L)
        entries[DeviceHistory.key(Endpoint("LAB.local", 47321))] = 30L
        assertEquals(listOf(first, second), DeviceHistory.read(entries))
        entries.remove(DeviceHistory.key(first))
        assertEquals(listOf(second), DeviceHistory.read(entries))
    }
}
