import SwiftUI
import PhotoCore

actor CollageRenderer {
    func render(draft: CollageDraft, assets: [LocalAsset], media: MediaStore, longEdge: Double, originals: Bool, allowNetwork: Bool = false) async throws -> UIImage {
        let width = draft.ratio >= 1 ? longEdge : longEdge * draft.ratio
        let height = draft.ratio >= 1 ? longEdge / draft.ratio : longEdge
        let frames = CollageInteractionGeometry.frames(draft: draft, size: CGSize(width: width, height: height))
        guard frames.count == draft.cells.count else { throw PhotoError.message("拼图模板和照片数量不一致") }
        var images: [UIImage] = []
        for cell in draft.cells {
            if let asset = assets.first(where: { $0.id == cell.assetID }) {
                images.append(try await media.image(asset, maxSize: Int(longEdge * 1.5), original: originals, allowNetwork: allowNetwork))
            } else { throw PhotoError.message("有画格缺少照片，请先替换后再导出") }
        }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor(hex: draft.background).setFill(); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for i in frames.indices where images.indices.contains(i) && draft.cells.indices.contains(i) {
                let image = images[i]
                let f = frames[i], cell = draft.cells[i], rect = CGRect(x: f.x, y: f.y, width: f.width, height: f.height)
                let base = cell.fit ? min(rect.width / image.size.width, rect.height / image.size.height) : max(rect.width / image.size.width, rect.height / image.size.height)
                let size = CGSize(width: image.size.width * base * cell.scale, height: image.size.height * base * cell.scale)
                let draw = CGRect(x: rect.midX - size.width / 2 + cell.offsetX * rect.width, y: rect.midY - size.height / 2 + cell.offsetY * rect.height, width: size.width, height: size.height)
                context.cgContext.saveGState(); context.cgContext.clip(to: rect); image.draw(in: draw); context.cgContext.restoreGState()
            }
            if !draft.watermark.isEmpty {
                let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: longEdge / 65), .foregroundColor: UIColor.white, .backgroundColor: UIColor.black.withAlphaComponent(0.35)]
                let text = draft.watermark as NSString, size = text.size(withAttributes: attributes)
                text.draw(at: CGPoint(x: width - size.width - 24 * longEdge / 3000, y: height - size.height - 24 * longEdge / 3000), withAttributes: attributes)
            }
        }
    }
}

extension UIColor {
    convenience init(hex: String) {
        let value = UInt64(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x141414
        self.init(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255, alpha: 1)
    }
}

struct CollageEditor: View {
    @Environment(\.photoToolbarEdge) private var toolbarEdge
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let collectionID: String

    @State private var draft: CollageDraft
    @State private var requirements = [CollageSlot(), CollageSlot(), CollageSlot()]
    @State private var activeCell = 0
    @State private var showTags = false
    @State private var showReplace = false
    @State private var showTemplates = false
    private struct RandomOption: Identifiable {
        let id = UUID()
        var preview: CollageDraft?
        var error: String?
    }
    @State private var randomOption: RandomOption?
    @State private var showAIPairing = false
    private enum FollowUp { case templates, replacement, saveTemplate }
    @State private var followUp: FollowUp?
    @State private var showSettings = false
    @State private var showTemplateNamePrompt = false
    @State private var showShare = false
    @State private var shareImage: UIImage?
    @State private var sharing = false
    @State private var scopeAllFinalists = false
    @State private var templateName = ""
    @State private var saving = false
    @State private var status = ""
    @State private var undoStack: [CollageSnapshot] = []
    @State private var applyingUndo = false
    @State private var persisted = ""

    private let renderer = CollageRenderer()
    init(collectionID: String) {
        self.collectionID = collectionID
        _draft = State(initialValue: CollageDraft(collectionID: collectionID))
        _scopeAllFinalists = State(initialValue: UserDefaults.standard.bool(forKey: Self.scopeKey(collectionID)))
    }

    private static func scopeKey(_ id: String) -> String { "collage-all-finalists-\(id)" }
    private var portfolio: Portfolio? { model.state.portfolios.first { $0.id == collectionID } }
    private var portfolioAssets: [LocalAsset] {
        let ids = Set(portfolio?.assetIDs ?? [])
        return model.state.assets.filter { ids.contains($0.id) }
    }
    private var allFinalistAssets: [LocalAsset] {
        let ids = Set(model.state.batches.flatMap { $0.photos.filter(\.finalist).map(\.assetID) })
        return model.state.assets.filter { ids.contains($0.id) }
    }
    private var source: [LocalAsset] { scopeAllFinalists ? allFinalistAssets : portfolioAssets }
    /// The source is always resolved before keyword and tag filters are applied.
    private var tagSearchUniverse: [LocalAsset] { PhotoSearch.filter(source, keyword: draft.keyword, tags: []) }
    private var candidates: [LocalAsset] { PhotoSearch.filter(source, keyword: draft.keyword, tags: draft.tagNames, any: draft.matchAny) }
    private var replacementCandidates: [LocalAsset] {
        let slot = requirements.indices.contains(activeCell) ? requirements[activeCell] : CollageSlot()
        return candidates.filter { PhotoSearch.matches($0, slot) }
    }
    private var renderAssets: [LocalAsset] { draft.cells.compactMap { $0.assetID.flatMap { model.assetByID[$0] } } }
    private var fingerprint: String { draftFingerprint(draft) }

