import Foundation

/// Uncensored English vocabulary, natural bigrams, and fast edit-distance candidate lookup.
///
/// Apple's `UITextChecker` actively censors everyday profanity and casual vocabulary (`fuck` -> `duck`,
/// `fucking` -> `ducking`, `shit` -> `shot`), and omits modern developer/internet terms. This lexicon treats
/// real human language as first-class:
/// - Protected words are never flagged as misspelled or replaced with sanitized lookalikes.
/// - Mistyping an uncensored word (`fukc`, `fuvk`, `fucjing`, `shti`, `bullshti`, `muesil`) generates the
///   intended uncensored word as a top-ranked candidate directly.
/// - Compact natural English bigrams provide context-aware tie-breaking (`from the` vs `form the`,
///   `what the fuck` vs `what the duck`).
enum TypingUncensoredLexicon {
    /// Everyday profanity, casual slang, and modern technical words that Apple's checker censors or lacks.
    /// Ordered roughly by conversational frequency so profanity ranks ahead of rare sanitized soundalikes.
    static let uncensoredExtras: [String] = [
        // Core profanity & inflections (first-class, never censored)
        "fuck", "fucking", "fucked", "fucker", "fuckers", "fucks", "fuckin", "fuckup", "fuckups",
        "motherfucker", "motherfuckers", "motherfucking", "clusterfuck", "mindfuck",
        "shit", "shitty", "shitting", "shits", "shitter", "bullshit", "dipshit", "apeshit", "horseshit", "batshit",
        "bitch", "bitches", "bitching", "bitchy", "bitched",
        "ass", "asses", "asshole", "assholes", "badass", "dumbass", "jackass", "smartass", "kickass", "halfass",
        "damn", "damned", "dammit", "damnit", "goddamn", "goddamnit", "goddamned",
        "crap", "crappy", "piss", "pissed", "pissing", "pisses",
        "dick", "dicks", "dickhead", "cock", "cocks", "pussy", "bastard", "bastards", "hell", "hells",
        "douche", "douchebag", "prick", "pricks", "twat", "wanker", "bollocks", "arse", "arsehole", "cunt", "cunts",
        "slut", "whore", "tit", "tits", "boob", "boobs", "titty", "titties",
        "wtf", "stfu", "lmao", "lmfao", "omfg", "af",

        // Modern casual & conversational vocabulary
        "lol", "idk", "tbh", "ngl", "imo", "imho", "fyi", "brb", "omg", "smh", "rn", "irl", "fomo", "tldr",
        "afk", "dm", "dms", "bro", "bruh", "nah", "nope", "yup", "yep", "yeah", "yea", "ya",
        "gonna", "wanna", "gotta", "kinda", "sorta", "lemme", "gimme", "outta", "dunno", "hella", "legit",
        "vibe", "vibes", "vibing", "slop", "slopped", "deslop", "lowkey", "highkey", "fr", "nocap",
        "goat", "sus", "yeet", "cringe", "based", "meme", "memes", "def", "prob", "probs", "prolly",
        "tho", "thru", "pls", "plz", "thx", "ty", "np", "nvm", "jk", "gg", "ez", "nerf", "buff", "meta",
        "ping", "pinged", "pinging", "sync", "synced", "syncing",

        // Developer, Apple & AI vocabulary (everyday engineering speech)
        "repo", "repos", "git", "github", "cli", "ios", "macos", "ipados", "xcode", "swift", "swiftui", "uikit",
        "json", "yaml", "toml", "sql", "sqlite", "api", "apis", "sdk", "llm", "llms", "gpu", "cpu", "ram", "ssd",
        "ssh", "tmux", "zsh", "bash", "pr", "prs", "ci", "cd", "async", "await", "auth", "oauth", "prod",
        "staging", "localhost", "dotfiles", "muesli", "testflight", "haptics", "keycap", "keycaps",
        "autocorrect", "swipe", "swiping", "bigram", "bigrams", "unigram", "unigrams", "refactor", "refactored",
        "lint", "linter", "regex", "cron", "daemon", "sandbox", "sandboxed", "worktree", "worktrees",
        "commit", "commits", "rebase", "rebased", "diffs", "config", "configs", "env", "envs", "venv",
        "pip", "npm", "pnpm", "bun", "cargo", "rustup", "docker", "kubernetes", "k8s", "terraform", "redis",
        "postgres", "graphql", "grpc", "websocket", "websockets", "webhook", "webhooks", "protobuf", "wasm",
        "mlx", "coreml", "parakeet", "whisper", "claude", "codex", "gemini", "deepseek", "anthropic", "openai",
        "xcodegen", "swiftpm", "jetsam", "taptic", "iphone", "ipad", "macbook", "airpods",
        "backend", "frontend", "readme", "codebase", "filename", "username", "workflow", "endpoint",
        "fallback", "callback", "rollback", "hotfix", "changelog", "roadmap", "markdown", "runtime",
        "keychain", "yolo", "eta", "bool", "cors", "govt",
    ]

