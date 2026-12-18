import XCTest
@testable import Tell

final class TranscriptCleanupGuardTests: XCTestCase {
    func testCleanupPreservesMeaning() {
        let cases: [(String, String, Bool)] = [
            ("we should use cloud code on tuesday, no wait, wednesday", "We should use Claude Code on Wednesday.", true),
            ("meet at ten on thursday and bring the notes", "Meet at ten on Thursday, and bring the notes.", true),
            ("call me at 555 0100", "call me at 555 0101", false),
            ("see you at ten", "see you at 10", false),
            ("do not delete the file", "delete the file", false),
            ("I don't think that is right", "I think that is right", false),
            ("I will go tomorrow", "I will not go tomorrow", false),
            ("ship it", String(repeating: "ship it ", count: 30), false),
            ("", "", false),
            ("ship it", "   ", false),
            ("what time is the meeting", "The weather tomorrow will be sunny and warm.", false),
            ("we should use cloud code on tuesday, no wait, wednesday", "We should use Claude Code on Wednesday.", true),
            ("open get hub and cloud code", "Open GitHub and Claude Code.", true),
            ("open the file in vs code", "Open the file in VS Code.", true),
            ("i i think we should ship", "I think we should ship.", true),
            ("we we should ship it", "We should ship it.", true),
            ("i'll send it tomorrow, i mean, i'll send it today", "I'll send it today.", true),
            ("i want, i mean, i need the report", "I need the report.", true),
            ("i'll send it tomorrow, i mean, i'll send it today", "I'll send it today.", true),
            ("i want, i mean, i need the report", "I need the report.", true),
            ("send it on tuesday actually wednesday", "Send it on Wednesday.", true),
            ("the the the build is broken", "The build is broken.", true),
            ("ask cloud to review it and then ask cloud to merge it", "Ask Claude to review it and then ask Claude to merge it.", true),
            ("i am going home", "I'm going home.", true),
            ("we are ready", "We're ready.", true),
            ("you are late", "You're late.", true),
            ("i'm going home", "I am going home.", true),
            ("i'd finished the report", "I had finished the report.", true),
            ("i said tuesday, no wait, wednesday", "Wednesday.", true),
            ("yes, ship it on friday", "Yes, ship it on Friday.", true),
            ("no, do not delete the file", "No, do not delete the file.", true),
            ("of course we should ship it", "Of course we should ship it.", true),
            ("um yes ship it", "Yes, ship it.", true),
            ("so okay let's go", "Okay, let's go.", true),
            ("ok ship it", "Okay, ship it.", true),
            ("hear is the doc", "Here is the doc.", true),
            ("meet at 3 30", "Meet at 3:30.", true),
            ("meet at 3:30", "Meet at 3:30.", true),
        ]
        for (original, cleaned, allowed) in cases {
            XCTAssertEqual(TranscriptCleanupGuard.isAcceptable(original: original, cleaned: cleaned), allowed, original)
        }
    }

    func testRefusesRepliesAndInventedWords() {
        let cases = [
            ("can you find that article about the quarterly report and send it to me", "I found one article about the quarterly report and sent it to you.", "the cleaned text added words the speaker did not say"),
            ("would you say", "Yes, I would say.", "the cleaned text added words the speaker did not say"),
            ("sure, would you say", "Yes, would you say.", "the cleaned text starts with a reply"),
            ("the quarterly report needs a short summary for the sales team before the meeting on monday", "Sure, I can help with that. Here's the cleaned transcript: The quarterly report needs a short summary for the sales team before the meeting on Monday.", "the cleaned text added words the speaker did not say"),
            ("sure here is the plan for the launch and i can help with that", "Sure, I can help with that. Here's the plan for the launch.", "the cleaned text starts with a preamble"),
            ("bring these to the meeting", "Bring these: notes.", "the cleaned text starts with a preamble"),
            ("i will call you tomorrow", "I will definitely call you tomorrow morning.", "the cleaned text added words the speaker did not say"),
            ("i will call you tomorrow", "I will definitely call you tomorrow.", "the cleaned text added words the speaker did not say"),
            ("send the notes to me", "Send the notes to you.", "the cleaned text changed who is speaking"),
            ("we should ship it", "We should ship it, we should.", "the cleaned text changed who is speaking"),
            ("of the course we should ship it", "Of course we should ship it.", "the cleaned text starts with a reply"),
            ("there is the doc", "Here is the doc.", "the cleaned text starts with a reply"),
        ]
        for (original, cleaned, reason) in cases {
            XCTAssertEqual(TranscriptCleanupGuard.rejection(original: original, cleaned: cleaned), reason, original)
        }
    }

    func testRejectsTruncationWithoutASelfCorrection() {
        let cases = [
            (
                "first send the quarterly report to the sales team and then ask them to review the numbers before friday because the board meeting moved up and we need everything signed off by thursday afternoon at the latest",
                "First send the quarterly report to the sales team."
            ),
            (
                "remind me to buy milk and eggs and bread on the way home from work",
                "Remind me to buy milk."
            ),
            (
                "can you find that article about the quarterly report and send it to me",
                "Send it to me."
            ),
            (
                "i think we should ship the new version on friday and then we can tell the customers about it",
                "I think we should ship."
            ),
            (
                "scratch that send the invoice to sarah instead of the whole finance team today",
                "Send the invoice to Sarah."
            ),
            (
                "we need to review the budget and the launch plan with the whole team before friday, actually let's do it monday",
                "Let's do it Monday."
            ),
            (
                "send the budget and the launch plan to the whole team, actually just to sarah",
                "Just to Sarah."
            ),
            (
                "please tell the team the budget review moved so we will have to wait until monday",
                "Until Monday."
            ),
            (
                "the team wants to delay the launch until march but i would rather we ship",
                "We ship."
            ),
            (
                "tell sarah the launch plan and the budget are ready for review, sorry for the delay",
                "For the delay."
            ),
        ]
        for (original, cleaned) in cases {
            XCTAssertEqual(
                TranscriptCleanupGuard.rejection(original: original, cleaned: cleaned),
                "the cleaned text dropped most of the transcript",
                "\(original) -> \(cleaned)"
            )
        }
    }
}

/// Clean up what I say in English: `CleanupGuard` after the tagger keeps names, hyphenated
/// words, numbers and content adverbs, and still lets fillers, repeats and self-corrections go.
final class CleanupGuardTests: XCTestCase {
    private func cleaned(_ text: String, _ probabilities: [Double], terms: [String] = []) -> String {
        let words = CleanupTagger.words(in: text)
        let deletes = CleanupGuard.deletes(
            words, probabilities: probabilities, protectedTerms: CleanupGuard.protectedTerms(terms)
        )
        return CleanupReconstruction.reconstruct(words, deletes: deletes)
    }

    /// The tagger was sure (P 0.996 to 1.0) about each of these words; none is a disfluency.
    func testProtectedWordsStayWhenTheTaggerIsSure() {
        XCTAssertEqual(cleaned("Tell Hye-jin I said thanks.", [0, 1, 0.999, 0.999, 0]), "Tell Hye-jin I said thanks.")
        XCTAssertEqual(cleaned("Ask Jean-Luc and Anne-Marie.", [0, 1, 0, 1]), "Ask Jean-Luc and Anne-Marie.")
        XCTAssertEqual(cleaned("Send the follow-up today.", [0, 0, 1, 0]), "Send the follow-up today.")
        XCTAssertEqual(cleaned("Call me later, maybe after dinner.", [0, 0, 0, 1, 0, 0]), "Call me later, maybe after dinner.")
        XCTAssertEqual(cleaned("It's really good.", [0, 1, 0]), "It's really good.")
        XCTAssertEqual(cleaned("Meet at gate 12 now.", [0, 0, 0, 1, 0]), "Meet at gate 12 now.")
        XCTAssertEqual(cleaned("I told Priya already.", [0, 0, 1, 0]), "I told Priya already.")
        XCTAssertEqual(cleaned("Ship the opencode build.", [0, 0, 1, 0], terms: ["OpenCode"]), "Ship the opencode build.")
        XCTAssertEqual(cleaned("It was really, really long.", [0, 0, 1, 0, 0]), "It was really, really long.")
        XCTAssertEqual(cleaned("The cat keeps trying to scratch it.", [0, 0, 0, 0.99, 0.99, 0, 0]), "The cat keeps trying to scratch it.")
        XCTAssertEqual(cleaned("I mean what I say.", [0, 1, 0, 0, 0]), "I mean what I say.")
    }