    private func draftFingerprint(_ value: CollageDraft) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(value).base64EncodedString()) ?? ""
    }

    private func recommendationVersion(draft value: CollageDraft, scope: Bool, candidates assets: [LocalAsset], requirements slots: [CollageSlot], configuration: AIConfiguration) -> CollageRecommendationVersion {
        let assetFingerprint = assets.map { asset in
            [
                asset.id,
                asset.digest ?? "",
                asset.name,
                asset.analysis?.subject ?? "",
                asset.analysis?.distance ?? "",
                asset.analysis?.labels.joined(separator: "\u{1F}") ?? "",
                asset.analysis?.description ?? ""
            ].joined(separator: "\u{1F}")
        }.joined(separator: "\u{1E}")
        return CollageRecommendationVersion(
            draftFingerprint: draftFingerprint(value),
            allFinalists: scope,
            candidateFingerprint: assetFingerprint,
            requirements: slots,
            configuration: configuration
        )
    }

    private func recommendationSnapshotIsCurrent(_ request: CollageRecommendationSnapshot) -> Bool {
        let currentVersion = recommendationVersion(
            draft: draft,
            scope: scopeAllFinalists,
            candidates: candidates,
            requirements: requirements,
            configuration: model.aiConfig
        )
        return CollageRecommendationFreshness.canApply(started: request.version, current: currentVersion)
            && Keychain.load() == request.key
    }

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let panes = geometry.duoPanes {
                    foldedLayout(sideBySide: panes.sideBySide)
                }
                else if geometry.offersTwoColumns || geometry.size.width > geometry.size.height {
                    HStack(spacing: 6) {
                        if toolbarEdge == nil {
                            VStack(spacing: 6) { utilityActions }
                                .padding(6).photoGlass(cornerRadius: 26)
                        }
                        canvas
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("collage-workspace-canvas")
                        actionRail(isHorizontal: false)
                            .accessibilityIdentifier("collage-workspace-tools")
                    }.padding(6)
                } else { portraitLayout(size: geometry.size) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .photoBackdrop()
        }
        .photoStudioChrome()
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(toolbarEdge == nil ? .hidden : .visible, for: .navigationBar)
        .toolbar {
            if toolbarEdge != nil {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭", systemImage: "xmark") { persist(); dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("撤销", systemImage: "arrow.uturn.backward") { undo() }.disabled(undoStack.isEmpty)
                    Button("分享", systemImage: "square.and.arrow.up") { Task { await prepareShare() } }
                        .disabled(exportUnavailable)
                    Button("保存", systemImage: "square.and.arrow.down") { Task { await save() } }
                        .disabled(exportUnavailable)
                }
            }
        }
        .onAppear {
            if let existing = model.state.drafts.first(where: { $0.collectionID == collectionID }) { draft = existing }
            requirements = draft.requirements ?? Array(repeating: CollageSlot(), count: draft.cells.count)
            requirements = Array((requirements + Array(repeating: CollageSlot(), count: draft.cells.count)).prefix(draft.cells.count))
            draft.requirements = requirements
            activeCell = min(activeCell, max(0, draft.cells.count - 1))
        }
        .onChange(of: requirements) { _, value in
            draft.requirements = value
        }
        .task(id: fingerprint) {
            do {
                try await Task.sleep(for: .milliseconds(180))
                try Task.checkCancellation()
                // The interactive canvas already displays the crop. Composite
                // originals only on an explicit export or share.
                persist()
            } catch is CancellationError { }
            catch { status = error.localizedDescription }
        }
        .onDisappear { persist() }
        .sheet(isPresented: $showReplace) { replacementPicker }
        .sheet(isPresented: $showTemplates, onDismiss: {
            if followUp == .saveTemplate { followUp = nil; requestTemplateName() }
        }) { templatePicker }
        .sheet(item: $randomOption) { option in randomPanel(option) }
        .sheet(isPresented: $showAIPairing) { aiPairingPanel }
        .sheet(isPresented: $showSettings, onDismiss: {
            if followUp == .templates { showTemplates = true }
            if followUp == .replacement { showReplace = true }
            followUp = nil
        }) { settingsSheet }
        .sheet(isPresented: $showShare, onDismiss: { shareImage = nil }) {
            if let shareImage { ShareSheet(items: [shareImage]).presentationDetents([.medium]) }
        }
        .alert("保存快捷模板", isPresented: $showTemplateNamePrompt) {
            TextField("模板名称", text: $templateName)
            Button("取消", role: .cancel) { templateName = "" }
            Button("保存模板") { saveTemplate() }
                .disabled(templateName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("为当前布局和每格要求起一个名称。")
        }
    }

    @ViewBuilder private func foldedLayout(sideBySide: Bool) -> some View {
        DuoWorkspace {
            canvas
                .padding(8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
                .padding(6)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("collage-workspace-canvas")
        } secondary: {
            VStack(spacing: 8) {
                actionRail(isHorizontal: !sideBySide)
                if toolbarEdge == nil { HStack { utilityActions } }
            }.padding(6)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("collage-workspace-tools")
        }
    }

    @ViewBuilder private func portraitLayout(size: CGSize) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                canvas.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(8)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            portraitDock
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var canvas: some View {
        VStack(spacing: 9) {
            if !draft.cells.isEmpty {
                CollageInteractiveCanvas(
                    draft: $draft,
                    activeCell: $activeCell,
                    assets: renderAssets,
                    onEditStarted: rememberUndo,
                    onEmptyCell: { index in activeCell = index; showReplace = true }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !status.isEmpty {
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private var exportUnavailable: Bool {
        saving || sharing || draft.cells.contains { $0.assetID == nil }
    }

    @ViewBuilder private func actionRail(isHorizontal: Bool) -> some View {
        Group {
            if isHorizontal {
                HStack(spacing: 4) { railActions }
            } else {
                VStack(spacing: 4) { railActions }
            }
        }
        .padding(5)
        .photoGlass(cornerRadius: 26)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("collage-action-rail")
    }

    @ViewBuilder private var railActions: some View {
        railItem("模板", symbol: "square.grid.2x2", identifier: "collage-templates") { showTemplates = true }
        railItem("随机", symbol: "shuffle", identifier: "collage-random", action: openRandomPanel)
        railItem("AI 搭配", symbol: "sparkles", identifier: "collage-ai-pairing") { showAIPairing = true }
        railItem("替换", symbol: "arrow.triangle.2.circlepath", identifier: "collage-replace") { showReplace = true }
        railItem("设置", symbol: "slider.horizontal.3", identifier: "collage-settings") { showSettings = true }
    }

    @ViewBuilder private var utilityActions: some View {
        railButton("关闭", symbol: "xmark", disabled: false) { persist(); dismiss() }
        railButton("撤销", symbol: "arrow.uturn.backward", disabled: undoStack.isEmpty) { undo() }
        railButton(sharing ? "准备分享" : "分享", symbol: "square.and.arrow.up", disabled: exportUnavailable) { Task { await prepareShare() } }
        railButton(saving ? "保存中" : "保存", symbol: "square.and.arrow.down", disabled: exportUnavailable) { Task { await save() } }
    }

    private func railItem(_ title: String, symbol: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
                Text(title).font(.system(size: 10, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(width: 58, height: 49)
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .foregroundStyle(title == "AI 搭配" ? PhotoPalette.accent : Color.primary)
        .disabled((title == "AI 搭配" && saving) || (title == "替换" && draft.cells.isEmpty))
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }

    private func railButton(_ title: String, symbol: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? Color.secondary : Color.primary)
        .disabled(disabled)
        .accessibilityLabel(title)
    }

    private var portraitDock: some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                dockButton("模板", symbol: "square.grid.2x2", identifier: "collage-templates") { showTemplates = true }
                dockButton("随机", symbol: "shuffle", identifier: "collage-random", action: openRandomPanel)
                dockButton("AI 搭配", symbol: "sparkles", identifier: "collage-ai-pairing") { showAIPairing = true }
                dockButton("替换", symbol: "arrow.triangle.2.circlepath", identifier: "collage-replace") { showReplace = true }
                dockButton("设置", symbol: "slider.horizontal.3", identifier: "collage-settings") { showSettings = true }
            }
            if toolbarEdge == nil {
                HStack(spacing: 4) {
                    compactUtilityButton("关闭", symbol: "xmark") { persist(); dismiss() }
                    compactUtilityButton("撤销", symbol: "arrow.uturn.backward", disabled: undoStack.isEmpty) { undo() }
                    compactUtilityButton(sharing ? "准备分享" : "分享", symbol: "square.and.arrow.up", disabled: exportUnavailable) { Task { await prepareShare() } }
                    compactUtilityButton(saving ? "保存中" : "保存", symbol: "square.and.arrow.down", disabled: exportUnavailable) { Task { await save() } }
                }
            }
        }
        .padding(6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func dockButton(_ title: String, symbol: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { dockItem(title, symbol: symbol) }
            .buttonStyle(.plain)
            .disabled((title == "AI 搭配" && saving) || (title == "替换" && draft.cells.isEmpty))
            .accessibilityLabel(title)
            .accessibilityIdentifier(identifier)
    }

    private func compactUtilityButton(_ title: String, symbol: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? Color.secondary : Color.primary)
        .disabled(disabled)
        .accessibilityLabel(title)
    }

    private func dockItem(_ title: String, symbol: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium))
            Text(title).font(.system(size: 10, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(title == "AI 搭配" ? PhotoPalette.accent : Color.primary)
        .frame(maxWidth: .infinity, minHeight: 52)
        .contentShape(Rectangle())
    }

    private var editorControls: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("布局与画面").font(.title3.weight(.semibold))
                Spacer()
                Text("\(candidates.count) 张可选").font(.caption).foregroundStyle(.secondary)
            }
            Picker("布局", selection: Binding(get: { draft.layout }, set: setLayout)) {
                Text("三张横图").tag("rows"); Text("三张竖图").tag("columns"); Text("一大两小").tag("hero"); Text("四宫格").tag("grid")
            }.pickerStyle(.menu)
            Picker("画幅", selection: Binding(get: { draft.ratio }, set: setRatio)) {
                Text("3:4").tag(0.75); Text("1:1").tag(1.0); Text("4:3").tag(4.0 / 3); Text("9:16").tag(9.0 / 16)
            }.pickerStyle(.segmented)
            activeCellControls
            DisclosureGroup("细节设置") {
                VStack(alignment: .leading, spacing: 12) {
                    Slider(value: $draft.gap, in: 0...100, onEditingChanged: { if $0 { rememberUndo() } }) { Text("间距") }
                    Slider(value: $draft.frame, in: 0...200, onEditingChanged: { if $0 { rememberUndo() } }) { Text("留白") }
                    TextField("背景色 #141414", text: $draft.background).textFieldStyle(.roundedBorder)
                    TextField("文字水印", text: $draft.watermark).textFieldStyle(.roundedBorder)
                }.padding(.top, 8)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .photoGlass(cornerRadius: 26)
        .padding(.vertical, 4)
    }

    private var templatePicker: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 12)], spacing: 12) {
                        ForEach(["rows", "columns", "hero", "grid"], id: \.self) { layout in
                            Button {
                                setLayout(layout)
                                showTemplates = false
                            } label: {
                                VStack(spacing: 8) {
                                    CollageTemplatePreview(layout: layout).frame(width: 80, height: 98)
                                    Text(["rows": "横向三联", "columns": "纵向三联", "hero": "主图与细节", "grid": "四宫格"][layout] ?? "")
                                        .font(.subheadline.weight(.medium))
                                }.frame(maxWidth: .infinity).padding(.vertical, 12)
                                    .background(PhotoPalette.accent.opacity(draft.layout == layout ? 0.16 : 0.05), in: RoundedRectangle(cornerRadius: 16))
                            }.buttonStyle(.plain).accessibilityIdentifier("layout-" + layout)
                        }
                    }
                    Text("快捷搭配").font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(model.state.templates) { template in
                        Button {
                            apply(template)
                            showTemplates = false
                        } label: {
                            HStack(spacing: 16) {
                                CollageTemplatePreview(layout: template.layout)
                                    .frame(width: 94, height: 116)
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(template.name).font(.headline).foregroundStyle(.primary)
                                    Text(template.layout == "rows" ? "三张横图 · 上下排列" : template.layout == "columns" ? "三张竖图 · 左右排列" : template.layout == "hero" ? "一张主图 · 两张辅助图" : "四张照片 · 2×2 排列")
                                        .font(.caption).foregroundStyle(.secondary)
                                    let slotSummary = template.slots.prefix(template.layout == "grid" ? 4 : 3).enumerated().compactMap { index, slot -> String? in
                                        let value = [slot.subject, slot.distance].filter { !$0.isEmpty }.joined(separator: " · ")
                                        return value.isEmpty ? nil : "\(index + 1)  \(value)"
                                    }
                                    if !slotSummary.isEmpty {
                                        Text(slotSummary.joined(separator: "　"))
                                            .font(.caption2).foregroundStyle(PhotoPalette.accent).lineLimit(2)
                                    } else {
                                        Text("每格可自由选图").font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "arrow.right.circle.fill").foregroundStyle(PhotoPalette.accent)
                            }
                            .padding(12)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("collage-template-\(template.id)")
                    }
                    Button { followUp = .saveTemplate; showTemplates = false } label: {
                        Label("把当前布局保存为模板", systemImage: "plus")
                            .frame(maxWidth: .infinity, minHeight: 48)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(16)
            }
            .navigationTitle("选择模板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showTemplates = false } } }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder private var activeCellControls: some View {
        if requirements.indices.contains(activeCell), draft.cells.indices.contains(activeCell) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("第 \(activeCell + 1) 格").font(.headline)
                    Spacer()
                    if draft.cells.indices.contains(activeCell), draft.cells[activeCell].assetID != nil,
                       draft.cells.indices.contains(where: { $0 != activeCell && draft.cells[$0].assetID != nil }) {
                        Menu {
                            ForEach(draft.cells.indices.filter { $0 != activeCell && draft.cells[$0].assetID != nil }, id: \.self) { index in
                                Button("与第 \(index + 1) 格交换") { swapCells(activeCell, index) }
                                    .disabled(draft.cells[activeCell].locked || draft.cells[index].locked)
                            }
                        } label: {
                            Label("交换", systemImage: "arrow.left.arrow.right")
                                .font(.caption.weight(.medium))
                        }
                        .accessibilityIdentifier("collage-swap-cell")
                    }
                    Button("替换照片") { followUp = .replacement; showSettings = false }
                        .buttonStyle(.bordered).controlSize(.small)
                        .accessibilityIdentifier("collage-replace-photo")
                }
                Picker("主体", selection: Binding(get: { requirements[activeCell].subject }, set: { updateRequirement(subject: $0) })) {
                    Text("不限主体").tag("")
                    ForEach(model.state.tags.filter { $0.domain == .subject }) { Text($0.name).tag($0.name) }
                }.pickerStyle(.menu)
                Picker("景别", selection: Binding(get: { requirements[activeCell].distance }, set: { updateRequirement(distance: $0) })) {
                    Text("不限景别").tag("")
                    ForEach(model.state.tags.filter { $0.domain == .distance }) { Text($0.name).tag($0.name) }
                }.pickerStyle(.menu)
                Toggle("锁定照片", isOn: Binding(get: { draft.cells[activeCell].locked }, set: { value in rememberUndo(); draft.cells[activeCell].locked = value }))
                Toggle("完整显示", isOn: Binding(get: { draft.cells[activeCell].fit }, set: { value in rememberUndo(); draft.cells[activeCell].fit = value }))
                Slider(value: Binding(get: { draft.cells[activeCell].scale }, set: { draft.cells[activeCell].scale = CollageCropMath.scale(starting: 1, magnification: $0) }), in: 1...4, onEditingChanged: { if $0 { rememberUndo() } }) {
                    Text("缩放 \(draft.cells[activeCell].scale, specifier: "%.1f")×")
                }
                Text("也可以直接拖动画格调整构图，双指缩放。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 18))
        }
    }

    private var replacementPicker: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Picker("来源", selection: Binding(get: { scopeAllFinalists }, set: setSourceScope)) {
                    Text("本作品集").tag(false); Text("全部精筛").tag(true)
                }.pickerStyle(.segmented).padding(.horizontal)
                TextField("搜索名称、描述或标签", text: $draft.keyword)
                    .textFieldStyle(.roundedBorder).padding(.horizontal)
                HStack(spacing: 10) {
                    Button { showTags = true } label: {
                        Label(draft.tagNames.isEmpty ? "标签筛选" : "标签 · \(draft.tagNames.count)", systemImage: "line.3.horizontal.decrease.circle")
                    }.buttonStyle(.bordered)
                    Button("清除") { draft.keyword = ""; draft.tagNames = []; draft.matchAny = false }.buttonStyle(.plain).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(replacementCandidates.count) 张").font(.caption).foregroundStyle(.secondary)
                }.padding(.horizontal)
                if replacementCandidates.isEmpty {
                    ContentUnavailableView("没有符合条件的照片", systemImage: "photo.badge.magnifyingglass", description: Text("检查当前来源、标签或本格主体和景别要求。"))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(replacementCandidates) { asset in
                                Button { replaceActiveCell(with: asset) } label: {
                                    HStack(spacing: 12) {
                                        AssetImage(asset: asset, size: 180, fill: true, aspect: 1)
                                            .frame(width: 68, height: 68).clipShape(RoundedRectangle(cornerRadius: 11))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(asset.name).font(.subheadline.weight(.medium)).lineLimit(1)
                                            Text(asset.analysis?.labels.joined(separator: " · ") ?? "尚无 AI 标签")
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                        Spacer()
                                        if draft.cells.indices.contains(activeCell), draft.cells[activeCell].assetID == asset.id { Image(systemName: "checkmark.circle.fill").foregroundStyle(PhotoPalette.accent) }
                                    }
                                    .padding(8).background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 15))
                                }.buttonStyle(.plain).accessibilityIdentifier("collage-candidate-\(asset.id)")
                            }
                        }.padding(.horizontal).padding(.bottom, 18)
                    }
                }
            }
            .padding(.top, 12)
            .navigationTitle("替换第 \(activeCell + 1) 格")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showReplace = false } } }
        }
        .accessibilityIdentifier("collage-replacement-picker")
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $showTags) { tagPicker }
    }

    private var settingsSheet: some View {
        NavigationStack {
            ScrollView { editorControls.padding(.horizontal, 10) }
                .navigationTitle("拼图设置")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showSettings = false } } }
        }
        .accessibilityIdentifier("collage-settings-panel")
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func randomPanel(_ option: RandomOption) -> some View {
        NavigationStack {
            Group {
                if let preview = option.preview {
                    CollageInteractiveCanvas(draft: .constant(preview), activeCell: .constant(-1),
                        assets: preview.cells.compactMap { $0.assetID.flatMap { model.assetByID[$0] } },
                        onEditStarted: {}, onEmptyCell: { _ in })
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else {
                    ContentUnavailableView("暂时无法组合", systemImage: "shuffle",
                                           description: Text(option.error ?? "请调整筛选条件"))
                }
            }
            .padding(12)
            .safeAreaInset(edge: .bottom) {
                if let preview = option.preview {
                    HStack(spacing: 10) {
                        Button { openRandomPanel() } label: {
                            Label("换一组", systemImage: "shuffle").frame(minHeight: 38)
                        }.buttonStyle(.bordered).accessibilityIdentifier("collage-reshuffle")
                        Button { applyRandomPreview(preview.cells) } label: {
                            Text("应用随机组合").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 38)
                        }.buttonStyle(.borderedProminent).foregroundStyle(PhotoPalette.onAccent)
                        .accessibilityIdentifier("collage-random-apply")
                    }.padding(.horizontal, 16).padding(.bottom, 8)
                }
            }
            .navigationTitle("随机组合")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { randomOption = nil } } }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var aiPairingPanel: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(PhotoPalette.accent)
                        .frame(width: 42, height: 42)
                        .background(PhotoPalette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("AI 搭配").font(.headline)
                        Text("根据照片内容、色彩和构图为每格推荐照片").font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 10) {
                    Label("\(candidates.count) 张候选", systemImage: "photo.stack")
                    Spacer()
                    Label(scopeAllFinalists ? "全部精筛" : "本作品集", systemImage: "line.3.horizontal.decrease")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(12)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                if !model.hasAnalysisService {
                    Label("请先在设置中配置多模态服务。", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    showAIPairing = false
                    Task { await recommend() }
                } label: {
                    Label(saving ? "正在搭配…" : "开始 AI 搭配", systemImage: "sparkles")
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(PhotoPalette.accent)
                .foregroundStyle(PhotoPalette.onAccent)
                .disabled(saving || !model.hasAnalysisService || candidates.isEmpty)
                .accessibilityIdentifier("collage-ai-pairing-apply")
                }
                .padding(18)
            }
            .navigationTitle("AI 搭配")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { showAIPairing = false } } }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var tagPicker: some View {
        NavigationStack {
            CollageTagFilterView(assets: tagSearchUniverse, library: model.state.tags, selected: Binding(get: { Set(draft.tagNames) }, set: { draft.tagNames = Array($0) }), any: $draft.matchAny)
                .navigationTitle("标签筛选")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showTags = false } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func rememberUndo() {
        guard !applyingUndo else { return }
        undoStack.append(CollageSnapshot(draft: draft, requirements: requirements))
        if undoStack.count > 40 { undoStack.removeFirst(undoStack.count - 40) }
    }

    private func undo() {
        guard let snapshot = undoStack.popLast() else { return }
        applyingUndo = true
        draft = snapshot.draft
        requirements = snapshot.requirements
        activeCell = min(activeCell, max(0, draft.cells.count - 1))
        DispatchQueue.main.async { applyingUndo = false }
    }

    private func persist() {
        draft.requirements = requirements
        let version = fingerprint
        guard persisted != version else { return }
        do {
            try model.change { state in
                state.drafts.removeAll { $0.collectionID == collectionID }
                state.drafts.append(draft)
            }
            persisted = version
        } catch { status = "草稿未保存 · " + error.localizedDescription }
    }

    private func setLayout(_ value: String) {
        guard value != draft.layout else { return }
        if value != "grid", draft.cells.dropFirst(3).contains(where: \.locked) { status = "请先解锁第 4 格"; return }
        rememberUndo()
        draft.layout = value
        let count = value == "grid" ? 4 : 3
        draft.cells = Array((draft.cells + Array(repeating: CollageCell(), count: count)).prefix(count))
        requirements = Array((requirements + Array(repeating: CollageSlot(), count: count)).prefix(count))
        activeCell = min(activeCell, count - 1)
    }

    private func setRatio(_ value: Double) { guard value != draft.ratio else { return }; rememberUndo(); draft.ratio = value }
    private func setSourceScope(_ value: Bool) {
        scopeAllFinalists = value
        UserDefaults.standard.set(value, forKey: Self.scopeKey(collectionID))
    }

    private func updateRequirement(subject: String? = nil, distance: String? = nil) {
        guard requirements.indices.contains(activeCell) else { return }
        rememberUndo()
        if let subject { requirements[activeCell].subject = subject }
        if let distance { requirements[activeCell].distance = distance }
    }

    private func apply(_ template: QuickTemplate) {
        let count = template.layout == "grid" ? 4 : 3
        guard !draft.cells.dropFirst(count).contains(where: \.locked) else { status = "请先解锁第 4 格"; return }
        rememberUndo()
        draft.layout = template.layout
        draft.cells = Array((draft.cells + Array(repeating: CollageCell(), count: count)).prefix(count))
        requirements = Array((template.slots + Array(repeating: CollageSlot(), count: count)).prefix(count))
        activeCell = 0
    }

    private func openRandomPanel() {
        do {
            var preview = draft
            preview.cells = try PhotoSearch.randomCombination(candidates: candidates, requirements: requirements, cells: draft.cells)
            randomOption = RandomOption(preview: preview)
        } catch {
            randomOption = RandomOption(error: error.localizedDescription)
        }
    }

    private func applyRandomPreview(_ cells: [CollageCell]) {
        guard cells.count == draft.cells.count else { return }
        rememberUndo()
        draft.cells = cells
        status = "已按当前范围随机组合"
        randomOption = nil
    }

    private func replaceActiveCell(with asset: LocalAsset) {
        guard draft.cells.indices.contains(activeCell), !draft.cells[activeCell].locked else {
            status = "本格已锁定，请先解锁"; return
        }
        guard candidates.contains(where: { $0.id == asset.id }), PhotoSearch.matches(asset, requirements[activeCell]) else {
            status = "照片不符合当前来源或本格要求"; return
        }
        rememberUndo()
        draft.cells[activeCell] = CollageCell(asset.id)
        status = "已替换第 \(activeCell + 1) 格"
        showReplace = false
    }

    private func swapCells(_ first: Int, _ second: Int) {
        guard draft.cells.indices.contains(first), draft.cells.indices.contains(second) else { return }
        guard !draft.cells[first].locked, !draft.cells[second].locked else {
            status = "先解锁要交换的照片"
            return
        }
        rememberUndo()
        draft.cells = CollageInteractionGeometry.swappingCells(draft.cells, first: first, second: second)
        activeCell = second
        status = "照片已交换，构图设置随照片保留"
    }

    private func saveTemplate() {
        let name = templateName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let template = QuickTemplate(name: name, layout: draft.layout, slots: requirements)
        model.perform { try model.change { state in
            state.templates.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            state.templates.append(template)
        } }
        templateName = ""
        status = "模板已保存"
    }

    private func requestTemplateName() {
        templateName = ""
        showTemplateNamePrompt = true
    }

    private func prepareShare() async {
        sharing = true
        defer { sharing = false }
        do {
            shareImage = try await renderer.render(draft: draft, assets: renderAssets, media: model.media, longEdge: 3000, originals: true, allowNetwork: model.allowCloudDownload)
            showShare = true
        } catch { status = error.localizedDescription }
    }

    func save() async {
        saving = true; defer { saving = false }
        do {
            let snapshot = draft
            let image = try await renderer.render(draft: snapshot, assets: renderAssets, media: model.media, longEdge: 3000, originals: true, allowNetwork: model.allowCloudDownload)
            let path = "creations/\(UUID().uuidString).jpg"
            let url = try model.media.url(path)
            try await Task.detached(priority: .userInitiated) {
                guard let data = image.jpegData(compressionQuality: 0.9) else { throw PhotoError.message("拼图导出失败") }
                try data.write(to: url, options: .atomic)
            }.value
            do {
                try model.change { $0.creations.append(Creation(collectionID: collectionID, kind: "collage", title: "拼图", path: path, sourceIDs: snapshot.cells.compactMap(\.assetID))) }
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
            status = "已保存到作品集创作"
        } catch { status = error.localizedDescription }
    }

    func recommend() async {
        guard !saving else { return }
        guard model.hasAnalysisService else { status = "请先在设置中配置多模态服务"; return }
        let requestDraft = draft
        let requestRequirements = requirements
        let requestCandidates = candidates
        let requestConfiguration = model.aiConfig
        let requestKey = Keychain.load()
        let requestVersion = recommendationVersion(
            draft: requestDraft,
            scope: scopeAllFinalists,
            candidates: requestCandidates,
            requirements: requestRequirements,
            configuration: requestConfiguration
        )
        let request = CollageRecommendationSnapshot(
            draft: requestDraft,
            requirements: requestRequirements,
            candidates: requestCandidates,
            version: requestVersion,
            key: requestKey
        )
        saving = true; defer { saving = false }
        do {
            let solution = try PhotoSearch.randomCombination(candidates: request.candidates, requirements: request.requirements, cells: request.draft.cells)
            var shortlist = solution.compactMap { cell in request.candidates.first { $0.id == cell.assetID } }
            for requirement in request.requirements {
                for asset in request.candidates.filter({ PhotoSearch.matches($0, requirement) }).shuffled().prefix(4) where !shortlist.contains(where: { $0.id == asset.id }) { shortlist.append(asset) }
            }
            for cell in request.draft.cells where cell.locked {
                if let asset = request.candidates.first(where: { $0.id == cell.assetID }), !shortlist.contains(where: { $0.id == asset.id }) { shortlist.append(asset) }
            }
            guard !shortlist.isEmpty else { throw PhotoError.message("当前筛选范围没有可用于 AI 搭配的照片") }
            var images: [UIImage] = []
            for asset in shortlist.prefix(10) {
                try Task.checkCancellation()
                images.append(try await model.media.image(asset, maxSize: 768, allowNetwork: model.allowCloudDownload))
            }
            shortlist = Array(shortlist.prefix(images.count))
            guard recommendationSnapshotIsCurrent(request) else {
                status = "选图范围或条件已变化，已忽略过期搭配"
                return
            }
            let mapping = shortlist.enumerated().map { "图片\($0.offset + 1)：\($0.element.id)，\($0.element.analysis?.labels.joined(separator: "、") ?? "未分析")" }.joined(separator: "\n")
            let constraints = String(data: try JSONEncoder().encode(request.requirements), encoding: .utf8)!
            let locks = String(data: try JSONEncoder().encode(request.draft.cells), encoding: .utf8)!
            let result = try await model.intelligence.response(prompt: "实际观察这些候选图片的色彩、构图和人物朝向，选择协调且不重复的搭配。返回JSON {\"ids\":[按格子顺序的真实ID],\"reason\":\"中文理由\"}。只允许以下候选ID，必须符合每格主体景别和锁定。候选：\(mapping)\n每格要求数据：\(constraints)\n当前格子和锁定数据：\(locks)", images: images, config: request.version.configuration, key: request.key)
            struct Recommendation: Decodable { var ids: [String]; var reason: String }
            let recommendation = try JSONDecoder().decode(Recommendation.self, from: Intelligence.json(result))
            guard recommendationSnapshotIsCurrent(request) else {
                status = "选图范围或条件已变化，已忽略过期搭配"
                return
            }
            guard recommendation.ids.count == request.draft.cells.count, Set(recommendation.ids).count == recommendation.ids.count else { throw PhotoError.message("AI 搭配数量无效") }
            for index in recommendation.ids.indices {
                guard let asset = shortlist.first(where: { $0.id == recommendation.ids[index] }), PhotoSearch.matches(asset, request.requirements[index]), !request.draft.cells[index].locked || request.draft.cells[index].assetID == asset.id else { throw PhotoError.message("AI 搭配超出来源或不符合模板") }
            }
            rememberUndo()
            for index in recommendation.ids.indices where !request.draft.cells[index].locked { draft.cells[index] = CollageCell(recommendation.ids[index]) }
            status = recommendation.reason
        } catch { status = error.localizedDescription }
    }
}

private struct CollageSnapshot {
    var draft: CollageDraft
    var requirements: [CollageSlot]
}

private struct CollageTemplatePreview: View {
    let layout: String

    var body: some View {
        GeometryReader { geometry in
            let size = CollageInteractionGeometry.aspectFit(aspect: 0.78, inside: geometry.size)
            let frames = previewFrames(size: size)
            ZStack {
                RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.primary.opacity(0.055))
                ForEach(frames.indices, id: \.self) { index in
                    let frame = frames[index]
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(PhotoPalette.accent.opacity(index == 0 ? 0.8 : 0.38))
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2)
                }
            }
            .frame(width: size.width, height: size.height)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityHidden(true)
    }

    private func previewFrames(size: CGSize) -> [LayoutRect] {
        var draft = CollageDraft(collectionID: "template-preview")
        draft.layout = layout
        draft.frame = 26
        return CollageInteractionGeometry.frames(draft: draft, size: size)
    }
}

