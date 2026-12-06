import RakerModel
import SafetyPolicy
import SpaceIndex

extension SafetyPolicy {
    /// The data an app manages that an item of a scanned tree is, is inside, or holds. The path
    /// tells the first three; for a folder, the tree also tells whether it holds a library
    /// package, such as a Photos library someone moved into it.
    public func managedLocation(of index: SizeTree.Index, in tree: SizeTree) -> ManagedLocation? {
        if let location = managedLocation(of: tree.path(of: index)) { return location }
        guard tree.kind(of: index) == .directory else { return nil }
        var stack = [index]
        while let current = stack.popLast() {
            for child in tree.children(of: current) {
                if isLibraryPackage(named: tree.name(of: child)) { return managedLocation(of: tree.path(of: child)) }
                if tree.kind(of: child) == .directory { stack.append(child) }
            }
        }
        return nil
    }
}

extension ManagedLocation {
    /// How a finding says the item is app data: who manages it, so the person is asked before
    /// staging it and it's skipped while the app runs.
    public var constraint: Constraint {
        .managedByApp(name: app, bundleIDs: bundleIDs)
    }

    /// What a list says about the item: what it is, and why removing it here breaks the app.
    public var findingExplanation: String {
        "\(title). \(explanation)"
    }
}