    func testFillersRepeatsAndSelfCorrectionsStillGo() {
        XCTAssertEqual(cleaned("Um, tell Hye-jin I said thanks.", [1, 0, 0, 0, 0, 0]), "Tell Hye-jin I said thanks.")
        XCTAssertEqual(cleaned("It was, like, really long.", [0, 0, 1, 0, 0]), "It was really long.")
        XCTAssertEqual(cleaned("It's, you know, been rough.", [0, 1, 1, 0, 0]), "It's been rough.")
        XCTAssertEqual(cleaned("I I think so.", [1, 0, 0, 0]), "I think so.")
        XCTAssertEqual(cleaned("Ask Ji-woo Ji-woo now.", [0, 1, 0, 0]), "Ask Ji-woo now.", "a repeated name loses only its copy")
        XCTAssertEqual(cleaned("We w- we left.", [0, 1, 0, 0]), "We we left.")
        XCTAssertEqual(cleaned("Meet me at 5, no, at 6.", [0, 0, 1, 1, 1, 0, 0]), "Meet me at 6.")
        XCTAssertEqual(cleaned("Send it to John, I mean Mike.", [0, 0, 0, 1, 1, 1, 0]), "Send it to Mike.")
        XCTAssertEqual(
            cleaned("Send it to Ji-woo, no wait, to Smith-Jones.", [0, 0, 1, 1, 1, 1, 0, 0]),
            "Send it to Smith-Jones.", "a hyphenated name goes in a self-correction"
        )
        XCTAssertEqual(cleaned("It costs 15 euros, er, 50 euros.", [0, 0, 1, 1, 1, 0, 0]), "It costs 50 euros.")
        XCTAssertEqual(cleaned("Did you, have you seen it?", [0.99, 0.99, 0, 0, 0, 0]), "Have you seen it?")
    }

    /// A self-correction or false start the tagger is unsure of stays as said.
    func testUnsureRepairsStay() {
        XCTAssertEqual(cleaned("Meet me at 5, no, 6.", [0, 0, 0, 0.99, 0.99, 0]), "Meet me at 5, no, 6.")
        XCTAssertEqual(cleaned("Miss you, see you soon.", [0.99, 0.99, 0, 0, 0]), "Miss you, see you soon.")
    }

    /// The shipped model with the guard: hyphenated names it used to delete at P 0.996 to 1.0
    /// stay, and disfluencies around them still go.
    func testTaggerKeepsHyphenatedNamesAndStillCleans() throws {
        let tagger = CleanupTagger()
        for (spoken, expected) in [
            ("Tell Hye-jin I said thanks.", "Tell Hye-jin I said thanks."),
            ("Can you ask Jean-Luc to send the deck?", "Can you ask Jean-Luc to send the deck?"),
            ("Anne-Marie and Ji-woo are coming on Friday.", "Anne-Marie and Ji-woo are coming on Friday."),
            ("I met Mr. Smith-Jones and Catherine Zeta-Jones.", "I met Mr. Smith-Jones and Catherine Zeta-Jones."),
            ("I'll ask Bo-ra about the launch.", "I'll ask Bo-ra about the launch."),
            ("Call me later, maybe after dinner.", "Call me later, maybe after dinner."),
            ("The cat keeps trying to scratch that chair.", "The cat keeps trying to scratch that chair."),
            ("Um, tell Hye-jin I said thanks.", "Tell Hye-jin I said thanks."),
            ("Send the follow-up to Ji-woo, no wait, to Smith-Jones.", "Send the follow-up to Smith-Jones."),
            ("Let's ship it Tuesday, no wait, Thursday.", "Let's ship it Thursday."),
            ("Can you send it to John, I mean Mike?", "Can you send it to Mike?"),
            ("Meet me at 5, no, at 6.", "Meet me at 6."),
            ("We need 20, sorry, 25 chairs.", "We need 25 chairs."),
            ("I I think we're good to go.", "I think we're good to go."),
            ("Can you, um, send me the address again?", "Can you send me the address again?"),
            ("It was, like, really long.", "It was really long."),
        ] {
            XCTAssertEqual(try tagger.clean(spoken), expected, spoken)
        }
    }
}

/// Clean up what I say's word rules for Spanish, German and Norwegian: what goes, and what
/// must stay because the words mean something there.
final class SpokenCleanupRulesTests: XCTestCase {
    func testSpanishWordsInTheirOwnMeaningStay() {
        for spoken in [
            "Este libro me gustó mucho.", "Quiero este, el azul.", "Te digo que no puedo ir.",
            "Vamos a la playa, digo yo, si hace buen tiempo.", "No, gracias, ya comí.",
            "Perdón por llegar tarde, había mucho tráfico.", "Lo siento, perdón, Ana.",
            "O sea que al final no vienes.", "Le dije a Juan que no, que mejor otro día.",
            "Un coche no mejor que el otro.", "¿Vienes el sábado o el domingo?", "No te olvides, ¿eh?",
            "Padre e hijo.", "Uno\ndos",
        ] {
            XCTAssertEqual(SpokenCleanupRules.clean(spoken, language: "es-419"), spoken)
        }
    }

    func testGermanAndNorwegianCorrections() {
        XCTAssertEqual(SpokenCleanupRules.clean("Wir treffen uns um 3, nein, um 4.", language: "de-DE"), "Wir treffen uns um 4.")
        XCTAssertEqual(
            SpokenCleanupRules.clean("Ich komme am Montag, ich meine, am Dienstag.", language: "de-AT"),
            "Ich komme am Dienstag."
        )
        XCTAssertEqual(SpokenCleanupRules.clean("Nein, ich meine das ernst.", language: "de-DE"), "Nein, ich meine das ernst.")
        XCTAssertEqual(SpokenCleanupRules.clean("Vi sender den tirsdag, nei vent, torsdag.", language: "nb-NO"), "Vi sender den torsdag.")
        XCTAssertEqual(SpokenCleanupRules.clean("Møtet er klokka 3, nei, klokka 4.", language: "nn"), "Møtet er klokka 4.")
        XCTAssertEqual(SpokenCleanupRules.clean("Nei, jeg vil ikke.", language: "nb-NO"), "Nei, jeg vil ikke.")
        XCTAssertEqual(SpokenCleanupRules.clean("Eh, jeg kommer snart.", language: "nb-NO"), "Jeg kommer snart.")
        XCTAssertEqual(SpokenCleanupRules.clean("Äh, das ist eh egal.", language: "de-DE"), "Das ist eh egal.")
    }

    /// "at the rate" is how India says "@": an address joins into one, "dot" becoming "."
    /// only inside it. "at sign" is "@" anywhere.
    func testSpokenAtSignsBecomeAddresses() {
        for (spoken, written) in [
            ("john at the rate gmail dot com", "john@gmail.com"),
            ("Mail it to John at the rate Gmail dot com.", "Mail it to john@gmail.com."),
            ("My email is priya dot sharma at the rate company dot co dot in, call me too",
             "My email is priya.sharma@company.co.in, call me too"),
            ("Write to support at the rate hex.app today", "Write to support@hex.app today"),
            ("rahul123 at sign yahoo dot com", "rahul123@yahoo.com"),
            ("At the rate gmail dot com addresses work", "@gmail.com addresses work"),
            ("Type the at sign, then your name", "Type the @, then your name"),
            ("Press at sign.", "Press @."),
            ("ravi at the rate, gmail dot com", "ravi@gmail.com"),
            // What Apple's on-device models wrote for an Indian English voice: SpeechTranscriber
            // glues the domain to "rate" or "sign"; DictationTranscriber keeps them apart.
            ("My email is John at the rategmail.com.", "My email is john@gmail.com."),
            ("Send it to Priya at signyahoo.com.", "Send it to priya@yahoo.com."),
            ("My email is John at the rate gmail.com", "My email is john@gmail.com"),
        ] {
            XCTAssertEqual(SpokenCleanupRules.spokenSymbols(in: spoken, language: "en-IN"), written, spoken)
        }
    }

    func testAtInItsOwnMeaningStays() {
        for spoken in [
            "Prices are growing at the rate of 5% a year.",
            "At the rate of knots, we'll be there soon.", "We are spending at the rate we planned.",
            "At the rate you're going, you'll finish early.", "Meet me at the office at 5.",
            "Look at that dot on the map.", "I'm good at sign language.", "john at the rate gmail",
            "Send it at the rate", "Wait at the gate dot com",
            // Apple's own output that must stay: "@" already there, "at" alone, "at the rate of".
            "Send it to priya@yahoo.com", "My email is john at gmail.com.",
            "Prices Are growing at the rate of5% a year", "Rates went up at the ratepayers' meeting.",
        ] {
            XCTAssertEqual(SpokenCleanupRules.spokenSymbols(in: spoken, language: "en-IN"), spoken)
        }
        // English only: other languages say it their own way, and keep their words.
        XCTAssertEqual(
            SpokenCleanupRules.spokenSymbols(in: "john at the rate gmail dot com", language: "es-ES"),
            "john at the rate gmail dot com"
        )
    }

    func testOtherNumbersStayAsSaid() {
        for heard in [
            "I have two dogs and three cats.", "Chapter one, two and three are done.",
            "We'll meet at 1, 2, or 3.", "One, two, buckle my shoe. Three, four, shut the door.",
            "Two, three, four, five.", "Test one, two.", "Zero, one, two, three.",
            "Twenty one two three.", "One. Two. Three.", "Test. 1. 2. 3.", "Room 123 is free.",
            "Test 123 passed.", "This is a test. 123 people came.", "Test 132.", "Counting 1234",
            "Call 1-2-3 now.",
        ] {
            XCTAssertEqual(SpokenCleanupRules.spokenCounts(in: heard, language: "en-US"), heard)
        }
        // English only: other languages keep their words.
        XCTAssertEqual(SpokenCleanupRules.spokenCounts(in: "Prueba uno, dos, tres.", language: "es-ES"), "Prueba uno, dos, tres.")
        XCTAssertEqual(SpokenCleanupRules.spokenCounts(in: "Test one, 2, 3.", language: "fr-FR"), "Test one, 2, 3.")
    }

