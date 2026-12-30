import SwiftUI
import PhotoCore

/// Membership is derived from the current library so undo, re-selection and
/// removal from a portfolio immediately change the next step.
struct SelectionJourney {
    enum Step: Int, CaseIterable {
        case source, coarse, fine, library, collage
        var title: String { ["导入", "初筛", "精筛", "入库", "拼图"][rawValue] }
    }
    let coarseLeft: Int
    let fineLeft: Int
    let eligible: Int
    let finalists: [String]
    let unfiled: [String]
    let destinations: [Portfolio]
    let step: Step
    init(batch: ImportBatch, portfolios: [Portfolio]) {
        coarseLeft = batch.photos.filter { $0.coarse == .unseen }.count
        fineLeft = batch.photos.filter { $0.admitted && $0.fine == .unseen }.count
        eligible = batch.photos.filter(\.admitted).count
        let ids = batch.photos.filter(\.finalist).map(\.assetID)
        finalists = ids
        let selected = Set(ids)
        destinations = portfolios.filter { !selected.isDisjoint(with: $0.assetIDs) }
        let assigned = Set(destinations.lazy.flatMap(\.assetIDs))
        unfiled = ids.filter { !assigned.contains($0) }
        if batch.photos.isEmpty { step = .source }
        else if coarseLeft > 0 || eligible == 0 { step = .coarse }
        else if fineLeft > 0 || ids.isEmpty { step = .fine }
        else { step = unfiled.isEmpty ? .collage : .library }
    }

    var nextTitle: String {
        switch step {
        case .source: "导入照片"
        case .coarse: coarseLeft > 0 ? "初筛还剩 \(coarseLeft) 张" : "回看初筛"
        case .fine: fineLeft > 0 ? "精筛还剩 \(fineLeft) 张" : "回看精筛"
        case .library: "\(unfiled.count) 张待入库"
        case .collage: "已入库 · 可以拼图"
        }
    }

    /// Called inside AppModel.change, so a failed save cannot leave an empty
    /// portfolio behind or make the UI advance to creation.
    static func file(_ selection: Set<String>, batchID: String, into target: String?,
                     name: String, state: inout LocalLibraryState) throws -> String {
        guard let batch = state.batches.first(where: { $0.id == batchID }) else {
            throw PhotoError.message("找不到本次导入")
        }
        let ids = batch.photos.filter { $0.finalist && selection.contains($0.assetID) }.map(\.assetID)
        guard !ids.isEmpty, Set(ids) == selection, selection.isSubset(of: Set(state.assets.map(\.id))) else {
            throw PhotoError.message("请选择本次精筛保留的照片")
        }
        if let target {
            try state.addToPortfolio(ids, portfolioID: target)
            return target
        }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw PhotoError.message("填写作品集名称") }
        var portfolio = Portfolio(name: title)
        portfolio.date = state.assets.lazy.filter { selection.contains($0.id) }.compactMap(\.takenAt).min() ?? batch.createdAt
        portfolio.assetIDs = ids
        portfolio.coverID = ids.first
        state.portfolios.append(portfolio)
        return portfolio.id
    }
}

