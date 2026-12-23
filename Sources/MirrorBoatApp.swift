import SwiftUI
import AppKit
import Darwin

// Assumptions:
// 1. Authentication is already configured in ossutil; this app never reads or stores AK/SK.
// 2. The app targets large single-file uploads and uses stable 64 MiB multipart chunks.
// 3. Existing multipart tasks are monitored but never deleted automatically.

@main
struct MirrorBoatApp: App {
    @StateObject private var controller = UploadController()

    var body: some Scene {
        WindowGroup("镜舟 · 大文件上传器") {
            ContentView()
                .environmentObject(controller)
                .frame(minWidth: 980, minHeight: 700)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 760)
    }
}

enum AppTheme: String, CaseIterable, Identifiable {
    case cloud = "云白"
    case ocean = "深海"
    case sand = "沙金"

    var id: String { rawValue }

    var background: Color {
        switch self {
        case .cloud: return Color(hex: 0xF2F1EC)
        case .ocean: return Color(hex: 0x101820)
        case .sand: return Color(hex: 0xEAE1D3)
        }
    }

    var panel: Color {
        switch self {
        case .cloud: return Color(hex: 0xFCFBF7)
        case .ocean: return Color(hex: 0x17232D)
        case .sand: return Color(hex: 0xF7F1E8)
        }
    }

    var raised: Color {
        switch self {
        case .cloud: return Color.white
        case .ocean: return Color(hex: 0x1D2C37)
        case .sand: return Color(hex: 0xFFF9EF)
        }
    }

    var text: Color {
        switch self {
        case .cloud: return Color(hex: 0x17211E)
        case .ocean: return Color(hex: 0xE9F0EF)
        case .sand: return Color(hex: 0x2B241C)
        }
    }

    var secondary: Color {
        switch self {
        case .cloud: return Color(hex: 0x66706C)
        case .ocean: return Color(hex: 0x91A5AE)
        case .sand: return Color(hex: 0x75685A)
        }
    }

    var accent: Color {
        switch self {
        case .cloud: return Color(hex: 0x176B57)
        case .ocean: return Color(hex: 0x45C39F)
        case .sand: return Color(hex: 0xA64B2A)
        }
    }

    var line: Color {
        switch self {
        case .cloud: return Color.black.opacity(0.09)
        case .ocean: return Color.white.opacity(0.10)
        case .sand: return Color.black.opacity(0.10)
        }
    }
}

extension Color {
    init(hex: UInt, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xff) / 255,
            green: Double((hex >> 8) & 0xff) / 255,
            blue: Double(hex & 0xff) / 255,
            opacity: alpha
        )
    }
}

enum UploadState: Equatable {
    case idle
    case checking
    case uploading
    case paused
    case completed
    case failed(String)

    var title: String {
        switch self {
        case .idle: return "待开始"
        case .checking: return "正在核对"
        case .uploading: return "正在上传"
        case .paused: return "已暂停"
        case .completed: return "上传完成"
        case .failed: return "需要处理"
        }
    }
}

final class UploadController: ObservableObject {
    @Published var sourcePath = ""
    @Published var targetPath = ""
    @Published var state: UploadState = .idle
    @Published var totalBytes: Int64 = 0
    @Published var uploadedBytes: Int64 = 0
    @Published var speedBytesPerSecond: Double = 0
    @Published var etaSeconds: Double?
    @Published var partCount = 0
    @Published var multipartIDs: [String] = []
    @Published var selectedUploadID = ""
    @Published var logs: [String] = []
    @Published var ossutilPath = ""
    @Published var isProcessRunning = false
    @Published var lastChecked: Date?
    @Published var remoteFinalSize: Int64?

    private var uploadProcess: Process?
    private var timer: Timer?
    private var isPolling = false
    private var lastSampleBytes: Int64 = 0
    private var lastSampleDate = Date()
    private let workQueue = DispatchQueue(label: "mirrorboat.ossutil", qos: .utility)

    init() {
        ossutilPath = Self.findOssutil()
        refreshLocalFile()
        appendLog("应用已启动；不会读取或保存AccessKey。")
        if ossutilPath.isEmpty {
            state = .failed("未找到 ossutil")
            appendLog("未找到ossutil，请先安装阿里云官方命令行工具。")
        } else {
            appendLog("已找到ossutil：\(ossutilPath)")
        }
        startMonitor()
    }

    deinit {
        timer?.invalidate()
    }