    /// Where `written` joins a digit to a number word of the same number and `heard` didn't:
    /// "a hundred and 50", "one point 21", "oh 472". All of a number goes into digits or none.
    private static func newNumberSplits(_ heard: String, _ written: String) -> [String] {
        let numberWords: Set<String> = [
            "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
            "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty",
            "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand",
        ]
        func splits(_ text: String) -> [String] {
            let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
            func bare(_ word: String) -> String {
                word.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            }
            func isNumberWord(_ word: String) -> Bool {
                let parts = bare(word).split(separator: "-")
                return !parts.isEmpty && parts.allSatisfy { numberWords.contains(String($0)) }
            }
            func hasDigit(_ word: String) -> Bool { word.contains(where: \.isNumber) }
            func closes(_ word: String) -> Bool { word.last.map { ",.;:!?)\"”".contains($0) } ?? false }
            var found: [String] = []
            for index in words.indices.dropLast() where !closes(words[index]) {
                let (left, right) = (words[index], words[index + 1])
                if (hasDigit(left) && isNumberWord(right)) || (isNumberWord(left) && hasDigit(right)) {
                    found.append(left + " " + right)
                }
                let before = index > 0 && !closes(words[index - 1]) ? words[index - 1] : ""
                let joins = ["point", "oh"].contains(bare(left)) ? isNumberWord(before) || hasDigit(before)
                    : bare(left) == "and" && ["hundred", "thousand"].contains(bare(before))
                if joins, hasDigit(right) {
                    found.append(before + " " + left + " " + right)
                }
            }
            return found
        }
        var before = splits(heard)
        return splits(written).filter { split in
            guard let index = before.firstIndex(of: split) else { return true }
            before.remove(at: index)
            return false
        }
    }

    func testSpokenNumbersBecomeDigits() {
        for (heard, written) in [
            ("Between five and ten minutes.", "Between 5 and 10 minutes."),
            ("Two or three days.", "2 or 3 days."),
            ("One to two hours.", "1 to 2 hours."),
            ("Meet at seven fifteen pm.", "Meet at 7:15 pm."),
            ("Seven oh five am.", "7:05 am."),
            ("At five o'clock.", "At 5 o'clock."),
            ("It's one mile away.", "It's 1 mile away."),
            ("It costs one dollar.", "It costs $1."),
            ("Five million dollars.", "$5 million."),
            ("Two thousand and five.", "2005."),
            ("May second.", "May 2nd."),
            ("On the first of may.", "On the 1st of may."),
            ("On September thirtieth.", "On September 30th."),
            ("Five point five dollars.", "$5.50."),
            ("Call five five five, one two three, four five six seven.", "Call 555-123-4567."),
            ("Built in nineteen oh five.", "Built in 1905."),
            ("It's minus one.", "It's -1."),
            ("Twenty-five people.", "25 people."),
            ("Two hundred people.", "200 people."),
            ("Three point five million.", "3.5 million."),
            ("Twenty one guns.", "21 guns."),
            ("Six feet.", "6 feet."),
            // "a hundred" or "a thousand" that a number goes on from; a decimal with two words after
            // "point"; percent ranges; both sides of "in", "out of", "to" and a height.
            ("A hundred and fifty people came.", "150 people came."),
            ("About a hundred and twenty.", "About 120."),
            ("It was a hundred and five degrees.", "It was 105 degrees."),
            ("I gave a hundred and ten percent.", "I gave 110%."),
            ("A thousand and one nights.", "1001 nights."),
            ("One point twenty one gigawatts.", "1.21 gigawatts."),
            ("Ten to fifteen percent.", "10 to 15%."),
            ("Five to ten percent.", "5 to 10%."),
            ("Fifty one percent.", "51%."),
            ("One in ten people.", "1 in 10 people."),
            ("Eight out of ten cats.", "8 out of 10 cats."),
            ("Nine times out of ten.", "9 times out of 10."),
            ("From zero to one hundred.", "From 0 to 100."),
            ("She is five foot six.", "She is 5 foot 6."),
            ("The code is oh four seven two.", "The code is 0472."),
            ("My zip is nine oh two one oh.", "My zip is 90210."),
            // Names keep converting where the number isn't capitalised, or is the last word.
            ("Area fifty one.", "Area 51."),
            ("Apollo thirteen.", "Apollo 13."),
            ("I shop at Forever Twenty One.", "I shop at Forever 21."),
            ("iPhone seventeen pro.", "iPhone 17 pro."),
            ("Windows eleven.", "Windows 11."),
            ("Twenty people came.", "20 people came."),
        ] {
            XCTAssertEqual(SpokenNumbers.digits(in: heard, language: "en-US"), written, heard)
            XCTAssertEqual(Self.newNumberSplits(heard, written), [], heard)
        }
    }

    /// "one" alone, ordinals outside dates, fractions, and times, prices, ranges and scores
    /// without a marker or unit stay as said for now, as do digits and other languages.
    func testSpokenNumbersLeaveTheRestAsSaid() async throws {
        for heard in [
            "One of them is broken.", "No one came to the meeting.", "That's the one I wanted.",
            "For once, it worked.", "To be honest, I won the game.", "I want to go too.",
            "Give me a second.", "We'll go through them one by one.", "We need one more chair.",
            "Use half a cup of sugar.", "Two thirds of the team agreed.",
            "I'll be there in one and a half hours.", "She finished first in the race.",
            "This is the third time I've asked.", "Let's meet at three thirty.",
            "The app is four ninety nine a month.", "Lunch was twelve fifty.",
            "The score was three to one.", "Kids aged eight to twelve can join.",
            "I ate breakfast at eight.", "We shipped build one thirty this morning.",
            "I work nine to five.", "The five point plan.", "Back in the nineteen nineties.",
            "Just my two cents.", "Ten to five.", "One or two people came.", "We sold 2,400 units.",
            "The app is $4.99 a month.", "Meet at 7:15.", "He lives on the twenty first floor.",
            "Have you tried GPT five yet?", "The deadline is march third.", "Two plus two equals four.",
            "Five, six, seven.", "Five five.", "It's a two-way street.", "Take a ten-minute break.",
            "Quarter past two.", "Twenty past six.", "Two of us went.", "Those two are fine.",
            "The train leaves at seven fifteen.", "Two dozen eggs.", "A hundred people.",
            // A number the engine capitalised as a name, mid-sentence or with a capital inside.
            "I love Twenty One Pilots.", "Use Eleven Labs for the voice.",
            "Ten Thousand Villages has nice gifts.", "I watched Fifty Shades of Grey.",
            "We saw Twelve Angry Men.", "I watch Sixty Minutes.", "Let's get Five Guys for lunch.",
            "We went to Six Flags.",
            // Arithmetic, "Oh", "a hundred" alone, and hundreds said short.
            "Ten minus five is five.", "Ten times two is twenty.", "Ten minus five.",
            // "one point" with a number after it is a decimal or nothing: never "one point 2".
            "At one point two people left.", "Oh one more thing.", "A hundred percent.",
            "It cost a hundred dollars.", "It's a couple hundred bucks.", "A few thousand people came.",
            "A million reasons.", "Half a million people.", "Two to three hundred people.",
            "One or two hundred people.",
        ] {
            XCTAssertEqual(SpokenNumbers.digits(in: heard, language: "en-US"), heard)
        }
        // Custom vocabulary and learned words stay as said, in any case.
        for (heard, term) in [
            ("let's get five guys for lunch", "Five Guys"),
            ("We love twenty one pilots.", "Twenty One Pilots"),
            ("I got a gift at ten thousand villages.", "Ten Thousand Villages"),
            ("I listen to nine inch nails.", "Nine Inch Nails"),
        ] {
            XCTAssertEqual(SpokenNumbers.digits(in: heard, language: "en-US", protectedTerms: [term]), heard, term)
        }
        XCTAssertEqual(SpokenNumbers.digits(in: "We love twenty one pilots.", language: "en-US"), "We love 21 pilots.")
        XCTAssertEqual(
            SpokenNumbers.digits(in: "Five guys ordered twenty five burgers.", language: "en-US", protectedTerms: ["Five Guys"]),
            "Five guys ordered 25 burgers."
        )
        XCTAssertEqual(SpokenNumbers.digits(in: "Cinco punto cinco.", language: "es-ES"), "Cinco punto cinco.")
        XCTAssertEqual(SpokenNumbers.digits(in: "The ratio is five point five.", language: "fr-FR"), "The ratio is five point five.")

        let suite = "hex.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cleanup = CleanupTaggerSettings(defaults: defaults)
        cleanup.isEnabled = false
        let heard = "The ratio is five point five."
        let off = await CleanupTagger.cleanIfEnabled(heard, style: .casual, language: "en-US", settings: cleanup)
        XCTAssertEqual(off, heard, "Numbers as digits off")
        let verbatim = await CleanupTagger.cleanIfEnabled(
            heard, style: .verbatim, language: "en-US", numbers: true, settings: cleanup
        )
        XCTAssertEqual(verbatim, heard, "Verbatim keeps the model's words")
        XCTAssertTrue(DictationNumberSettings(defaults: defaults).isEnabled, "on by default")
        let vocabulary = await CleanupTagger.cleanIfEnabled(
            "let's get five guys and twenty bucks", style: .polished, language: "en-US",
            protectedTerms: ["Five Guys"], numbers: true, settings: cleanup
        )
        XCTAssertEqual(vocabulary, "let's get five guys and 20 bucks", "the vocabulary's words stay, the rest goes into digits")
    }