    /// Direct unambiguous profanity typos that Apple's checker either mangles to sanitized words or misses.
    static let uncensoredTypoMap: [String: String] = [
        "fuk": "fuck", "fck": "fuck", "fukc": "fuck", "fcuk": "fuck", "fuvk": "fuck", "fucj": "fuck",
        "fuxk": "fuck", "fvck": "fuck", "fuuck": "fuck", "ffuck": "fuck", "fuckk": "fuck",
        "fuking": "fucking", "fucjing": "fucking", "fukcing": "fucking", "fuckign": "fucking",
        "fuckinng": "fucking", "fuvking": "fucking", "fcuking": "fucking", "fcking": "fucking",
        "fukced": "fucked", "fuvked": "fucked", "fcuked": "fucked", "fuked": "fucked", "fucjed": "fucked",
        "shti": "shit", "shiy": "shit", "shjt": "shit", "shitt": "shit", "shhit": "shit", "siht": "shit",
        "shtity": "shitty", "shity": "shitty", "bullshti": "bullshit", "bulshit": "bullshit", "bullshiy": "bullshit",
        "btich": "bitch", "bithc": "bitch", "biitch": "bitch", "asshoel": "asshole", "asshloe": "asshole",
        "damnt": "damnit", "damit": "dammit", "godamn": "goddamn",
        "muesil": "muesli", "museli": "muesli", "meusli": "muesli",
    ]

    /// Sanitized lookalikes Apple's `UITextChecker` substitutes for profanity typos.
    static let sanitizedTrapReplacements: [String: Set<String>] = [
        "duck": ["fuck"],
        "ducking": ["fucking"],
        "ducked": ["fucked"],
        "ducker": ["fucker"],
        "ducks": ["fucks"],
        "shot": ["shit"],
        "shut": ["shit"],
        "shirt": ["shit"],
        "batch": ["bitch"],
        "birch": ["bitch"],
        "damp": ["damn"],
        "dame": ["damn"],
    ]

    /// Words guaranteed never to be flagged as misspelled by Apple's puritanical checker.
    static let protectedWords: Set<String> = Set(uncensoredExtras)

    /// Combined frequency rank (`0` = most common). Combines `TypingSwipeLexicon.words` (~4,318 words)
    /// with high-priority uncensored extras so everyday profanity outranks rare sanitized soundalikes.
    static let frequencyRank: [String: Int] = {
        var ranks: [String: Int] = [:]
        ranks.reserveCapacity(TypingSwipeLexicon.words.count + uncensoredExtras.count)
        for (index, word) in TypingSwipeLexicon.words.enumerated() {
            let lowered = word.lowercased()
            if ranks[lowered] == nil {
                ranks[lowered] = index
            }
        }
        // Core conversational profanity gets realistic high conversational frequency ranks (150..500)
        // so `fukc`/`fuvk` naturally beat `duck` (~2,400) on prior probability as well as edit cost.
        for (offset, word) in uncensoredExtras.enumerated() {
            let lowered = word.lowercased()
            let priorityRank = offset < 55 ? 160 + offset * 6 : 1200 + offset * 4
            if let existing = ranks[lowered] {
                ranks[lowered] = min(existing, priorityRank)
            } else {
                ranks[lowered] = priorityRank
            }
        }
        return ranks
    }()

    /// Symmetric-delete index (1-delete signatures) over `uncensoredExtras` for <0.05 ms candidate retrieval.
    private static let extraDeleteIndex: [String: [String]] = {
        var index: [String: [String]] = [:]
        for word in uncensoredExtras where word.count >= 3 {
            let chars = Array(word)
            for i in 0..<chars.count {
                var copy = chars
                copy.remove(at: i)
                index[String(copy), default: []].append(word)
            }
        }
        return index
    }()

