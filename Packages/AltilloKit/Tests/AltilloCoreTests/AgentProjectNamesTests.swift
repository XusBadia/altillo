import Foundation
import Testing
@testable import AltilloCore

/// The folder's name on screen: the parent only shows up when two different folders are called the same.
struct AgentProjectNamesTests {
    private func session(_ cwd: String, agent: AgentKind = .claude) -> AgentSession {
        AgentSession(agent: agent, sessionID: UUID().uuidString, cwd: cwd, phase: .working,
                     startedAt: .distantPast, lastActivity: .distantPast, source: .hooks)
    }

    private func names(_ paths: String...) -> [AgentProjectNames.Name] {
        let sessions = paths.map { session($0) }
        let names = AgentProjectNames(sessions)
        return sessions.map { names[$0] }
    }

    @Test func differentNamesStayAsTheyAre() {
        let shown = names("/Users/me/shop/web", "/Users/me/admin/app")
        #expect(shown.map(\.text) == ["web", "app"])
        #expect(shown.map(\.compact) == ["web", "app"])
        #expect(shown.allSatisfy { !$0.isQualified })
    }

    @Test func sameNameInDifferentFoldersShowsTheParent() {
        let shown = names("/Users/me/shop/app", "/Users/me/admin/app", "/Users/me/notes")
        #expect(shown.map(\.text) == ["shop/app", "admin/app", "notes"])
        #expect(shown.map(\.compact) == ["shop/app", "admin/app", "notes"])
        #expect(shown.map(\.isQualified) == [true, true, false])
    }

    @Test func theSameFolderIsNotAClash() {
        #expect(names("/Users/me/shop/app", "/Users/me/shop/app").map(\.text) == ["app", "app"])
        #expect(names("/Users/me/shop/app", "/Users/me/shop/app/").map(\.text) == ["app", "app"])
        #expect(names("/tmp/app", "/private/tmp/app").map(\.text) == ["app", "app"])
        #expect(names("/w/shop/app", "/w/shop/app/", "/w/admin/app").map(\.text) == ["shop/app", "shop/app", "admin/app"])
    }

    @Test func goesUpAsManyLevelsAsItTakes() {
        #expect(names("/a/shop/app", "/b/shop/app").map(\.text) == ["a/shop/app", "b/shop/app"])
        // Only the ones that need it go further up.
        #expect(names("/a/shop/app", "/b/shop/app", "/b/admin/app").map(\.text)
            == ["a/shop/app", "b/shop/app", "admin/app"])
    }

    @Test func rootEmptyAndOddPaths() {
        #expect(names("/app", "/shop/app").map(\.text) == ["/app", "shop/app"])
        #expect(names("/shop/app", "/x/shop/app").map(\.text) == ["/shop/app", "x/shop/app"])
        #expect(names("/shop//app/", "/admin/./app").map(\.text) == ["shop/app", "admin/app"])
        #expect(AgentProjectNames([]) == AgentProjectNames([session("/shop/app")]))

        // No folder to go by: the project name as it was, and nobody else's changes.
        for path in ["", "/", "//"] {
            let odd = session(path)
            let app = session("/shop/app")
            let names = AgentProjectNames([odd, odd, app])
            #expect(names[odd].text == odd.project)
            #expect(names[app].text == "app")
        }
        var hinted = session("")
        hinted.project = "app"
        #expect(AgentProjectNames([hinted, session("/shop/app")])[hinted].text == "app")
    }

    @Test func aSessionOutsideTheSetKeepsItsName() {
        #expect(AgentProjectNames([])[session("/shop/app")].text == "app")
    }

    @Test(arguments: [
        ["/w/acme-storefront-production/app", "/w/acme-storefront-staging/app"],
        ["/w/shop/a-really-long-application-name", "/w/admin/a-really-long-application-name"],
        ["/w/acme-storefront-production/a-really-long-name", "/w/acme-storefront-staging/a-really-long-name"],
        ["/one/packages/clients/web/app", "/two/packages/clients/web/app"],
        ["/w/long-storefront-name/app", "/w/long-storefront-name-old/app"],
        ["/w/xxxxxxxxxxxxxxxxxxxxAyyyyyyyyyyyyyyyyyyyy/app", "/w/xxxxxxxxxxxxxxxxxxxxByyyyyyyyyyyyyyyyyyyy/app"],
        ["/w/acme-shop-one-eu/app", "/w/acme-shop-two-eu/app", "/w/acme-shop-two-us/app", "/w/b/app"],
        ["/app", "/a-very-long-parent-folder-name/app"],
    ])
    func compactNamesStillTellThemApart(paths: [String]) {
        let sessions = paths.map { session($0) }
        let names = AgentProjectNames(sessions)
        #expect(Set(sessions.map { names[$0].text }).count == paths.count)
        #expect(Set(sessions.map { names[$0].compact }).count == paths.count)
        #expect(sessions.allSatisfy { names[$0].compact.count <= AgentProjectNames.compactLength })
    }

    @Test func compactNamesKeepThePartThatDiffers() {
        #expect(names("/w/acme-storefront-production/app", "/w/acme-storefront-staging/app").map(\.compact)
            == ["…-production/app", "…ont-staging/app"])
        #expect(names("/w/shop/customer-portal-web", "/w/admin/customer-portal-web").map(\.compact)
            == ["shop/custo…l-web", "admin/custo…-web"])
        #expect(names("/one/packages/web/app", "/two/packages/web/app").map(\.compact) == ["one/…/app", "two/…/app"])
    }

    @Test func theProjectItselfNeverChanges() {
        let shop = session("/w/shop/app")
        _ = AgentProjectNames([shop, session("/w/admin/app")])
        #expect(shop.project == "app")
    }
}
