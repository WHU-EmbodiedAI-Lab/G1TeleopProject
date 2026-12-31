import SwiftUI
import UniformTypeIdentifiers

private struct DiagnosticReport: FileDocument, Transferable {
    static var readableContentTypes: [UTType] { [.plainText] }
    let text: String
    init(_ text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { Data($0.text.utf8) }
            .suggestedFileName("G1-Teleop.log.txt")
    }
}

struct DiagnosticControls: View {
    @State private var report: DiagnosticReport?
    @State private var excerpt = ""
    @State private var message = ""
    @State private var busy = false
    @State private var exporting = false
    @State private var clearing = false
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自动保留最近约 2 MB，包含操作、连接、追踪统计和机载响应。不保存画面或手部坐标。")
                .foregroundStyle(.secondary).font(.callout)
            HStack {
                Button { Task { await refresh() } } label: {
                    Label(report == nil ? "生成日志" : "刷新日志", systemImage: "arrow.clockwise")
                }
                if let report {
                    ShareLink(item: report, preview: SharePreview("G1 遥操作诊断日志")) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                    Button("存到文件") { exporting = true }
                }
                Spacer()
                Button(role: .destructive) { clearing = true } label: {
                    Label("清空", systemImage: "trash").labelStyle(.iconOnly)
                }
            }
            .disabled(busy)
            if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary) }
            if !excerpt.isEmpty {
                DisclosureGroup("查看最近事件", isExpanded: $expanded) {
                    ScrollView {
                        Text(excerpt).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 210)
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: report, contentType: .plainText,
                      defaultFilename: "G1-Teleop") { result in
            if case .failure = result { message = "导出失败，请检查文件夹权限和剩余空间。" }
        }
        .confirmationDialog("清空本机全部诊断日志？", isPresented: $clearing, titleVisibility: .visible) {
            Button("清空日志", role: .destructive) { Task { await refresh(clear: true) } }
        }
    }

    @MainActor private func refresh(clear: Bool = false) async {
        busy = true
        defer { busy = false }
        report = nil
        excerpt = ""
        do {
            let text = try await TeleopDiagnostics.store.snapshot(clear: clear)
            if clear { message = "已清空。后续操作会继续记录。"; return }
            guard !text.isEmpty else { message = "暂无日志。"; return }
            report = DiagnosticReport(text)
            excerpt = text.suffix(12_000).split(separator: "\n").suffix(18).reversed().joined(separator: "\n\n")
            message = "已生成截至 \(Date().formatted(date: .omitted, time: .standard)) 的快照。复现新问题后请刷新。"
        } catch {
            message = "日志操作失败（\((error as NSError).code)），请检查剩余空间。"
        }
    }
}