    /// High-signal natural English bigrams (`prevWord -> [nextWord: logBonus]`) for contextual disambiguation.
    static let commonBigrams: [String: [String: Double]] = [
        "what": ["the": 0.35, "is": 0.28, "are": 0.25, "do": 0.24, "a": 0.20, "about": 0.24, "if": 0.22, "you": 0.20],
        "the": [
            "fuck": 0.36, "shit": 0.28, "hell": 0.26, "same": 0.22, "best": 0.24, "first": 0.22, "most": 0.20,
            "only": 0.20, "whole": 0.20, "way": 0.22, "time": 0.20, "other": 0.20, "new": 0.18, "next": 0.20,
        ],
        "in": ["the": 0.38, "a": 0.24, "this": 0.24, "my": 0.22, "that": 0.20, "case": 0.22, "fact": 0.22, "front": 0.22],
        "of": ["the": 0.38, "this": 0.24, "that": 0.22, "course": 0.28, "shit": 0.32, "my": 0.20, "them": 0.22, "us": 0.20],
        "from": ["the": 0.36, "my": 0.24, "here": 0.24, "now": 0.22, "scratch": 0.26, "this": 0.22],
        "for": ["the": 0.34, "a": 0.22, "you": 0.22, "me": 0.22, "sure": 0.28, "now": 0.24, "fuck": 0.34, "real": 0.26],
        "on": ["the": 0.36, "my": 0.28, "this": 0.24, "it": 0.24, "top": 0.24, "time": 0.22],
        "to": ["the": 0.34, "be": 0.34, "do": 0.30, "get": 0.28, "go": 0.26, "make": 0.26, "see": 0.24, "have": 0.24, "work": 0.22],
        "at": ["the": 0.34, "all": 0.30, "least": 0.28, "this": 0.22, "work": 0.22, "home": 0.22],
        "with": ["the": 0.34, "a": 0.22, "this": 0.24, "you": 0.24, "me": 0.24, "it": 0.24],
        "out": ["of": 0.38, "there": 0.24, "here": 0.22, "now": 0.20],
        "kind": ["of": 0.38],
        "sort": ["of": 0.38],
        "piece": ["of": 0.36],
        "full": ["of": 0.34],
        "lot": ["of": 0.38],
        "want": ["to": 0.40, "a": 0.20, "it": 0.22, "you": 0.22],
        "going": ["to": 0.42, "on": 0.24, "back": 0.22, "out": 0.22],
        "have": ["to": 0.38, "a": 0.26, "been": 0.28, "no": 0.24, "some": 0.22],
        "need": ["to": 0.40, "a": 0.24, "some": 0.22, "help": 0.22],
        "try": ["to": 0.38, "it": 0.24, "this": 0.24],
        "trying": ["to": 0.40],
        "used": ["to": 0.36],
        "able": ["to": 0.38],
        "supposed": ["to": 0.40],
        "about": ["to": 0.32, "the": 0.28, "it": 0.26, "this": 0.26, "that": 0.24],
        "i": [
            "don't": 0.34, "think": 0.30, "know": 0.30, "want": 0.30, "need": 0.28, "have": 0.30,
            "will": 0.26, "can": 0.28, "am": 0.28, "was": 0.26, "just": 0.28, "really": 0.26,
            "love": 0.24, "hate": 0.24, "mean": 0.26, "guess": 0.24, "feel": 0.24, "fucking": 0.34,
        ],
        "don't": ["know": 0.38, "want": 0.34, "think": 0.34, "have": 0.30, "care": 0.30, "even": 0.28, "worry": 0.30, "need": 0.28, "give": 0.28],
        "can't": ["believe": 0.34, "wait": 0.34, "even": 0.28, "tell": 0.26, "figure": 0.28, "get": 0.24],
        "didn't": ["know": 0.34, "even": 0.28, "mean": 0.30, "have": 0.26, "want": 0.26, "see": 0.26],
        "let": ["me": 0.38, "us": 0.28, "it": 0.24, "him": 0.22, "her": 0.22, "them": 0.24],
        "make": ["sure": 0.38, "sense": 0.34, "it": 0.26, "a": 0.22, "this": 0.22],
        "right": ["now": 0.38, "here": 0.28, "there": 0.26, "away": 0.28],
        "so": ["much": 0.34, "good": 0.28, "bad": 0.26, "many": 0.28, "far": 0.28, "fucking": 0.38],
        "too": ["much": 0.36, "many": 0.32, "bad": 0.28, "late": 0.28, "far": 0.26],
        "as": ["well": 0.36, "soon": 0.32, "far": 0.28, "long": 0.28, "much": 0.26],
        "thank": ["you": 0.44],
        "thanks": ["for": 0.36, "so": 0.26],
        "sounds": ["good": 0.38, "great": 0.34, "like": 0.34],
        "looks": ["good": 0.36, "great": 0.34, "like": 0.36],
        "my": ["way": 0.28, "bad": 0.28, "god": 0.28, "own": 0.24, "phone": 0.24],
        "holy": ["shit": 0.44, "fuck": 0.40, "cow": 0.32, "hell": 0.32],
        "no": ["shit": 0.36, "way": 0.36, "problem": 0.34, "idea": 0.34, "worries": 0.34, "one": 0.30],
        "oh": ["shit": 0.38, "fuck": 0.36, "my": 0.34, "no": 0.32, "yeah": 0.32, "god": 0.30],
        "fuck": ["is": 0.30, "up": 0.34, "off": 0.36, "that": 0.34, "this": 0.34, "it": 0.34, "yeah": 0.34, "sake": 0.36, "you": 0.30, "me": 0.28],
        "fucking": ["hate": 0.34, "love": 0.34, "awesome": 0.32, "crazy": 0.30, "insane": 0.30, "great": 0.28, "good": 0.28, "sick": 0.28, "wild": 0.28],
        "a": ["lot": 0.34, "bit": 0.34, "few": 0.32, "little": 0.32, "good": 0.26, "great": 0.26, "shit": 0.26, "fucking": 0.30],
        "is": ["a": 0.26, "the": 0.26, "not": 0.28, "it": 0.26, "that": 0.24, "this": 0.24, "so": 0.24, "going": 0.26, "fucking": 0.30],
        "are": ["you": 0.36, "we": 0.28, "they": 0.28, "not": 0.26, "the": 0.24, "so": 0.22],
        "do": ["you": 0.38, "not": 0.32, "we": 0.26, "it": 0.28, "that": 0.26, "this": 0.26],
        "can": ["you": 0.36, "we": 0.30, "i": 0.28, "be": 0.28, "do": 0.26, "get": 0.24],
        "will": ["be": 0.36, "do": 0.26, "get": 0.24, "have": 0.26, "make": 0.24],
        "should": ["be": 0.36, "we": 0.28, "i": 0.26, "have": 0.28, "work": 0.26],
        "would": ["be": 0.38, "have": 0.30, "love": 0.30, "like": 0.30, "not": 0.24],
    ]

