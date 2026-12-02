import SwiftUI
import UIKit
import UniformTypeIdentifiers
#if SWIFT_PACKAGE
import LegadoCore
#endif

// 章节标题「可视化设计器」（参考应用 1:1）：顶部「取消 · 浅色设计器 · 应用」、撤销 / 重做、画布（点选元素、蓝色选择框），
// 底部四个标签：元素（添加元素、图层：显示 / 锁定 / 排序）、样式（选中元素或画布的属性）、资源（相册 / 文件图片）、
// 源码（CSS + HTML，改完「同步到画布」）。

struct ReaderTitleDesignerView: View {
    let config: ReaderTitleStyleConfig
    let dark: Bool
    let foreground: UIColor
    let background: UIColor
    let fontSize: CGFloat
    let fontPath: String
    let onApply: (ReaderTitleTemplate) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: ReaderTitleTemplate
    @State private var history: [ReaderTitleTemplate] = []
    @State private var future: [ReaderTitleTemplate] = []
    @State private var selectedID: String? = nil
    @State private var tab = 0
    @State private var cssText = ""
    @State private var htmlText = ""
    @State private var codeMessage: String? = nil
    @State private var assets: [String] = ReaderTitleStyleStore.assetNames()
    @State private var showsPhotoPicker = false
    @State private var showsFilePicker = false
    @State private var assetMessage: String? = nil

    init(template: ReaderTitleTemplate, config: ReaderTitleStyleConfig, dark: Bool, foreground: UIColor,
         background: UIColor, fontSize: CGFloat, fontPath: String, onApply: @escaping (ReaderTitleTemplate) -> Void) {
        self.config = config
        self.dark = dark
        self.foreground = foreground
        self.background = background
        self.fontSize = fontSize
        self.fontPath = fontPath
        self.onApply = onApply
        _draft = State(initialValue: template)
        _selectedID = State(initialValue: template.elements.first { $0.kind == .chapterName }?.id)
    }

    private var selectedIndex: Int? {
        guard let selectedID else { return nil }
        return draft.elements.firstIndex { $0.id == selectedID }
    }

    private var selectedElement: ReaderTitleElement? { selectedIndex.map { draft.elements[$0] } }

