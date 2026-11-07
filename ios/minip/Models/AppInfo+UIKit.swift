import UIKit

extension AppInfo.EdgeInsets {
    func toUIEdgeInsets() -> UIEdgeInsets {
        UIEdgeInsets(top: top ?? .zero, left: left ?? .zero, bottom: bottom ?? .zero, right: right ?? .zero)
    }
}