    var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(uploadedBytes) / Double(totalBytes), 0), 1)
    }

    var statusDetail: String {
        switch state {
        case .idle:
            return multipartIDs.isEmpty ? "选择文件并检查目标" : "发现未完成的分片任务"
        case .checking:
            return "正在读取OSS分片状态"
        case .uploading:
            return uploadedBytes == 0 ? "等待第一块64MB分片完成" : "分片上传与断点记录均已开启"
        case .paused:
            return "再次开始会使用应用断点目录续传"
        case .completed:
            return "OSS已生成完整对象"
        case .failed(let message):
            return message
        }
    }

    func chooseSource() {
        let panel = NSOpenPanel()
        panel.title = "选择要上传的大文件"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            sourcePath = url.path
            refreshLocalFile()
            appendLog("已选择：\(url.lastPathComponent)")
            refreshRemote()
        }
    }

    func refreshLocalFile() {
        guard !sourcePath.isEmpty else {
            totalBytes = 0
            return
        }
        // FileManager.attributesOfItem may block on extended-attribute reads for
        // large files on some USB ExFAT volumes. POSIX stat reads only metadata.
        var info = Darwin.stat()
        let result = sourcePath.withCString { Darwin.lstat($0, &info) }
        totalBytes = result == 0 ? Int64(info.st_size) : 0
    }

    func startUpload() {
        guard !isProcessRunning else { return }
        refreshLocalFile()
        guard !ossutilPath.isEmpty else {
            state = .failed("未找到ossutil")
            return
        }
        guard totalBytes > 0, FileManager.default.fileExists(atPath: sourcePath) else {
            state = .failed("源文件不存在")
            appendLog("无法开始：源文件不存在。")
            return
        }
        guard targetPath.hasPrefix("oss://"), targetPath.split(separator: "/").count >= 3 else {
            state = .failed("OSS目标格式不正确")
            appendLog("目标应类似 oss://bucket/path/file.vmdk")
            return
        }
        if let remoteFinalSize, remoteFinalSize > 0 {
            if remoteFinalSize == totalBytes {
                state = .completed
                appendLog("OSS中已经存在大小一致的完整对象，无需重复上传。")
            } else {
                state = .failed("OSS中已有同名对象，请更换目标名称")
                appendLog("为避免覆盖，未启动上传：OSS同名对象大小与本地不一致。")
            }
            return
        }

        let checkpoint = checkpointDirectory()
        do {
            try FileManager.default.createDirectory(atPath: checkpoint, withIntermediateDirectories: true)
        } catch {
            state = .failed("无法创建断点目录")
            appendLog("断点目录创建失败：\(error.localizedDescription)")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ossutilPath)
        process.arguments = [
            "cp", sourcePath, targetPath,
            "--checkpoint-dir=\(checkpoint)",
            "--bigfile-threshold=104857600",
            "--part-size=67108864",
            "--parallel=4"
        ]
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        process.standardInput = FileHandle.nullDevice

        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async { self?.consumeProcessOutput(text) }
        }
        error.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async { self?.consumeProcessOutput(text) }
        }

        process.terminationHandler = { [weak self] task in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isProcessRunning = false
                self.uploadProcess = nil
                output.fileHandleForReading.readabilityHandler = nil
                error.fileHandleForReading.readabilityHandler = nil
                if task.terminationStatus == 0 {
                    self.appendLog("上传进程已正常结束，正在核对完整对象。")
                } else if self.state == .paused {
                    self.appendLog("上传已暂停；分片和断点记录会保留。")
                } else {
                    self.state = .failed("上传进程退出，代码 \(task.terminationStatus)")
                    self.appendLog("上传进程异常结束，退出代码：\(task.terminationStatus)")
                }
                self.refreshRemote()
            }
        }

        do {
            try process.run()
            uploadProcess = process
            isProcessRunning = true
            state = .uploading
            lastSampleBytes = uploadedBytes
            lastSampleDate = Date()
            appendLog("开始上传：64MB分片，4路并发，已启用断点续传。")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.refreshRemote() }
        } catch {
            state = .failed("无法启动ossutil")
            appendLog("启动失败：\(error.localizedDescription)")
        }
    }

    func pauseUpload() {
        guard let process = uploadProcess, process.isRunning else { return }
        state = .paused
        process.interrupt()
        appendLog("正在安全暂停上传进程……")
    }

    func revealSource() {
        guard FileManager.default.fileExists(atPath: sourcePath) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: sourcePath)])
    }

    func refreshRemote() {
        guard !isPolling, !ossutilPath.isEmpty, targetPath.hasPrefix("oss://") else { return }
        isPolling = true
        if lastChecked == nil && !isProcessRunning && state != .paused && state != .completed { state = .checking }
        let object = targetPath
        let executable = ossutilPath
        let knownTotal = totalBytes

        workQueue.async { [weak self] in
            guard let self else { return }
            let finalOutput = Self.run(executable, ["ls", object])
            let finalSize = Self.parseFinalObjectSize(finalOutput, object: object)
            let multipartOutput = Self.run(executable, ["ls", object, "-m"])
            let ids = Self.parseUploadIDs(multipartOutput)

            var bestBytes: Int64 = 0
            var bestCount = 0
            var bestID = ""
            for id in ids {
                let partsOutput = Self.run(executable, ["listpart", object, id])
                let result = Self.parseParts(partsOutput)
                if result.bytes >= bestBytes {
                    bestBytes = result.bytes
                    bestCount = result.count
                    bestID = id
                }
            }

            DispatchQueue.main.async {
                self.isPolling = false
                self.multipartIDs = ids
                self.selectedUploadID = bestID
                self.partCount = bestCount
                self.lastChecked = Date()
                self.remoteFinalSize = finalSize

                if let finalSize, finalSize > 0, knownTotal == 0 || finalSize == knownTotal {
                    self.uploadedBytes = finalSize
                    self.speedBytesPerSecond = 0
                    self.etaSeconds = 0
                    self.state = .completed
                    return
                }

                self.updateSpeed(using: bestBytes)
                self.uploadedBytes = self.isProcessRunning ? max(self.uploadedBytes, bestBytes) : bestBytes
                if self.isProcessRunning {
                    self.state = .uploading
                } else if self.state != .paused {
                    self.state = ids.isEmpty ? .idle : .idle
                }
            }
        }
    }

    private func updateSpeed(using bytes: Int64) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastSampleDate)
        if elapsed >= 1 {
            let delta = bytes - lastSampleBytes
            let instant = delta > 0 ? Double(delta) / elapsed : 0
            if instant > 0 {
                speedBytesPerSecond = speedBytesPerSecond == 0 ? instant : (speedBytesPerSecond * 0.55 + instant * 0.45)
            } else if !isProcessRunning {
                speedBytesPerSecond = 0
            }
            if speedBytesPerSecond > 0, totalBytes > bytes {
                etaSeconds = Double(totalBytes - bytes) / speedBytesPerSecond
            } else {
                etaSeconds = nil
            }
            lastSampleBytes = bytes
            lastSampleDate = now
        }
    }

    private func consumeProcessOutput(_ text: String) {
        let cleaned = text
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        for line in cleaned.suffix(6) {
            appendLog(line)
            if let percent = Self.parsePercent(line), totalBytes > 0 {
                let estimated = Int64(Double(totalBytes) * percent / 100)
                if estimated > uploadedBytes { uploadedBytes = estimated }
            }
        }
    }

    private func startMonitor() {
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.refreshRemote()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.refreshRemote() }
    }

    private func checkpointDirectory() -> String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let safeName = String(targetPath.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" })
        return base.appendingPathComponent("MirrorBoat/checkpoints/\(safeName)").path
    }

    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        logs.append("\(formatter.string(from: Date()))  \(message)")
        if logs.count > 160 { logs.removeFirst(logs.count - 160) }
    }

    private static func findOssutil() -> String {
        let candidates = ["/usr/local/bin/ossutil", "/opt/homebrew/bin/ossutil", "/usr/bin/ossutil"]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) ?? ""
    }

    private static func run(_ executable: String, _ arguments: [String]) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        task.standardInput = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return "ERROR \(error.localizedDescription)"
        }
    }

    private static func parseUploadIDs(_ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "\\b[A-F0-9]{32}\\b") else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let swiftRange = Range(match.range, in: text) else { return nil }
            return String(text[swiftRange])
        }
    }

    private static func parseParts(_ text: String) -> (bytes: Int64, count: Int) {
        var bytes: Int64 = 0
        var count = 0
        for line in text.split(separator: "\n") {
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard tokens.count >= 2, Int(tokens[0]) != nil else { continue }
            let numbers = tokens.compactMap { Int64($0) }
            guard let size = numbers.last, size > 0 else { continue }
            bytes += size
            count += 1
        }
        return (bytes, count)
    }

    private static func parseFinalObjectSize(_ text: String, object: String) -> Int64? {
        for line in text.split(separator: "\n") where line.contains(object) {
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            // ossutil 1.x prints date/time fields before Size(B). Selecting the
            // largest integer avoids mistaking the year or timezone for size.
            let values = tokens.compactMap { Int64($0) }.filter { $0 > 0 }
            if let size = values.max() { return size }
        }
        return nil
    }

    private static func parsePercent(_ text: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: "([0-9]+(?:\\.[0-9]+)?)%") else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let valueRange = Range(match.range(at: 1), in: text) else { return nil }
        return Double(text[valueRange])
    }
}

