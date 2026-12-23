import Testing
@testable import Nurby

struct ErrorTextTests {
    @Test func engineErrorsReadPlainly() {
        let e = ErrorText("`sketch.dimension` is not available right now: no sketch is being edited", command: "sketch.dimension")
        #expect(e == ErrorText(title: "Couldn't set that dimension", detail: "No sketch is being edited."))
        #expect(ErrorText("radius too large", command: "solid.fillet") == ErrorText(title: "Couldn't make the fillet", detail: "Radius too large."))
    }

    @Test func statusCodesAreDropped() {
        #expect(ErrorText.clean("Nurby AI 503: the model is overloaded") == "The model is overloaded.")
        #expect(ErrorText.clean("Expression: unknown parameter `wall_x`") == "Unknown parameter wall_x.")
        #expect(ErrorText.clean("OpenRouter 500: ") == "OpenRouter 500:")
    }

    @Test func messagesWithTheirOwnTitle() {
        #expect(ErrorText("Couldn't save: disk is full") == ErrorText(title: "Couldn't save", detail: "Disk is full."))
        #expect(ErrorText("There is already a branch called b.").detail == "There is already a branch called b.")
    }

    @MainActor @Test func theCommandGoesWithItsError() async {
        let d = DesignModel()
        d.error = "a"; d.error = "a"
        #expect(d.errorCount == 2 && d.errorCommand == nil)
        d.error = nil
        #expect(d.errorCount == 2)
    }
}
