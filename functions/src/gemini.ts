import {
  GoogleGenAI,
  HarmCategory,
  HarmBlockThreshold,
  ThinkingLevel,
  Type,
  type GenerateContentConfig,
  type Part,
  type Schema,
} from '@google/genai';
import { readFileSync } from 'fs';
import { join } from 'path';
import { vertexLocation } from './config';

// Chosen by an evaluation on real cat clips; see ADR-0032 for the results.
// Google retires it on 2027-09-02 at the earliest, and calls to a retired model
// fail with 404, so check the date before then:
// https://docs.cloud.google.com/vertex-ai/generative-ai/docs/learn/model-versions
const MODEL = 'gemini-3.8-flash';

// LOW matched MEDIUM on accuracy at half the latency and cost. This model
// rejects MINIMAL with a 400.
const THINKING_LEVEL = ThinkingLevel.LOW;

// Thinking tokens count towards this limit, so too low a value cuts the JSON off
// mid-response. LOW used at most 667 tokens in total across the evaluation, but
// HIGH reached 2969: measure again before raising the thinking level.
const MAX_OUTPUT_TOKENS = 2048;

// Safety settings — BLOCK_ONLY_HIGH across all categories.
// Critical for CatVox: standard violence thresholds would trigger on natural
// feline hunting and play-fighting behaviour.
const SAFETY_SETTINGS = [
  HarmCategory.HARM_CATEGORY_DANGEROUS_CONTENT,
  HarmCategory.HARM_CATEGORY_HARASSMENT,
  HarmCategory.HARM_CATEGORY_HATE_SPEECH,
  HarmCategory.HARM_CATEGORY_SEXUALLY_EXPLICIT,
].map((category) => ({
  category,
  threshold: HarmBlockThreshold.BLOCK_ONLY_HIGH,
}));

// The machine-enforced output contract lives in code so Gemini on Vertex AI can
// apply it via responseSchema. Field descriptions should stay aligned with
// TRD §4.3 and the behavioral expectations described in docs/systemInstruction.md.
export const ANALYSIS_RESPONSE_SCHEMA: Schema = {
  type: Type.OBJECT,
  description: 'Structured CatVox multimodal cat behavior analysis result.',
  required: [
    'primary_emotion',
    'confidence_score',
    'analysis',
    'persona_type',
    'cat_thought',
    'owner_tip',
  ],
  properties: {
    primary_emotion: {
      type: Type.STRING,
      description: 'Short label naming the cat\'s main observed emotional state in this clip.',
    },
    confidence_score: {
      type: Type.NUMBER,
      format: 'double',
      description:
        'Confidence score from 0.00 to 1.00 inclusive. Use up to two digits after the decimal point when needed to preserve meaningful precision, for example 0.99.',
    },
    analysis: {
      type: Type.STRING,
      description:
        'Two to three sentences of expert feline behavior analysis grounded in the observed video and audio.',
    },
    persona_type: {
      type: Type.STRING,
      description:
        'Exact CatVox persona label that best matches the observed behavior, using the current persona names defined by the system instruction.',
    },
    cat_thought: {
      type: Type.STRING,
      description:
        'First-person inner monologue written in the voice of the selected persona and grounded in the observed behavior.',
    },
    owner_tip: {
      type: Type.STRING,
      description:
        'Practical, actionable advice for the owner based on the observed behavior, using a professional tone when wellbeing is a concern.',
    },
  },
};

export const ANALYSIS_GENERATION_CONFIG: GenerateContentConfig = {
  // No temperature: Google recommends the default for Gemini 3 models.
  maxOutputTokens: MAX_OUTPUT_TOKENS,
  thinkingConfig: { thinkingLevel: THINKING_LEVEL },
  responseMimeType: 'application/json',
  responseSchema: ANALYSIS_RESPONSE_SCHEMA,
};

// Loaded from docs/systemInstruction.md at build time (copied to assets/ by
// the build script). Edit docs/systemInstruction.md to change the prompt — no
// .ts changes needed unless the machine-enforced response schema also changes.
const SYSTEM_INSTRUCTION = readFileSync(
  join(__dirname, '../assets/systemInstruction.md'),
  'utf-8'
);

/**
 * Calls Vertex AI Gemini with the given GCS video URI.
 * Returns the raw JSON string from the model (not yet parsed).
 */
export async function callGemini(
  projectId: string,
  gcsUri: string,
  mimeType = 'video/quicktime'
): Promise<string> {
  const ai = new GoogleGenAI({
    vertexai: true,
    project: projectId,
    location: vertexLocation(),
    apiVersion: 'v1',
  });

  const response = await ai.models.generateContent({
    model: MODEL,
    contents: [
      {
        role: 'user',
        parts: [
          {
            fileData: {
              fileUri: gcsUri,
              mimeType,
            },
          },
          { text: 'Analyse this cat video and return a JSON result.' },
        ],
      },
    ],
    config: {
      ...ANALYSIS_GENERATION_CONFIG,
      systemInstruction: SYSTEM_INSTRUCTION,
      safetySettings: SAFETY_SETTINGS,
    },
  });

  const candidates = response.candidates;
  const parts = candidates?.[0]?.content?.parts ?? [];
  const finishReason = candidates?.[0]?.finishReason;

  // Gemini Flash is a thinking model: parts may include reasoning chunks
  // flagged with `thought: true`. The Gen AI SDK text getter already excludes
  // thought parts and concatenates visible text from the first candidate.
  const text = response.text ?? '';

  if (!text) {
    const summary = JSON.stringify({
      candidateCount: candidates?.length ?? 0,
      finishReason,
      partCount: parts.length,
      partTypes: parts.map(partTypeLabel),
    });
    throw new Error(`Empty response from Vertex AI — ${summary}`);
  }

  return text;
}

function partTypeLabel(part: Part): string {
  if (part.thought) return 'thought';
  if (part.text !== undefined) return 'text';
  if (part.fileData !== undefined) return 'fileData';
  if (part.inlineData !== undefined) return 'inlineData';
  if (part.functionCall !== undefined) return 'functionCall';
  if (part.functionResponse !== undefined) return 'functionResponse';
  return 'unknown';
}
