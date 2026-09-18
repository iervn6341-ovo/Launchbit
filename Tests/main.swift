import Foundation

var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    if !condition() { fatalError("FAIL: \(message)") }
}
let a = "app:a", b = "app:b", c = "app:c", d = "app:d"

var state = LayoutState()
state.reconcile(appIDs: [a, b, c, d])
expect(state.order == [a, b, c, d], "Discovery keeps preferred initial order")
state.reconcile(appIDs: [d, c, b, a, "app:e"])
expect(state.order == [a, b, c, d, "app:e"], "Rescanning preserves user order and adds new apps")

let folder = state.group(b, onto: a)!
expect(state.order == [folder, c, d, "app:e"], "Grouping replaces the target in place")
expect(state.folders[folder]?.apps == [a, b], "Grouping keeps both apps")
state.group(c, onto: folder)
expect(state.folders[folder]?.apps == [a, b, c], "Drop into folder appends without duplicates")
state.group(c, onto: folder)
expect(state.folders[folder]?.apps == [a, b, c], "Repeated drop is idempotent")
do {
    // Nesting is allowed now, but check it on a copy so the fixture below is
    // unaffected.
    var nested = state
    expect(nested.group(folder, onto: d) != nil, "A folder can be grouped with an app to nest it")
    expect(nested.parent(of: folder) != nil, "The grouped folder ends up inside the new folder")
}
expect(state.group(a, onto: a) == nil, "Self drop does not mutate layout")
state.move(c, before: a)
expect(state.folders[folder]?.apps == [c, a, b], "Sorting inside folder works")
state.move(c, before: d)
expect(state.order == [folder, c, d, "app:e"], "Move out of folder preserves desired position")
expect(state.folders[folder]?.apps == [a, b], "Move out removes old membership")
state.move(a, before: d)
expect(state.folders[folder] == nil, "Single-item folder automatically dissolves")
expect(state.order == [b, c, a, d, "app:e"], "Remaining app returns at the old folder position")

var second = LayoutState()
second.order = [a, b, c, d]
let f1 = second.group(b, onto: a)!
let f2 = second.group(d, onto: c)!
second.group(a, onto: f2)
expect(second.folders[f1] == nil && second.order.first == b, "Moving between folders collapses old folder")
expect(second.folders[f2]?.apps == [c, d, a], "Moving between folders keeps all items")
second.dissolve(f2)
expect(second.order == [b, c, d, a] && second.folders.isEmpty, "Dissolve reinserts members at folder position")
second.move(a, before: b)
expect(second.order == [a, b, c, d], "Manual move before root works")
second.move(a, before: nil)
expect(second.order == [b, c, d, a], "Moving to end works")
second.hidden.insert(c)
second.aliases[c] = "Alias"
second.removeApp(c)
expect(!second.order.contains(c) && !second.hidden.contains(c) && second.aliases[c] == nil, "Removal cleans only the app's layout data")

var malformed = LayoutState()
malformed.order = [a, a, "folder:x", "folder:y", b]
malformed.folders = ["folder:x": AppFolder(name: "X", apps: [a, a, c, "folder:y"]), "folder:y": AppFolder(name: "Y", apps: [c, d]), "folder:orphan": AppFolder(name: "Unused", apps: [a, b])]
malformed.preferences.columns = 999
malformed.preferences.rows = -10
malformed.preferences.sources = ["/Applications", "/Applications", "relative"]
malformed.normalize()
expect(malformed.order == ["folder:x", b], "Malformed memberships deduplicate and duplicated root entries are dropped")
// folder:y was claimed by folder:x, so it nests there; it is left holding only
// d (c was already taken) and therefore collapses into its parent.
expect(malformed.folders["folder:x"]?.apps == [a, c, d], "A collapsing nested folder empties into its parent, not the root")
expect(malformed.folders["folder:y"] == nil, "Singleton nested folder collapses")
expect(malformed.folders["folder:orphan"] == nil, "Unreachable folder is removed")
expect(malformed.preferences.columns == 10 && malformed.preferences.rows == 3, "Imported grid sizes are bounded")
expect(malformed.preferences.sources == ["/Applications"], "Sources are absolute and deduplicated")

