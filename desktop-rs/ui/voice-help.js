// The text of "How to make a voice". Plain data: edit the words here, the screens draw them.
export const HELP = {
  title: 'How to make a voice',
  intro: 'A custom voice is a saved recipe: one or more Kokoro voices mixed by weight, plus speed, pitch, volume and pauses. Once saved it works like any other voice.',
  steps: [
    'Click Make a voice and give it a name.',
    'Pick the language first. It sets the sample sentence and the language the voice is used for.',
    'Choose the main voice. Add a second or third voice with "Add a voice to the blend" if you want a mix.',
    'Set each weight. Click Preview, change something, preview again.',
    'Set speed, pitch, volume and pauses if you want them, then Save voice.',
  ],
  sections: [
    ['Weights', 'Weights are shares. 70/30 and 7/3 are the same blend, and the screen shows the percentages it will save. Start with one main voice at 60 to 80 percent and one or two helpers. A weight of 0 leaves the voice out.'],
    ['Blends that work', 'Voices of the same language and the same gender blend smoothly. Mixing languages or accents can sound odd. More than three voices tends to blur the character, so keep it to two or three.'],
    ['Speed, pitch, volume, pauses', 'Speed 0.85 to 1.15 sounds natural; 1.25 and over suits skimming. Pitch of -2 to +2 semitones is subtle, beyond 3 sounds processed. Volume 80 to 120 percent evens out quiet voices. Pauses are in milliseconds: about 250 after a sentence, 600 after a paragraph, 1500 after a chapter. Leave them empty to use the setting for all voices.'],
    ['Preview and the built-in voice', 'Preview reads one sentence in the voice\'s language. The first preview of a voice takes a few seconds, repeats are instant. The built-in engine speaks one voice at a time and cannot blend. To blend, pick a Kokoro server as the engine, or use a single voice and change pitch and speed instead.'],
    ['Edit, duplicate, rename, delete', 'Your voices lists each saved voice with Edit, Rename, Duplicate and Delete. Duplicate a voice before trying bigger changes, so the original stays as it was.'],
    ['Where it shows up', 'A saved voice appears in "Who reads each language" for its language and in the voice list when you make an audiobook. A voice made on one engine only works with that engine.'],
    ['Phone and server', 'A blend is stored as plain text, for example af_heart(0.7)+af_bella(0.3). The phone app and Kokoro servers read the same text.'],
  ],
  examples: [
    ['Warm narrator', 'af_heart 70, af_bella 30. Speed 0.95.'],
    ['British storyteller', 'bm_george 60, bm_lewis 40. Pitch -1, speed 0.95.'],
    ['Crisp audiobook voice', 'bf_emma 80, bf_isabella 20. Speed 1.05, sentence pause 200.'],
  ],
}
