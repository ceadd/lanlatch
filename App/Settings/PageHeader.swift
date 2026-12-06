import SwiftUI

/// The title row every Settings page starts with, so pages line up: title, optional subtitle, trailing actions.
struct PageHeader<Title: View, Subtitle: View, Actions: View>: View {
    @ViewBuilder var title: Title
    @ViewBuilder var subtitle: Subtitle
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                title
                    .font(.system(size: 20, weight: .bold))
                subtitle
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .layoutPriority(1)
            Spacer(minLength: 12)
            HStack(spacing: 8) { actions }
                .fixedSize()
        }
        .padding(.horizontal, PageMetrics.horizontal)
        .padding(.top, 18)
        .padding(.bottom, 6)
    }
}

extension PageHeader where Subtitle == EmptyView {
    init(@ViewBuilder title: () -> Title, @ViewBuilder actions: () -> Actions) {
        self.init(title: title, subtitle: { EmptyView() }, actions: actions)
    }
}

extension PageHeader where Subtitle == EmptyView, Actions == EmptyView {
    init(@ViewBuilder title: () -> Title) {
        self.init(title: title, subtitle: { EmptyView() }, actions: { EmptyView() })
    }
}

/// Shared spacing: the grouped forms' own inset, so headers line up with section cards.
enum PageMetrics {
    static let horizontal: CGFloat = 20
}

/// Secondary explanatory text under a control or in a section footer.
struct HelpText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// An inline validation or failure message under a control.
struct ErrorText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Palette.red)
            .fixedSize(horizontal: false, vertical: true)
    }
}