    static func isProtected(_ word: String) -> Bool {
        protectedWords.contains(word.lowercased())
    }

    static func isKnownWord(_ word: String) -> Bool {
        frequencyRank[word.lowercased()] != nil
    }

    static func rank(of word: String) -> Int? {
        frequencyRank[word.lowercased()]
    }

    /// Context bigram bonus (`>= 0`, subtracted from candidate score) for `(previousWord -> word)`.
    static func bigramBonus(previousWord: String?, candidate: String) -> Double {
        guard let prev = previousWord?.lowercased(), !prev.isEmpty else { return 0 }
        return commonBigrams[prev]?[candidate.lowercased()] ?? 0
    }

    /// Fast candidate lookup for uncensored extras within edit distance 1–2 of `typed`.
    static func uncensoredCandidates(for typed: String) -> [String] {
        let lower = typed.lowercased()
        guard lower.count >= 3, lower.count <= 20, lower.allSatisfy(\.isLetter) else { return [] }
        var found: [String] = []
        var seen = Set<String>()
        func add(_ word: String) {
            guard word != lower, seen.insert(word).inserted else { return }
            found.append(word)
        }
        if let direct = uncensoredTypoMap[lower] {
            add(direct)
        }
        // Check 1-delete overlap against extraDeleteIndex (catches 1-sub, 1-ins, 1-del, 1-swap).
        if let exact = extraDeleteIndex[lower] {
            for word in exact { add(word) }
        }
        let chars = Array(lower)
        for i in 0..<chars.count {
            var copy = chars
            copy.remove(at: i)
            let deleted = String(copy)
            if protectedWords.contains(deleted) {
                add(deleted)
            }
            if let matches = extraDeleteIndex[deleted] {
                for word in matches where TypingEditDistance.between(lower, word) <= 2 {
                    add(word)
                }
            }
        }
        // Adjacent swaps directly into protectedWords.
        if chars.count >= 3 {
            for i in 0..<(chars.count - 1) where chars[i] != chars[i + 1] {
                var swapped = chars
                swapped.swapAt(i, i + 1)
                let candidate = String(swapped)
                if protectedWords.contains(candidate) { add(candidate) }
            }
        }
        return found
    }

    /// Prior penalty equivalent to `TypingCandidate` usage/guess prior for an uncensored word that `UITextChecker`
    /// omitted or censored.
    static func uncensoredPrior(for word: String) -> Double {
        let lower = word.lowercased()
        guard let rank = frequencyRank[lower] else { return 0.45 }
        switch rank {
        case ..<250: return 0.08
        case 250..<600: return 0.14
        case 600..<1500: return 0.22
        default: return 0.30
        }
    }
}
