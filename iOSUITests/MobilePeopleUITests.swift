import XCTest

final class MobilePeopleUITests: XCTestCase {
    func testNamesAPersonAndUndoesRemovingAPhoto() {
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
        contacts.buttons["Cancel"].tap()
        XCTAssertTrue(contacts.waitForHostedDisappearance())
        XCTAssertTrue(field.waitForHostedExistence())
        XCTAssertEqual(field.value as? String, "Mila")
        app.buttons["people.save"].tap()
        XCTAssertTrue(title.waitForHostedExistence())
        XCTAssertTrue(title.wait(for: \.label, toEqual: "Mila", timeout: hostedUIWaitLimit))

        app.pressOnScreen(app.firstPhoto, forDuration: 0.65)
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

        app.pressOnScreen(app.firstPhoto, forDuration: 0.65)
        let info = app.buttons["Info"].firstMatch
        XCTAssertTrue(info.waitForHostedExistence())
        info.tap()
        let portrait = app.buttons.matching(identifier: "people.photoFace").firstMatch
        XCTAssertTrue(portrait.waitForHostedExistence())
        XCTAssertEqual(portrait.label, "Mila")
    }
}
