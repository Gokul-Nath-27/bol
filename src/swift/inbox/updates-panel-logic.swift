import CoreGraphics
import Foundation

enum UpdatesPanelLogic {
	static let itemLimit = 10
	static let margin: CGFloat = 12
	static let size = CGSize(width: 380, height: 460)

	static func items(unread: [InboxItem], history: [InboxItem], limit: Int = itemLimit) -> [InboxItem] {
		Array((unread + history).sorted { $0.createdAt > $1.createdAt }.prefix(limit))
	}

	static func moved(from index: Int?, by delta: Int, count: Int) -> Int? {
		guard count > 0 else { return nil }
		guard let index else { return delta >= 0 ? 0 : count - 1 }
		return min(max(index + delta, 0), count - 1)
	}

	static func origin(visibleFrame: CGRect, size: CGSize = size) -> CGPoint {
		CGPoint(
			x: visibleFrame.maxX - size.width - margin,
			y: visibleFrame.maxY - size.height - margin)
	}

	static func frame(visibleFrame: CGRect, contentHeight: CGFloat) -> CGRect {
		let height = min(max(contentHeight, 120), min(size.height, visibleFrame.height - margin * 2))
		let sized = CGSize(width: size.width, height: height)
		return CGRect(origin: origin(visibleFrame: visibleFrame, size: sized), size: sized)
	}
}
