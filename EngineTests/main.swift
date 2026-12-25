import Foundation

// Simulates Chinese & English readers with noisy speech recognition and verifies alignment accuracy.
// Build & run on macOS:
//   swiftc -O -o /tmp/cuecn-tests \
//     CueCN/Engine/TextNormalizer.swift CueCN/Engine/ScriptDocument.swift \
//     CueCN/Engine/SpeechAligner.swift CueCN/Engine/VoiceCommands.swift \
//     CueCN/Engine/PointTracker.swift EngineTests/main.swift && /tmp/cuecn-tests

var failures = 0
func check(_ cond: Bool, _ msg: String) {
    if !cond {
        print("FAIL: \(msg)")
        failures += 1
    }
}

struct RNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return state
    }
}

// MARK: - 1. Chinese + Mixed Normalization & Pinyin Homophones

print("== Chinese Normalization & Homophones ==")
check(TextNormalizer.tokens("60秒", chineseNumbers: true) == ["六", "十", "秒"], "60秒 normalization")
check(TextNormalizer.tokens("12个月", chineseNumbers: true) == ["十", "二", "个", "月"], "12个月 normalization")
check(TextNormalizer.tokens("2026年", chineseNumbers: true) == ["二", "零", "二", "六", "年"], "2026年 normalization")
check(TextNormalizer.tokens("50%", chineseNumbers: true) == ["百", "分", "之", "五", "十"], "50% CN normalization")
check(TextNormalizer.tokens("3.5倍", chineseNumbers: true) == ["三", "点", "五", "倍"], "3.5倍 normalization")
check(TextNormalizer.tokens("OpenAI的GPT-5", chineseNumbers: true) == ["openai", "的", "gpt", "五"], "Mixed CN/EN normalization")

for (a, b) in [("力", "利"), ("芯", "新"), ("型", "心"), ("生", "身"), ("算", "蒜"), ("智", "治")] {
    let pa = TextNormalizer.phonetic(a)
    let pb = TextNormalizer.phonetic(b)
    print("  pinyin \(a)=\(pa)  \(b)=\(pb)")
    check(!pa.isEmpty && pa == pb, "Homophone mismatch: \(a)(\(pa)) vs \(b)(\(pb))")
}
// Polyphone & Southern Mandarin l/n tolerance
check(TextNormalizer.chinesePhoneticSimilarity("行", TextNormalizer.phonetic("行"), "航", TextNormalizer.phonetic("航")) >= 0.8, "Polyphone 行/航")
check(TextNormalizer.chinesePhoneticSimilarity("长", TextNormalizer.phonetic("长"), "章", TextNormalizer.phonetic("章")) >= 0.8, "Polyphone 长/章")
check(TextNormalizer.chinesePhoneticSimilarity("重", TextNormalizer.phonetic("重"), "充", TextNormalizer.phonetic("充")) >= 0.8, "Polyphone 重/充")
check(TextNormalizer.chinesePhoneticSimilarity("蓝", TextNormalizer.phonetic("蓝"), "南", TextNormalizer.phonetic("南")) >= 0.7, "l/n tolerance 蓝/南")
check(TextNormalizer.chinesePhoneticSimilarity("便", TextNormalizer.phonetic("便"), "想", TextNormalizer.phonetic("想")) == 0, "Unrelated initials 便/想 must not match")
check(TextNormalizer.chinesePhoneticSimilarity("天", TextNormalizer.phonetic("天"), "前", TextNormalizer.phonetic("前")) == 0, "Unrelated initials 天/前 must not match")
check(TextNormalizer.chinesePhoneticSimilarity("先", TextNormalizer.phonetic("先"), "信", TextNormalizer.phonetic("信")) == 0, "Distinct vowels 先/信 must not match")

// MARK: - 2. Chinese Punctuation Gluing & Space Preservation

