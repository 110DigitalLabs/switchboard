import Foundation
import Testing
@testable import Switchboard

@MainActor
struct TerminalDrawerTests {
    private func makeStore() -> SessionStore {
        let defaults = UserDefaults(suiteName: "TerminalDrawerTests-\(UUID())")!
        return SessionStore(settings: AppSettings(defaults: defaults))
    }

    private func add(_ store: SessionStore) -> Session {
        let session = Session(kind: .folder, folderPath: "/w/a", agent: .claudeCode)
        store.add(session, startTerminal: false)
        store.selectedID = session.id
        return session
    }

    @Test func toggleOpensAndClosesTheSelectedRowsDrawer() {
        let store = makeStore()
        let session = add(store)
        store.openDrawer(session.id, startShell: false)
        #expect(store.isDrawerOpen(session.id))
        store.toggleDrawer()
        #expect(!store.isDrawerOpen(session.id))
    }

    @Test func closingTheRowClosesItsDrawer() {
        let store = makeStore()
        let session = add(store)
        store.openDrawer(session.id, startShell: false)
        store.close(session.id)
        #expect(!store.isDrawerOpen(session.id))
    }

    @Test func drawersAreKeptPerRow() {
        let store = makeStore()
        let a = add(store)
        let b = add(store)
        store.openDrawer(a.id, startShell: false)
        #expect(store.isDrawerOpen(a.id))
        #expect(!store.isDrawerOpen(b.id))
    }

    @Test func drawerStartsInTheWorktreeThenFolderThenHome() {
        var session = Session(kind: .folder, folderPath: "/repo", agent: .claudeCode)
        session.workingDirectory = "/repo/.claude/worktrees/x"
        #expect(SessionStore.drawerDirectory(for: session, home: "/h") { _ in true } == "/repo/.claude/worktrees/x")
        #expect(SessionStore.drawerDirectory(for: session, home: "/h") { $0 == "/repo" } == "/repo")
        #expect(SessionStore.drawerDirectory(for: session, home: "/h") { _ in false } == "/h")
    }
}