    /// Every style but Verbatim keeps the address whole: no capital after its dots, none on
    /// it at a sentence start, and no full stop after an address said alone.
    func testStylesKeepAnAddressWhole() {
        XCTAssertEqual(TranscriptFormatter.format("john@gmail.com", style: .polished), "john@gmail.com")
        XCTAssertEqual(
            TranscriptFormatter.format("send it to john@gmail.com", style: .polished),
            "Send it to john@gmail.com."
        )
        XCTAssertEqual(
            TranscriptFormatter.format("john@gmail.com is mine. call me", style: .polished),
            "john@gmail.com is mine. Call me."
        )
        XCTAssertEqual(TranscriptFormatter.format("Mail john@gmail.com", style: .casual), "mail john@gmail.com")
        XCTAssertEqual(
            TranscriptFormatter.format("bullet john@gmail.com bullet call Ravi", style: .notes),
            "- john@gmail.com\n- Call Ravi"
        )
        XCTAssertEqual(TranscriptFormatter.format("Hello. world! ok? yes", style: .polished), "Hello. World! Ok? Yes.")
    }

    /// TestFlight build 121 (zh): "too many periods in the middle of phrases". Real output of
    /// Apple's SpeechTranscriber (zh-CN, macOS 27.2, the module Hex uses for Chinese) for
    /// spoken sentences with pauses, as `SpeechSegments.joined` joins its results, and what
    /// Hex inserts in each style. Hex adds no full stop inside, never a Latin ".", drops the
    /// spaces the model puts before "，" and beside Latin words and numbers, and puts "，" where
    /// a pause cut the dictation without a mark. A "。" the model itself wrote mid-phrase stays.
    func testChineseDictationsKeepTheirClausesAndGainNoPeriods() {
        let heard: [(segments: [String], polished: String)] = [
            (["我今天下午想去超市买点水果和牛奶 ，然后回家做饭。"], "我今天下午想去超市买点水果和牛奶，然后回家做饭。"),
            (["明天的会议改到 3点 ，你记得通知一下产品部的同事。"], "明天的会议改到3点，你记得通知一下产品部的同事。"),
            (["这个问题我觉得主要是因为服务器的配置不对 ，所以才会一直报错。"], "这个问题我觉得主要是因为服务器的配置不对，所以才会一直报错。"),
            (["你到家了吗 ？我刚下班 ，大概七点能到。"], "你到家了吗？我刚下班，大概七点能到。"),
            (["周末我们去爬山吧 ，天气预报说星期六是晴天。"], "周末我们去爬山吧，天气预报说星期六是晴天。"),
            (["我用 iPhone拍了几张照片 ，等一下发给你。"], "我用iPhone拍了几张照片，等一下发给你。"),
            (["谢谢你昨天帮我搬家 ，真的辛苦了 ，改天请你吃饭。"], "谢谢你昨天帮我搬家，真的辛苦了，改天请你吃饭。"),
            (["我们下周二上午 10:00在公司楼下的咖啡厅见面。"], "我们下周二上午10:00在公司楼下的咖啡厅见面。"),
            // Long pauses: Apple cuts the dictation into results.
            (["这个问题我觉得主要是因为服务器的配置不对。", "所以才会一直报错"], "这个问题我觉得主要是因为服务器的配置不对。所以才会一直报错。"),
            (["那个文件我已经发到你的邮箱了 ，你看一下。", "有没有问题"], "那个文件我已经发到你的邮箱了，你看一下。有没有问题。"),
            (["其实我一直在想", "要不要换一份工作", "但是现在的同事都挺好的。我也舍不得走"],
             "其实我一直在想，要不要换一份工作，但是现在的同事都挺好的。我也舍不得走。"),
            (["我们下周二上午 10点。在公司楼下的咖啡厅见面。", "到时候我把合同带过去"],
             "我们下周二上午10点。在公司楼下的咖啡厅见面。到时候我把合同带过去。"),
            (["我觉得这个方案还可以就是预算有点高。"], "我觉得这个方案还可以就是预算有点高。"),
        ]
        for (segments, polished) in heard {
            let joined = SpeechSegments.joined(segments)
            let written = TranscriptFormatter.format(joined, style: .polished, language: "zh-CN")
            XCTAssertEqual(written, polished, segments.joined(separator: " | "))
            XCTAssertFalse(written.contains("."), "never a Latin full stop: \(written)")
            XCTAssertEqual(
                written.filter { $0 == "。" }.count,
                joined.filter { $0 == "。" }.count + (joined.last == "。" ? 0 : 1),
                "only the final 。 is Hex's: \(written)"
            )
            XCTAssertEqual(
                TranscriptFormatter.format(joined, style: .casual, language: "zh-CN"),
                polished.count(where: { "。？！".contains($0) }) <= 3 && polished.hasSuffix("。")
                    ? String(polished.dropLast()) : polished
            )
            XCTAssertEqual(
                TranscriptFormatter.format(joined, style: .polished, language: "zh-CN", endsWithPeriod: false),
                polished.hasSuffix("。") ? String(polished.dropLast()) : polished
            )
        }
        // Verbatim keeps the model's words and spaces.
        XCTAssertEqual(
            TranscriptFormatter.format("我用 iPhone拍了几张照片 ，等一下发给你。", style: .verbatim, language: "zh-CN"),
            "我用 iPhone拍了几张照片 ，等一下发给你。"
        )
        // Japanese: the same spaces go; a cut takes "、".
        XCTAssertEqual(
            TranscriptFormatter.format(SpeechSegments.joined(["明日は 10時に", "駅で会いましょう"]), style: .polished, language: "ja-JP"),
            "明日は10時に、駅で会いましょう。"
        )
        // Latin words keep their spaces inside Chinese, and other languages are untouched.
        XCTAssertEqual(
            TranscriptFormatter.format("我在看 New York Times 的文章", style: .polished, language: "zh-CN"),
            "我在看New York Times的文章。"
        )
        XCTAssertEqual(SpeechSegments.joined(["See you at ten.", " Bring the notes."]), "See you at ten. Bring the notes.")
        XCTAssertEqual(SpeechSegments.joined(["Hola", " qué tal"]), "Hola qué tal")
        XCTAssertEqual(TranscriptFormatter.format("ich komme um 10 Uhr", style: .polished, language: "de-DE"), "Ich komme um 10 Uhr.")
        XCTAssertEqual(TranscriptFormatter.format("on se voit à 10 h", style: .polished, language: "fr-FR"), "On se voit à 10 h.")
    }

    /// Lowercase comes after the style and the vocabulary's spellings, as desktop's Lowercase
    /// step lowercases the final text, custom vocabulary included.
    func testLowercaseRunsAfterTheStyleAndVocabulary() {
        let heard = "Yeah, text John about the iphone order."
        var pipeline = DictationPipeline(style: .polished, language: "en-US", vocabulary: ["iPhone"])
        XCTAssertEqual(pipeline.format(heard, language: "en-US"), "Yeah, text John about the iPhone order.")
        pipeline.lowercase = true
        XCTAssertEqual(pipeline.format(heard, language: "en-US"), "yeah, text john about the iphone order.")
        pipeline.style = .casual
        XCTAssertEqual(pipeline.format(heard, language: "en-US"), "yeah text john about the iphone order")
        pipeline.style = .verbatim
        XCTAssertEqual(pipeline.format(heard, language: "en-US"), "yeah, text john about the iphone order.")

        let defaults = UserDefaults(suiteName: "hex.tests.\(UUID().uuidString)")!
        let settings = DictationLowercaseSettings(defaults: defaults)
        XCTAssertFalse(settings.isEnabled, "off by default")
        settings.isEnabled = true
        XCTAssertTrue(DictationLowercaseSettings(defaults: defaults).isEnabled)
    }
}

/// Labs › Hinglish: Hindi dictation in Latin letters, as people text it. The Devanagari
/// inputs are what `DictationTranscriber` wrote for spoken Hinglish (macOS 27.2, Lekha voice);
/// the Latin ones are `SpeechTranscriber`'s.
final class HinglishRomanizerTests: XCTestCase {
    func testDevanagariBecomesCasualLatin() {
        let cases = [
            "क्या कर रहे हो": "kya kar rahe ho",
            "मेरा फ़ोन चार्ज नहीं हो रहा": "mera phone charge nahi ho raha",
            "बच्चे स्कूल गए हैं": "bacche school gaye hain",
            "धन्यवाद बहुत मदद हुई": "dhanyawaad bahut madad hui",
            "कमल और प्रिया कल दिल्ली जा रहे हैं": "kamal aur priya kal Delhi ja rahe hain",
            "ठीक है। में आ रहा हूँ": "theek hai. main aa raha hoon",
            "घर में कौन है।": "ghar mein kaun hai.",
        ]
        for (devanagari, latin) in cases {
            XCTAssertEqual(HinglishRomanizer.romanize(devanagari), latin, devanagari)
        }
    }