print("\n== Chinese ScriptDocument Segmentation ==")
let sampleMix = "兄弟们，今天聊“算力”和 OpenAI！"
let mixDoc = ScriptDocument(text: sampleMix)
let displayTexts = mixDoc.words.map(\.text)
print("  words: \(displayTexts)")
check(mixDoc.isChinese, "mixDoc should detect Chinese")
check(displayTexts.contains("们，"), "Closing comma must glue onto 们")
check(displayTexts.contains("“算"), "Opening quote must glue onto 算")
check(displayTexts.contains("力”"), "Closing quote must glue onto 力")
check(displayTexts.contains("OpenAI！"), "Closing exclamation must glue onto OpenAI")
check(mixDoc.words[1].spaceBefore == false, "No space between adjacent Chinese chars")
if let openaiIdx = mixDoc.words.firstIndex(where: { $0.text.hasPrefix("OpenAI") }) {
    check(mixDoc.words[openaiIdx].spaceBefore == true, "Preserve explicit space before OpenAI")
}
// Zero-width / BOM sanitization (WeChat / Feishu paste artifacts)
let zwDoc = ScriptDocument(text: "\u{FEFF}算\u{200B}力\u{200D}成\u{200C}本")
check(zwDoc.words.map(\.text) == ["算", "力", "成", "本"], "Zero-width chars must be stripped cleanly")

// MARK: - 3. Chinese Voice Following Simulation

let chineseScript = """
兄弟们，OpenAI 刚发布面向金融机构的最新智能助手，自测准确率超过百分之五十。很多人还在吵这东西准不准，其实完全看浅了。

你想啊，过去华尔街和国内大机构最值钱的是什么？是研报速度、信息差，还有分析师熬夜扒财报的人力壁垒。现在当头部机构都在同一分钟把同一份财报喂给 AI 助手，全市场得出结论的速度会被压缩到几十秒。

这就很有意思了：以前拼的是谁先算出答案，以后大家几乎同时算出一样的答案，信息差直接归零。更要命的是，当所有模型都给出类似买卖信号，市场共识瞬间拥挤，行情波动和踩踏反而会比以前更猛。

说实在的，未来真正值钱的早就不只是算数和整理材料的能力，而是你在共识还没形成之前，敢不敢做出逆向判断的独立思考。
"""

let cnHomophones: [String: [String]] = [
    "金": ["今", "斤"], "融": ["容", "荣"], "机": ["基", "积"], "构": ["够", "购"],
    "准": ["转"], "确": ["却"], "率": ["律"], "壁": ["闭", "毕"], "垒": ["累", "类"],
    "财": ["才", "材"], "报": ["爆", "抱"], "模": ["莫", "磨"], "型": ["行", "心", "新"],
    "信": ["新", "心"], "息": ["西", "希"], "差": ["查", "插"], "共": ["供", "工"],
    "识": ["时", "实"], "算": ["蒜"], "力": ["利", "立"], "独": ["读", "毒"],
]
let cnNoise = ["嗯", "呃", "那个", "就是", "然后"]

struct Spoken { let tokens: [String]; let truePos: Int }

func simulateChinese(_ doc: ScriptDocument, rng: inout RNG, errorRate: Double, skipSentence: Bool, restart: Bool) -> [Spoken] {
    var out: [Spoken] = []
    var w = 0
    let starts = Set(doc.sentenceStarts)
    while w < doc.words.count {
        if skipSentence, starts.contains(w), w > 30, Double.random(in: 0..<1, using: &rng) < 0.05 {
            w = doc.nextSentenceStart(after: w)
            continue
        }
        if restart, !starts.contains(w), Double.random(in: 0..<1, using: &rng) < 0.008 {
            let s = doc.sentenceStart(containing: w)
            if w - s >= 6 {
                out.append(Spoken(tokens: ["嗯"], truePos: doc.tokenIndex(forWord: w)))
                w = s
                continue
            }
        }
        let word = doc.words[w]
        let toks = Array(doc.tokens[word.tokenRange])
        let truePos = word.tokenRange.upperBound
        let r = Double.random(in: 0..<1, using: &rng)
        if toks.isEmpty {
            w += 1
            continue
        }
        if r < errorRate * 0.55, let first = toks.first, let subs = cnHomophones[first] {
            var replaced = toks
            replaced[0] = subs.randomElement(using: &rng)!
            out.append(Spoken(tokens: replaced, truePos: truePos))
        } else if r < errorRate * 0.8 {
            // Dropped character
        } else if r < errorRate {
            out.append(Spoken(tokens: toks, truePos: truePos))
            let extra = TextNormalizer.tokens(cnNoise.randomElement(using: &rng)!, chineseNumbers: true)
            out.append(Spoken(tokens: extra, truePos: truePos))
        } else {
            out.append(Spoken(tokens: toks, truePos: truePos))
        }
        w += 1
    }
    return out
}

