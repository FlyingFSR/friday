import Testing
@testable import FridayMac

struct FillerCleanerTests {
  // MARK: - Positive: Leading Fillers (F1)

  @Test
  func stripsLeadingChineseHesitationFillersWithAndWithoutPause() {
    #expect(FillerCleaner.clean("嗯，我觉得这个方案可以。") == "我觉得这个方案可以。")
    #expect(FillerCleaner.clean("嗯。今天我们来讨论一下") == "今天我们来讨论一下")
    #expect(FillerCleaner.clean("呃，明天早上开会") == "明天早上开会")
    #expect(FillerCleaner.clean("额，我再确认一下") == "我再确认一下")
    #expect(FillerCleaner.clean("唔，这个地方要改") == "这个地方要改")
    #expect(FillerCleaner.clean("啊，我觉得这个方案可以") == "我觉得这个方案可以")
    #expect(FillerCleaner.clean("啊，明天早上开会") == "明天早上开会")
    // Bare leading hesitation (no comma after filler, common in Qwen3-ASR).
    #expect(FillerCleaner.clean("嗯我想问一下") == "我想问一下")
    #expect(FillerCleaner.clean("呃我觉得这个可以") == "我觉得这个可以")
    #expect(FillerCleaner.clean("额明天早上开会") == "明天早上开会")
    #expect(FillerCleaner.clean("嗯嗯这个方案不错") == "这个方案不错")
    #expect(FillerCleaner.clean("嗯，啊，这个地方要改") == "这个地方要改")
  }

  @Test
  func stripsChainedAndDiscourseLeadingFillers() {
    #expect(FillerCleaner.clean("呃，那个，我们明天先发一版") == "我们明天先发一版")
    #expect(FillerCleaner.clean("嗯，就是，明天再说") == "明天再说")
    #expect(FillerCleaner.clean("那个，你帮我看一下") == "你帮我看一下")
    #expect(FillerCleaner.clean("就是说，这个方案需要改") == "这个方案需要改")
    #expect(FillerCleaner.clean("那个，那个，我觉得可以") == "我觉得可以")
    #expect(FillerCleaner.clean("那个，那个方案很好") == "那个方案很好")
  }

  @Test
  func stripsLeadingFillersAfterSentenceBoundariesAndNewlines() {
    #expect(FillerCleaner.clean("第一句。嗯，第二句") == "第一句。第二句")
    #expect(FillerCleaner.clean("第一点\n嗯，第二点") == "第一点\n第二点")
    #expect(FillerCleaner.clean("First sentence. Um, we should go.") == "First sentence. We should go.")
  }

  @Test
  func stripsLeadingEnglishFillersAndRecapitalizesPlainLowercaseOnly() {
    #expect(FillerCleaner.clean("Um, we should ship this today.") == "We should ship this today.")
    #expect(FillerCleaner.clean("Uh, um, let's check the logs.") == "Let's check the logs.")
    #expect(FillerCleaner.clean("um what should we do") == "what should we do")
    // Must not corrupt camelCase product/brand names.
    #expect(FillerCleaner.clean("Um, macOS works well.") == "macOS works well.")
    #expect(FillerCleaner.clean("Uh, xAI released a model.") == "xAI released a model.")
  }

  // MARK: - Positive: Mid-Sentence Fillers (F2)

  @Test
  func stripsMidSentencePauseBoundedChineseFillers() {
    #expect(FillerCleaner.clean("这个方案，呃，我觉得，那个，需要改一下") == "这个方案，我觉得，需要改一下")
    #expect(FillerCleaner.clean("我觉得，呃，嗯，可以试试") == "我觉得，可以试试")
    #expect(FillerCleaner.clean("我觉得，啊，这个方案不错") == "我觉得，这个方案不错")
    #expect(FillerCleaner.clean("这个问题，就是说，还得再测一下") == "这个问题，还得再测一下")
    #expect(FillerCleaner.clean("这个功能，就是，明天能上线") == "这个功能，明天能上线")
  }

