//
//  LCAppSkeletonBanner.swift
//  LiveContainerSwiftUI
//

import SwiftUI

struct LCAppSkeletonBanner: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RoundedRectangle(cornerRadius: 13)
                .fill(Color.gray.opacity(0.28))
                .frame(width: 48, height: 48)

            RoundedRectangle(cornerRadius: 4)
                .fill(Color.gray.opacity(0.28))
                .frame(height: 15)

            RoundedRectangle(cornerRadius: 6)
                .fill(Color.gray.opacity(0.22))
                .frame(width: 82, height: 18)

            Spacer(minLength: 0)

            RoundedRectangle(cornerRadius: 16)
                .fill(Color.gray.opacity(0.28))
                .frame(height: 33)
        }
        .padding(13)
        .frame(height: 172)
        .background(RoundedRectangle(cornerRadius: 20).fill(Color.gray.opacity(0.12)))
    }
}
