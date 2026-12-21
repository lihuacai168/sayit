# SayIt

Offline macOS voice-to-text dictation that turns spoken audio into clean text inserted at the active cursor.

## Language

**Dictation Session**:
A single end-to-end voice input cycle, from recording speech to inserting the resulting text at the cursor.
_Avoid_: Recording, run, job

**Raw Transcript**:
The literal text produced directly from speech recognition before any language cleanup.
_Avoid_: ASR text, raw text, recognition output

**Text Refiner**:
The post-recognition stage that turns a **Raw Transcript** into **Refined Text** by removing filler words, fixing obvious homophone errors and self-corrections, and restoring punctuation without adding meaning or expanding content.
_Avoid_: Reasoning model, post-processor, rewriter, AI polisher

**Refined Text**:
The cleaned output of the **Text Refiner** ready to be inserted at the user's cursor.
_Avoid_: Polished text, final text, LLM output

**Hotword**:
A user-configured domain term or proper noun supplied to improve recognition and spelling accuracy.
_Avoid_: Keyword, custom word, prompt hint
