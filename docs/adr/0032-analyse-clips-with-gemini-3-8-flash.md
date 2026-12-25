# ADR-0032: Analyse Clips with Gemini 3.8 Flash on the US Multi-Region

- Status: Accepted
- Date: 2026-12-25
- Owners: Kathelix / CatVox
- Related docs: `docs/HLD.md`, `docs/TRD.md` (§4, §6.2, §7.2),
  `docs/DEBUG.md`, `functions/src/gemini.ts`, `functions/src/config.ts`
- Related ADRs: ADR-0010 (Separate Vertex Response Schema from System
  Instruction), ADR-0012 (Use Google Gen AI SDK for Vertex Gemini Calls)

## Context

The backend called `gemini-2.5-flash` on `us-central1`. Vertex AI retired that
model on 2026-10-20, and from then on every scan failed: the model call returned
`404 Publisher model … was not found` and the app received an HTTP 500. The smoke
and integration checks never called the model, so they stayed green.

Three newer Flash models were generally available: `gemini-3.8-flash`,
`gemini-3.5-flash` and `gemini-3.5-flash-lite`. `gemini-3.6-flash` and
`gemini-3.7-flash` were ruled out because both retire on 2027-01-28.

None of the three is served on `us-central1` for this project (404). All three
answer on `us`, a multi-region that keeps processing in the United States, and on
`global`, which can process a request anywhere.

The candidates were compared on 39 real cat clips, including two cats tussling
and leg-up grooming, plus one synthetic clip with no cat. Answers were scored
blind against notes written beforehand from the frames and a sound classifier.
Each clip is worth 2 points per setup, from two runs. Tests ran on `us` with no
temperature set:

| Setup | Cat clips (of 78) | No-cat clip | Latency median / p90 | Cost per clip |
|---|---|---|---|---|
| 3.8-flash, LOW thinking | 74 | right 6 of 6 | 5.6 s / 9.9 s | $0.0044 |
| 3.8-flash, MEDIUM thinking | 73 | right 6 of 6 | 10.6 s / 16.4 s | $0.0085 |
| 3.5-flash, MINIMAL thinking | 74 | right 4 of 6 | 3.8 s / 7.9 s | $0.0044 |

- 3.5-flash-lite was screened on 11 clips. It is the cheapest, but it misread the
  most clips and never handled the no-cat clip properly.
- Every setup returned schema-valid JSON, and no clip was blocked by the safety
  filters. The tests allowed 8192 output tokens; only 3.8-flash with `HIGH`
  thinking ever used more than 2048 (2 of 11 calls).
- Setting temperature to 0.7 on 3.8-flash changed nothing measurable. That is
  expected, because Google's [guide][guide] says this model ignores
  `temperature`, `top_p` and `top_k`.
- `global` costs about 10% less but was slower, with one 40-second call.

The scoring has limits: there was one judge, who could not listen to the audio,
and the differences between the top setups are small.

## Decision

1. **Model:** `gemini-3.8-flash`. It tied for the best accuracy, never invented a
   cat, and has the latest retirement date of the three (2027-09-02 at the
   earliest).
2. **Thinking level:** `LOW`. `MEDIUM` cost twice as much and took twice as long
   for no gain. This model rejects `MINIMAL`.
3. **Location:** `us`, set as a default in code (`DEFAULT_VERTEX_LOCATION`) and
   independent of the function region. `CATVOX_VERTEX_LOCATION` still overrides
   it. This replaces the `location: "us-central1"` setting in ADR-0012; the rest
   of ADR-0012 stands.
4. **Temperature:** not set. The model ignores it, so the old 0.7 is gone.
5. **Output limit:** 2048 tokens. On this model the limit includes thinking
   tokens. `LOW` used at most 667 in total over 125 calls, but `HIGH` reached
   2969, so a higher thinking level needs a new measurement.
6. **Real scan in the integration suite:** the mutable environment's suite sends
   a small real cat clip through the signed upload and `analyseVideo`. It retries
   once on 429 or 5xx, because the suite gates the protected deploy.

Considered alternative: `gemini-3.5-flash` with `MINIMAL` thinking. It is about
2 seconds faster at the same cost and accuracy, but it once described a cat
in the clip that has none, and it can retire earlier (from 2027-05-19).

## Consequences

- Scans work again, and clips are still processed in the United States.
- A model that is retired, or not served at the configured location, now fails
  the integration suite. That suite runs only after a merge that touches the
  Functions inputs, so in a quiet period the first sign is still the error alert
  from a real user's failed scan. Check the
  [lifecycle page](https://docs.cloud.google.com/vertex-ai/generative-ai/docs/learn/model-versions)
  well before 2027-09-02.
- Each integration run makes at least one paid model call, at under one US cent.
- `us` costs about 10% more than `global`: roughly $0.0004 per clip.
- The next model change should repeat the comparison on real clips. Thinking
  levels, token accounting and served locations all differed between these models.

[guide]: https://docs.cloud.google.com/gemini/platform/models/guides/gemini-3-8-flash