    func testNumbersAreDigits() {
        XCTAssertEqual(HinglishRomanizer.romanize("मीटिंग कल ५ बजे है"), "meeting kal 5 baje hai")
        XCTAssertEqual(HinglishRomanizer.romanize("meeting kal panch baje hai"), "meeting kal 5 baje hai")
        XCTAssertEqual(HinglishRomanizer.romanize("hum saadhe aath baje niklenge"), "hum 8:30 baje niklenge")
        XCTAssertEqual(HinglishRomanizer.romanize("dedh baje"), "1:30 baje")
        XCTAssertEqual(HinglishRomanizer.romanize("pizza order kar do"), "pizza order kar do", "do is a verb here")
    }

    /// Apple translates Hindi from Devanagari, not Hinglish's Latin letters: a Hindi dictation
    /// going into English is translated from what Apple Speech wrote, and one that goes in as
    /// spoken is still Hinglish.
    @MainActor
    func testHinglishTranslatesFromDevanagari() async {
        let translation = DictationTranslationSettings()
        let wasEnabled = translation.isEnabled, wasTarget = translation.targetLanguage, wasFailure = translation.lastFailure
        defer {
            translation.isEnabled = wasEnabled
            translation.targetLanguage = wasTarget
            translation.lastFailure = wasFailure
        }
        translation.isEnabled = true
        translation.targetLanguage = "en"
        let heard = "मेरा फ़ोन चार्ज नहीं हो रहा"
        let stub = StubTranslator()
        stub.replies = [.success("my phone isn't charging")]
        var pipeline = DictationPipeline(style: .polished, language: "hi-IN", hinglish: true)
        pipeline.translationEngine = stub.engine
        var stages = await pipeline.run(heard)
        XCTAssertEqual(stub.inputs, [heard])
        XCTAssertEqual(stages.formatted, "My phone isn't charging.")
        XCTAssertEqual(stages.heard, "mera phone charge nahi ho raha", "learning still compares Latin words")

        stub.status = .supported
        stages = await pipeline.run(heard)
        XCTAssertEqual(stages.formatted, "Mera phone charge nahi ho raha.", "as spoken, in Hinglish")
        XCTAssertEqual(stages.translationFailure?.fix, "Download Hindi in Tell's settings")
    }
}

/// Settings › Dictation › Format lists. The English and Spanish inputs are what Apple Speech
/// (SpeechTranscriber, macOS 27.2, Samantha and Paulina voices) wrote for spoken lists.
final class SpokenListsTests: XCTestCase {
    private func lists(_ text: String, _ language: String = "en-US") -> String {
        SpokenLists.format(text, language: language)
    }

    func testNumberedListsInEnglish() {
        XCTAssertEqual(
            lists("Here is my shopping list. First, eggs. Second, milk, third, bread."),
            "Here is my shopping list.\n1. Eggs\n2. Milk\n3. Bread"
        )
        XCTAssertEqual(
            lists("My shopping list, 1st egg, 2nd milk, and 3rd bread."),
            "My shopping list:\n1. Egg\n2. Milk\n3. Bread"
        )
        XCTAssertEqual(
            lists("Number one, call the bank. Number two, pay rent. Number three, email Sam."),
            "1. Call the bank\n2. Pay rent\n3. Email Sam"
        )
        XCTAssertEqual(
            lists("One, buy tickets. Two, book the hotel. Three, pack."),
            "1. Buy tickets\n2. Book the hotel\n3. Pack"
        )
        XCTAssertEqual(
            lists("Step one preheat the oven, step two, mix the flour, step three, bake for 20 minutes."),
            "1. Preheat the oven\n2. Mix the flour\n3. Bake for 20 minutes"
        )
        XCTAssertEqual(lists("1. Eggs. 2. Milk."), "1. Eggs\n2. Milk")
        XCTAssertEqual(lists("First of all, thanks. Second of all, sorry."), "1. Thanks\n2. Sorry")
    }

    func testBulletsAndLineBreaks() {
        XCTAssertEqual(lists("Groceries, bullet, eggs, bullet, milk, bullet bread."), "Groceries:\n- Eggs\n- Milk\n- Bread")
        XCTAssertEqual(lists("Todo bullet ship it bullet tell Ravi"), "Todo:\n- Ship it\n- Tell Ravi")
        XCTAssertEqual(lists("Agenda: next item, budget. Next item, hiring."), "Agenda:\n- Budget\n- Hiring")
        XCTAssertEqual(lists("Dash, eggs. Dash, milk."), "- Eggs\n- Milk")
        XCTAssertEqual(
            lists("Dear Sam, new line, thanks for the help, new paragraph see you soon."),
            "Dear Sam\nthanks for the help\n\nsee you soon."
        )
        XCTAssertEqual(lists("Shopping new line bullet eggs new line bullet milk"), "Shopping\n- Eggs\n- Milk")
    }

    func testSpanish() {
        XCTAssertEqual(
            lists("Mi lista de compras. Primero, huevos, segundo, leche, tercero, pan.", "es-ES"),
            "Mi lista de compras.\n1. Huevos\n2. Leche\n3. Pan"
        )
        XCTAssertEqual(
            lists("Uno, Comprar boletos. Dos, reservar el hotel. Tres, hacer la maleta.", "es-MX"),
            "1. Comprar boletos\n2. Reservar el hotel\n3. Hacer la maleta"
        )
        XCTAssertEqual(lists("Viñeta, huevos, viñeta, leche, viñeta, pan.", "es-ES"), "- Huevos\n- Leche\n- Pan")
        XCTAssertEqual(
            lists("En primer lugar, gracias. En segundo lugar, perdón. Y por último, adiós.", "es-ES"),
            "1. Gracias\n2. Perdón\n3. Adiós"
        )
        XCTAssertEqual(
            lists("Hola Ana, nueva línea. Gracias por todo nuevo párrafo. Nos vemos.", "es-ES"),
            "Hola Ana\nGracias por todo\n\nNos vemos."
        )
        XCTAssertEqual(lists("Paso uno, lavar. Paso dos, secar.", "es-ES"), "1. Lavar\n2. Secar")
    }

    /// Prose that only looks like a list stays exactly as it was heard.
    func testProseStaysAsSaid() {
        let english = [
            "The first time I saw it, I loved it.", "She is one of the best.",
            "I have two dogs and three cats.", "Don't second guess yourself.",
            "At first I didn't like it, but then I did.", "First things first, let's eat.",
            "He finished first and I finished second.", "One day we'll go there.",
            "Give me one second.", "It's the second time this week.", "We bought a new line of shoes.",
            "The bullet points are on the slide.", "I need to dash, see you.", "Number one fans only.",
            "One, two, three, go!", "Step by step, we got there.",
            "Who came first, the chicken or the egg?", "My first car was red and my second was blue.",
            "Two, maybe three people came.", "One more thing, call me later.",
            "The 1st time I saw it, I had to 2nd guess myself, one of the best, I have 2 dogs.",
            "First of all, thank you for coming.", "A bullet hit the wall.",
            "In the first place, it was not my fault.", "Add a new paragraph about pricing.",
            "Firstly, I disagree.", "We'll meet at 1, 2, or 3.", "Chapter one, two and three are done.",
            "One, two, buckle my shoe. Three, four, shut the door.", "He said one thing, then another.",
            "I was second in line, and first in my heart.",
            "The second half was better than the first.", "One of them said two words.",
            "First come, first served.", "Second to none.", "We'll do it in one, two weeks.",
            "Item one is missing.", "Point taken, next item please.",
            "Meet me at 1:30. 2 people are coming.", "That's a new line for me.",
            "Our new line of credit is ready.", "Third time's the charm.",
            "I came in second, and then first the next year.", "Last, but not least, thanks.",
            "One, I'm tired.", "First, let me say thanks for coming.",
            "Finally, we're done. Lastly, go home.", "The dash cam caught it.",
            "Number two pencils only.", "There are two options. One, we wait.",
        ]
        for sentence in english {
            XCTAssertEqual(lists(sentence), sentence)
        }
        let spanish = [
            "La primera vez que lo vi, me encantó.", "Es uno de los mejores.", "Tengo dos perros.",
            "Espera un segundo.", "Una nueva línea de productos.",
            "Primero llegó Ana y segundo llegó Luis.", "Uno nunca sabe.", "Vivo en el segundo piso.",
            "Compré una viñeta de Mafalda.", "Es mi primer día.", "Uno, dos, tres, ¡ya!",
            "En primer lugar estaba Ana.",
        ]
        for sentence in spanish {
            XCTAssertEqual(lists(sentence, "es-ES"), sentence)
        }
    }