struct ContentView: View {
    @EnvironmentObject private var controller: UploadController
    @AppStorage("mirrorboat.theme") private var themeRaw = AppTheme.cloud.rawValue

    private var theme: AppTheme { AppTheme(rawValue: themeRaw) ?? .cloud }

    var body: some View {
        ZStack {
            theme.background.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                ScrollView {
                    VStack(spacing: 18) {
                        heroPanel
                        pathPanel
                        metricGrid
                        activityPanel
                    }
                    .padding(24)
                }
            }
        }
        .foregroundStyle(theme.text)
        .preferredColorScheme(theme == .ocean ? .dark : .light)
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("镜舟")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                Text("大文件上传器 · 本地运行")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.secondary)
            }
            Spacer()
            HStack(spacing: 4) {
                ForEach(AppTheme.allCases) { item in
                    Button(item.rawValue) { themeRaw = item.rawValue }
                        .buttonStyle(ThemeButtonStyle(active: item == theme, theme: theme))
                }
            }
            .padding(4)
            .background(theme.panel)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            Button {
                controller.refreshRemote()
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .buttonStyle(SecondaryButtonStyle(theme: theme))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(theme.background.opacity(0.96))
        .overlay(alignment: .bottom) { Rectangle().fill(theme.line).frame(height: 1) }
    }

    private var heroPanel: some View {
        HStack(spacing: 28) {
            ZStack {
                Circle()
                    .stroke(theme.line, lineWidth: 12)
                Circle()
                    .trim(from: 0, to: max(controller.progress, 0.006))
                    .stroke(theme.accent, style: StrokeStyle(lineWidth: 12, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 2) {
                    Text(percentText)
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("完成")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.secondary)
                }
            }
            .frame(width: 154, height: 154)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 9) {
                    Circle().fill(statusColor).frame(width: 9, height: 9)
                    Text(controller.state.title)
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                }
                Text(controller.statusDetail)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondary)
                Text("\(ByteCountFormatter.string(fromByteCount: controller.uploadedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: controller.totalBytes, countStyle: .file))")
                    .font(.system(size: 15, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.text.opacity(0.86))
                HStack(spacing: 10) {
                    if controller.isProcessRunning {
                        Button { controller.pauseUpload() } label: {
                            Label("暂停", systemImage: "pause.fill")
                        }
                        .buttonStyle(PrimaryButtonStyle(theme: theme))
                    } else {
                        Button { controller.startUpload() } label: {
                            Label(controller.state == .paused ? "继续上传" : "开始上传", systemImage: "arrow.up.circle.fill")
                        }
                        .buttonStyle(PrimaryButtonStyle(theme: theme))
                        .disabled(controller.ossutilPath.isEmpty || controller.state == .completed)
                    }
                    Button { controller.revealSource() } label: {
                        Label("显示源文件", systemImage: "folder")
                    }
                    .buttonStyle(SecondaryButtonStyle(theme: theme))
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 8) {
                Text("安全边界")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(theme.secondary)
                Label("复用本机ossutil配置", systemImage: "checkmark")
                Label("不保存AccessKey", systemImage: "checkmark")
                Label("不自动删除分片", systemImage: "checkmark")
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(theme.secondary)
        }
        .padding(26)
        .background(theme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).stroke(theme.line, lineWidth: 1) }
    }

    private var pathPanel: some View {
        VStack(spacing: 0) {
            PathRow(title: "本地文件", systemImage: "externaldrive", value: $controller.sourcePath, theme: theme) {
                controller.chooseSource()
            }
            Rectangle().fill(theme.line).frame(height: 1).padding(.leading, 48)
            PathRow(title: "OSS目标", systemImage: "shippingbox", value: $controller.targetPath, theme: theme) {
                controller.refreshRemote()
            }
        }
        .background(theme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).stroke(theme.line, lineWidth: 1) }
    }

    private var metricGrid: some View {
        HStack(spacing: 12) {
            MetricCard(label: "实时速度", value: speedText, note: controller.speedBytesPerSecond > 0 ? "按已完成分片估算" : "等待分片完成", theme: theme)
            MetricCard(label: "预计剩余", value: etaText, note: "网络波动会动态修正", theme: theme)
            MetricCard(label: "已完成分片", value: "\(controller.partCount)", note: "固定64MB / 分片", theme: theme)
            MetricCard(label: "遗留任务", value: "\(controller.multipartIDs.count)", note: controller.multipartIDs.count > 1 ? "完成后可清理旧任务" : "不自动删除", theme: theme)
        }
    }

    private var activityPanel: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("任务信息")
                        .font(.system(size: 14, weight: .bold))
                    Spacer()
                    if let checked = controller.lastChecked {
                        Text("最近核对 \(checked.formatted(date: .omitted, time: .standard))")
                            .font(.system(size: 11))
                            .foregroundStyle(theme.secondary)
                    }
                }
                InfoLine(label: "活动UploadID", value: controller.selectedUploadID.isEmpty ? "尚未发现" : controller.selectedUploadID, theme: theme)
                InfoLine(label: "ossutil", value: controller.ossutilPath.isEmpty ? "未安装" : controller.ossutilPath, theme: theme)
                InfoLine(label: "进程状态", value: controller.isProcessRunning ? "由本应用管理" : "仅监控远端", theme: theme)
                Text("提示：普通OSS文件列表在分片合并前不会出现最终文件；本工具直接读取Multipart Upload和Part信息。")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)

            Rectangle().fill(theme.line).frame(width: 1)

            VStack(alignment: .leading, spacing: 10) {
                Text("运行日志")
                    .font(.system(size: 14, weight: .bold))
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(controller.logs.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(theme.secondary)
                                    .textSelection(.enabled)
                                    .id(index)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: controller.logs.count) { newValue in
                        if newValue > 0 { proxy.scrollTo(newValue - 1, anchor: .bottom) }
                    }
                }
                .frame(height: 142)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
        }
        .background(theme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).stroke(theme.line, lineWidth: 1) }
    }

    private var percentText: String { String(format: "%.1f%%", controller.progress * 100) }
    private var speedText: String {
        guard controller.speedBytesPerSecond > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(controller.speedBytesPerSecond), countStyle: .file) + "/s"
    }
    private var etaText: String {
        guard let seconds = controller.etaSeconds, seconds.isFinite, seconds > 0 else { return "—" }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds > 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds) ?? "—"
    }
    private var statusColor: Color {
        switch controller.state {
        case .completed: return Color(hex: 0x2D9D63)
        case .uploading: return theme.accent
        case .failed: return Color(hex: 0xC84D3D)
        case .paused: return Color(hex: 0xC58A23)
        default: return theme.secondary
        }
    }
}