struct JourneySteps: View {
    let active: SelectionJourney.Step
    let journey: SelectionJourney
    let choose: (SelectionJourney.Step) -> Void
    var body: some View {
        HStack(spacing: 2) {
            ForEach(SelectionJourney.Step.allCases, id: \.rawValue) { step in
                let current = step == active
                let available = step == .source || step == .coarse ||
                    (step == .fine && journey.eligible > 0) ||
                    (step == .library && !journey.finalists.isEmpty) ||
                    (step == .collage && !journey.destinations.isEmpty)
                Button { choose(step) } label: {
                    VStack(spacing: 5) {
                        Text(step.title).font(.subheadline.weight(current ? .bold : .medium))
                            .lineLimit(1).minimumScaleFactor(0.7)
                        Capsule().fill(current ? PhotoPalette.accent : Color.secondary.opacity(0.13))
                            .frame(height: 3)
                    }.frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(current ? PhotoPalette.accent : available ? Color.primary : Color.secondary.opacity(0.6))
                .accessibilityLabel(step.title)
                .accessibilityAddTraits(current ? .isSelected : [])
                .disabled(!available)
            }
        }.padding(.horizontal, 12)
    }
}

struct BatchLibraryView: View {
    @EnvironmentObject var model: AppModel
    let batch: ImportBatch
    let journey: SelectionJourney
    let openCollage: (String) -> Void
    let openPortfolio: (String) -> Void
    @State private var selected = Set<String>()
    @State private var name = ""
    @State private var destination: String?
    @State private var confirmation: String?
    @State private var failure: String?
    @State private var saving = false
    @State private var choosingAnother = false
    private var offersDestinations: Bool {
        journey.unfiled.isEmpty && journey.destinations.count > 1 && !choosingAnother
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let id = confirmation, let portfolio = journey.destinations.first(where: { $0.id == id }) {
                    VStack(spacing: 14) {
                        Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(PhotoPalette.accent)
                        Text("已加入「\(portfolio.name)」").font(.title3.bold())
                        Button { openCollage(id) } label: {
                            Label("开始拼图", systemImage: "square.grid.2x2").frame(maxWidth: .infinity, minHeight: 44)
                        }.buttonStyle(.borderedProminent).foregroundStyle(PhotoPalette.onAccent)
                        Button("查看作品集") { openPortfolio(id) }
                        Button(journey.unfiled.isEmpty ? "加入其他作品集" : "继续入库") {
                            selected = Set(journey.unfiled.isEmpty ? journey.finalists : journey.unfiled)
                            name = batch.name; destination = nil; confirmation = nil; choosingAnother = true
                        }.font(.subheadline)
                    }.padding(20).photoGlass(cornerRadius: 24)
                } else if offersDestinations {
                    Text("选择作品集开始拼图").font(.headline)
                    ForEach(journey.destinations) { portfolio in
                        Button { openCollage(portfolio.id) } label: {
                            HStack(spacing: 12) {
                                if let id = portfolio.coverID, let asset = model.assetByID[id] {
                                    AssetImage(asset: asset, size: 240, fill: true, aspect: 1)
                                        .frame(width: 60, height: 60).clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                                Text(portfolio.name).font(.headline)
                                Spacer()
                                Image(systemName: "square.grid.2x2")
                            }.padding(12).photoGlass(cornerRadius: 20)
                        }.buttonStyle(.plain)
                    }
                    Button("加入其他作品集") { choosingAnother = true }
                } else {
                    HStack {
                        Text("本次精筛 · \(journey.finalists.count) 张").font(.headline)
                        Spacer()
                        Button(selected.count == journey.finalists.count ? "取消全选" : "全选") {
                            selected = selected.count == journey.finalists.count ? [] : Set(journey.finalists)
                        }
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 5)], spacing: 5) {
                        ForEach(journey.finalists, id: \.self) { id in
                            if let photo = model.assetByID[id] {
                                Button {
                                    if !selected.insert(id).inserted { selected.remove(id) }
                                } label: {
                                    AssetImage(asset: photo, size: 360, fill: true, aspect: 1)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                        .overlay(alignment: .topTrailing) {
                                            Image(systemName: selected.contains(id) ? "checkmark.circle.fill" : "circle")
                                                .symbolRenderingMode(.palette).foregroundStyle(.white, PhotoPalette.accent)
                                                .background(.black.opacity(0.24), in: Circle()).padding(7)
                                        }
                                }.buttonStyle(.plain).accessibilityLabel(photo.name)
                                .accessibilityAddTraits(selected.contains(id) ? .isSelected : [])
                            }
                        }
                    }
                }
            }.padding(16).frame(maxWidth: 850).frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {
            if confirmation == nil && !offersDestinations {
                VStack(spacing: 8) {
                    HStack {
                        Menu {
                            Button("新建作品集") { destination = nil }
                            ForEach(model.state.portfolios) { portfolio in
                                Button(portfolio.name) { destination = portfolio.id }
                            }
                        } label: {
                            Label(model.state.portfolios.first { $0.id == destination }?.name ?? "新建作品集",
                                  systemImage: "folder.badge.plus").lineLimit(1)
                        }
                        if destination == nil {
                            TextField("作品集名称", text: $name).textFieldStyle(.roundedBorder)
                                .submitLabel(.done)
                        }
                    }.frame(minHeight: 38)
                    Button(action: file) {
                        Text("确认入库 · \(selected.count) 张").frame(maxWidth: .infinity, minHeight: 36)
                    }.buttonStyle(.borderedProminent).foregroundStyle(PhotoPalette.onAccent)
                    .accessibilityIdentifier("journey-file")
                    .disabled(saving || selected.isEmpty || (destination == nil && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }.padding(12).frame(maxWidth: 560).photoGlass(cornerRadius: 24).padding(.horizontal, 12)
            }
        }
        .onAppear {
            if name.isEmpty {
                name = batch.name
                selected = Set(journey.unfiled.isEmpty ? journey.finalists : journey.unfiled)
            }
            if journey.unfiled.isEmpty, confirmation == nil, journey.destinations.count == 1 {
                confirmation = journey.destinations.first?.id
            }
        }
        .alert("未能入库", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func file() {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            var savedID: String?
            try model.change { state in
                savedID = try SelectionJourney.file(selected, batchID: batch.id, into: destination, name: name, state: &state)
            }
            confirmation = savedID
        } catch { failure = error.localizedDescription }
    }
}
