package com.klrotech.krdesk.files

import android.content.ContentResolver
import android.net.Uri
import android.provider.OpenableColumns
import com.klrotech.krdesk.protocol.protobuf.FileRequest
import com.klrotech.krdesk.protocol.protobuf.FileResponse
import com.klrotech.krdesk.protocol.protobuf.Service
import com.klrotech.krdesk.transport.ServiceStream
import com.klrotech.krdesk.transport.SessionConnection
import java.io.File
import java.io.IOException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runInterruptible

internal class FileTransferClient(private val connection: SessionConnection) {
    suspend fun list(path: List<String>, after: String = ""): FileResponse = useStream { stream ->
        stream.send(request(FileRequest.Operation.LIST, path).setAfterName(after).build())
        stream.finishWriting()
        reply(stream).also { stream.expectEnd() }
    }

    suspend fun upload(
        resolver: ContentResolver,
        uri: Uri,
        cache: File,
        path: List<String>,
        progress: (Long, Long) -> Unit,
    ) = runInterruptible(Dispatchers.IO) {
        val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        } ?: throw IOException("无法读取文件名。")
        // A provider can omit or misreport the size. Stage the exact bytes to send.
        val temporary = File.createTempFile("krdesk-upload-", ".part", cache)
        try {
            val source = resolver.openInputStream(uri) ?: throw IOException("无法打开所选文件。")
            source.use { input -> temporary.outputStream().use { output -> input.copyTo(output, ServiceStream.CHUNK_SIZE) } }
            val size = temporary.length()
            transact { stream ->
                stream.send(request(FileRequest.Operation.UPLOAD, path + name).setSize(size).build())
                reply(stream)
                temporary.inputStream().use { input ->
                    val data = ByteArray(ServiceStream.CHUNK_SIZE)
                    var sent = 0L
                    progress(sent, size)
                    while (sent < size) {
                        val count = input.read(data)
                        if (count < 0) throw IOException("本地文件读取不完整。")
                        stream.output.write(data, 0, count)
                        sent += count
                        progress(sent, size)
                    }
                }
                stream.finishWriting()
                reply(stream)
                stream.expectEnd()
            }
        } finally {
            temporary.delete()
        }
    }

    suspend fun download(path: List<String>, temporary: File, progress: (Long, Long) -> Unit) = useStream { stream ->
        stream.send(request(FileRequest.Operation.DOWNLOAD, path).build())
        stream.finishWriting()
        val metadata = reply(stream)
        if (!metadata.hasSize() || metadata.size < 0) throw IOException("远程端返回了无效的文件大小。")
        val data = ByteArray(ServiceStream.CHUNK_SIZE)
        temporary.outputStream().use { output ->
            var received = 0L
            progress(received, metadata.size)
            while (received < metadata.size) {
                val count = minOf(data.size.toLong(), metadata.size - received).toInt()
                stream.input.readFully(data, 0, count)
                output.write(data, 0, count)
                received += count
                progress(received, metadata.size)
            }
        }
        stream.expectEnd()
    }

    private suspend fun <T> useStream(operation: (ServiceStream) -> T): T =
        runInterruptible(Dispatchers.IO) { transact(operation) }

    private fun <T> transact(operation: (ServiceStream) -> T): T {
        val stream = connection.openService(Service.SERVICE_FILES)
        try {
            return operation(stream)
        } catch (failure: Throwable) {
            stream.abort()
            throw failure
        }
    }

    private fun request(operation: FileRequest.Operation, path: List<String>) =
        FileRequest.newBuilder().setOperation(operation).addAllPath(path)

    private fun reply(stream: ServiceStream): FileResponse {
        val reply = FileResponse.parseFrom(stream.receive())
        if (reply.status != FileResponse.Status.OK) throw IOException(when (reply.status) {
            FileResponse.Status.INVALID_REQUEST -> "文件路径或请求无效。"
            FileResponse.Status.NOT_FOUND -> "远程文件或文件夹已移动，或无法读取。"
            FileResponse.Status.ALREADY_EXISTS -> "远程目录中已有同名文件。"
            FileResponse.Status.UNAVAILABLE -> "对方的共享文件夹暂不可用。"
            FileResponse.Status.IO_ERROR -> "对方无法写入共享文件夹。"
            else -> "远程端返回了无效的文件传输应答。"
        })
        return reply
    }
}