  @Test
  func stripsSingleCommaAndBareMidSentenceHesitationFillers() {
    // Left-comma only.
    #expect(FillerCleaner.clean("这个方案，呃我觉得可以") == "这个方案，我觉得可以")
    #expect(FillerCleaner.clean("这个方案，额我觉得可以") == "这个方案，我觉得可以")
    #expect(FillerCleaner.clean("这个方案，嗯我们可以试试") == "这个方案，我们可以试试")
    #expect(FillerCleaner.clean("这个方案，啊我觉得可以") == "这个方案，我觉得可以")
    // Right-comma only.
    #expect(FillerCleaner.clean("这个方案呃，我觉得不错") == "这个方案，我觉得不错")
    #expect(FillerCleaner.clean("我觉得嗯，可以试试") == "我觉得，可以试试")
    #expect(FillerCleaner.clean("然后啊，我们明天再看") == "然后，我们明天再看")
    #expect(FillerCleaner.clean("但是啊，这个方案有点复杂") == "但是，这个方案有点复杂")
    #expect(FillerCleaner.clean("我觉得啊，这样改更稳") == "我觉得，这样改更稳")
    #expect(FillerCleaner.clean("然后额，我们明天开会") == "然后，我们明天开会")
    // Bare mid-sentence without commas.
    #expect(FillerCleaner.clean("我觉得呃这个方案可以") == "我觉得这个方案可以")
    #expect(FillerCleaner.clean("然后嗯明天早上开会") == "然后明天早上开会")
    #expect(FillerCleaner.clean("我觉得额这个方案不错") == "我觉得这个方案不错")
    #expect(FillerCleaner.clean("check 呃 this") == "check this")
  }

  @Test
  func stripsMidSentenceEnglishAndMixedFillers() {
    #expect(FillerCleaner.clean("I think, um, we should ship it.") == "I think, we should ship it.")
    #expect(FillerCleaner.clean("I think, um we should ship it.") == "I think, we should ship it.")
    #expect(FillerCleaner.clean("I think um, we should ship it.") == "I think, we should ship it.")
    #expect(FillerCleaner.clean("I think um we should ship it.") == "I think we should ship it.")
    #expect(FillerCleaner.clean("我觉得 um 这个 pull request，uh，可以合并") == "我觉得 这个 pull request，可以合并")
  }

  // MARK: - Positive: Trailing Fillers (F3)

  @Test
  func stripsTrailingPureHesitationFillers() {
    #expect(FillerCleaner.clean("今天先到这里，呃。") == "今天先到这里。")
    #expect(FillerCleaner.clean("今天先到这里，嗯") == "今天先到这里")
    #expect(FillerCleaner.clean("今天先到这里，啊。") == "今天先到这里。")
    #expect(FillerCleaner.clean("今天先到这里呃") == "今天先到这里")
    #expect(FillerCleaner.clean("明天再说嗯。") == "明天再说。")
    #expect(FillerCleaner.clean("Let's pause here, um.") == "Let's pause here.")
  }

  // MARK: - Positive: Mild Consecutive Stutters (F4)

  @Test
  func collapsesAllowlistedChineseStuttersAtClauseBoundaryOrDirectDouble() {
    #expect(FillerCleaner.clean("我，我觉得可以") == "我觉得可以")
    #expect(FillerCleaner.clean("我、我觉得可以") == "我觉得可以")
    #expect(FillerCleaner.clean("然后，我，我觉得可以") == "然后，我觉得可以")
    #expect(FillerCleaner.clean("我们，我们明天见") == "我们明天见")
    #expect(FillerCleaner.clean("我，我觉得就是就是太慢了") == "我觉得就是太慢了")
    #expect(FillerCleaner.clean("然后然后我们就出发了") == "然后我们就出发了")
    #expect(FillerCleaner.clean("那个那个方案更好") == "那个方案更好")
  }

  @Test
  func collapsesAllowlistedEnglishStuttersPreservingFirstTokenCase() {
    #expect(FillerCleaner.clean("I, I think the, the plan works.") == "I think the plan works.")
    #expect(FillerCleaner.clean("The, the build passed.") == "The build passed.")
    #expect(FillerCleaner.clean("we we need to check") == "we need to check")
  }