    var body: some View {
        VStack(spacing: 0) {
            header
            canvas
            Capsule().fill(Color.secondary.opacity(0.3)).frame(width: 36, height: 4).padding(.vertical, 6)
            ScrollView {
                Group {
                    switch tab {
                    case 0: elementsTab
                    case 1: styleTab
                    case 2: assetsTab
                    default: codeTab
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            tabBar
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .onAppear { refreshCode() }
        .sheet(isPresented: $showsPhotoPicker) {
            ReadingPhotoPickerController { result in
                showsPhotoPicker = false
                if case .success(let data)? = result { addAsset(data, ext: "png") }
            }
        }
        .sheet(isPresented: $showsFilePicker) {
            ReaderTitleImageFilePicker { url in
                showsFilePicker = false
                guard let url else { return }
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) {
                    addAsset(data, ext: url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased())
                }
            }
        }
    }

    // MARK: 头部与画布

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold))
                        .frame(width: 40, height: 40).background(Circle().fill(Color.primary.opacity(0.06)))
                }
                Button("取消") { dismiss() }
                    .font(.system(size: 16, weight: .medium))
                    .padding(.horizontal, 14).frame(height: 40)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                Text("\(dark ? "深色" : "浅色")设计器").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("应用") {
                    onApply(draft)
                    dismiss()
                }
                .font(.system(size: 16, weight: .semibold))
                .padding(.horizontal, 16).frame(height: 40)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
                .accessibilityIdentifier("reader.titleDesigner.apply")
            }
            .buttonStyle(.plain)
            HStack {
                Button(action: undo) {
                    Image(systemName: "arrow.uturn.backward").frame(width: 34, height: 34)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                }
                .disabled(history.isEmpty)
                Spacer()
                Text("章节标题").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button(action: redo) {
                    Image(systemName: "arrow.uturn.forward").frame(width: 34, height: 34)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                }
                .disabled(future.isEmpty)
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(Color.primary)
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    private var canvas: some View {
        VStack(spacing: 6) {
            ReaderTitlePreviewView(template: draft, config: config, sampleTitle: "第一章 章节名",
                                   foreground: foreground, fontSize: fontSize, fontPath: fontPath,
                                   selectedID: selectedID) { id in
                selectedID = id
            }
            .frame(height: CGFloat(min(max(draft.canvasHeight, 60), 260)))
            .background(Color(uiColor: background))
            .overlay(Rectangle().strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1))
            .clipped()
            .padding(.horizontal, 14)
            .padding(.top, 14)
            Text(selectedElement?.kind.title ?? "画布")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity)
        .background(Color.secondary.opacity(0.1))
    }

    private var tabBar: some View {
        HStack {
            ForEach(Array(["元素", "样式", "资源", "源码"].enumerated()), id: \.offset) { index, title in
                Button {
                    if index == 3 { refreshCode() }
                    tab = index
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: ["square.grid.2x2", "drop", "photo", "chevron.left.forwardslash.chevron.right"][index])
                            .font(.system(size: 17))
                        Text(title).font(.system(size: 10))
                    }
                    .foregroundStyle(tab == index ? Color.accentColor : Color.secondary)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 4)
        .background(Color(uiColor: .secondarySystemBackground).opacity(0.6).ignoresSafeArea(edges: .bottom))
    }

    // MARK: 编辑

    private func mutate(recording: Bool = true, _ change: (inout ReaderTitleTemplate) -> Void) {
        if recording {
            history.append(draft)
            if history.count > 100 { history.removeFirst(history.count - 100) }
            future.removeAll()
        }
        change(&draft)
        refreshCode()
    }

    private func mutateSelected(recording: Bool = true, _ change: (inout ReaderTitleElement) -> Void) {
        guard let index = selectedIndex, !draft.elements[index].locked else { return }
        mutate(recording: recording) { change(&$0.elements[index]) }
    }

    private func undo() {
        guard let last = history.popLast() else { return }
        future.append(draft)
        draft = last
        refreshCode()
    }

    private func redo() {
        guard let next = future.popLast() else { return }
        history.append(draft)
        draft = next
        refreshCode()
    }

    private func refreshCode() {
        cssText = ReaderTitleCSS.css(draft)
        htmlText = ReaderTitleCSS.html(draft)
    }

    private func addElement(_ kind: ReaderTitleElementKind) {
        var element = ReaderTitleElement(kind: kind)
        if kind == .image, let first = assets.first { element.imageName = first }
        mutate { $0.elements.append(element) }
        selectedID = element.id
        tab = 1
    }

    private func addAsset(_ data: Data, ext: String) {
        do {
            let name = try ReaderTitleStyleStore.saveAsset(data, ext: ext)
            assets = ReaderTitleStyleStore.assetNames()
            assetMessage = "已添加图片"
            if let element = selectedElement, element.kind == .image {
                mutateSelected { $0.imageName = name }
            }
        } catch {
            assetMessage = "图片保存失败：\(error.localizedDescription)"
        }
    }

    // MARK: 元素

    private var elementsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("添加元素")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                ForEach(ReaderTitleElementKind.allCases) { kind in
                    Button { addElement(kind) } label: {
                        VStack(spacing: 6) {
                            Image(systemName: kind.icon).font(.system(size: 16)).foregroundStyle(Color.accentColor)
                            Text(kind.title).font(.system(size: 12)).foregroundStyle(Color.primary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 62)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack {
                sectionTitle("图层")
                Spacer()
                Button("画布") {
                    selectedID = nil
                    tab = 1
                }
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12).frame(height: 26)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
                .buttonStyle(.plain)
            }
            .padding(.top, 6)
            ForEach(Array(draft.elements.enumerated()), id: \.element.id) { index, element in
                layerRow(element, index: index)
            }
            if draft.elements.isEmpty {
                Text("还没有元素，点上面添加。").font(.system(size: 13)).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }

    private func layerRow(_ element: ReaderTitleElement, index: Int) -> some View {
        let selected = element.id == selectedID
        return HStack(spacing: 10) {
            Image(systemName: element.kind.icon)
                .font(.system(size: 12))
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color(uiColor: .systemBackground)))
            VStack(alignment: .leading, spacing: 2) {
                Text(element.layerTitle).font(.system(size: 14, weight: .medium)).lineLimit(1)
                Text("层 \(index + 1)").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                mutate { $0.elements[index].hidden.toggle() }
            } label: {
                Image(systemName: element.hidden ? "eye.slash" : "eye").font(.system(size: 14)).foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            Button {
                mutate { $0.elements[index].locked.toggle() }
            } label: {
                Image(systemName: element.locked ? "lock" : "lock.open").font(.system(size: 14)).foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 54)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture { selectedID = element.id }
        .contextMenu {
            Button {
                selectedID = element.id
                tab = 1
            } label: { Label("编辑样式", systemImage: "drop") }
            if index > 0 {
                Button { mutate { $0.elements.swapAt(index, index - 1) } } label: { Label("上移一层", systemImage: "arrow.up") }
            }
            if index < draft.elements.count - 1 {
                Button { mutate { $0.elements.swapAt(index, index + 1) } } label: { Label("下移一层", systemImage: "arrow.down") }
            }
            Button {
                var copy = element
                copy.id = "qr-" + UUID().uuidString.prefix(8).lowercased()
                mutate { $0.elements.insert(copy, at: index + 1) }
            } label: { Label("复制", systemImage: "plus.square.on.square") }
            Button(role: .destructive) {
                mutate { $0.elements.remove(at: index) }
                if selectedID == element.id { selectedID = nil }
            } label: { Label("删除", systemImage: "trash") }
        }
    }

    // MARK: 样式

    @ViewBuilder private var styleTab: some View {
        if let element = selectedElement {
            VStack(alignment: .leading, spacing: 10) {
                if element.locked {
                    Text("这个元素已锁定，在图层里解锁后才能修改。").font(.system(size: 12)).foregroundStyle(.orange)
                }
                if element.kind == .text {
                    sectionTitle("内容")
                    TextField("文字", text: Binding(
                        get: { element.text },
                        set: { value in mutateSelected(recording: false) { $0.text = value } }
                    ))
                    .padding(.horizontal, 12).frame(height: 40)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
                }
                sectionTitle("布局")
                pickerRow("对齐", value: element.align, options: [(0, "左"), (1, "居中"), (2, "右")]) { value in
                    mutateSelected { $0.align = value }
                }
                sliderRow("上边距", value: element.marginTop, range: 0...80, unit: "px") { value, recording in
                    mutateSelected(recording: recording) { $0.marginTop = value }
                }
                sliderRow("下边距", value: element.marginBottom, range: 0...80, unit: "px") { value, recording in
                    mutateSelected(recording: recording) { $0.marginBottom = value }
                }
                if element.kind.isTextual {
                    sectionTitle("文字")
                    sliderRow("字号", value: element.fontScale, range: 0.4...3, step: 0.02, unit: "em") { value, recording in
                        mutateSelected(recording: recording) { $0.fontScale = value }
                    }
                    pickerRow("字重", value: element.weight,
                              options: [(300, "细"), (400, "常规"), (500, "中"), (600, "半粗"), (700, "粗"), (900, "特粗")]) { value in
                        mutateSelected { $0.weight = value }
                    }
                    toggleRow("斜体", isOn: element.italic) { value in mutateSelected { $0.italic = value } }
                    sliderRow("字间距", value: element.letterSpacing, range: -2...20, step: 0.5, unit: "px") { value, recording in
                        mutateSelected(recording: recording) { $0.letterSpacing = value }
                    }
                    colorRow("颜色", hex: element.colorHex, fallback: foreground) { hex in mutateSelected { $0.colorHex = hex } }
                } else {
                    sectionTitle("尺寸")
                    sliderRow("宽度", value: element.width, range: 4...360, step: 1, unit: "px") { value, recording in
                        mutateSelected(recording: recording) { $0.width = value }
                    }
                    sliderRow(element.kind == .line || element.kind == .ornament ? "粗细" : "高度", value: element.height,
                              range: element.kind == .line || element.kind == .ornament ? 0.5...8 : 1...200,
                              step: 0.5, unit: "px") { value, recording in
                        mutateSelected(recording: recording) { $0.height = value }
                    }
                    if element.kind != .ornament {
                        sliderRow("圆角", value: element.cornerRadius, range: 0...40, step: 1, unit: "px") { value, recording in
                            mutateSelected(recording: recording) { $0.cornerRadius = value }
                        }
                    }
                    if element.kind == .block {
                        colorRow("色块颜色", hex: element.backgroundHex, fallback: foreground) { hex in mutateSelected { $0.backgroundHex = hex } }
                    } else if element.kind != .image {
                        colorRow("颜色", hex: element.colorHex, fallback: foreground) { hex in mutateSelected { $0.colorHex = hex } }
                    } else {
                        Menu {
                            ForEach(assets, id: \.self) { name in
                                Button(name) { mutateSelected { $0.imageName = name } }
                            }
                        } label: {
                            valueRow("图片", value: element.imageName.isEmpty ? "未选择" : element.imageName)
                        }
                        .disabled(assets.isEmpty)
                    }
                }
                if element.kind.isTextual {
                    sectionTitle("装饰")
                    pickerRow("下划线", value: element.underline ? 1 : 0, options: [(0, "无"), (1, "下划线")]) { value in
                        mutateSelected { $0.underline = value == 1 }
                    }
                    toggleRow("左侧竖线", isOn: element.leadingBar) { value in mutateSelected { $0.leadingBar = value } }
                    sliderRow("描边宽", value: element.strokeWidth, range: 0...4, step: 0.25, unit: "px") { value, recording in
                        mutateSelected(recording: recording) { $0.strokeWidth = value }
                    }
                    colorRow("描边色", hex: element.strokeHex, fallback: .black, allowsFollow: false) { hex in
                        mutateSelected { $0.strokeHex = "#" + hex }
                    }
                }
                sectionTitle("效果")
                sliderRow("透明度", value: element.opacity * 100, range: 0...100, step: 1, unit: "%") { value, recording in
                    mutateSelected(recording: recording) { $0.opacity = value / 100 }
                }
                if element.kind.isTextual {
                    HStack {
                        Text("阴影").font(.system(size: 14))
                        TextField("0 2px 6px rgba(0,0,0,.2)", text: Binding(
                            get: { element.shadow },
                            set: { value in mutateSelected(recording: false) { $0.shadow = value } }
                        ))
                        .font(.system(size: 13, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                        .padding(.horizontal, 10).frame(height: 36)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    }
                }
                Text("高级：CSS 源码 [data-qr-id=\"\(element.id)\"]")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
            }
            .disabled(element.locked)
            .padding(.top, 4)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("画布")
                sliderRow("画布高度", value: draft.canvasHeight, range: 60...260, step: 1, unit: "pt") { value, recording in
                    mutate(recording: recording) { $0.canvasHeight = value }
                }
                sliderRow("上方间距", value: draft.topSpacing, range: 0...80, step: 1, unit: "pt") { value, recording in
                    mutate(recording: recording) { $0.topSpacing = value }
                }
                sliderRow("与正文间距", value: draft.bottomSpacing, range: 0...80, step: 1, unit: "pt") { value, recording in
                    mutate(recording: recording) { $0.bottomSpacing = value }
                }
                Text("点画布里的元素或图层可以单独调整它的样式。").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .padding(.top, 4)
        }
    }

    // MARK: 资源

    private var assetsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionTitle("图片资源")
                Spacer()
                Button { showsPhotoPicker = true } label: {
                    Label("从相册", systemImage: "photo").font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 10).frame(height: 30)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                Button { showsFilePicker = true } label: {
                    Label("从文件", systemImage: "folder").font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 10).frame(height: 30)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
            }
            .buttonStyle(.plain)
            if assets.isEmpty {
                Text("还没有图片，点右上方「从相册」或「从文件」添加")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    ForEach(assets, id: \.self) { name in
                        Button {
                            if let element = selectedElement, element.kind == .image {
                                mutateSelected { $0.imageName = name }
                            } else {
                                var element = ReaderTitleElement(kind: .image)
                                element.imageName = name
                                mutate { $0.elements.append(element) }
                                selectedID = element.id
                            }
                        } label: {
                            Group {
                                if let image = ReaderTitleStyleStore.assetImage(name) {
                                    Image(uiImage: image).resizable().scaledToFit()
                                } else {
                                    Image(systemName: "photo")
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 70, maxHeight: 70)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                try? FileManager.default.removeItem(at: ReaderTitleStyleStore.assetDirectory.appendingPathComponent(name))
                                assets = ReaderTitleStyleStore.assetNames()
                            } label: { Label("删除图片", systemImage: "trash") }
                        }
                    }
                }
                Text("轻点图片：选中了图片元素就替换它，否则添加一个新的图片元素。")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            if let assetMessage {
                Text(assetMessage).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }

    // MARK: 源码

    private var codeTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("源码")
                Spacer()
                Button("同步到画布") {
                    if let parsed = ReaderTitleCSS.parse(html: htmlText, css: cssText, base: draft) {
                        history.append(draft)
                        future.removeAll()
                        draft = parsed
                        codeMessage = "已同步到画布"
                        if let selectedID, !draft.elements.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
                    } else {
                        codeMessage = "HTML 里没有找到元素，未同步。"
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12).frame(height: 30)
                .background(Capsule().fill(Color.accentColor))
                .buttonStyle(.plain)
            }
            Text("CSS").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            codeEditor($cssText)
            Text("HTML").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            codeEditor($htmlText)
            if let codeMessage {
                Text(codeMessage).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }

    private func codeEditor(_ text: Binding<String>) -> some View {
        TextEditor(text: text)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(Color.white)
            .disableAutocorrection(true)
            .textInputAutocapitalization(.never)
            .padding(8)
            .frame(height: 170)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(white: 0.1)))
            .readerTransparentTextEditor()
    }

    // MARK: 控件

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
    }

    private func valueRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title).font(.system(size: 14)).foregroundStyle(Color.primary)
            Spacer()
            Text(value).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }

    private func pickerRow(_ title: String, value: Int, options: [(Int, String)], onChange: @escaping (Int) -> Void) -> some View {
        Menu {
            ForEach(options, id: \.0) { option in
                Button { onChange(option.0) } label: {
                    if option.0 == value { Label(option.1, systemImage: "checkmark") } else { Text(option.1) }
                }
            }
        } label: {
            valueRow(title, value: options.first { $0.0 == value }?.1 ?? "\(value)")
        }
    }

    private func toggleRow(_ title: String, isOn: Bool, onChange: @escaping (Bool) -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { isOn }, set: onChange))
            .font(.system(size: 14))
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }

    private func sliderRow(_ title: String, value: Double, range: ClosedRange<Double>, step: Double = 1, unit: String,
                           onChange: @escaping (Double, Bool) -> Void) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(title).font(.system(size: 14))
                Spacer()
                Text(format(value, step: step) + unit).font(.system(size: 13)).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(
                get: { min(max(value, range.lowerBound), range.upperBound) },
                set: { newValue in onChange((newValue / step).rounded() * step, false) }
            ), in: range, onEditingChanged: { editing in
                // 开始拖动时记一次撤销点，拖动过程中不再记录。
                if editing { onChange(value, true) }
            })
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }

    private func format(_ value: Double, step: Double) -> String {
        step >= 1 ? String(Int(value.rounded())) : String(format: step >= 0.1 ? "%.1f" : "%.2f", value)
    }

    private func colorRow(_ title: String, hex: String, fallback: UIColor, allowsFollow: Bool = true,
                          onChange: @escaping (String) -> Void) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 14))
            Spacer()
            if allowsFollow {
                Button(hex.isEmpty ? "跟随正文" : "改回跟随") { onChange("") }
                    .font(.system(size: 12))
                    .foregroundStyle(hex.isEmpty ? Color.secondary : Color.accentColor)
                    .disabled(hex.isEmpty)
            }
            ColorPicker("", selection: Binding(
                get: { Color(uiColor: UIColor(readerHex: hex.replacingOccurrences(of: "#", with: "")) ?? fallback) },
                set: { color in onChange(UIColor(color).readerHex) }
            ), supportsOpacity: false)
            .labelsHidden()
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }
}

