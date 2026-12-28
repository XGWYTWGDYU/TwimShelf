import UIKit

extension UITraitCollection {
    /// Room for the wide layout: asked of the window, never of the device. An iPhone's window can be
    /// drawn large as well (iPhone Mirroring, the inner display of an iPhone Duo), and an iPad's can
    /// be narrow. A large iPhone held sideways is wide but low, and keeps the narrow layout.
    var isRoomy: Bool { horizontalSizeClass == .regular && verticalSizeClass == .regular }
}
