import XCTest

final class MobilePeopleUITests: XCTestCase {
    func testAnUnnamedPersonsMenuOpensTheNameEditor() {
        continueAfterFailure = false
        let app = UITestApplication.launchEnglishFixture(["-EncryptedMemoriesPeopleFixture"])
        defer { app.terminate() }
        XCTAssertTrue(app.settingsButton.waitForHostedExistence())
        app.settingsButton.tap()
        let smartSearch = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Smart Search'")).firstMatch
        XCTAssertTrue(smartSearch.waitForHostedExistence())
        smartSearch.tap()
        let faces = app.switches["smartsearch.faces"]
        XCTAssertTrue(faces.waitForHostedExistence())
        XCTAssertEqual(faces.value as? String, "1")
        faces.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["smartsearch.toggle"].value as? String, "1")
        app.backButton(to: "Settings").tap()
        app.buttons["Done"].tap()
        let collections = app.tab(titled: "Collections")
        XCTAssertTrue(collections.waitForHostedExistence())
        collections.tap()
        app.openCollectionsRow(app.buttons["people.entry"], in: "Collections")
        let person = app.buttons.matching(identifier: "people.person").firstMatch
        let settings = app.buttons["Open Settings"]
        XCTAssertTrue(settings.waitForHostedExistence())
        XCTAssertFalse(person.exists)
        settings.tap()
        XCTAssertTrue(faces.waitForHostedExistence())
        XCTAssertEqual(faces.value as? String, "0")
        faces.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        app.backButton(to: "Settings").tap()
        app.buttons["Done"].tap()
        XCTAssertTrue(person.waitForHostedExistence())

        app.pressOnScreen(person, forDuration: 1)
        let nameAction = app.buttons.matching(NSPredicate(format: "label IN %@", ["Add Name", "Rename"])).firstMatch
        XCTAssertTrue(nameAction.waitForHostedExistence())
        XCTAssertEqual(nameAction.label, "Add Name")
        nameAction.tap()

