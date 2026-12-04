package com.klrotech.krdesk.ui.files

import android.text.format.Formatter
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.klrotech.krdesk.files.FileTransferClient
import com.klrotech.krdesk.protocol.protobuf.FileEntry
import com.klrotech.krdesk.ui.components.HomeHeading
import java.io.File
import java.io.IOException
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.theme.MiuixTheme

@Composable
internal fun FileBrowser(
    client: FileTransferClient?,
    connectionStatus: String,
    choosingDocument: (Boolean) -> Unit,
    disconnect: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val colors = MiuixTheme.colorScheme
    var path by remember(client) { mutableStateOf(emptyList<String>()) }
    var entries by remember(client) { mutableStateOf(emptyList<FileEntry>()) }
    var cursor by remember(client) { mutableStateOf("") }
    var job by remember { mutableStateOf<Job?>(null) }
    var status by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    var percentage by remember { mutableIntStateOf(-1) }
    var stagedDownload by remember { mutableStateOf<File?>(null) }
    var pickerOpen by remember { mutableStateOf(false) }

    fun run(label: String, work: suspend ((Long, Long) -> Unit) -> Unit) {
        if (job != null) return
        status = label
        error = null
        percentage = -1
        val reported = AtomicInteger(-1)
        job = scope.launch {
            try {
                work { done, size ->
                    val next = if (size == 0L) 100 else (100.0 * done / size).toInt()
                    if (reported.getAndSet(next) != next) {
                        val current = coroutineContext[Job]
                        scope.launch { if (job === current) percentage = next }
                    }
                }
            } catch (cancelled: CancellationException) {
                status = ""
                throw cancelled
            } catch (failure: Exception) {
                status = ""
                error = failure.localizedMessage ?: "文件操作失败。"
            } finally {
                job = null
            }
        }
    }

    suspend fun load(folder: List<String>, after: String = "") {
        val page = client?.list(folder, after) ?: return
        path = folder
        entries = (if (after.isEmpty()) emptyList() else entries) + page.entriesList
        cursor = page.nextPage
    }

    fun picker(active: Boolean) {
        pickerOpen = active
        choosingDocument(active)
    }

    val uploadPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        picker(false)
        if (client != null && uri != null) {
            run("正在准备上传…") { report ->
                client.upload(context.contentResolver, uri, context.cacheDir, path, report)
                status = "上传完成"
                load(path)
            }
        }
    }
    val savePicker = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { uri ->
        picker(false)
        val source = stagedDownload
        stagedDownload = null
        if (source != null) {
            if (uri == null) {
                source.delete()
                status = ""
            } else {
                run("正在保存…") {
                    try {
                        runInterruptible(Dispatchers.IO) {
                            val output = context.contentResolver.openOutputStream(uri, "w")
                                ?: throw IOException("无法打开目标文件。")
                            output.use { destination -> source.inputStream().use { it.copyTo(destination) } }
                        }
                        status = "下载完成"
                    } finally {
                        source.delete()
                    }
                }
            }
        }
    }

    fun download(entry: FileEntry) {
        if (client == null) return
        run("正在下载 ${entry.name}…") { report ->
            val destination = File.createTempFile("krdesk-download-", ".part", context.cacheDir)
            try {
                client.download(path + entry.name, destination, report)
                status = "请选择保存位置"
                stagedDownload = destination
                picker(true)
                try {
                    savePicker.launch(entry.name)
                } catch (failure: Exception) {
                    stagedDownload = null
                    picker(false)
                    throw failure
                }
            } finally {
                if (stagedDownload !== destination) destination.delete()
            }
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            stagedDownload?.delete()
            choosingDocument(false)
        }
    }
    LaunchedEffect(client) {
        if (client != null) run("正在读取文件夹…") { load(emptyList()); status = "" }
    }

    val ready = client != null && job == null && !pickerOpen
    Column(
        Modifier.fillMaxSize().safeDrawingPadding().padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.weight(1f)) { HomeHeading("文件传输") }
            Button(onClick = disconnect) { Text("断开连接") }
        }
        if (client == null) {
            Text(connectionStatus, color = colors.onSurfaceSecondary)
        } else {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(enabled = ready && path.isNotEmpty(), onClick = {
                    run("正在读取文件夹…") { load(path.dropLast(1)); status = "" }
                }) { Text("上一级") }
                Button(enabled = ready, onClick = {
                    run("正在读取文件夹…") { load(path); status = "" }
                }) { Text("刷新") }
                Button(enabled = ready, onClick = {
                    picker(true)
                    try {
                        uploadPicker.launch(arrayOf("*/*"))
                    } catch (failure: Exception) {
                        picker(false)
                        error = failure.localizedMessage ?: "无法打开系统文件选择器。"
                    }
                }) { Text("上传文件") }
            }
            Text(path.joinToString(" / ").ifEmpty { "共享文件夹" }, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (status.isNotEmpty()) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(if (job != null && percentage >= 0) "$status $percentage%" else status, Modifier.weight(1f))
                    if (job != null) Button(onClick = { job?.cancel() }) { Text("取消") }
                }
            }
            error?.let { Text(it, color = colors.error) }
            LazyColumn(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                if (entries.isEmpty() && ready && error == null) {
                    item { Text("文件夹为空", color = colors.onSurfaceSecondary) }
                }
                items(entries) { entry ->
                    Card(Modifier.fillMaxWidth()) {
                        Row(Modifier.padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                            Column(Modifier.weight(1f).padding(end = 8.dp)) {
                                Text(entry.name, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                Text(if (entry.directory) "文件夹" else Formatter.formatFileSize(context, entry.size.coerceAtLeast(0)),
                                    color = colors.onSurfaceSecondary)
                            }
                            Button(enabled = ready, onClick = {
                                if (entry.directory) run("正在读取文件夹…") { load(path + entry.name); status = "" }
                                else download(entry)
                            }) { Text(if (entry.directory) "打开" else "下载") }
                        }
                    }
                }
                if (cursor.isNotEmpty()) item {
                    Button(enabled = ready, onClick = {
                        run("正在读取文件夹…") { load(path, cursor); status = "" }
                    }) { Text("加载更多") }
                }
            }
        }
    }
}