struct PathRow: View {
    let title: String
    let systemImage: String
    @Binding var value: String
    let theme: AppTheme
    let action: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .foregroundStyle(theme.accent)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 11, weight: .bold)).foregroundStyle(theme.secondary)
                TextField(title, text: $value)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(theme.text)
            }
            Button(title == "本地文件" ? "选择" : "核对", action: action)
                .buttonStyle(SecondaryButtonStyle(theme: theme))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}

struct MetricCard: View {
    let label: String
    let value: String
    let note: String
    let theme: AppTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.system(size: 11, weight: .bold)).foregroundStyle(theme.secondary)
            Text(value).font(.system(size: 23, weight: .semibold, design: .rounded)).monospacedDigit()
            Text(note).font(.system(size: 10)).foregroundStyle(theme.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(theme.raised)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).stroke(theme.line, lineWidth: 1) }
    }
}

struct InfoLine: View {
    let label: String
    let value: String
    let theme: AppTheme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.secondary)
                .frame(width: 86, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    let theme: AppTheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            .foregroundStyle(Color.white)
            .background(theme.accent.opacity(configuration.isPressed ? 0.76 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 9))
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    let theme: AppTheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .foregroundStyle(theme.text)
            .background(theme.raised.opacity(configuration.isPressed ? 0.72 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).stroke(theme.line, lineWidth: 1) }
    }
}

struct ThemeButtonStyle: ButtonStyle {
    let active: Bool
    let theme: AppTheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: active ? .bold : .medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .foregroundStyle(active ? Color.white : theme.secondary)
            .background(active ? theme.accent : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
