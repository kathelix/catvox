# Integration test fixtures

## `analysis-path.mov`

The clip the backend integration suite sends through the real scan path
(`getSignedUploadURL`, a signed-URL upload, then `analyseVideo`, which calls
Gemini). See `functions/integration/analysisPath.ts`.

It is a 2.6-second excerpt of a real clip supplied by the repository owner for
this purpose: a cat sitting on a rug meows once at the camera. 240×426, 15 fps,
H.264 and AAC in a QuickTime container, about 37 KB. It costs under one US cent
to analyse. The sound stays in because CatVox reads vocalisation and body
language together, so a silent clip would not be a realistic scan.

This repository is public, so any replacement must meet the same rules:

- **Frame:** only the cat. No people, screens, documents or readable text.
- **Soundtrack:** only the cat. No speech, TV, music or names.
- **Metadata:** none. Phone clips carry GPS coordinates, the capture time and
  the phone model. `functions/test/analysisPath.test.js` fails if the fixture
  contains any of the Apple location or device keys.

Produce one from a phone clip with (start and length to suit):

```bash
ffmpeg -ss 1.0 -i source.mov -t 2.6 -map 0:v:0 -map 0:a:0 \
  -vf "scale=240:-2,fps=15,format=yuv420p" \
  -c:v libx264 -profile:v main -preset veryslow -crf 30 \
  -c:a aac -ac 1 -b:a 48k \
  -map_metadata -1 -map_chapters -1 -movflags +faststart \
  -fflags +bitexact -flags:v +bitexact -flags:a +bitexact \
  functions/integration/fixtures/analysis-path.mov
```
