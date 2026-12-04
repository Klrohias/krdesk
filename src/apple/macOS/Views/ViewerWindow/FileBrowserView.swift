import AppKit
import KRDeskCore
import SwiftUI

struct FileBrowserView: View {
    let client: FileTransferClient
    @State private var path: [String] = []
    @State private var entries: [KRFiles_FileEntry] = []
    @State private var cursor = ""
    @State private var activePanel: NSSavePanel?
    @State private var operation: Task<Void, Never>?
    @State private var operationID: UUID?
    @State private var status = ""
    @State private var failure: String?
    @State private var progress: Double?

    private var busy: Bool { operation != nil || activePanel != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("上一级", systemImage: "chevron.up") { browse(Array(path.dropLast())) }
                    .disabled(path.isEmpty || busy)
                Text(path.isEmpty ? "共享文件夹" : path.joined(separator: " / "))
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer()
                Button("刷新", systemImage: "arrow.clockwise") { browse(path) }
                    .disabled(busy)
                Button("上传文件…", systemImage: "arrow.up.circle", action: chooseUpload)
                    .disabled(busy)
            }
            List {
                if entries.isEmpty, operation == nil, failure == nil {
                    Text("文件夹为空").foregroundStyle(.secondary)
                }
                ForEach(entries, id: \.name) { entry in
                    HStack {
                        Label(entry.name, systemImage: entry.directory ? "folder" : "doc")
                        Spacer()
                        if entry.directory {
                            Button("打开") { browse(path + [entry.name]) }
                        } else {
                            Text(Int64(clamping: entry.size), format: .byteCount(style: .file))
                                .foregroundStyle(.secondary)
                            Button("下载…") { chooseDownload(entry.name) }
                        }
                    }
                }
                if !cursor.isEmpty {
                    Button("加载更多") { browse(path, after: cursor) }
                }
            }
            .disabled(busy)
            if operation != nil {
                HStack {
                    Text(status)
                    if let progress {
                        ProgressView(value: progress).frame(maxWidth: 180)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                    Button("取消", action: cancel)
                }
            } else if let failure {
                Text(failure).foregroundStyle(.red).textSelection(.enabled)
            } else if !status.isEmpty {
                Text(status).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { browse(path) }
        .onDisappear {
            activePanel?.cancel(nil)
            cancel()
        }
    }

    private func browse(_ folder: [String], after: String = "") {
        run("正在读取文件夹…") { _ in
            let page = try await client.list(folder, after: after)
            try Task.checkCancellation()
            path = folder
            entries = (after.isEmpty ? [] : entries) + page.entries
            cursor = page.nextPage
            status = ""
        }
    }

    private func chooseUpload() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.prompt = "上传"
        activePanel = panel
        panel.begin { response in
            activePanel = nil
            guard response == .OK, let url = panel.url else { return }
            run("正在上传 \(url.lastPathComponent)…") { report in
                try await client.upload(url, into: path, progress: report)
                status = "上传完成"
                let page = try await client.list(path)
                try Task.checkCancellation()
                entries = page.entries
                cursor = page.nextPage
            }
        }
    }

    private func chooseDownload(_ name: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.prompt = "下载"
        activePanel = panel
        panel.begin { response in
            activePanel = nil
            guard response == .OK, let url = panel.url else { return }
            run("正在下载 \(name)…") { report in
                try await client.download(path + [name], to: url, progress: report)
                status = "已保存到 \(url.path)"
            }
        }
    }

    private func run(_ label: String, work: @escaping (FileTransferClient.Progress) async throws -> Void) {
        guard operation == nil else { return }
        let id = UUID()
        operationID = id
        status = label
        failure = nil
        progress = nil
        operation = Task {
            do {
                try await work { current, total in
                    Task { @MainActor in
                        guard operationID == id else { return }
                        progress = total == 0 ? 1 : Double(current) / Double(total)
                    }
                }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
            if operationID == id {
                operationID = nil
                operation = nil
            }
        }
    }

    private func cancel() {
        operation?.cancel()
        operation = nil
        operationID = nil
        status = ""
    }
}