private extension View {
    /// TextEditor 默认是白底：iOS 16 起用 scrollContentBackground 去掉，更早的系统靠全局外观。
    @ViewBuilder func readerTransparentTextEditor() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self.onAppear { UITextView.appearance().backgroundColor = .clear }
        }
    }
}

/// 从「文件」选图片。
struct ReaderTitleImageFilePicker: UIViewControllerRepresentable {
    let onPick: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.image], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL?) -> Void
        init(onPick: @escaping (URL?) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onPick(urls.first) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onPick(nil) }
    }
}

// MARK: - 编辑模板

/// 「编辑模板」：完整的 HTML / CSS，上方一排占位符可直接插入；应用后读回成元素。
struct ReaderTitleTemplateEditor: View {
    let title: String
    let onApply: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(title: String, initial: String, onApply: @escaping (String) -> Void) {
        self.title = title
        self.onApply = onApply
        _text = State(initialValue: initial)
    }

    private let placeholders: [(String, String)] = [
        ("插入 章节名", "<h2 style=\"text-align:center; font-family:章节名字体;\">章节名</h2>"),
        ("插入 章节数", "<p style=\"text-align:center; opacity:0.5; font-family:章节数字体;\">章节数</p>"),
        ("插入 原始标题", "<h2 style=\"text-align:center;\">原始标题</h2>"),
        ("插入 章节名字体", "font-family:章节名字体;"),
        ("插入 章节数字体", "font-family:章节数字体;")
    ]

    var body: some View {
        ReadingNavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                Text("支持完整 HTML/CSS，占位符可直接插入：")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(placeholders, id: \.0) { item in
                            Button(item.0) { text += (text.hasSuffix("\n") || text.isEmpty ? "" : "\n") + item.1 }
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.primary)
                                .padding(.horizontal, 12).frame(height: 30)
                                .background(Capsule().fill(Color.orange.opacity(0.18)))
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                TextEditor(text: $text)
                    .font(.system(size: 13, design: .monospaced))
                    .disableAutocorrection(true)
                    .textInputAutocapitalization(.never)
                    .readingScrollContentBackgroundHidden()
                    .padding(8)
                    .background { ThemeCardSurface(radius: 14) }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            .padding(.top, 8)
            .background { AppThemeCanvas().ignoresSafeArea() }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        onApply(text)
                        dismiss()
                    }
                }
            }
        }
    }
}