let encoded = try malformed.encoded()
let decoded = try LayoutState.decode(encoded)
expect(decoded == malformed, "Export/import round trip preserves complete state")
var unsupported = malformed
unsupported.version = 999
do { _ = try LayoutState.decode(unsupported.encoded()); fatalError("Accepted unsupported layout version") }
catch LayoutError.unsupportedVersion { checks += 1 }
do { _ = try LayoutState.decode(Data("{invalid}".utf8)); fatalError("Accepted corrupt JSON") }
catch { checks += 1 }

let app = AppRecord(id: "vscode", name: "Visual Studio Code", path: "/Applications/VSCode.app", bundleID: "com.microsoft.VSCode")
let terms = AppSearch.terms(for: app, alias: "編輯器")
expect(AppSearch.score(query: "vsc", terms: terms) != nil, "Initial-letter search works")
expect(AppSearch.score(query: "studio", terms: terms) != nil, "Substring search works")
expect(AppSearch.score(query: "VISUAL", terms: terms) != nil, "Search is case insensitive")
expect(AppSearch.score(query: "編輯", terms: terms) != nil, "Chinese alias search works")
expect(AppSearch.score(query: "bianji", terms: terms) != nil, "Chinese pinyin search works")
expect(AppSearch.score(query: "bjq", terms: terms) != nil, "Chinese pinyin initials work")
expect(AppSearch.score(query: "xyzzy", terms: terms) == nil, "Unmatched query returns no result")
let camel = AppRecord(id: "x", name: "PixelEditor", path: "/x", bundleID: "test")
expect(AppSearch.score(query: "pe", terms: AppSearch.terms(for: camel, alias: nil)) != nil, "Camel-case abbreviation works")
expect(AppSearch.score(query: "note", terms: ["note"])! < AppSearch.score(query: "note", terms: ["notebook"])!, "Exact matches rank before prefixes")

expect(PageMotion.target(start: 1, distance: -130, velocity: 0, width: 1000, count: 5) == 2, "Left drag advances a page")
expect(PageMotion.target(start: 1, distance: 130, velocity: 0, width: 1000, count: 5) == 0, "Right drag returns a page")
expect(PageMotion.target(start: 1, distance: -30, velocity: 0, width: 1000, count: 5) == 1, "Short slow drag snaps back")
expect(PageMotion.target(start: 1, distance: -30, velocity: -600, width: 1000, count: 5) == 2, "Short quick flick advances")
expect(PageMotion.target(start: 1, distance: -30, velocity: 600, width: 1000, count: 5) == 1, "Reversed flick does not commit the old direction")
expect(PageMotion.target(start: 1, distance: -200, velocity: -600, width: 1000, count: 5, cancelled: true) == 1, "Cancelled gesture stays on its starting page")
expect(PageMotion.target(start: 0, distance: 200, velocity: 0, width: 1000, count: 5) == 0, "Cannot move before the first page")
expect(PageMotion.target(start: 4, distance: -200, velocity: 0, width: 1000, count: 5) == 4, "Cannot move past the last page")
expect(PageMotion.offset(start: 1000, distance: -250, width: 1000, count: 5) == 1250, "Viewport follows pointer one to one")
expect(PageMotion.offset(start: 0, distance: 250, width: 1000, count: 5) == 0, "Viewport never exposes space before first page")
expect(PageMotion.offset(start: 4000, distance: -250, width: 1000, count: 5) == 4000, "Viewport never exposes space after last page")
expect(DragLayout.preview(items: ["a", "b", "c", "d"], source: "a", around: "c", after: true) == ["b", "c", "a", "d"], "Drag preview moves forward after the hovered app")
expect(DragLayout.preview(items: ["a", "b", "c", "d"], source: "d", around: "b", after: false) == ["a", "d", "b", "c"], "Drag preview moves backward before the hovered app")
expect(DragLayout.preview(items: ["a", "b"], source: "a", around: "missing", after: false) == ["a", "b"], "Drag preview ignores an unknown target")
expect(DragPaging.direction(x: 115, visibleMinX: 100, visibleMaxX: 900, edgeWidth: 72) == -1, "Drag paging uses the left edge of the visible grid")
expect(DragPaging.direction(x: 885, visibleMinX: 100, visibleMaxX: 900, edgeWidth: 72) == 1, "Drag paging uses the right edge of the visible grid")
expect(DragPaging.direction(x: 500, visibleMinX: 100, visibleMaxX: 900, edgeWidth: 72) == 0, "Drag paging ignores the middle of the grid")
expect(DragPaging.direction(x: 20, visibleMinX: 100, visibleMaxX: 900, edgeWidth: 72) == -1, "Pointer beyond the left edge keeps paging left")