func runChineseTest(name: String, seed: UInt64, errorRate: Double, skip: Bool, restart: Bool) -> (within3Pct: Double, endPos: Int, total: Int) {
    var rng = RNG(state: seed)
    let doc = ScriptDocument(text: chineseScript)
    let aligner = SpeechAligner(doc: doc)
    let stream = simulateChinese(doc, rng: &rng, errorRate: errorRate, skipSentence: skip, restart: restart)
    var hyp: [String] = []
    var updates = 0, within3 = 0, bigErr = 0
    for s in stream {
        hyp.append(contentsOf: s.tokens)
        aligner.update(hypothesis: hyp)
        if hyp.count > 120 && Int.random(in: 0..<12, using: &rng) == 0 {
            hyp = []
            aligner.newUtterance()
        }
        let err = abs(s.truePos - aligner.position)
        updates += 1
        if err <= 3 { within3 += 1 }
        if err > 15 { bigErr += 1 }
    }
    let pct = 100.0 * Double(within3) / Double(max(1, updates))
    print("  \(name.padding(toLength: 30, withPad: " ", startingAt: 0)) ±3: \(String(format: "%.1f%%", pct))  off>15: \(bigErr)  end: \(aligner.position)/\(doc.tokens.count)")
    return (pct, aligner.position, doc.tokens.count)
}

print("\n== Chinese Voice Follow Accuracy ==")
for seed: UInt64 in [1, 42, 2026] {
    let r = runChineseTest(name: "CN clean seed \(seed)", seed: seed, errorRate: 0.0, skip: false, restart: false)
    check(r.within3Pct >= 99.0 && r.endPos >= r.total - 2, "CN clean read degraded on seed \(seed)")
}
for seed: UInt64 in [1, 42, 2026] {
    let r = runChineseTest(name: "CN 10% homophone+noise \(seed)", seed: seed, errorRate: 0.10, skip: false, restart: false)
    check(r.within3Pct >= 90.0 && r.endPos >= r.total - 4, "CN 10% noise degraded on seed \(seed)")
}
do {
    let r = runChineseTest(name: "CN 15% noise+skip+restart", seed: 7, errorRate: 0.15, skip: true, restart: true)
    check(r.endPos >= r.total - 6, "CN skip+restart did not reach end")
}

// MARK: - 3b. Strict "不说不翻 / 闲聊不跳" stability test

print("\n== Strict Zero-Drift & Off-Script Guard ==")
do {
    let doc = ScriptDocument(text: chineseScript)
    let aligner = SpeechAligner(doc: doc)
    // Read first sentence cleanly
    let s1End = doc.nextSentenceStart(after: 0)
    var hyp: [String] = []
    for w in 0..<s1End {
        hyp.append(contentsOf: doc.tokens[doc.words[w].tokenRange])
        aligner.update(hypothesis: hyp)
    }
    let posAfterS1 = aligner.position
    // Now user pauses and talks off-script / says a single stray word from later
    let offScript = TextNormalizer.tokens("等一下我喝口水刚才那个灯有点暗算了重拍吧不对接着来", chineseNumbers: true)
    for tok in offScript {
        hyp.append(tok)
        aligner.update(hypothesis: hyp)
    }
    print("  pos after sentence 1: \(posAfterS1), after off-script chatter: \(aligner.position)")
    check(aligner.position == posAfterS1, "Must NOT advance during off-script speech (moved \(posAfterS1) -> \(aligner.position))")

    // Now user resumes reading sentence 2 -> must smoothly advance through sentence 2
    let s2End = doc.nextSentenceStart(after: s1End)
    for w in s1End..<s2End {
        hyp.append(contentsOf: doc.tokens[doc.words[w].tokenRange])
        aligner.update(hypothesis: hyp)
    }
    let targetAfterS2 = doc.tokenIndex(forWord: s2End)
    print("  after resuming sentence 2: \(aligner.position)/\(targetAfterS2)")
    check(abs(aligner.position - targetAfterS2) <= 2, "Must resume cleanly on sentence 2")
}

