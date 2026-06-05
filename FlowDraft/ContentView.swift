//
//  ContentView.swift
//  FlowDraft
//
//  The subtitle UI: a sleek dark capsule with a small status row, the live Bangla
//  line, and a dimmed English source line.
//

import SwiftUI

struct ContentView: View {

    /// Observed view model. `@Observable` means SwiftUI tracks exactly the
    /// properties read in `body` and re-renders the hosting view on change.
    var viewModel: TranslationViewModel

    /// Preferred Bengali display font. `.custom` gracefully falls back to the
    /// system font (which already renders Bengali) if the font isn't installed.
    private let banglaFont = "Noto Sans Bengali"

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            statusRow

            Text(displayedBangla)
                .font(.custom(banglaFont, size: 27).weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
                .minimumScaleFactor(0.6)
                .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(.easeInOut(duration: 0.22), value: viewModel.banglaText)

            if !viewModel.englishText.isEmpty {
                Text(viewModel.englishText)
                    .font(.system(size: 12, weight: .regular, design: .rounded))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .background(capsule)
        .padding(12)
    }

    private var displayedBangla: String {
        viewModel.banglaText.isEmpty ? "শোনা হচ্ছে…" : viewModel.banglaText   // "Listening…"
    }

    private var statusRow: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(viewModel.status.color)
                .frame(width: 8, height: 8)
                .shadow(color: viewModel.status.color.opacity(0.8), radius: 3)
            Text(viewModel.status.label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)
            Spacer(minLength: 8)
            Text("FlowDraft")
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.35))
                .tracking(0.5)
        }
    }

    private var capsule: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        return shape
            .fill(.ultraThinMaterial)
            .overlay(shape.fill(Color.black.opacity(0.5)))
            .overlay(shape.strokeBorder(Color.white.opacity(0.09), lineWidth: 1))
            .compositingGroup()
            .shadow(color: .black.opacity(0.45), radius: 20, y: 9)
    }
}

#Preview {
    let vm = TranslationViewModel()
    vm.status = .capturing
    vm.englishText = "So the key takeaway from today's sync is shipping by Friday."
    vm.banglaText = "তাহলে আজকের আলোচনার মূল কথা হলো শুক্রবারের মধ্যে রিলিজ করা।"
    return ContentView(viewModel: vm)
        .frame(width: 760, height: 128)
        .background(.black)
}
