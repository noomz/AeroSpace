@testable import AppBundle
import Common
import Testing

private func th(_ children: TemplateNode...) -> TemplateSplit { TemplateSplit(orientation: .h, layout: .tiles, children: children) }
private func tv(_ children: TemplateNode...) -> TemplateSplit { TemplateSplit(orientation: .v, layout: .tiles, children: children) }
private func thAcc(_ children: TemplateNode...) -> TemplateSplit { TemplateSplit(orientation: .h, layout: .accordion, children: children) }
private func s(_ split: TemplateSplit) -> TemplateNode { .split(split) }
private func slot(_ app: String) -> TemplateNode { .slot(appBundleId: app) }
private func tw(_ id: UInt64, _ app: String?) -> TemplateWindow { TemplateWindow(id: OpaqueWindowId(id), appBundleId: app) }

/// Fixtures ported from aerospace-responsive src/template.rs. Its containers alternate axis implicitly; here every
/// split names its orientation. One deliberate difference: unmatched windows keep their given (current tree) order
/// instead of being sorted by id.
@Suite
struct ProjectTemplateTest {
    @Test func firstMatchingSlotDepthFirstWins() {
        assertEquals(project(th(slot("m"), slot("m")), [tw(3, "m"), tw(1, "m"), tw(2, "m")]), h(w(1), w(2), w(3)).asSplit)
        // A nested slot comes before a later top-level one
        assertEquals(project(th(s(tv(slot("x"), slot("m"))), slot("m")), [tw(1, "m"), tw(2, "x")]), v(w(2), w(1)).asSplit)
    }

    @Test func restGoesToTheEndOfTheRootInGivenOrder() {
        let template = th(slot("a"), s(tv(slot("b"), slot("c"))))
        let windows = [tw(7, "z"), tw(2, "y"), tw(1, "a"), tw(5, "b"), tw(6, "c"), tw(8, nil)]
        assertEquals(project(template, windows), h(w(1), v(w(5), w(6)), w(7), w(2), w(8)).asSplit)
    }

    @Test func manyWindowsInASlotSitSideBySideLowestIdFirst() {
        let template = th(slot("a"), s(tv(slot("b"), slot("c"))))
        assertEquals(project(template, [tw(9, "b"), tw(4, "b"), tw(1, "a"), tw(5, "c")]), h(w(1), v(w(4), w(9), w(5))).asSplit)
    }

    @Test func emptySplitIsDroppedAndOneChildSplitCollapses() {
        let template = th(slot("a"), s(tv(slot("b"), slot("c"))), slot("d"))
        assertEquals(project(template, [tw(1, "a"), tw(4, "d")]), h(w(1), w(4)).asSplit)
        assertEquals(project(template, [tw(1, "a"), tw(3, "c"), tw(4, "d")]), h(w(1), w(3), w(4)).asSplit)
    }

    @Test func collapseExposesSameOrientationNestingWhichMerges() {
        let windows = [tw(1, "a"), tw(2, "b"), tw(3, "c"), tw(4, "d")]
        // h[a, v[h[b, c]], d]: v has one child, so h[b, c] lands in the h root and merges
        assertEquals(project(th(slot("a"), s(tv(s(th(slot("b"), slot("c"))))), slot("d")), windows), h(w(1), w(2), w(3), w(4)).asSplit)
        // h[a, v[h[v[b, c]], d]]: the h collapses and its v merges into the outer v
        let deeper = th(slot("a"), s(tv(s(th(s(tv(slot("b"), slot("c"))))), slot("d"))))
        assertEquals(project(deeper, windows), h(w(1), v(w(2), w(3), w(4))).asSplit)
        // An opposite-orientation child stays nested: v[h[b], h[c, e]] -> v[b, h[c, e]]
        let opposite = th(slot("a"), s(tv(s(th(slot("b"))), s(th(slot("c"), slot("e"))))))
        assertEquals(
            project(opposite, [tw(1, "a"), tw(2, "b"), tw(3, "c"), tw(5, "e")]),
            h(w(1), v(w(2), h(w(3), w(5)))).asSplit,
        )
    }

    @Test func sameOrientationWithAnotherLayoutStaysNested() {
        assertEquals(project(th(slot("a"), s(thAcc(slot("b"), slot("c")))), [tw(1, "a"), tw(2, "b"), tw(3, "c")]), h(w(1), hAcc(w(2), w(3))).asSplit)
    }

    @Test func rootTakesThePlaceOfItsOnlySplit() {
        let template = th(slot("a"), s(tv(slot("b"), s(th(slot("c"), slot("d"))))))
        assertEquals(project(template, [tw(2, "b"), tw(3, "c"), tw(4, "d")]), v(w(2), h(w(3), w(4))).asSplit)
        // A rest window keeps the root two-child, so no promotion
        assertEquals(project(template, [tw(2, "b"), tw(3, "c"), tw(9, "z")]), h(v(w(2), w(3)), w(9)).asSplit)
    }

    @Test func singleWindowAndEmptyWorkspace() {
        let template = tv(s(th(slot("a"), slot("b"))))
        assertEquals(project(template, [tw(1, "b")]), v(w(1)).asSplit)
        assertEquals(project(template, []), v().asSplit)
    }

    @Test func motivatingCaseIsCanonicalUnderEveryNormalization() {
        let template = th(slot("line"), s(tv(slot("igcl"), slot("msgr"))))
        let tree = project(template, [tw(49, "msgr"), tw(10, "igcl"), tw(44, "line")])
        assertEquals(tree, h(w(44), v(w(10), w(49))).asSplit)
        for flags in allNormalizationFlags {
            assertEquals(tree.canonical(flags), tree, additionalMsg: "\(flags)")
        }
    }
}