// MARK: - 3c. Explicit Chinese Sentence-Skip Catch-Up Test ("跳过某句直接跟着跳")

print("\n== Chinese Sentence-Skip Catch-Up ==")
do {
    let doc = ScriptDocument(text: chineseScript)
    check(doc.sentenceStarts.count >= 4, "Need >=4 sentences in test script")
    // Read sentence 0, SKIP sentence 1 completely, speak sentence 2 -> must catch up within <= 5 chars
    let s1 = doc.sentenceStarts[1]
    let s2 = doc.sentenceStarts[2]
    let s3 = doc.sentenceStarts[3]
    let a = SpeechAligner(doc: doc)
    var hyp: [String] = []
    for w in 0..<s1 {
        hyp.append(contentsOf: doc.tokens[doc.words[w].tokenRange])
        a.update(hypothesis: hyp)
    }
    var caughtAfterChars = -1
    var spokenInS2 = 0
    for w in s2..<min(s3, s2 + 10) {
        let toks = doc.tokens[doc.words[w].tokenRange]
        guard !toks.isEmpty else { continue }
        hyp.append(contentsOf: toks)
        spokenInS2 += toks.count
        a.update(hypothesis: hyp)
        if abs(a.wordPosition - (w + 1)) <= 1 {
            caughtAfterChars = spokenInS2
            break
        }
    }
    print("  skip 1 whole sentence (\(s2 - s1) chars) → caught up after \(caughtAfterChars) spoken chars")
    check(caughtAfterChars > 0 && caughtAfterChars <= 6, "Sentence skip catch-up too slow: \(caughtAfterChars)")
}

// MARK: - 3d. Rigorous Spontaneous Ad-Lib Tests ("随性加词不动，念到对应句再动")