  // MARK: - False-Positive Guardrails

  @Test
  func preservesStandaloneAndShortRepliesIncludingParticles() {
    let replies = [
      "嗯",
      "嗯嗯",
      "呃",
      "额",
      "嗯好的",
      "嗯，好的",
      "嗯，对啊",
      "嗯，可以",
      "嗯，收到",
      "嗯，没问题",
      "嗯，谢谢",
      "就是就是",
      "对啊，就是就是",
      "嗯，OK",
      "今天完了。嗯，好。"
    ]
    for input in replies {
      #expect(FillerCleaner.clean(input) == input)
    }
  }

  @Test
  func preservesExclamationsAndModalParticles() {
    let cases = [
      "啊太好了",
      "啊，太好了",
      "啊，原来如此",
      "啊，真的吗",
      "对啊，我也这么想",
      "是啊，确实如此",
      "好啊，明天见",
      "这个方案啊，我觉得不错",
      "我觉得可以啊",
      "今天先到这里啊",
      "我觉得可以吧",
      "你觉得对不对呢",
      "好的哦"
    ]
    for input in cases {
      #expect(FillerCleaner.clean(input) == input)
    }
  }

  @Test
  func preservesECompoundsAndRareValidWords() {
    let cases = [
      "额度不够用",
      "额外加一个功能",
      "额头有点烫",
      "这个名额，我们留给新人",
      "你看下余额，再决定",
      "超过限额，请稍后再试",
      "我们全额退款",
      "这个方案，额度不够",
      "嗯哼，我知道了",
      "他有点呃逆"
    ]
    for input in cases {
      #expect(FillerCleaner.clean(input) == input)
    }
  }

  @Test
  func preservesDemonstrativesEnumerationsConjunctionsAndHedges() {
    let cases = [
      "那个方案比那个时候好",
      "我买这个，那个，还有第三个",
      "比如这个、那个、其他的",
      "这就是原因，就是想问一下",
      "就是，这也太慢了吧",
      "不是这个，就是那个",
      "先做这个然后做那个",
      "其实大概反正都要测一遍",
      "额度不够用"
    ]
    for input in cases {
      #expect(FillerCleaner.clean(input) == input)
    }
  }

  @Test
  func preservesClauseEndObjectsAndChineseReduplication() {
    let cases = [
      "你把文件给我，我觉得可以",
      "不要管他，他自己会处理",
      "先看这个，这个方案更好",
      "先看看，再想想，刚刚好",
      "高高兴兴出门，平平安安回家",
      "对，对的",
      "好，好的"
    ]
    for input in cases {
      #expect(FillerCleaner.clean(input) == input)
    }
  }

  @Test
  func preservesQuotedSpeechAndURLs() {
    #expect(FillerCleaner.clean("他说「嗯，那个方案可以」") == "他说「嗯，那个方案可以」")
    #expect(FillerCleaner.clean("她说“呃，我觉得不行”") == "她说“呃，我觉得不行”")
    #expect(FillerCleaner.clean("标题是《嗯，那个故事》") == "标题是《嗯，那个故事》")
    #expect(FillerCleaner.clean(#"He said "um, wait a minute"."#) == #"He said "um, wait a minute"."#)
    #expect(FillerCleaner.clean("打开 https://example.com/um/uh?a=1 然后继续") == "打开 https://example.com/um/uh?a=1 然后继续")
    // Outside-quote filler is still cleaned while inside-quote filler survives.
    #expect(FillerCleaner.clean("嗯，他说「嗯，那个方案可以」") == "他说「嗯，那个方案可以」")
  }

  @Test
  func preservesEnglishNonFillersUnitsAndValidDoubles() {
    let cases = [
      "10 um filter",
      "10   um filter",
      "10 um, filter",
      "uh-huh, I agree",
      "uh-oh, something broke",
      "bring an umbrella and an album",
      "check foo_um_bar in quantum term",
      "I know that that works",
      "He had had enough"
    ]
    for input in cases {
      #expect(FillerCleaner.clean(input) == input)
    }
  }
}
