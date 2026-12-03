package com.klrotech.krdesk.device

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class RemoteTargetTest {
    @Test fun parsesAnAddressWithOptionalPort() {
        assertEquals(Endpoint("127.0.0.1", 11111), Endpoint.parse(" 127.0.0.1:11111 "))
        assertEquals(Endpoint("example.local", 47321), Endpoint.parse("example.local"))
        assertEquals(Endpoint("2001:db8::1", 47322), Endpoint.parse("[2001:db8::1]:47322"))
        assertEquals(Endpoint("2001:db8::1", 47321), Endpoint.parse("2001:db8::1"))
        assertNull(Endpoint.parse("[2001:db8::1]47322"))
        assertNull(Endpoint.parse("example.local:0"))
        assertNull(Endpoint.parse("example.local:65536"))
        assertNull(Endpoint.parse("https://example.local:47321"))
    }

    @Test fun requiresAValidShareableId() {
        assertEquals(RemoteTarget.DeviceId("482735619"), RemoteTarget.DeviceId.parse("482735619"))
        assertNull(RemoteTarget.DeviceId.parse("082735619"))
        assertNull(RemoteTarget.DeviceId.parse("48273561"))
        assertNull(RemoteTarget.DeviceId.parse("1234x6789"))
        assertNull(RemoteTarget.DeviceId.parse("192.168.1.20"))
    }
}
