# Codex and Claude usage estimates

The app estimates API costs in USD from local request records. Subscription quotas,
credits, negotiated rates, regional premiums and tool fees are outside this estimate.
The tables below show Standard prices per million tokens, checked on 2026-12-24.

## Codex

[OpenAI’s price table](https://developers.openai.com/api/docs/pricing.md) lists short
and long rates by model and service tier. Subtract cached input from total input
before charging the remaining input at full price. Each request is priced separately.
The app does not infer a 30-minute or 12-hour cache write from an input count.

| Model | Input | Cached input | Output | Chart color |
| --- | ---: | ---: | ---: | --- |
| GPT-6.3 Astra | $8 | $0.40 | $40 | `#5042C8` |
| GPT-6.2 Astra | $8 | $0.40 | $40 | `#9268D8` |
| GPT-6.2 Sol | $2 | $0.10 | $10 | `#D35D19` |
| GPT-6.1 Terra | $1 | $0.05 | $5 | `#288968` |
| GPT-6.1 Sol | $2 | $0.10 | $10 | `#EE7430` |
| GPT-6 Astra | $10 | $1 | $50 | `#6F52F0` |
| GPT-6 Sol | $2 | $0.20 | $10 | `#E85028` |
| GPT-6 Luna | $0.10 | $0.01 | $0.50 | `#F8D068` |
| GPT-5.6 Sol | $5 | $0.50 | $30 | `#D56F9B` |
| GPT-5.6 Terra | $2 | $0.20 | $12 | `#6BAB73` |
| GPT-5.6 Luna | $0.20 | $0.02 | $1.20 | `#4CB8B0` |
| GPT-5.5 | $5 | $0.50 | $30 | `#919BB0` |

For the listed GPT-6 and GPT-5.6 models, more than 272,000 input tokens including
cached tokens doubles the input and cached-input rates and multiplies the output
rate by 1.5 for the entire request. Fast doubles the applicable Standard price.
The scanner recognizes `fast` and `priority` in native Codex session records.
On macOS a Fast trace can also identify a turn. With no tier evidence, the
estimate uses Standard.

An explicit `ultrafast` request takes precedence over a Fast trace. The rate
is 6× Standard for GPT-6 Astra and GPT-6.1 Sol. For
[GPT-6.2 Astra and Sol](https://developers.openai.com/api/docs/pricing?latest-pricing=ultrafast)
it is 3× Standard until 2027-03-01 at 00:00 Pacific (08:00 UTC), then 6×.
The multiplier applies after choosing the short or long rate. If the request
time needed to select a rate is missing, or the model has no Ultrafast price,
the tokens stay unpriced. The chart groups Fast and Ultrafast together after
pricing each request at its own rate.

GPT-5.4 and GPT-5.5 use distinct Fast prices up to 272,000 input tokens.
Larger Fast requests have no published rate in the table and stay unpriced.
Standard [GPT-5.4 Pro](https://developers.openai.com/api/docs/models/gpt-5.4-pro)
and [GPT-5.5 Pro](https://developers.openai.com/api/docs/models/gpt-5.5-pro)
requests above that limit cost $60 per million input tokens and $270 per
million output tokens. The full input rate applies even if cache reads are logged.

### GPT-5.6 historical prices

The app uses the local report day for these date changes. Model snapshot dates
identify aliases. Calls without a report day use the current rates.

- At [launch](https://openai.com/index/gpt-5-6/), Terra cost $2.50 / $0.25 / $15
  and Luna cost $1 / $0.10 / $6 for input, cached input and output. The
  [reduced prices](https://openai.com/index/advancing-the-price-performance-frontier-with-gpt-5-6/)
  took effect July 30, 2026.
- The [API changelog](https://developers.openai.com/api/docs/changelog.md) dates
  Fast to July 30 and long-context Fast to August 5. Earlier Fast requests
  without confirmed rates stay unpriced.
- [GPT-5.6 Sol and its gpt-5.6 alias](https://developers.openai.com/api/docs/models/gpt-5.6-sol)
  used $4 / $0.40 / $20 from August 21 through November 29, 2026. The
  [archived OpenAI notice](https://drag.email/updates/openai/gpt-5-6-sol-promo-ending)
  specifies November 30 for the return to $5 / $0.50 / $30. It gives no cutoff hour.

## Claude

[Anthropic’s pricing table](https://platform.claude.com/docs/en/about-claude/pricing)
lists separate counts for uncached input, reads, writes and output. The 1-hour
write count is part of the write total. Only the remaining writes use the
5-minute rate.

| Model | Input | Cache read | 5-minute write | 1-hour write | Output |
| --- | ---: | ---: | ---: | ---: | ---: |
| Fable 5.2, Mythos 5.2 | $8 | $0.20 | $10 | $16 | $40 |
| Fable 5.1, Mythos 5.1 | $10 | $0.25 | $12.50 | $20 | $50 |
| Fable 5, Mythos 5 | $10 | $1 | $12.50 | $20 | $50 |
| Opus 5.6, Opus 5.5 | $4 | $0.20 | $5 | $8 | $20 |
| Opus 5 | $5 | $0.50 | $6.25 | $10 | $25 |
| Sonnet 5.6, Sonnet 5.5 | $2 | $0.10 | $2.50 | $4 | $10 |
| Sonnet 5 | $2 | $0.20 | $2.50 | $4 | $10 |
| Haiku 5.5 up to 100,000 prompt tokens | $0.10 | $0.01 | $0.125 | $0.20 | $0.50 |
| Haiku 5.5 above 100,000 prompt tokens | $0.50 | $0.05 | $0.625 | $1 | $2.50 |

Haiku 5.5 counts input, reads and both write durations toward its threshold.
Its higher rates apply to the whole request. The other Claude 5 models listed
here use the same Standard rates across the context window.

[Claude Fast mode](https://platform.claude.com/docs/en/build-with-claude/fast-mode)
uses the response’s `message.usage.speed`. An explicit `fast` doubles all listed
rates for Fable 5.2, Mythos 5.2, Opus 5.6, Opus 5.5 and Opus 5. A Fast record
without a verified rate keeps its token count and has no price. Missing speed
uses Standard.

[Anthropic’s release notes](https://platform.claude.com/docs/en/release-notes/overview)
date the Sonnet 5.5 cache-read reduction from $0.20 to $0.10 to October 7, 2026.
[Opus 4.8 Fast](https://claude.com/changelog/fast-mode-opus-4-8) cost $10 input
and $50 output from May 28 through November 29, 2026. The scanner uses UTC
day boundaries for these changes and retains the March 13, 2026 transition to
standard full-context prices for Opus 4.6 and Sonnet 4.6.

## Catalog, cache and incomplete records

The bundled GPT-5.6, GPT-6 and Claude 5 prices take precedence over models.dev.
For older Codex models a catalog entry can override Standard rates. The bundled
long-context tier fills in when the entire context block is absent. Explicit
partial blocks use the catalog’s base rate for omitted fields. Fast and Ultrafast prices come
from the bundled tables. macOS reads a local catalog if available. Windows can
refresh the catalog daily. The macOS pricing fingerprint triggers recalculation
from requests, including paginated session ledgers.

Known provider prefixes and dated aliases share the same presentation. Chart
colors are app choices based on the original Astra, Sol and Luna artwork.
Unrecognized models keep their names and use a neutral color.

### Codex counters

When a log lacks a model name, the scanner labels the model `unknown` and leaves
the price unset. A record with only `total_tokens` contributes to the total and
unpriced counts. It adds nothing to input or output counts. For mixed records,
the estimate retains the priced portion and marks the total as partial.
Cumulative counters are reconciled before aggregation, so repeated totals add
no tokens.

For a missing or invalid cumulative field, the scanner keeps the previous
value and adds any known per-turn increment. When that field returns, its
cumulative change covers any intervening gap. Cache reads that cannot yet
be attributed to input are carried forward until input is available.
The same reconciliation applies to the parent snapshot used by a fork.