private struct CollageRecommendationSnapshot {
    var draft: CollageDraft
    var requirements: [CollageSlot]
    var candidates: [LocalAsset]
    var version: CollageRecommendationVersion
    var key: String
}

private struct CollageInteractiveCanvas: View {
    @EnvironmentObject private var model: AppModel
    @Binding var draft: CollageDraft
    @Binding var activeCell: Int
    let assets: [LocalAsset]
    let onEditStarted: () -> Void
    let onEmptyCell: (Int) -> Void
    @State private var dragOrigin: CGPoint = .zero
    @State private var dragIndex: Int?
    @State private var pinchOrigin = 1.0
    @State private var pinchIndex: Int?

    private var lookup: [String: LocalAsset] { Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }

    var body: some View {
        GeometryReader { geometry in
            let aspect = CGFloat(draft.ratio)
            let size = CollageInteractionGeometry.aspectFit(aspect: aspect, inside: geometry.size)
            let frames = CollageInteractionGeometry.frames(draft: draft, size: size)
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(hex: draft.background))
                ForEach(draft.cells.indices, id: \.self) { index in
                    let frame = frames.indices.contains(index) ? frames[index] : LayoutRect(x: 0, y: 0, width: size.width, height: size.height)
                    let rect = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
                    cell(index, frame: rect)
                        .position(x: rect.midX, y: rect.midY)
                }
                if !draft.watermark.isEmpty {
                    let longEdge = Double(max(size.width, size.height))
                    Text(draft.watermark)
                        .font(.system(size: max(1, longEdge / 65)))
                        .foregroundStyle(.white)
                        .padding(2)
                        .background(.black.opacity(0.35))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(.trailing, 24 * longEdge / 3000)
                        .padding(.bottom, 24 * longEdge / 3000)
                        .allowsHitTesting(false)
                }
                RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.32), lineWidth: 1).allowsHitTesting(false)
            }
            .frame(width: size.width, height: size.height)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func cell(_ index: Int, frame: CGRect) -> some View {
        let value = draft.cells[index]
        ZStack {
            if let id = value.assetID, let asset = lookup[id] {
                AssetImage(asset: asset, size: 900, fill: !value.fit, aspect: nil)
                    .frame(width: frame.width, height: frame.height)
                    .scaleEffect(value.scale)
                    .offset(x: value.offsetX * frame.width, y: value.offsetY * frame.height)
                    .frame(width: frame.width, height: frame.height)
                    .clipped()
            } else {
                RoundedRectangle(cornerRadius: 5).fill(Color(white: 0.22))
                    .overlay {
                        VStack(spacing: 6) {
                            Image(systemName: "plus").font(.title3.weight(.medium))
                            Text("添加照片").font(.caption)
                        }.foregroundStyle(.white.opacity(0.85))
                    }
            }
            if activeCell == index {
                RoundedRectangle(cornerRadius: 5).strokeBorder(PhotoPalette.accent, lineWidth: 2.5)
            } else {
                RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(0.42), lineWidth: 1)
            }
        }
        .frame(width: frame.width, height: frame.height)
        .contentShape(Rectangle())
        .onTapGesture {
            activeCell = index
            if draft.cells[index].assetID == nil { onEmptyCell(index) }
        }
        .simultaneousGesture(dragGesture(index: index, frame: frame))
        .simultaneousGesture(magnificationGesture(index: index))
        .accessibilityElement()
        .accessibilityLabel("第 \(index + 1) 格\(value.assetID == nil ? "，空格" : "")")
        .accessibilityValue("\(value.offsetX),\(value.offsetY),\(value.scale)")
        .accessibilityAddTraits(.isButton)
    }

    private func dragGesture(index: Int, frame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 5)
            .onChanged { value in
                guard draft.cells[index].assetID != nil, !draft.cells[index].locked else { return }
                if dragIndex != index {
                    onEditStarted(); dragIndex = index; activeCell = index
                    dragOrigin = CGPoint(x: draft.cells[index].offsetX, y: draft.cells[index].offsetY)
                }
                let offset = CollageCropMath.offset(
                    origin: dragOrigin,
                    translation: value.translation,
                    cellSize: frame.size
                )
                draft.cells[index].offsetX = offset.x
                draft.cells[index].offsetY = offset.y
            }
            .onEnded { _ in dragIndex = nil }
    }

    private func magnificationGesture(index: Int) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                guard draft.cells[index].assetID != nil, !draft.cells[index].locked else { return }
                if pinchIndex != index {
                    onEditStarted(); pinchIndex = index; activeCell = index
                    pinchOrigin = draft.cells[index].scale
                }
                draft.cells[index].scale = CollageCropMath.scale(starting: pinchOrigin, magnification: value)
            }
            .onEnded { _ in pinchIndex = nil }
    }
}