        XCTAssertTrue(app.textFields["people.name"].waitForHostedExistence())
    }

    func testNamesAPersonAndUndoesRemovingAPhoto() throws {
        continueAfterFailure = false
        let app = UITestApplication.launchEnglishFixture(["-EncryptedMemoriesPeopleFixture"])
        defer { app.terminate() }
        let collections = app.tab(titled: "Collections")
        XCTAssertTrue(collections.waitForHostedExistence())
        collections.tap()
        app.openCollectionsRow(app.buttons["people.entry"], in: "Collections")
        let person = app.buttons.matching(identifier: "people.person").firstMatch
        XCTAssertTrue(person.waitForHostedExistence())
        app.tapOnScreen(person)

        let title = app.buttons["people.edit"]
        XCTAssertTrue(title.waitForHostedExistence())
        XCTAssertTrue(app.firstPhoto.waitForHostedExistence())
        XCTAssertEqual(app.photos.count, 4)
        title.tap()
        let field = app.textFields["people.name"]
        XCTAssertTrue(field.waitForHostedExistence())
        field.tap()
        XCTAssertTrue(field.typeHostedText("Mila"))
        let chooseContact = app.buttons["Choose from Contacts"].firstMatch
        XCTAssertTrue(chooseContact.waitForHostedExistence())
        chooseContact.tap()
        let contacts = app.navigationBars["Contacts"]
        XCTAssertTrue(contacts.waitForHostedExistence())
        if UIDevice.current.userInterfaceIdiom == .pad {
            // The iPad picker is a native popover with Cancel in its own navigation bar.
            let cancel = contacts.buttons["Cancel"]
            XCTAssertTrue(cancel.waitForHostedExistence())
            cancel.tap()
        } else {
            let picker = try app.snapshot()
            let cancel = try XCTUnwrap(
                Self.contactCancelFrame(in: picker), "The Contacts picker must show its Cancel action")
            app.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: cancel.midX - picker.frame.minX, dy: cancel.midY - picker.frame.minY)
            ).tap()
        }
        XCTAssertTrue(contacts.waitForHostedDisappearance())
        XCTAssertTrue(field.waitForHostedExistence())
        XCTAssertEqual(field.value as? String, "Mila")
        app.buttons["people.save"].tap()
        XCTAssertTrue(title.waitForHostedExistence())
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Mila", timeout: hostedUIWaitLimit))

        let photo = try app.visiblePhoto(beside: app.verticalTabColumn())
        app.pressOnScreen(photo, forDuration: gridPhotoMenuPressDuration)
        XCTAssertFalse(app.buttons["viewer.originalAvailable"].exists, "Holding a photo opened the viewer")
        let correction = app.buttons["Not Mila"].firstMatch
        XCTAssertTrue(correction.waitForHostedExistence())
        correction.tap()
        let undo = app.buttons["Undo"].firstMatch
        XCTAssertTrue(undo.waitForHostedExistence())
        XCTAssertTrue(app.photos.element(boundBy: 3).waitForHostedDisappearance())
        XCTAssertEqual(app.photos.count, 3)
        undo.tap()
        XCTAssertTrue(app.photos.element(boundBy: 3).waitForHostedExistence())
        XCTAssertEqual(app.photos.count, 4)

        let select = app.buttons["people.selectPhotos"]
        XCTAssertTrue(select.waitForHostedExistence())
        select.tap()
        app.tapOnScreen(app.photos.element(boundBy: 0))
        app.tapOnScreen(app.photos.element(boundBy: 1))
        let actions = app.buttons["people.photoActions"]
        XCTAssertTrue(actions.waitForHostedExistence())
        actions.tap()
        XCTAssertTrue(correction.waitForHostedExistence())
        correction.tap()
        XCTAssertTrue(undo.waitForHostedExistence())
        XCTAssertTrue(app.photos.element(boundBy: 2).waitForHostedDisappearance())
        XCTAssertTrue(app.photos.element(boundBy: 1).waitForHostedExistence())
        XCTAssertEqual(app.photos.count, 2)
        undo.tap()
        XCTAssertTrue(app.photos.element(boundBy: 3).waitForHostedExistence())
        XCTAssertEqual(app.photos.count, 4)

        app.tab(titled: "Search").tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForHostedExistence())
        search.tap()
        XCTAssertTrue(search.typeHostedText("Mila"))
        let submit = app.keyboards.buttons["Search"].firstMatch
        XCTAssertTrue(submit.waitForHostedExistence())
        submit.tap()
        let clear = search.buttons.firstMatch
        XCTAssertTrue(clear.waitForHostedExistence())
        clear.tap()
        XCTAssertTrue(app.buttons["Mila"].firstMatch.waitForHostedExistence())
        search.tap()
        XCTAssertTrue(search.typeHostedText("Mila"))
        let suggestion = app.buttons.matching(identifier: "people.searchSuggestion").firstMatch
        XCTAssertTrue(suggestion.waitForHostedExistence())
        suggestion.tap()
        XCTAssertTrue(suggestion.waitForHostedDisappearance())
        XCTAssertTrue(app.photos.element(boundBy: 3).waitForHostedExistence())
        XCTAssertEqual(app.photos.count, 4)

        app.tapOnScreen(app.firstPhoto)
        let info = app.buttons["Info"].firstMatch
        XCTAssertTrue(info.waitForHostedExistence())
        info.tap()
        let portrait = app.buttons.matching(identifier: "people.photoFace").firstMatch
        XCTAssertTrue(portrait.waitForHostedExistence())
        XCTAssertEqual(portrait.label, "Mila")
    }

    private static func contactCancelFrame(in snapshot: any XCUIElementSnapshot) -> CGRect? {
        func isContactsBar(_ node: any XCUIElementSnapshot) -> Bool {
            node.elementType == .navigationBar && node.identifier == "Contacts"
        }

        // The native picker can move Cancel to a toolbar beside its navigation bar.
        // Match both layouts in one snapshot, outside the underlying name editor.
        let pickerBars = snapshot.matchingSubtree { $0.children.contains(where: isContactsBar) }
            .flatMap(\.children)
            .filter { node in
                isContactsBar(node)
                    || (node.elementType == .toolbar
                        && !node.matchingSubtree { $0.identifier == "BackButton" }.isEmpty)
            }
        return pickerBars.flatMap { bar in
            bar.matchingSubtree { $0.elementType == .button && $0.label == "Cancel" }
        }.map(\.frame).first { !$0.isEmpty && snapshot.frame.contains($0) }
    }
}