print("\n== Spontaneous Ad-Lib Hold & Re-Anchor ==")
do {
    let doc = ScriptDocument(text: chineseScript)

    // Case A: Short ad-lib containing a 2-char spoiler keyword from the NEXT sentence ("华尔街"/"研报"/"财报")
    let s2Start = doc.sentenceStarts[2] // "你想啊，过去华尔街和国内大机构..."
    let s3Start = doc.sentenceStarts[3] // "现在当头部机构都在同一分钟..."
    let a1 = SpeechAligner(doc: doc)
    var hyp1: [String] = []
    for w in 0..<s2Start {
        hyp1.append(contentsOf: doc.tokens[doc.words[w].tokenRange])
        a1.update(hypothesis: hyp1)
    }
    let lockedPos1 = a1.position
    // Improvise with spoiler 2-char keywords that appear in upcoming sentences
    let adLib1 = TextNormalizer.tokens("顺便插一句啊我前两天跟个朋友聊天他说华尔街那边看财报效率确实高但是大家别急", chineseNumbers: true)
    for tok in adLib1 {
        hyp1.append(tok)
        a1.update(hypothesis: hyp1)
    }
    print("  Case A (ad-lib with spoiler 2-char keywords): locked=\(lockedPos1) after=\(a1.position) adLib=\(a1.isAdLibbing)")
    check(a1.position == lockedPos1, "Case A: Must hold position during ad-lib with 2-char spoilers (\(lockedPos1) -> \(a1.position))")
    check(a1.isAdLibbing, "Case A: Should enter ad-lib hold state")

    // Resume reading sentence 2 -> must unlock and catch up within <= 6 chars
    var resumedA = -1
    var cntA = 0
    for w in s2Start..<min(s3Start, s2Start + 10) {
        let toks = doc.tokens[doc.words[w].tokenRange]
        guard !toks.isEmpty else { continue }
        hyp1.append(contentsOf: toks)
        cntA += toks.count
        a1.update(hypothesis: hyp1)
        if !a1.isAdLibbing && abs(a1.wordPosition - (w + 1)) <= 1 {
            resumedA = cntA
            break
        }
    }
    print("  Case A resume on next sentence: unlocked after \(resumedA) chars")
    check(resumedA > 0 && resumedA <= 6, "Case A: Re-anchor too slow (\(resumedA))")

    // Case B: Long 65-char improvisation with multiple topic words from far later ("模型/市场/共识/独立"),
    // then skip sentence 2 and jump straight into sentence 3
    let a2 = SpeechAligner(doc: doc)
    var hyp2: [String] = []
    for w in 0..<s2Start {
        hyp2.append(contentsOf: doc.tokens[doc.words[w].tokenRange])
        a2.update(hypothesis: hyp2)
    }
    let lockedPos2 = a2.position
    let longAdLib = TextNormalizer.tokens(
        "我多聊两句这个背景其实我自己平时看市场行情也发现很多模型给出来的结论都差不多大家很容易形成共识但真正能赚钱的还是得靠你独立去琢磨不要人云亦云行了扯远了咱们说回正题",
        chineseNumbers: true
    )
    var driftedDuringLong = false
    for tok in longAdLib {
        hyp2.append(tok)
        a2.update(hypothesis: hyp2)
        if a2.position != lockedPos2 { driftedDuringLong = true }
    }
    print("  Case B (65-char ad-lib with topic overlap): locked=\(lockedPos2) after=\(a2.position) drifted=\(driftedDuringLong)")
    check(!driftedDuringLong && a2.position == lockedPos2, "Case B: Drifted during long ad-lib (\(lockedPos2) -> \(a2.position))")

    // Now skip sentence 2 and jump directly to sentence 3 ("现在当头部机构都在同一分钟...")
    let s4Start = doc.sentenceStarts[4]
    var resumedB = -1
    var cntB = 0
    for w in s3Start..<min(s4Start, s3Start + 12) {
        let toks = doc.tokens[doc.words[w].tokenRange]
        guard !toks.isEmpty else { continue }
        hyp2.append(contentsOf: toks)
        cntB += toks.count
        a2.update(hypothesis: hyp2)
        if !a2.isAdLibbing && abs(a2.wordPosition - (w + 1)) <= 1 {
            resumedB = cntB
            break
        }
    }
    print("  Case B resume after skipping 1 sentence: unlocked after \(resumedB) chars")
    check(resumedB > 0 && resumedB <= 7, "Case B: Failed to re-anchor onto sentence 3 (\(resumedB))")

    // Case C: Mid-sentence ad-lib then resume the second half of the same sentence
    let a3 = SpeechAligner(doc: doc)
    var hyp3: [String] = []
    let midPoint = s3Start + 12
    for w in 0..<midPoint {
        hyp3.append(contentsOf: doc.tokens[doc.words[w].tokenRange])
        a3.update(hypothesis: hyp3)
    }
    let lockedPos3 = a3.position
    let midAdLib = TextNormalizer.tokens("你想这多夸张啊以前分析师得通宵干活现在全变了", chineseNumbers: true)
    for tok in midAdLib {
        hyp3.append(tok)
        a3.update(hypothesis: hyp3)
    }
    print("  Case C (mid-sentence ad-lib): locked=\(lockedPos3) after=\(a3.position)")
    check(a3.position == lockedPos3, "Case C: Drifted during mid-sentence ad-lib (\(lockedPos3) -> \(a3.position))")

    var resumedC = -1
    var cntC = 0
    for w in midPoint..<min(s4Start, midPoint + 12) {
        let toks = doc.tokens[doc.words[w].tokenRange]
        guard !toks.isEmpty else { continue }
        hyp3.append(contentsOf: toks)
        cntC += toks.count
        a3.update(hypothesis: hyp3)
        if !a3.isAdLibbing && abs(a3.wordPosition - (w + 1)) <= 1 {
            resumedC = cntC
            break
        }
    }
    print("  Case C resume second half of sentence: unlocked after \(resumedC) chars")
    check(resumedC > 0 && resumedC <= 7, "Case C: Failed to resume second half of sentence (\(resumedC))")

    // Case D: Ad-lib starting immediately with a real literal content char from next sentence ("想")
    let a4 = SpeechAligner(doc: doc)
    var hyp4: [String] = []
    for w in 0..<s2Start {
        hyp4.append(contentsOf: doc.tokens[doc.words[w].tokenRange])
        a4.update(hypothesis: hyp4)
    }
    let lockedPos4 = a4.position
    let sneakyAdLib = TextNormalizer.tokens("我想先插一句闲话今天天气确实不错大家别着急", chineseNumbers: true)
    for tok in sneakyAdLib {
        hyp4.append(tok)
        a4.update(hypothesis: hyp4)
    }
    print("  Case D (ad-lib starting with literal char '想' from next line): locked=\(lockedPos4) after=\(a4.position) adLib=\(a4.isAdLibbing)")
    check(a4.position == lockedPos4, "Case D: Must not drift on single literal char at ad-lib start (\(lockedPos4) -> \(a4.position))")
    check(a4.isAdLibbing, "Case D: Should enter ad-lib hold state")

    var resumedD = -1
    var cntD = 0
    for w in s2Start..<min(s3Start, s2Start + 10) {
        let toks = doc.tokens[doc.words[w].tokenRange]
        guard !toks.isEmpty else { continue }
        hyp4.append(contentsOf: toks)
        cntD += toks.count
        a4.update(hypothesis: hyp4)
        if !a4.isAdLibbing && abs(a4.wordPosition - (w + 1)) <= 1 {
            resumedD = cntD
            break
        }
    }
    print("  Case D resume on next sentence: unlocked after \(resumedD) chars")
    check(resumedD > 0 && resumedD <= 6, "Case D: Failed to resume next sentence (\(resumedD))")

    // Case E: Mid-sentence ad-lib then restart from the BEGINNING of that sentence (delta < 0)
    let a5 = SpeechAligner(doc: doc)
    var hyp5: [String] = []
    for w in 0..<midPoint {
        hyp5.append(contentsOf: doc.tokens[doc.words[w].tokenRange])
        a5.update(hypothesis: hyp5)
    }
    let lockedPos5 = a5.position
    for tok in TextNormalizer.tokens("哎呀这句我顺便多说一句大家平时一定遇到过", chineseNumbers: true) {
        hyp5.append(tok)
        a5.update(hypothesis: hyp5)
    }
    check(a5.position == lockedPos5 && a5.isAdLibbing, "Case E: Must hold before sentence restart (\(lockedPos5) -> \(a5.position))")
    var resumedE = -1
    var cntE = 0
    for w in s3Start..<midPoint {
        let toks = doc.tokens[doc.words[w].tokenRange]
        guard !toks.isEmpty else { continue }
        hyp5.append(contentsOf: toks)
        cntE += toks.count
        a5.update(hypothesis: hyp5)
        if !a5.isAdLibbing && abs(a5.wordPosition - (w + 1)) <= 1 {
            resumedE = cntE
            break
        }
    }
    print("  Case E (ad-lib → restart earlier sentence): locked=\(lockedPos5) unlocked after \(resumedE) chars")
    check(resumedE > 0 && resumedE <= 7, "Case E: Failed to re-anchor on earlier sentence (\(resumedE))")

    // Case F: Ad-lib spanning a recognizer utterance recycle (`newUtterance()`), then resume
    let a6 = SpeechAligner(doc: doc)
    var hyp6: [String] = []
    for w in 0..<s2Start {
        hyp6.append(contentsOf: doc.tokens[doc.words[w].tokenRange])
        a6.update(hypothesis: hyp6)
    }
    let lockedPos6 = a6.position
    for tok in TextNormalizer.tokens("我先聊两句别的大家听个乐子", chineseNumbers: true) {
        hyp6.append(tok)
        a6.update(hypothesis: hyp6)
    }
    check(a6.isAdLibbing && a6.position == lockedPos6, "Case F: Must enter ad-lib before utterance recycle")
    // Simulate iOS recognizer rolling over to a fresh utterance mid ad-lib
    a6.newUtterance()
    hyp6 = []
    for tok in TextNormalizer.tokens("另外提醒一下拍视频记得关掉自动降帧不然暗光会发糊", chineseNumbers: true) {
        hyp6.append(tok)
        a6.update(hypothesis: hyp6)
    }
    check(a6.isAdLibbing && a6.position == lockedPos6, "Case F: Must stay locked across utterance recycle (\(lockedPos6) -> \(a6.position))")
    var resumedF = -1
    var cntF = 0
    for w in s2Start..<min(s3Start, s2Start + 10) {
        let toks = doc.tokens[doc.words[w].tokenRange]
        guard !toks.isEmpty else { continue }
        hyp6.append(contentsOf: toks)
        cntF += toks.count
        a6.update(hypothesis: hyp6)
        if !a6.isAdLibbing && abs(a6.wordPosition - (w + 1)) <= 1 {
            resumedF = cntF
            break
        }
    }
    print("  Case F (ad-lib across utterance recycle): locked=\(lockedPos6) unlocked after \(resumedF) chars")
    check(resumedF > 0 && resumedF <= 6, "Case F: Failed to resume after utterance recycle (\(resumedF))")
}