private struct CollageTagFilterView: View {
    let assets: [LocalAsset]
    let library: [LibraryTag]
    @Binding var selected: Set<String>
    @Binding var any: Bool

    private var tags: [LibraryTag] {
        let labels = Set(assets.flatMap { $0.analysis?.labels ?? [] })
        let known = library.filter { labels.contains($0.name) }
        let knownNames = Set(known.map(\.name))
        return known + labels.subtracting(knownNames).sorted().map { LibraryTag($0, .other) }
    }

    var body: some View {
        Form {
            Toggle("满足任一标签", isOn: $any)
            ForEach(TagDomain.allCases, id: \.self) { domain in
                let domainTags = tags.filter { $0.domain == domain }
                if !domainTags.isEmpty {
                    DisclosureGroup {
                        ForEach(domainTags) { tag in
                            Button {
                                if !selected.insert(tag.name).inserted { selected.remove(tag.name) }
                            } label: {
                                HStack {
                                    Text(tag.name)
                                    Spacer()
                                    if selected.contains(tag.name) { Image(systemName: "checkmark.circle.fill").foregroundStyle(PhotoPalette.accent) }
                                }
                                .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                        }
                    } label: {
                        HStack {
                            Text(domain.title)
                            let count = domainTags.filter { selected.contains($0.name) }.count
                            if count > 0 { Text("\(count)").font(.caption).foregroundStyle(PhotoPalette.accent) }
                        }
                    }
                }
            }
            if selected.isEmpty { Text("当前范围还没有 AI 标签").font(.caption).foregroundStyle(.secondary) }
            Button("清除已选标签") { selected.removeAll() }
        }
        .scrollContentBackground(.hidden)
        .photoBackdrop()
    }
}

private extension Color {
    init(hex: String) { self.init(uiColor: UIColor(hex: hex)) }
}
