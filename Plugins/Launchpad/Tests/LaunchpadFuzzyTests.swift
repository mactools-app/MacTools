import XCTest
@testable import MacTools
@testable import LaunchpadPlugin

final class LaunchpadFuzzyTests: XCTestCase {

    func testEmptyQueryMatchesWithZero() {
        XCTAssertEqual(LaunchpadFuzzy.score(name: "Safari", query: ""), 0)
    }

    func testPrefixScoresHighest() {
        XCTAssertEqual(LaunchpadFuzzy.score(name: "Safari", query: "saf"), LaunchpadFuzzy.prefixScore)
    }

    func testSubstringScoresBelowPrefix() {
        let s = LaunchpadFuzzy.score(name: "Google Safari", query: "saf")
        XCTAssertEqual(s, LaunchpadFuzzy.substringScore)
        XCTAssertLessThan(s!, LaunchpadFuzzy.prefixScore)
    }

    func testCaseInsensitive() {
        XCTAssertEqual(LaunchpadFuzzy.score(name: "SAFARI", query: "saf"), LaunchpadFuzzy.prefixScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "safari", query: "SAF"), LaunchpadFuzzy.prefixScore)
    }

    func testSubsequenceMatches() {
        // a-m-o-n appears in order across "Activity Monitor" but not contiguously.
        let s = LaunchpadFuzzy.score(name: "Activity Monitor", query: "amon")
        XCTAssertNotNil(s)
        XCTAssertLessThan(s!, LaunchpadFuzzy.substringScore)   // weaker than a substring hit
    }

    func testNonMatchReturnsNil() {
        XCTAssertNil(LaunchpadFuzzy.score(name: "Safari", query: "xyz"))
        XCTAssertNil(LaunchpadFuzzy.score(name: "Safari", query: "safx"))   // 'x' breaks it
    }

    func testOrderMattersForSubsequence() {
        // "fas" is NOT a subsequence of "Safari" (f comes after a, s after r).
        XCTAssertNil(LaunchpadFuzzy.score(name: "Safari", query: "fas"))
    }

    func testRankingPrefixOverSubsequence() {
        let prefix = LaunchpadFuzzy.score(name: "Terminal", query: "ter")!
        let subseq = LaunchpadFuzzy.score(name: "Time Tracker", query: "ter")!  // t..e..r subsequence
        XCTAssertGreaterThan(prefix, subseq)
    }

    func testDelayedSubstringOutranksEarlierGapSubsequence() {
        XCTAssertEqual(LaunchpadFuzzy.score(name: "Salsa Safari", query: "saf"), LaunchpadFuzzy.substringScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "a_ab", query: "ab"), LaunchpadFuzzy.substringScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "aab", query: "ab"), LaunchpadFuzzy.substringScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "x_a_b_ab", query: "ab"), LaunchpadFuzzy.substringScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "微_企_微信", query: "微信"), LaunchpadFuzzy.substringScore)
    }

    func testSingleCharacterQueriesDistinguishPrefixAndSubstring() {
        XCTAssertEqual(LaunchpadFuzzy.score(name: "Safari", query: "s"), LaunchpadFuzzy.prefixScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "Safari", query: "S"), LaunchpadFuzzy.prefixScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "Safari", query: "a"), LaunchpadFuzzy.substringScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "微信", query: "微"), LaunchpadFuzzy.prefixScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "企业微信", query: "微"), LaunchpadFuzzy.substringScore)
    }

    func testSubsequenceConsecutiveRunScoringAndBounds() {
        XCTAssertEqual(LaunchpadFuzzy.score(name: "Activity Monitor", query: "amon"), 11)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "a_b_c", query: "abc"), 6)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "ab_c", query: "abc"), 7)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "a_bc", query: "abc"), 7)
        XCTAssertNil(LaunchpadFuzzy.score(name: "Safari", query: "safaris"))
        XCTAssertNil(LaunchpadFuzzy.score(name: "", query: "a"))
    }

    func testUnicodeCanonicalEquivalenceAndCaseFolding() {
        XCTAssertEqual(LaunchpadFuzzy.score(name: "Cafe\u{0301} Notes", query: "caf\u{00E9}"), LaunchpadFuzzy.prefixScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "Caf\u{00E9} Notes", query: "cafe\u{0301}"), LaunchpadFuzzy.prefixScore)
        XCTAssertNil(LaunchpadFuzzy.score(name: "Cafe\u{0301}", query: "cafe"))
        XCTAssertNil(LaunchpadFuzzy.score(name: "vis\u{0301}", query: "vis"))
        XCTAssertEqual(LaunchpadFuzzy.score(name: "\u{212A}elvin", query: "kel"), LaunchpadFuzzy.prefixScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "Kelvin", query: "\u{212A}el"), LaunchpadFuzzy.prefixScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "foo;bar", query: "foo\u{037E}bar"), LaunchpadFuzzy.prefixScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "STRA\u{1E9E}E", query: "\u{00DF}"), LaunchpadFuzzy.substringScore)
        XCTAssertNil(LaunchpadFuzzy.score(name: "\u{0130}stanbul", query: "i"))
        XCTAssertEqual(LaunchpadFuzzy.score(name: "\u{0130}stanbul", query: "i\u{0307}"), LaunchpadFuzzy.prefixScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "企业微信", query: "企信"), 4)
        XCTAssertNil(LaunchpadFuzzy.score(name: "Visual Studio Code", query: "微信"))
    }

    func testCRLFGraphemeBoundaryPreserved() {
        XCTAssertNil(LaunchpadFuzzy.score(name: "a\r\nb", query: "\r"))
        XCTAssertNil(LaunchpadFuzzy.score(name: "a\r\nb", query: "\n"))
        XCTAssertEqual(LaunchpadFuzzy.score(name: "a\r\nb", query: "\r\n"), LaunchpadFuzzy.substringScore)
        XCTAssertEqual(LaunchpadFuzzy.score(name: "a\r\nb", query: "ab"), 4)
    }
}
