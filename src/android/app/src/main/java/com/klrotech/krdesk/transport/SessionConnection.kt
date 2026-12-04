package com.klrotech.krdesk.transport

import com.klrotech.krdesk.protocol.AudioPacket
import com.klrotech.krdesk.protocol.Control
import com.klrotech.krdesk.protocol.Frame
import com.klrotech.krdesk.protocol.RemotePointer
import com.klrotech.krdesk.protocol.protobuf.Authentication
import com.klrotech.krdesk.protocol.protobuf.Service
import kotlinx.coroutines.channels.ReceiveChannel

/** Application channels over a peer-verified connection, independent of how the peer was reached. */
internal interface SessionConnection : AutoCloseable {
    val cloudAuthentication: Authentication? get() = null
    val control: ControlChannel
    val video: ReceiveChannel<ByteArray>
    val audio: ReceiveChannel<AudioPacket>
    val recovery: ReceiveChannel<Frame>

    fun openService(service: Service): ServiceStream
    fun enableMedia()
    fun sendPointer(point: RemotePointer)
}

internal interface ControlChannel {
    suspend fun read(): Control
    suspend fun write(message: Control)
}

internal fun interface SessionConnector {
    suspend fun connect(): SessionConnection
}
