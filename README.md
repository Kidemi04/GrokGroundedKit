# GrokGroundedKit

**[▶ Live Interactive Playground](https://kidemi04.github.io/GrokGroundedKit/)** · Zero-dependency Swift package for the **xAI / Grok API** with strict structured JSON extraction and deterministic **source-text grounding checks** to catch hallucinated dates, amounts, and merchants on receipts and payment screenshots.

Extracted from my private local-first SwiftUI personal finance app (kept closed-source for a future App Store release).

---

## Why This Exists

When extracting transactions from payment screenshots with multimodal LLMs, the failure mode that breaks real bookkeeping isn't JSON syntax — it's **silent hallucination**. For example, when a bank screen only shows `"Today, 12:29 AM"`, a model may invent a plausible-looking past date, causing the same expense to be recorded multiple times on different dates.

**GrokGroundedKit** separates extraction from trust:
- **Grok proposes** structured fields via strict `json_schema` output (text + optional image).
- **Deterministic Swift rules verify** every critical field against the OCR / source text before the app ever trusts it:
  - Dates must appear explicitly in the source text (or optionally match `Today`/`Yesterday` only during live capture, never during delayed batch imports). Future dates are rejected.
  - Amounts must match a real two-decimal number in the source text.
  - Merchants must share significant tokens with the source text.
  - Unambiguous currency (`USD`, `GBP`, `EUR`, `SGD`, `MYR`, `CNY`) and direction cues (`-`, `You Paid`, `+`, `Received`) override conflicting model guesses.
  - Reference / transaction IDs are extracted deterministically for deduplication.

---

## Architecture

```mermaid
flowchart LR
    A[Screenshot / Receipt] --> B[On-Device OCR]
    A --> C[GrokClient<br/>xAI /v1/chat/completions]
    B --> C
    C -->|Strict json_schema| D[ReceiptExtraction]
    B --> E[SourceGrounding.verify]
    D --> E
    E -->|isFullyGrounded == true| F[Safe to Auto-Post]
    E -->|ungrounded issues flagged| G[User Review Queue]
```

## In Production (iOS Personal Finance App)

> *Screenshots below use synthetic demo data from the private SwiftUI iOS app where `GrokGroundedKit` powers the cloud multimodal extraction tier.*

<!-- Add 2 sanitized demo screenshots under docs/images/ before publishing:
![Screenshot Intake & Grounding Review](docs/images/intake-demo.png)
-->

---

## Installation

Add `GrokGroundedKit` via Swift Package Manager (`Package.swift`):

```swift
dependencies: [
    .package(url: "https://github.com/Kidemi04/GrokGroundedKit.git", from: "0.1.0")
]
```

- **Platforms**: iOS 17+, macOS 14+
- **Dependencies**: None (`Foundation` only)

---

## Quick Start

### 1. Extract and verify a payment screenshot with Grok

```swift
import GrokGroundedKit

let client = GrokClient(
    apiKey: ProcessInfo.processInfo.environment["XAI_API_KEY"] ?? "",
    model: "grok-4"
)

let extractor = GroundedExtractor(client: client)
let response = try await extractor.extractAndVerify(
    ocrText: """
    19 Nov 2026
    You Paid USD 24.50
    Blue Bottle Coffee
    Transaction ID: TXN20261119A
    """,
    image: ImageAttachment(data: screenshotPNGData, mimeType: "image/png"),
    allowRelativeDates: false
)

for result in response.results {
    if result.isFullyGrounded {
        print("Verified:", result.extraction)
    } else {
        print("Needs user review:", result.issues)
    }
}
```

### 2. Stream a chat answer from Grok

```swift
let reply = try await client.streamChat(
    ChatRequest(
        systemPrompt: "You are a concise personal finance assistant.",
        userPrompt: "Summarize this week's dining expenses."
    )
) { delta in
    print(delta, terminator: "")
}
```

---

## Running the CLI Demo & Tests

Run the offline anti-hallucination demo (or pass `XAI_API_KEY` to call live Grok):

```bash
swift run GrokGroundedDemo

# Or call live xAI Grok API:
XAI_API_KEY="xai-..." swift run GrokGroundedDemo
```

All unit tests run offline using `MockHTTPTransport` (no API key or network required):

```bash
swift test
```

## License

MIT License — see [LICENSE](LICENSE).