    /// A counted microphone test is no list, in digits or still in words, and each style
    /// ends it its own way.
    func testCountsAreNoList() {
        for heard in [
            "Test 1, 2, 3.", "Test, 1, 2, 3.", "Test 1 2 3", "test one, two, three", "testing one two three",
            "counting one, two, three, four", "Counting 1, 2, 3, 4.", "1, 2, 3, testing.", "One, two, three, testing.",
        ] {
            XCTAssertEqual(lists(heard), heard)
        }
        XCTAssertEqual(
            DictationStyle.allCases.map { TranscriptFormatter.format("Test 1, 2, 3", style: $0, language: "en-US", lists: true) },
            ["Test 1, 2, 3.", "test 1, 2, 3", "Test 1, 2, 3", "Test 1, 2, 3"]
        )
    }

    /// The pipeline formats lists only with the switch on, and Lowercase still lowercases them.
    func testPipelineSwitchAndLowercase() {
        let heard = "First, eggs. Second, milk."
        var pipeline = DictationPipeline(style: .notes, language: "en-US")
        XCTAssertEqual(pipeline.format(heard, language: "en-US"), "- Eggs\n- Milk", "off: Notes as before")
        pipeline.formatLists = true
        XCTAssertEqual(pipeline.format(heard, language: "en-US"), "1. Eggs\n2. Milk")
        pipeline.lowercase = true
        XCTAssertEqual(pipeline.format(heard, language: "en-US"), "1. eggs\n2. milk")

        let defaults = UserDefaults(suiteName: "hex.tests.\(UUID().uuidString)")!
        let settings = DictationListSettings(defaults: defaults)
        XCTAssertTrue(settings.isEnabled, "on by default")
        settings.isEnabled = false
        XCTAssertFalse(DictationListSettings(defaults: defaults).isEnabled)
    }
}

/// iOS 27's speech models write "gonna", "wanna" and "gotta" (macOS 27.2's SpeechTranscriber
/// too: "I'm gonna call you later."); Polished writes them out, Casual and Verbatim keep them.
final class InformalContractionTests: XCTestCase {
    private func polished(_ text: String) -> String {
        TranscriptFormatter.format(text, style: .polished, language: "en-US")
    }

    func testPolishedWritesThemOut() {
        XCTAssertEqual(
            polished("I'm gonna call you later. I wanna finish this first."),
            "I'm going to call you later. I want to finish this first."
        )
        XCTAssertEqual(polished("I gotta go, lemme know. It's kinda late"), "I got to go, let me know. It's kind of late.")
        XCTAssertEqual(polished("Gonna be a long day."), "Going to be a long day.")
        XCTAssertEqual(polished("ok. wanna grab lunch?"), "Ok. Want to grab lunch?")
    }

    func testQuotesNamesAndOtherWordsStay() {
        XCTAssertEqual(polished("He said \"I'm gonna win\" and left."), "He said \"I'm gonna win\" and left.")
        XCTAssertEqual(polished("She sang “Wanna Be Startin' Somethin'” all night."), "She sang “Wanna Be Startin' Somethin'” all night.")
        XCTAssertEqual(polished("We played Gonna Fly Now on repeat."), "We played Gonna Fly Now on repeat.")
        XCTAssertEqual(polished("The gonnabe kinds and the wannabes."), "The gonnabe kinds and the wannabes.")
        XCTAssertEqual(
            TranscriptFormatter.format("Voy a gonna mañana.", style: .polished, language: "es-ES"),
            "Voy a gonna mañana.",
            "English only"
        )
    }
}

/// X (Philippe): "When dictating, in some languages punctuation has a space before, like
/// question and exclamation marks in French. Right now they're not inserted." French puts a
/// narrow no-break space before ? ! ; and a no-break space before : and inside « » (Canada none
/// before ? ! ;, Switzerland narrow ones inside « »). The texts are Apple Speech's (macOS 27.2.1,
/// say -v Thomas and Amélie): fr-FR and fr-CH write "ça va ?" with a plain space, fr-CA's
/// DictationTranscriber "ça va?", and the styles took the space out.
final class FrenchSpacingTests: XCTestCase {
    private let thin = "\u{202F}"
    private let nbsp = "\u{00A0}"

    func testFrenchGetsItsSpacesAfterTheStyle() {
        let heard = "Bonjour, comment ça va ? Tu viens ce soir ?"
        let pipeline = DictationPipeline(style: .polished, language: "fr-FR")
        XCTAssertEqual(pipeline.format(heard, language: "fr-FR"), "Bonjour, comment ça va\(thin)? Tu viens ce soir\(thin)?")
        XCTAssertEqual(
            pipeline.format("il y a trois choses: le pain; le lait et «les œufs» ! c'est tout", language: "fr-FR"),
            "Il y a trois choses\(nbsp): le pain\(thin); le lait et «\(nbsp)les œufs\(nbsp)»\(thin)! C'est tout."
        )
        var casual = DictationPipeline(style: .casual, language: "fr-FR")
        XCTAssertEqual(casual.format("Tu viens ce soir ? Génial !", language: "fr-FR"), "tu viens ce soir\(thin)? génial\(thin)!")
        casual.lowercase = true
        XCTAssertEqual(casual.format("Tu viens ?", language: "fr-FR"), "tu viens\(thin)?")
        XCTAssertEqual(DictationPipeline(style: .notes, language: "fr-FR").format("Tu viens ?", language: "fr-FR"), "Tu viens\(thin)?")
        XCTAssertEqual(
            DictationPipeline(style: .verbatim, language: "fr-FR").format(heard, language: "fr-FR"), heard,
            "Verbatim keeps the model's spaces"
        )
        XCTAssertEqual(DictationPipeline(style: .polished, language: "en-US").format("Really ? Yes", language: "en-US"), "Really? Yes.")
        XCTAssertEqual(
            DictationPipeline(style: .polished, language: "en-US").format("Tu viens ?", language: "fr-FR"),
            "Tu viens\(thin)?",
            "a translation into French is spaced as French"
        )
    }

    func testCanadaAndSwitzerlandFollowTheirOwn() {
        let canada = DictationPipeline(style: .polished, language: "fr-CA")
        XCTAssertEqual(canada.format("Bonjour, comment ça va? Tu viens ce soir?", language: "fr-CA"), "Bonjour, comment ça va? Tu viens ce soir?")
        XCTAssertEqual(FrenchSpacing.apply("ça va ? Oui ! Voici : «tout»", language: "fr-CA"), "ça va? Oui! Voici\(nbsp): «\(nbsp)tout\(nbsp)»")
        XCTAssertEqual(
            FrenchSpacing.apply("ça va ? Voici : « tout »", language: "fr-CH"),
            "ça va\(thin)? Voici\(nbsp): «\(thin)tout\(thin)»"
        )
        XCTAssertEqual(FrenchSpacing.convention(for: "fr-BE"), .france)
        XCTAssertEqual(FrenchSpacing.convention(for: "fr"), .france)
        XCTAssertNil(FrenchSpacing.convention(for: "en-CA"))
        XCTAssertNil(FrenchSpacing.convention(for: nil))
    }

    func testNoDoubledSpacesAndNothingOutsideWords() {
        let once = FrenchSpacing.apply("ça va  ?\nOui\(nbsp)! Quoi ?!", language: "fr-FR")
        XCTAssertEqual(once, "ça va\(thin)?\nOui\(thin)! Quoi\(thin)?!")
        XCTAssertEqual(FrenchSpacing.apply(once, language: "fr-FR"), once, "running twice changes nothing")
        let untouched = [
            "Rendez-vous à 10:30 ou 18:45", "Super :) et ;-) puis :D et :(",
            "Va sur https://exemple.fr/page?q=1", "Écris moi@exemple.fr! ou www.exemple.fr?",
            "Tape `a ? b : c` puis `x::y`", "? au début\n: en début de ligne",
        ]
        for text in untouched {
            XCTAssertEqual(FrenchSpacing.apply(text, language: "fr-FR"), text, text)
        }
        XCTAssertEqual(FrenchSpacing.apply("Il m'a dit «Tu viens?»", language: "fr-FR"), "Il m'a dit «\(nbsp)Tu viens\(thin)?\(nbsp)»")
    }
}

/// Settings › Dictation › Spoken punctuation. The inputs are what the speech models wrote for
/// spoken punctuation (macOS 27.2.1, `say` voices Samantha, Paulina, Thomas, Anna, Alice and
/// Luciana): Apple's SpeechTranscriber, which leaves most names as words, and Parakeet (desktop
/// Hex's unified English model), which leaves every one.
final class SpokenPunctuationTests: XCTestCase {
    private func punctuated(_ text: String, _ language: String = "en-US") -> String {
        SpokenPunctuation.format(text, language: language)
    }

