import Common

struct FrozenWorld {
    let monitors: [FrozenMonitor]
    let floatingLayouts: [OpaqueWindowId: InitialFloatingLayout]
}
