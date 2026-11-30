extension Workspace {
    @MainActor func normalizeContainers() {
        let root = rootTilingContainer
        root.unbindEmptyAndFlattenContainersRecursive()
        // rootTilingContainer.deriveAxLifeStatusRecursive()
        if config.enableNormalizationOppositeOrientationForNestedContainers {
            root.normalizeOppositeOrientationForNestedContainersRecursive(parentOrientation: nil)
        }
    }
}

extension TilingContainer {
    /// This function has probably way too many responsibilities:
    /// 1. It unbinds empty containers
    /// 2. It flattens containers that contain only a single child (excluding the root container)
    /// 3. It sets correct lifeStatus values
    ///
    /// todo: It's not clear what happens with mru in this function (does mru get rewritten by the recursive calls?).
    ///       Is it O(n^2) complexity?
    @MainActor fileprivate func unbindEmptyAndFlattenContainersRecursive() {
        if isRootContainer { // Special logic for root node to keep it always bound
            if let child = children.singleOrNil() as? TilingContainer, config.enableNormalizationFlattenContainers {
                child.unbindFromParent()
                for grandChild in child.children {
                    let data = grandChild.unbindFromParent()
                    grandChild.bind(to: self, adaptiveWeight: data.adaptiveWeight, index: INDEX_BIND_LAST)
                }
                self.copyFrom(child)
            }
            for child in children {
                (child as? TilingContainer)?.unbindEmptyAndFlattenContainersRecursive()
            }
            self.lifeStatus = .alive
        } else if let child = children.singleOrNil(), config.enableNormalizationFlattenContainers {
            child.unbindFromParent()
            let mru = parent?.mostRecentChild
            let previousBinding = unbindFromParent() // Kill the current node
            child.bind(to: previousBinding.parent, adaptiveWeight: previousBinding.adaptiveWeight, index: previousBinding.index)
            (child as? TilingContainer)?.unbindEmptyAndFlattenContainersRecursive()
            if mru != self {
                mru?.markAsMostRecentChild()
            } else {
                child.markAsMostRecentChild()
            }
        } else {
            var inhabitedChildrenCount = 0
            for child in children {
                (child as? TilingContainer)?.unbindEmptyAndFlattenContainersRecursive()
                inhabitedChildrenCount += child.tilingTreeNodeCasesOrDie().isInhabited ? 1 : 0
            }
            if children.isEmpty {
                unbindFromParent()
            }
            lifeStatus = derivedLifeStatus(inhabitedChildrenCount: inhabitedChildrenCount)
        }
    }

    /// Re-derives the life statuses of the containers below from their windows, without changing the tree.
    /// normalizeContainers sets them at the start of a session, but refresh() updates the windows' statuses after it, for
    /// example when windows come back after an unlock. Layout must not read a stale status: layoutTiles keeps the space of
    /// a skipped child in its siblings' weights
    @MainActor func refreshLifeStatusRecursive() {
        var inhabitedChildrenCount = 0
        for child in children {
            (child as? TilingContainer)?.refreshLifeStatusRecursive()
            inhabitedChildrenCount += child.tilingTreeNodeCasesOrDie().isInhabited ? 1 : 0
        }
        if !isRootContainer { // The root container is always alive, see unbindEmptyAndFlattenContainersRecursive
            lifeStatus = derivedLifeStatus(inhabitedChildrenCount: inhabitedChildrenCount)
        }
    }

    @MainActor private func derivedLifeStatus(inhabitedChildrenCount: Int) -> TilingContainerLifeStatus {
        if inhabitedChildrenCount == 1 && config.enableNormalizationFlattenContainers {
            .mustBeFlattened
        } else {
            inhabitedChildrenCount > 0 ? .alive : .deadOrInvisible
        }
    }
}
