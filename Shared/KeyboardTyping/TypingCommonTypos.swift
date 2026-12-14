import Foundation

/// High-frequency unambiguous English typos, contraction typos, and missing-space pairs that the native
/// iOS keyboard fixes reliably even where `UITextChecker` is ambiguous (e.g. "definatly" -> "defiantly",
/// "peice" -> "price", "happend" -> "happens") or drops apostrophes/spaces ("dosent", "alot", "inthe").
///
/// Kept separate from `TypingContractions` so `TypingContractions` preserves its exact-letters invariant.
/// Every entry here is strictly a non-word (never a real English word, abbreviation, brand, or tech term),
/// respects rejection/learning/lexicon/strict boundaries, and ignores ALL-CAPS and mid-sentence proper nouns.
enum TypingCommonTypos {
    static let table: [String: String] = [
        // Contraction typos (UITextChecker drops apostrophe candidates in TypingCandidatePool).
        "dosent": "doesn't", "doesent": "doesn't",
        "didint": "didn't", "dint": "didn't", "didtn": "didn't",
        "havnt": "haven't",
        "coudnt": "couldn't", "couldent": "couldn't", "coudlnt": "couldn't",
        "woudnt": "wouldn't", "wouldent": "wouldn't", "woudlnt": "wouldn't",
        "shoudnt": "shouldn't", "shouldent": "shouldn't", "shoudlnt": "shouldn't",
        "dontt": "don't", "cantt": "can't", "wontt": "won't",
        // Missing-space common pairs (native iOS fixes these automatically).
        "alot": "a lot", "inthe": "in the", "tothe": "to the", "ofthe": "of the",
        "onthe": "on the", "forthe": "for the", "atthe": "at the", "andthe": "and the",
        "isthe": "is the", "fromthe": "from the", "withthe": "with the",
        "wantto": "want to", "haveto": "have to", "goingto": "going to",
        "thankyou": "thank you", "ofcourse": "of course", "atleast": "at least",
        "incase": "in case", "infact": "in fact",
        // Unambiguous high-frequency English misspellings where UITextChecker is ambiguous, cold, or wrong.
        "teh": "the", "hte": "the", "thw": "the", "tje": "the", "rhe": "the",
        "tbe": "the", "tge": "the", "tne": "the", "thr": "the", "yhe": "the", "ghe": "the",
        "adn": "and", "nad": "and", "abd": "and", "anf": "and", "ajd": "and", "snd": "and", "znd": "and",
        "wiht": "with", "thier": "their",
        "taht": "that", "waht": "what", "jsut": "just",
        "yuo": "you", "yoi": "you", "yoy": "you", "ypu": "you", "uou": "you", "tou": "you",
        "fkr": "for", "fpr": "for", "fof": "for", "flr": "for",
        "noy": "not", "nlt": "not", "bue": "but", "biy": "but", "vut": "but",
        "csn": "can", "wsa": "was", "waz": "was", "aer": "are",
        "oen": "one", "onw": "one", "pne": "one",
        "otu": "out", "oyt": "out", "oyr": "out", "iut": "out",
        "npw": "now", "nlw": "now", "hwo": "how", "hpw": "how", "hkw": "how", "jow": "how",
        "thsi": "this", "htis": "this", "tihs": "this",
        "helo": "hello", "thnk": "think", "abot": "about", "becuse": "because",
        "woud": "would", "shoud": "should", "coud": "could", "peopl": "people",
        "keybord": "keyboard", "mornng": "morning", "messge": "message",
        "yesterdy": "yesterday", "beutiful": "beautiful",
        "thougth": "thought", "heigth": "height", "freind": "friend", "beleive": "believe",
        "wierd": "weird", "yeild": "yield", "togehter": "together", "wokring": "working",
        "questoin": "question", "chnage": "change", "knwo": "know", "tiem": "time",
        "liek": "like", "goign": "going", "peopel": "people", "shoudl": "should",
        "coudl": "could", "woudl": "would", "abotu": "about", "hvae": "have", "ahve": "have",
        "definatly": "definitely", "definately": "definitely", "definitly": "definitely",
        "peice": "piece", "happend": "happened", "refered": "referred", "prefered": "preferred",
        "grammer": "grammar", "maintainance": "maintenance", "dissapear": "disappear",
        "thorugh": "through", "throught": "through",
        "accomodate": "accommodate", "occured": "occurred", "occuring": "occurring",
        "occassion": "occasion", "embarass": "embarrass", "seperate": "separate",
        "tommorow": "tomorrow", "necesary": "necessary",
        "independant": "independent", "knowlege": "knowledge", "noticable": "noticeable",
        "persistant": "persistent", "posession": "possession", "relevent": "relevant",
        "succesful": "successful", "suprise": "surprise", "truely": "truly",
        "usualy": "usually", "writting": "writing", "comming": "coming",
        "diffrent": "different", "finaly": "finally", "intresting": "interesting",
        "mesage": "message", "realy": "really", "somthing": "something",
        "sucess": "success", "apparantly": "apparently", "recomend": "recommend",
        "immediatly": "immediately", "arguement": "argument", "existance": "existence",
        "buisness": "business", "calender": "calendar", "cieling": "ceiling",
        "begining": "beginning", "goverment": "government", "enviroment": "environment",
        "probaly": "probably", "probly": "probably", "basicly": "basically",
        "actualy": "actually", "actully": "actually", "especialy": "especially",
        "literaly": "literally", "recieved": "received", "tounge": "tongue",
        "untill": "until", "becuase": "because", "becasue": "because", "beacuse": "because",
        "everythign": "everything", "somethign": "something", "nothign": "nothing",
        "anythign": "anything", "everthing": "everything",
    ]

    /// Returns the unambiguous fix for `word`, preserving sentence-start capitalization.
    /// Returns nil on ALL-CAPS, mixed-case, mid-sentence capitalized proper nouns, or strict boundaries
    /// for missing-space splits and short words.
    static func correction(for word: String, strict: Bool = false, startsSentence: Bool = true) -> String? {
        let lowered = word.lowercased()
        guard let fixed = table[lowered] else { return nil }
        let isLower = word == lowered
        let isCapitalized = word.first?.isUppercase == true && word.dropFirst() == lowered.dropFirst()
        guard isLower || (isCapitalized && startsSentence) else { return nil }
        if strict {
            if fixed.contains(" ") { return nil }
            let isLongContraction = fixed.contains("'") && lowered.count >= 4
            let isSingleEditSwap = !fixed.contains("'") && TypingAutocorrectRule.isAdjacentSwap(lowered, fixed.lowercased())
            let isLongTypo = !fixed.contains("'") && lowered.count >= 6
            guard isLongContraction || isSingleEditSwap || isLongTypo else { return nil }
        }
        return isLower ? fixed : fixed.prefix(1).uppercased() + fixed.dropFirst()
    }
}