// MARK: - 4. Chinese Voice Commands & In-Script Guard

print("\n== Chinese Voice Commands ==")
let cmdDoc = ScriptDocument(text: "今天测试一下暂停提词会不会误触，下面继续正常讲解。")
let phrases: [(String, VoiceCommand?)] = [
    ("好的回到顶部", .top),
    ("重来一句", .backSentence),
    ("回退两行", .backLines(2)),
    ("下一句", .nextSentence),
    ("暂停提词", .pause),
    ("继续提词", .resume),
]
for (p, expected) in phrases {
    let hyp = TextNormalizer.tokens(p, chineseNumbers: true)
    let m = VoiceCommands.find(in: hyp, from: 0)
    print("  \"\(p)\" → \(m?.command.label ?? "none")")
    check(m?.command == expected, "Command mismatch for \(p)")
}
let pauseTokens = TextNormalizer.tokens("暂停提词", chineseNumbers: true)
check(VoiceCommands.phrase(pauseTokens, appearsIn: cmdDoc, near: 4), "In-script command guard failed for Chinese")

// MARK: - 5. Chinese Talking Points

print("\n== Chinese Talking Points ==")
let cnPoints = PointTracker(points: ["原相机画质零损耗", "语音跟读支持同音字容错", "字体和滚速各三档直切"])
var ptHyp: [String] = []
for s in ["我们先看原相机画质完全没有损耗", "接着聊聊语音跟读同音字容错能力", "最后字体和滚速都可以三档直切"] {
    ptHyp += TextNormalizer.tokens(s, chineseNumbers: true)
    cnPoints.update(hypothesis: ptHyp)
    print("  \"\(s)\" → 要点 \(cnPoints.current + 1)")
}
check(cnPoints.current == 2, "Chinese PointTracker should reach point 3")

// MARK: - 6. English Regression Sanity Check

print("\n== English Regression Sanity ==")
check(TextNormalizer.tokens("70,000", chineseNumbers: false) == ["seventy", "thousand"], "EN 70,000 regression")
check(TextNormalizer.tokens("50%", chineseNumbers: false) == ["fifty", "percent"], "EN 50% regression")
let enDoc = ScriptDocument(text: "Hi! This is Cue, a teleprompter that floats over your camera and follows your voice cleanly.")
let enAlign = SpeechAligner(doc: enDoc)
var enHyp: [String] = []
for w in enDoc.words {
    enHyp += TextNormalizer.tokens(forWord: w.text, chineseNumbers: false)
    enAlign.update(hypothesis: enHyp)
}
check(enAlign.position == enDoc.tokens.count, "EN clean read regression: \(enAlign.position)/\(enDoc.tokens.count)")

print("\n=== SUMMARY: \(failures == 0 ? "ALL PASSED" : "\(failures) FAILED") ===")
if failures > 0 { exit(1) }
