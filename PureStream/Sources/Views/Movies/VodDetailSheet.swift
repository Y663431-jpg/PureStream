import SwiftUI

struct VodDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var libraryManager: LibraryManager

    let vod: VodItem
    let onSelectEpisode: (Int, Int) -> Void

    @State private var selectedSourceIndex: Int = 0

    private var isFavorite: Bool {
        libraryManager.isFavorite(id: "vod_\(vod.id)")
    }

    private var currentSource: VodPlaySource? {
        guard vod.playSources.indices.contains(selectedSourceIndex) else { return nil }
        return vod.playSources[selectedSourceIndex]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    headerSection

                    actionButtons

                    if vod.playSources.isEmpty {
                        Text("该影片暂无可用的播放线路")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    } else {
                        if vod.playSources.count > 1 {
                            sourcePickerSection
                        }
                        if let source = currentSource {
                            episodesSection(source: source)
                        }
                    }

                    if !vod.summary.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("简介")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(vod.summary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineSpacing(4)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(PureTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14))
                    }
                }
                .padding(16)
            }
            .background(PureTheme.background.ignoresSafeArea())
            .navigationTitle("影片详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
        }
    }

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 14) {
            PureTheme.elevatedSurface
                .frame(width: 96, height: 140)
                .overlay {
                    CachedAsyncImage(
                        urlString: vod.coverURL,
                        headers: vod.headers,
                        contentMode: .fill,
                        placeholderIcon: "film"
                    )
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(PureTheme.hairlineBorder, lineWidth: 0.7)
                }
                .clipped()

            VStack(alignment: .leading, spacing: 6) {
                Text(vod.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                if !vod.badgeText.isEmpty {
                    Text(vod.badgeText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(PureTheme.accent)
                }

                let meta = [vod.typeName, vod.year, vod.area].filter { !$0.isEmpty }.joined(separator: " · ")
                if !meta.isEmpty {
                    Text(meta)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !vod.updateTime.isEmpty {
                    Text("更新：\(vod.updateTime)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Text("来源：\(vod.sourceName)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 12) {
            Button {
                HapticManager.shared.tap()
                onSelectEpisode(selectedSourceIndex, 0)
            } label: {
                Label("立即播放", systemImage: "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PureTheme.invertedText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.primary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .disabled(vod.playSources.isEmpty)

            Button {
                libraryManager.toggleFavorite(vod: vod)
                HapticManager.shared.impact()
            } label: {
                Label(isFavorite ? "已收藏" : "收藏", systemImage: isFavorite ? "star.fill" : "star")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isFavorite ? .yellow : .primary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(PureTheme.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(PureTheme.hairlineBorder, lineWidth: 0.7)
                    }
            }
        }
    }

    private var sourcePickerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("播放线路")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(vod.playSources.enumerated()), id: \.element.id) { idx, source in
                        let selected = idx == selectedSourceIndex
                        Button {
                            selectedSourceIndex = idx
                            HapticManager.shared.selection()
                        } label: {
                            HStack(spacing: 4) {
                                Text(source.name)
                                if source.containsHLS {
                                    Text("M3U8")
                                        .font(.system(size: 9, weight: .bold))
                                        .opacity(0.8)
                                }
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(selected ? PureTheme.invertedText : .primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(selected ? Color.primary : PureTheme.cardBackground, in: Capsule())
                            .overlay {
                                if !selected {
                                    Capsule().strokeBorder(PureTheme.hairlineBorder, lineWidth: 0.7)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func episodesSection(source: VodPlaySource) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("选集播放")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text("共 \(source.episodes.count) 集")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            let columns = [GridItem(.adaptive(minimum: 84), spacing: 8)]
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Array(source.episodes.enumerated()), id: \.element.id) { idx, ep in
                    Button {
                        HapticManager.shared.tap()
                        onSelectEpisode(selectedSourceIndex, idx)
                    } label: {
                        Text(ep.title)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 10)
                            .background(PureTheme.cardBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(PureTheme.hairlineBorder, lineWidth: 0.7)
                            }
                    }
                }
            }
        }
    }
}