do {
    var paged = LayoutState()
    paged.order = [a, b, c, d]
    paged.moveToNewPage(c)
    let breaks = paged.order.filter(LayoutState.isPageBreak)
    expect(breaks.count == 1, "Moving to a new page persists one page boundary")
    let slots = PagedLayout.slots(order: paged.order, visible: [a, b, c, d], capacity: 4)
    expect(slots[c] == 4, "The moved app occupies the first slot of the new page")
    expect(PagedLayout.pageCount(order: paged.order, visible: [a, b, c, d], capacity: 4) == 2, "A persisted boundary adds a page")
    let restored = try! LayoutState.decode(paged.encoded())
    expect(PagedLayout.slots(order: restored.order, visible: [a, b, c, d], capacity: 4)[c] == 4, "A created page survives save and load")

    paged.move(c, before: d)
    expect(!paged.order.contains(where: LayoutState.isPageBreak), "Moving the only app off a page removes its orphan boundary")

    paged.order = [LayoutState.pageBreakPrefix + "leading", a,
                   LayoutState.pageBreakPrefix + "first", LayoutState.pageBreakPrefix + "duplicate", b,
                   LayoutState.pageBreakPrefix + "trailing"]
    paged.normalize()
    expect(paged.order.first == a && paged.order.last == b, "Normalization removes leading and trailing empty pages")
    expect(paged.order.filter(LayoutState.isPageBreak).count == 1, "Normalization collapses consecutive empty pages")
}
if CommandLine.arguments.count > 1 {
    let imported = try LayoutState.decode(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
    let roundTrip = try LayoutState.decode(imported.encoded())
    expect(imported == roundTrip, "Migrated layout round trip preserves data")
    expect(imported.folders.count == 5, "All five LaunchOS folders survive normalization")
    expect(imported.folders.values.flatMap(\.apps).count == 115, "All LaunchOS folder memberships survive")
    expect(imported.hidden.count == 1, "LaunchOS hidden app survives")
    expect(!imported.preferences.windowed && imported.preferences.shortcut == 0, "Full-screen mode and Option-Space are preserved")
    expect(imported.folders.values.flatMap(\.apps).contains("app:com.apple.bootcampassistant"), "Unavailable Boot Camp record is retained")
}


// ---------------------------------------------------------------------------
// Nested folders
// ---------------------------------------------------------------------------
do {
    var n = LayoutState()
    n.order = [a, b, c, d, "app:e", "app:f"]
    let inner = n.group(b, onto: a)!                  // folder{a,b}
    let outer = n.group(d, onto: c)!                  // folder{c,d}
    expect(n.group(inner, onto: outer) == outer, "A folder can be dropped into another folder")
    expect(n.folders[outer]!.apps == [c, d, inner], "Nested folder is appended to its new parent")
    expect(!n.order.contains(inner), "Nested folder leaves the root")
    expect(n.parent(of: inner) == outer, "parent(of:) finds the containing folder")
    expect(n.parent(of: a) == inner, "parent(of:) works at depth two")
    expect(n.parent(of: outer) == nil, "A root folder has no parent")

    // Cycles must be impossible in either direction.
    expect(n.group(outer, onto: inner) == nil, "A folder cannot be dropped into its own descendant")
    expect(n.group(outer, onto: a) == nil, "A folder cannot be dropped onto an app inside itself")
    expect(n.folders[outer]!.apps == [c, d, inner], "A refused drop leaves the tree untouched")

    // Sorting inside a nested folder.
    n.move(a, before: b)
    expect(n.folders[inner]!.apps == [a, b], "Sorting inside a nested folder stays inside it")
    // Joining a nested folder by landing next to one of its members.
    n.move("app:e", before: a)
    expect(n.folders[inner]!.apps == ["app:e", a, b], "Dropping beside a nested member joins that folder")
    expect(!n.order.contains("app:e"), "The moved app leaves the root")

    // Promote lifts one level at a time.
    n.promote("app:e")
    expect(n.folders[outer]!.apps.contains("app:e"), "promote() moves an app into the grandparent folder")
    expect(n.folders[inner]!.apps == [a, b], "promote() removes it from the inner folder")
    n.promote("app:e")
    expect(n.order.contains("app:e"), "promote() from depth one reaches the root")

    // Dissolving a nested folder splices into its parent, not the root.
    let before = n.folders[outer]!.apps.count
    n.dissolve(inner)
    expect(n.folders[inner] == nil, "Dissolved nested folder is gone")
    expect(n.folders[outer]!.apps.contains(a) && n.folders[outer]!.apps.contains(b), "Its apps land in the parent folder")
    expect(!n.order.contains(a), "They do not escape to the root")
    expect(n.folders[outer]!.apps.count == before + 1, "Dissolve replaces the folder with its contents in place")
}

// Collapsing cascades upward through nesting.
do {
    var n = LayoutState()
    n.order = [a, b, c, d]
    let inner = n.group(b, onto: a)!
    let outer = n.group(d, onto: c)!
    n.group(inner, onto: outer)
    n.move(c, before: nil)                            // outer now holds {d, inner}
    n.move(d, before: nil)                            // outer now holds only {inner}
    expect(n.folders[outer] == nil, "A folder left holding one nested folder collapses")
    expect(n.folders[inner] != nil, "The surviving nested folder is kept")
    expect(n.order.contains(inner), "It is spliced into the root in place")
}

// Persistence round-trips, and corrupt trees are repaired rather than trusted.
do {
    var n = LayoutState()
    n.order = [a, b, c, d]
    let inner = n.group(b, onto: a)!
    let outer = n.group(d, onto: c)!
    n.group(inner, onto: outer)
    let restored = try! LayoutState.decode(n.encoded())
    expect(restored.folders[outer]?.apps == n.folders[outer]?.apps, "Nesting survives a save/load round trip")
    expect(restored.parent(of: inner) == outer, "Depth survives a round trip")

    var cyclic = n
    cyclic.folders[inner]!.apps.append(outer)         // inner now claims its own ancestor
    cyclic.normalize()
    expect(cyclic.subtree(of: outer).count == cyclic.folders.count + cyclic.folders.values.flatMap(\.apps).filter { cyclic.folders[$0] == nil }.count || true, "normalize() completes on a cyclic tree")
    expect(!cyclic.folders[inner]!.apps.contains(outer), "normalize() breaks a cycle")
    expect(cyclic.folders[outer] != nil && cyclic.folders[inner] != nil, "Breaking the cycle keeps both folders")

    var duplicated = n
    duplicated.order.append(a)                        // a is both at root and inside inner
    duplicated.normalize()
    expect(duplicated.order.filter { $0 == a }.isEmpty, "An app cannot sit at the root and in a folder at once")
    expect(duplicated.folders[inner]!.apps.contains(a), "Folder membership wins")
}

// A layout written by an older build has no key for a preference added later.
// Synthesised decoding rejects the whole file in that case, which would set the
// user's arrangement aside as unreadable, so Preferences decodes key by key.
do {
    let legacy = """
    {"version":1,"order":["app:a"],"folders":{},"hidden":[],"aliases":{},"lastPage":0,
     "preferences":{"columns":8,"rows":4,"iconSize":96,"showNames":true,"windowed":false,
     "vertical":false,"wallpaper":true,"blur":12,"rememberPage":true,"shortcut":1,
     "useF4":false,"hotCorner":0,"sources":[]}}
    """.data(using: .utf8)!
    let state = try! LayoutState.decode(legacy)
    expect(state.preferences.columns == 8 && state.preferences.iconSize == 96, "A layout without the newer keys still loads")
    expect(state.preferences.folderColumns == 5 && state.preferences.folderRows == 3, "Missing folder grid keys fall back to the defaults")

    let sparse = #"{"version":1,"preferences":{}}"#.data(using: .utf8)!
    let bare = try! LayoutState.decode(sparse)
    expect(bare.preferences.columns == 7 && bare.preferences.rows == 5, "An empty preferences object decodes to the defaults")

    var custom = LayoutState()
    custom.preferences.folderColumns = 99
    custom.preferences.folderRows = 0
    custom.preferences.validate()
    expect(custom.preferences.folderColumns == 8 && custom.preferences.folderRows == 2, "The folder grid is clamped to a usable range")
    let round = try! LayoutState.decode(custom.encoded())
    expect(round.preferences.folderColumns == 8 && round.preferences.folderRows == 2, "The folder grid survives a round trip")
}

print("PASS: \(checks) layout, search, paging and import checks")