    func testEnglishFromSpeechTranscriber() {
        XCTAssertEqual(punctuated("That is amazing exclamation point."), "That is amazing!")
        XCTAssertEqual(punctuated("That is amazing exclamation mark."), "That is amazing!")
        XCTAssertEqual(punctuated("I came semicolon, I saw semicolon, I conquered."), "I came; I saw; I conquered.")
        XCTAssertEqual(punctuated("It was good dash really good."), "It was good – really good.")
        XCTAssertEqual(punctuated("It is a well hyphen known fact."), "It is a well-known fact.")
        XCTAssertEqual(punctuated("She said, open quote, hello, their close quote, and left."), "She said, “hello, their”, and left.")
        XCTAssertEqual(punctuated("Call me, open Paren after lunch close, Paren, please."), "Call me, (after lunch), please.")
        XCTAssertEqual(punctuated("Wait for it, ellipsis."), "Wait for it…")
        XCTAssertEqual(punctuated("Feeling great hashtag blessed."), "Feeling great #blessed.")
        XCTAssertEqual(punctuated("Great job, Smiley."), "Great job :-)")
        XCTAssertEqual(punctuated("It is John Apostrophe S Carr."), "It is John's Carr.")
        XCTAssertEqual(punctuated("Open parenthesis, just getting close parenthesis."), "(just getting).")
        XCTAssertEqual(punctuated("Thanks so much, exclamation point CU tomorrow period."), "Thanks so much! CU tomorrow.")
        XCTAssertEqual(
            punctuated("Okay, comma, so here is the thing, comment, I can't make it."),
            "Okay, so here is the thing, comment, I can't make it."
        )
        XCTAssertEqual(punctuated("I'll be there at noon, see you soon."), "I'll be there at noon, see you soon.", "converted already")
    }

    func testEnglishFromParakeet() {
        XCTAssertEqual(punctuated("I'll be there at noon, comma, see you soon, period"), "I'll be there at noon, see you soon.")
        XCTAssertEqual(punctuated("Are you coming tonight question mark?"), "Are you coming tonight?", "never doubled")
        XCTAssertEqual(punctuated("Here is the plan colon we leave at noon full stop."), "Here is the plan: we leave at noon.")
        XCTAssertEqual(punctuated("It is a well-hyphen known fact"), "It is a well-known fact")
        XCTAssertEqual(punctuated("She said open quote hello there close quote and left."), "She said “hello there” and left.")
        XCTAssertEqual(punctuated("Open parenthesis just kidding close parenthesis."), "(just kidding).")
        XCTAssertEqual(
            punctuated("Thanks so much exclamation point see you tomorrow period."),
            "Thanks so much! See you tomorrow."
        )
        XCTAssertEqual(punctuated("Hi Sarah comma\nthanks for the update period"), "Hi Sarah,\nthanks for the update.")
    }

    /// Apple's DictationTranscriber writes the marks itself; its text passes through.
    func testDictationTranscriberTextStays() {
        for text in [
            "That is amazing!", "Here is the plan: we leave at noon.", "I came; I saw; I conquered",
            "It was good – really good", "She said \"hello there\" and left", "Call me (after lunch) please",
            "Wait for it…", "Email me a john@gmail.com", "Feeling great. #Blessed.", "Great job :-)",
            "It is John's car", "Hi Sarah,\nThanks for the update.", "He has a? Tattoo on his arm.",
            "Thanks so much! See you tomorrow.",
        ] {
            XCTAssertEqual(punctuated(text), text)
        }
    }

    func testSpanish() {
        XCTAssertEqual(punctuated("Llego mañana, punto nos vemos", "es-ES"), "Llego mañana. Nos vemos")
        XCTAssertEqual(punctuated("Dijo abrir comillas sola, cerrar comillas si se fue.", "es-ES"), "Dijo “sola” si se fue.")
        XCTAssertEqual(
            punctuated("Llámame a abrir paréntesis después de comer, cerrar paréntesis.", "es-MX"),
            "Llámame a (después de comer)."
        )
        XCTAssertEqual(punctuated("Espera puntos suspensivos.", "es-ES"), "Espera…")
        XCTAssertEqual(
            punctuated("Abrir signo de interrogación vienes cerrar signo de interrogación", "es-ES"),
            "¿vienes?"
        )
        XCTAssertEqual(punctuated("Hola coma Juan punto y aparte nos vemos", "es-ES"), "Hola, Juan.\n\nNos vemos")
        XCTAssertEqual(punctuated("Gracias coma nos vemos mañana punto", "es-ES"), "Gracias, nos vemos mañana.")
        XCTAssertEqual(punctuated("Vine punto y coma vi", "es-ES"), "Vine; vi")
        XCTAssertEqual(punctuated("Es genial signo de exclamación", "es-ES"), "Es genial!")
        XCTAssertEqual(punctuated("La lista dos puntos pan y leche", "es-ES"), "La lista dos puntos pan y leche", "two points, maybe")
    }

    func testFrench() {
        XCTAssertEqual(punctuated("Bonjour virgule comment ça va point d'interrogation", "fr-FR"), "Bonjour, comment ça va?")
        XCTAssertEqual(punctuated("Je suis venu, point, j'ai vu", "fr-FR"), "Je suis venu. J'ai vu")
        XCTAssertEqual(punctuated("Je suis venu point-virgule j'ai vu", "fr-FR"), "Je suis venu; j'ai vu")
        XCTAssertEqual(punctuated("C'est génial point d’exclamation", "fr-FR"), "C'est génial!")
        XCTAssertEqual(
            punctuated("Il a dit ouvrez les guillemets bonjour, fermez les guillemets", "fr-FR"),
            "Il a dit «bonjour»"
        )
        XCTAssertEqual(punctuated("Appelle-moi ouvrir la parenthèse après le déjeuner", "fr-CA"), "Appelle-moi (après le déjeuner")

        // French spacing comes after, in the pipeline.
        let pipeline = DictationPipeline(style: .polished, language: "fr-FR", spokenPunctuation: true)
        XCTAssertEqual(
            pipeline.format("bonjour virgule comment ça va point d'interrogation", language: "fr-FR"),
            "Bonjour, comment ça va\u{202F}?"
        )
        XCTAssertEqual(
            pipeline.format("il a dit ouvrez les guillemets bonjour fermez les guillemets", language: "fr-FR"),
            "Il a dit «\u{00A0}bonjour\u{00A0}»."
        )
    }

    func testGerman() {
        XCTAssertEqual(punctuated("Der Plan Doppelpunkt, wir gehen um 12.", "de-DE"), "Der Plan: wir gehen um 12.")
        XCTAssertEqual(punctuated("Er sagte Anführungszeichen Hallo, Abführungszeichen.", "de-DE"), "Er sagte „Hallo“.")
        XCTAssertEqual(
            punctuated("Er sagte Anführungszeichen unten Hallo, Anführungszeichen oben.", "de-DE"),
            "Er sagte „Hallo“."
        )
        XCTAssertEqual(punctuated("Ich kam Semikolon ich sah", "de-DE"), "Ich kam; ich sah")
        XCTAssertEqual(punctuated("Warte Auslassungspunkte", "de-DE"), "Warte…")
        XCTAssertEqual(punctuated("Ich komme morgen Punkt bis bald", "de-DE"), "Ich komme morgen. Bis bald")
        XCTAssertEqual(punctuated("Hallo Komma wie geht es dir Fragezeichen", "de-AT"), "Hallo, wie geht es dir?")
        XCTAssertEqual(punctuated("Danke für das Update Punkt", "de-DE"), "Danke für das Update.")
        XCTAssertEqual(punctuated("Ruf mich an Punkt", "de-DE"), "Ruf mich an.")
        XCTAssertEqual(punctuated("Ruf mich an Klammer auf nach dem Essen Klammer zu", "de-DE"), "Ruf mich an (nach dem Essen)")
    }

    func testItalian() {
        XCTAssertEqual(punctuated("Ciao virgola come stai punto interrogativo", "it-IT"), "Ciao, come stai?")
        XCTAssertEqual(punctuated("Chiamami, apri parentesi dopo pranzo)", "it-IT"), "Chiamami, (dopo pranzo)")
        XCTAssertEqual(punctuated("Ha detto apri virgolette ciao chiudi virgolette", "it-IT"), "Ha detto “ciao”")
        XCTAssertEqual(punctuated("Sono venuto punto e virgola ho visto", "it-IT"), "Sono venuto; ho visto")
        XCTAssertEqual(punctuated("È fantastico punto esclamativo", "it-IT"), "È fantastico!")
        XCTAssertEqual(punctuated("Arrivo domani punto a presto", "it-IT"), "Arrivo domani. A presto")
    }

    func testPortuguese() {
        XCTAssertEqual(punctuated("Olá vírgula tudo bem?", "pt-BR"), "Olá, tudo bem?")
        XCTAssertEqual(punctuated("Chego amanhã ponto final até logo.", "pt-BR"), "Chego amanhã. Até logo.")
        XCTAssertEqual(punctuated("Ele disse abre aspas ou lá fecha aspas.", "pt-BR"), "Ele disse “ou lá”.")
        XCTAssertEqual(
            punctuated("Me liga abre parênteses depois do almoço fecha parênteses.", "pt-PT"),
            "Me liga (depois do almoço)."
        )
        XCTAssertEqual(punctuated("Eu vim ponto e vírgula eu vi.", "pt-BR"), "Eu vim; eu vi.")
        XCTAssertEqual(punctuated("É incrível o ponto de exclamação!", "pt-BR"), "É incrível o ponto de exclamação!", "after an article")
    }

