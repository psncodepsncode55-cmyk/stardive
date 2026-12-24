# Amer

A voice agent for the iPhone, for Gulf Arabic mixed with English. Based on
[Stardive](https://github.com/DanielOu1208/stardive) by Daniel Ou (Apache-2.0; see LICENSE and NOTICE).

Added to Stardive's code: `Voice/` (the app), `Core/GeminiAgent/` (one model, Gemini 4 Live, for speech,
screen and actions), `voice.yml` and `.github/workflows/amer.yml`. Files taken over and changed say so
in their first lines. Stardive's own app and packages are unchanged; Amer uses `Core/RunnerClient` and
`Core/StardiveProtocol` from them and needs the same iCTRL runner on the phone.

The Gemini key is entered in the app and kept in the Keychain. There is none in this repository.