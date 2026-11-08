# Integration test fixtures

## `analysis-path.mov`

The clip the backend integration suite sends through the real scan path
(`getSignedUploadURL`, a signed-URL upload, then `analyseVideo`, which calls
Gemini). See `functions/integration/analysisPath.ts`.

It is synthetic on purpose: a 2-second FFmpeg test pattern with a 440 Hz tone,
320×180, H.264 and AAC in a QuickTime container, about 31 KB. It holds no
personal media, and it costs well under one US cent to analyse. With no cat in
frame the model still has to return the six-field JSON the app expects, which
is what the check asserts.

Regenerate it with:

```bash
ffmpeg -f lavfi -i "testsrc2=size=320x180:rate=15:duration=2" \
  -f lavfi -i "sine=frequency=440:sample_rate=22050:duration=2" \
  -c:v libx264 -pix_fmt yuv420p -profile:v baseline -crf 32 \
  -c:a aac -b:a 32k -ac 1 -shortest -movflags +faststart \
  -map_metadata -1 -fflags +bitexact -flags:v +bitexact -flags:a +bitexact \
  functions/integration/fixtures/analysis-path.mov
```