    /// Everyday sentences that use the names as words: none may change.
    func testProseStaysAsSaid() {
        let english = [
            "It was a long period of time.", "The comma is optional here.",
            "She put a dash of salt in the soup.", "He has a question mark tattoo on his arm.",
            "The colon is part of the digestive system.", "Put a period at the end of the sentence.",
            "I'm not sure what the hashtag is.", "The trial period ends tomorrow.",
            "There's a big question mark over his future.", "My period started this morning.",
            "We had a free period after lunch.", "The grace period is thirty days.",
            "Do you use the Oxford comma?", "She made a mad dash for the door.",
            "I watched a period drama last night.", "He was diagnosed with colon cancer.",
            "My dash cam caught the whole thing.", "Add a dash of lemon juice.",
            "The hyphen in that word is wrong.", "Use an apostrophe for possession.",
            "That hashtag is trending right now.", "What does the at sign mean in an email?",
            "He ended the call with a smiley face emoji.", "During that period we lived in Boston.",
            "The question mark key is broken.", "An exclamation point at the end feels too loud.",
            "Commas and periods go inside the quotes.", "Is that a comma or a period?",
            "I need a quote for the kitchen remodel.", "Can you quote me on that?",
            "He used air quotes around the word.", "The open quote was missing.",
            "It's a quote unquote expert opinion.", "The time period doesn't matter.",
            "He's in colon surgery right now.", "Every comma counts in a contract.",
            "That was the last period of the game.", "They scored in the third period.",
            "A semicolon joins two clauses.", "The ellipsis at the end looks passive aggressive.",
            "Click the dollar sign to see prices.", "Type the hashtag before the word.",
            "A smiley can soften a message.", "Draw a dash between the numbers.",
            "The comma-separated list is attached.", "The waiting period was annoying.",
            "Can you dash off a quick reply?", "We need to dash to the store.",
            "I'll dash home after work.", "This colon cleanse is a scam.",
            "Her period was late this month.", "What a period of growth for the company.",
            "The comma after Hi is optional.", "I love the Oxford comma debate.",
            "The quote from the plumber was too high.", "The ten-year period ended in June.",
            "That was a really tough period for us.", "It happened over a short period.",
            "The colon in the time looks wrong.", "Where is the question mark on this keyboard?",
            "Is there an exclamation mark in the title?", "My dog is called Dash.",
            "I'll text Dash later.", "George Smiley is a spy.", "We waited for a period of hours.",
            "The Jurassic period was long ago.", "Your period tracker sent a notification.",
            "Use a colon before a list.", "The dollar sign is missing.", "No comma needed.",
            "I used comma separated values.", "Period cramps are the worst.",
            "Comma placement matters.", "That smiley was a bit much.", "Leave the quote as it is.",
            "Write an exclamation point if you're excited.", "She's the period expert on the team.",
            "Hashtags are everywhere.", "Quote me if you want.", "He gave a quote to the press.",
            "In the past, period films were huge.", "Colon health is important.",
            "The first period starts at eight.", "Send a smiley to Mom.",
        ]
        let others: [(String, [String])] = [
            ("es-ES", [
                "El punto de vista es claro.",
                "La coma es opcional.",
                "Es un punto de encuentro.",
                "Entró en coma ayer.",
                "Tres coma cinco.",
                "Ganamos por dos puntos.",
                "Ese es el punto.",
                "Está en su punto.",
                "Hay dos puntos de vista.",
                "Escribió el guion de la película.",
                "Lo dijo entre comillas.",
                "Pon una coma aquí.",
                "El paciente sigue en coma.",
                "Llegamos al punto de partida.",
            ]),
            ("fr-FR", [
                "C'est un point important.",
                "La virgule est facultative.",
                "Deux points de vue différents.",
                "Le point de vue est clair.",
                "Il a marqué deux points.",
                "Mettez une virgule ici.",
                "Entre guillemets c'est faux.",
                "Un tiret suffit.",
                "C'est mon point fort.",
                "On fait le point demain.",
                "La cuisson à point.",
            ]),
            ("de-DE", [
                "Das ist ein wichtiger Punkt.",
                "Das Komma ist optional.",
                "Der Punkt ist, dass wir gehen.",
                "Wir treffen uns um Punkt acht.",
                "Das ist der springende Punkt.",
                "Ohne Komma geht es nicht.",
                "Zwei Komma fünf Prozent.",
                "Ein Fragezeichen bleibt.",
                "Setz einen Punkt dahinter.",
                "Das war ein guter Punkt.",
                "Der Doppelpunkt fehlt.",
                "Er hat ein Komma vergessen.",
            ]),
            ("it-IT", [
                "Il punto è questo.",
                "Un punto di vista diverso.",
                "La virgola è facoltativa.",
                "Ho fatto due punti.",
                "È un buon punto.",
                "Siamo al punto di partenza.",
                "Metti una virgola qui.",
                "Lo ha detto tra virgolette.",
                "Il trattino è corto.",
                "Facciamo il punto della situazione.",
            ]),
            ("pt-BR", [
                "O ponto de vista é claro.",
                "Esse é o ponto principal.",
                "A vírgula é opcional.",
                "Ganhamos por dois pontos.",
                "Esse é um bom ponto.",
                "Ele falou entre aspas.",
                "Coloque um hífen aqui.",
                "Estou no ponto de ônibus.",
                "Chegamos ao ponto final da viagem.",
                "Faltou uma vírgula.",
            ]),
        ]
        XCTAssertGreaterThanOrEqual(english.count, 60)
        for sentence in english {
            XCTAssertEqual(punctuated(sentence), sentence)
        }
        for (language, sentences) in others {
            for sentence in sentences {
                XCTAssertEqual(punctuated(sentence, language), sentence, language)
            }
        }
        // Numbers: a decimal or a time stays as said.
        XCTAssertEqual(punctuated("It costs two comma five million"), "It costs two comma five million")
        XCTAssertEqual(punctuated("The meeting is at 3 colon 30"), "The meeting is at 3 colon 30")
        XCTAssertEqual(punctuated("Tres coma cinco", "es-ES"), "Tres coma cinco")
        XCTAssertEqual(punctuated("Zwei Komma fünf Prozent", "de-DE"), "Zwei Komma fünf Prozent")
    }

    /// A closing name needs an open quote or bracket; a bare "quote" needs a closing one.
    func testQuotesAndBracketsPair() {
        XCTAssertEqual(punctuated("Close quote that"), "Close quote that")
        XCTAssertEqual(punctuated("He was fine close paren"), "He was fine close paren")
        XCTAssertEqual(punctuated("Can you quote me on that"), "Can you quote me on that")
        XCTAssertEqual(punctuated("He said \"hi end quote"), "He said \"hi\"", "a straight quote closes straight")
        XCTAssertEqual(punctuated("Lo dijo entre comillas", "es-ES"), "Lo dijo entre comillas")
    }

    /// Polished, Casual and Notes write the marks, Verbatim keeps the words, and the pipeline
    /// writes them only with the switch on (on by default).
    func testStylesAndPipeline() {
        let heard = "Okay comma so here is the plan colon we leave at noon period see you there exclamation point"
        let formatted = DictationStyle.allCases.map {
            TranscriptFormatter.format(heard, style: $0, language: "en-US", punctuation: true)
        }
        XCTAssertEqual(formatted, [
            "Okay, so here is the plan: we leave at noon. See you there!",
            "okay so here is the plan: we leave at noon. see you there!",
            "- So here is the plan: we leave at noon\n- See you there!",
            heard,
        ])
        XCTAssertEqual(
            TranscriptFormatter.format("love you smiley face", style: .polished, language: "en-US", punctuation: true),
            "Love you :-)"
        )

        var pipeline = DictationPipeline(style: .polished, language: "en-US")
        XCTAssertEqual(pipeline.format("Wow exclamation point", language: "en-US"), "Wow exclamation point.", "off")
        pipeline.spokenPunctuation = true
        XCTAssertEqual(pipeline.format("Wow exclamation point", language: "en-US"), "Wow!")
        pipeline.formatLists = true
        XCTAssertEqual(
            pipeline.format("Hi Sarah comma new line thanks for the update period", language: "en-US"),
            "Hi Sarah,\nThanks for the update."
        )
        XCTAssertEqual(
            pipeline.format("Groceries, dash, eggs, dash, milk.", language: "en-US"),
            "Groceries:\n- Eggs.\n- Milk.",
            "a spoken list's dashes stay bullets"
        )
        pipeline.lowercase = true
        XCTAssertEqual(pipeline.format("Wow exclamation point", language: "en-US"), "wow!")

        let defaults = UserDefaults(suiteName: "hex.tests.\(UUID().uuidString)")!
        let settings = DictationPunctuationSettings(defaults: defaults)
        XCTAssertTrue(settings.isEnabled, "on by default")
        settings.isEnabled = false
        XCTAssertFalse(DictationPunctuationSettings(defaults: defaults).isEnabled)
    }
}
