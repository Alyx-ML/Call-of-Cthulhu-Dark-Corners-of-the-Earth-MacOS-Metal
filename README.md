# Call of Cthulhu: Dark Corners of the Earth for macOS (Apple silicon, Metal)

This project makes a native macOS app of *Call of Cthulhu: Dark Corners of the Earth* (2005) from your own copy of the game.

- The app runs natively on Apple silicon. It does not use Rosetta, Wine or a Vulkan translation layer.
- Direct3D 9 goes directly to Metal.
- On the first Play, the app translates the game code of your copy on your Mac (static recompilation). This takes approximately 15 seconds and happens only one time.

This repository and the app contain no game files and no game code. You must own the game. The app supports only the GOG release.

## Requirements

- A Mac with Apple silicon (M1 or later).
- macOS 26 or later.
- Approximately 400 MB of free disk space: 100 MB for the app, 15 MB for the converted game code, and the temporary files of the first-start setup.
- The game folder of the GOG release, with these contents:
  - The `Engine` folder with `CoCMainWin32.exe`.
  - The other game folders from the GOG install (for example `Scripts`, `Resources`, `MainMenu`).

The app checks the SHA-256 of `Engine/CoCMainWin32.exe`. The supported value is:

```
f562e71e050565775f3bcf0ddbcec07fdac0deda4491ef98c956437ab61b13fe
```

The app does not use a file with a different value.

### How to get the game folder on a Mac

- Copy the game folder from a Windows computer with the GOG release installed.
- Or extract the GOG offline installer (`setup_call_of_cthulhu_*.exe`) with `innoextract`.

## Install

1. Download `Call.of.Cthulhu.DCoTE.zip` from the latest release on the **Releases** page of this repository.
2. Open the zip. Move **Call of Cthulhu DCoTE** to the Applications folder.
3. Open **Call of Cthulhu DCoTE**. If macOS does not open it, go to **System Settings > Privacy & Security** and click **Open Anyway**. You do this only one time.
4. In the launcher window, click **Choose Folder…** and select the game folder (the folder that contains the `Engine` folder).
5. Click **Play**.

On the first Play, the launcher window shows "Setting up the game for this Mac" and a progress bar. Then the game starts. Later starts go directly to the game.

The app reads the game data from the game folder. Do not delete the game folder. If you move the game folder, select the new folder in the launcher window with **Choose Folder…**.

## Saved games and settings

The app keeps saved games, game options and the enhancement settings in this folder:

```
~/Library/Application Support/CoCDCoTE-recomp
```

The converted game code is in the `Converted` folder in this folder. The app makes it again if you delete it.

## Launcher window

The launcher window opens each time you open the app. In the launcher window, you can:

- Select the game folder with **Choose Folder…**. A green mark shows that the folder can be used. A yellow mark shows the problem of the folder.
- Change the enhancement settings. These are the settings of **Options > Enhancements**. The HDR calibration is only in the game.
- Set the enhancement settings in the window to the default values with **Restore Defaults**.
- Start the game with **Play**. The game uses the settings of the window.

To quit without playing, close the window.

The launcher window remembers the game folder of the last **Play**.

## Enhancements

The game has a menu **Options > Enhancements**. The menu also shows in the pause menu.

| Setting | Values |
|---|---|
| Field of View | Game, 110%, 120%, 130%, 140% |
| Sanity Effects | Game, 75%, 50%, 25%, Off |
| Film Grain | Game, Off |
| Anti-Aliasing | Off; MetalFX Native, Quality (1.5x), Balanced (1.7x), Performance (2x); MTSR Native, Quality (1.5x), Balanced (1.7x), Performance (2x) |
| Headphone Audio (HRTF) | Off, On |
| Raw Mouse Input | Off, On |
| Global Illumination (RTGI) | Off, Low, Medium, High |
| Ambient Occlusion | Off, Low, Medium, High |
| GT7 Tone Mapping | Off, On |
| HDR Output | Off, On |
| Contact Shadows | Off, On |
| Bloom | Off, Low, Medium, High |
| Sharp Character Shadows (restart) | Off, On |
| Skip Intro Videos | Off, On |

**Options > Video** has the setting **Subtitle Size** (Game, 1.25x, 1.5x, 1.75x, 2x).

These items are always on: 16x anisotropic texture filtering, reduced color banding, 10-bit color output, game controller support (SDL3), the denoiser of Global Illumination and the temporal accumulation of Ambient Occlusion.

The game made its menus, text and pointer for 4:3 screens. On a wider screen, the app draws them in the centered 4:3 area, so that they keep their shape. Backgrounds and fades that fill the screen, and the bands behind the subtitles, keep the full width.

HDR Output needs a display with HDR (EDR) support. HDR Output and GT7 Tone Mapping change the 3D scene. The UI, the text and the menus stay at paper white.

- **Highlights:** the game clamps its final image to white. The app keeps the colors of the scene that are brighter than white (lamps, fire, bloom) from before the game's post-processing. With HDR Output, these highlights go above the white of the game, up to the peak. With GT7 Tone Mapping in SDR, they keep their detail.
- **GT7 Tone Mapping** is the tone mapping of Gran Turismo 7 (Polyphony Digital, MIT license), with the parameters of the reference. The toe of the curve makes the shadows darker, as in the reference, and the curve compresses the highlights. In SDR, the white of the game is at 250 nits of the reference. With HDR Output, the white of the game is at paper white and the highlights go up to the peak.
- **Global Illumination (RTGI)** adds light that bounces from lit surfaces onto the surfaces near them. The light keeps the color of the surface that it lights. The app traces rays in screen space, against the depth and the colors of the 3D scene. Thus the bounce light can come only from surfaces that are on the screen. A surface gives bounce light only from its front side, so the light does not leak through objects. Low, Medium and High use more rays and more light. On the test Mac (1800 × 1125, all other enhancements on), the game stayed at 60 frames per second with High.
- **The denoiser of Global Illumination** (always on, no setting) is REBLUR of the NVIDIA Real-time Denoisers (NRD). Each frame calculates the light with different noise. REBLUR keeps the light of the last frames for each surface, at most 0.5 seconds (30 frames at 60 frames per second), and smooths the result along the surfaces. It uses the camera of each frame to find the same surface in the last frame. A surface that was not visible in the last frame starts with no history. Characters use less of their history, because the game does not give their movement to the app.
- **Temporal accumulation of Ambient Occlusion** (always on, no setting) decreases the noise of Ambient Occlusion. The app keeps the mean of the last frames for each surface: at most 8 frames, and at most 4 frames for characters. A surface that moves with the camera (for example the bus) keeps its own history. The history of each pixel stays near the result of this frame for the pixels around it, so moving doors and characters do not leave ghosts.
- **Bloom** has no threshold: it mixes a wide blur of the scene into the scene (Low 4%, Medium 8%, High 15%). Bright areas spread light into their surroundings.
- **Field of View** multiplies the field of view of the player camera (the game: 55 degrees vertical). Cut scenes keep their field of view. All cameras use the aspect ratio of the window, so that the 3D image is not too wide.
- **Sanity Effects** sets the strength of the visual sanity effects of the game: Black And White, Blurred Vision, Vertigo Blur, Screen Distort and Camera Motion Blur. Off removes them. The sounds and the sanity value of the game do not change.
- **Film Grain** set to Off removes the noise that the game puts on the image.
- **Anti-Aliasing** smooths the edges of the 3D scene with a temporal scaler. The MetalFX values use the MetalFX temporal scaler of macOS. The MTSR values use MTSR. Native draws the 3D scene at the full resolution of the window. Quality, Balanced and Performance draw the 3D scene at 1/1.5, 1/1.7 and 1/2 of the resolution of the window, and the scaler upscales it. The menus, the text and the game's post-processing stay at the full resolution. With MetalFX on the test Mac (1800 × 1125, all enhancements on, Global Illumination High, in the town), the GPU time of a frame was 15 to 18 ms with Native, 9 to 11 ms with Quality and approximately 7.7 ms with Performance. With MetalFX, the textures of the 3D scene use sharper mipmap levels (a texture LOD bias of -1 with Native, down to -2 with Performance, as the MetalFX guide of Apple recommends).
  - **MTSR** is a temporal super resolution of the developer of this project (https://github.com/Alyx-ML/MTU). It uses Metal 4. MTSR has the same four sizes as MetalFX. With MTSR, the texture LOD bias is 0 with Native, -0.58 with Quality, -0.77 with Balanced and -1 with Performance, as the MTSR package specifies. The app does not give the movement of characters and doors to MTSR, only the movement of the camera. The GPU time of a frame with MTSR was not measured.
  - When the camera goes to a different place in one frame (a cut), the scaler starts with no history, so the old image does not show in the new view.
- **Raw Mouse Input** gives the game the movement of the mouse without the pointer acceleration of macOS. The same mouse movement then always turns the view by the same angle. The mouse sensitivity can feel different. If necessary, change the mouse sensitivity of the game.
- **Headphone Audio (HRTF)** plays the 3D sounds of the game through the spatial audio of macOS for headphones (the head-related transfer function of the AUSpatialMixer, with your personalized spatial audio profile when macOS has one). Use it with headphones. Without it, 3D sounds use left-right panning.
- **Contact shadows** use a fixed light straight above the scene, so they do not move when the camera moves. A surface that faces away from that light gets no contact shadow.

### HDR Calibration

The game has a menu **Options > HDR Calibration**. The menu also shows in the pause menu. Set **HDR Output** to On before you use it. The test image shows only with HDR Output on.

The two settings are those of the Capcom RE Engine (Resident Evil Village, Resident Evil 4). They have the same steps (-10 to +10) and the same values in nits.

| Setting | Values | Default |
|---|---|---|
| Max Brightness (HDR) | -10 (300 nits) to +10 (4000 nits) | 0 (1000 nits) |
| Brightness (HDR) | -10 (50 nits) to +10 (640 nits) | 0 (300 nits) |

1. Find the square on the left of the test image. It has a smaller square in it.
2. Increase **Max Brightness (HDR)** until the outline of the smaller square is barely visible.
3. Look at the bar and the gray steps on the right. Set **Brightness (HDR)** to the brightness that you prefer for the white of the game and the UI. The default (300 nits) is a balanced value. macOS always shows the desktop with EDR. Step 0 puts the white of the game at the white of the macOS desktop. Each other step multiplies that white by its value / 300 nits (+10: 2.13 times, -10: 0.17 times).

macOS does not give the brightness of the screen in nits. The app takes the peak of the screen as 100 nits × the potential EDR headroom of the screen (1600 nits on a Liquid Retina XDR display). The app converts the two settings from nits with this value.

## Mac features

- **Full screen:** use **View > Enter Full Screen** (Control-Command-F) or the green window button. The image keeps its aspect ratio.
- **Game Mode:** the app is a game for macOS. macOS can turn on Game Mode when the game is in full screen.
- **Window size:** when the game is not in full screen, use **Window > Window Size 50%**, **75%** or **100%** (of the screen), or drag the edge of the window. **Window > Minimize** (Command-M) and **Zoom** are also in the menu.
- **App menu:** **About**, **Hide** (Command-H), **Hide Others** (Option-Command-H), **Show All** and **Quit** (Command-Q). The menu bar shows the name "Call of Cthulhu".
- **Frame rate:** the game runs at 60 frames per second, also on a 120 Hz (ProMotion) display. The scripts of the game fail above 60 frames per second. The app presents each frame at an equal interval.
- **Pause in the background:** when you switch to a different app, the game stops and the sound stops. The game continues when you go back.
- **Game controllers:** controllers that macOS and SDL3 support work.
- **Screen size:** at each start, the game uses the size of the main display. If you use a different display, quit the game and start it again.

## Troubleshooting

- **"is not the supported version":** the `CoCMainWin32.exe` in your game folder is not the GOG release. Only the GOG release is supported.
- **An alert shows "… stopped because of an error":** the game stopped after **Play**. The alert shows the reason and the path of the log file. The log file is `game.log` in `~/Library/Application Support/CoCDCoTE-recomp`. The file `game.log.prev` in the same folder is the log file of the start before. To report the problem, attach `game.log`.
- **"The game could not be set up for this Mac":** the launcher window shows the reason. The file `convert.log` in `~/Library/Application Support/CoCDCoTE-recomp` has the messages of the setup. Click **Play** to try again.
- **The look direction is inverted:** the game has its own setting. Go to **Options > Controls > Advanced** and change the invert setting.
- **The launcher window shows a problem with the game folder:** the game folder moved, or the selected folder is not the game folder. Click **Choose Folder…** and select the game folder (the folder that contains the `Engine` folder).

## Repository contents

| Folder or file | Contents |
|---|---|
| `CoC-Recomp/` | The game project: start code, the launcher window, the Enhancements menu, the game controller input and the instruction patches. `STATUS.md` records the work and the verification. |
| `Recomp-Framework/` | The recompiler and the Windows runtime for macOS (Win32, Direct3D 9 to Metal, audio, video). The license is MIT (`Recomp-Framework/LICENSE`). |
| `CoC-Recomp/MTSR/` | The MTSR package: the source, the public header, the precompiled shaders (`lib/MTSR.metallib`) and its integration rules (`INTEGRATION.md`). |

The app in the release has no game code. A developer build (`CoC-Recomp/gen`, `CoC-Recomp/build`) contains the translated game code. Do not share it.

## Build from source

This section is for developers. A player does not build the app and does not need these tools.

The repository does not contain the third-party sources. The build does not download them, with one exception: the CMake build of NRD downloads ShaderMake, MathLib and sse2neon.

### Tools

| Tool | Version of the last build |
|---|---|
| macOS | 26 or later |
| Xcode with the Metal toolchain | The version for the macOS SDK 26 or later |
| CMake | 4.5.0 |
| Ninja | 1.13.2 |
| SDL3 (Homebrew, in `/opt/homebrew`) | 3.4.20 |
| Slang (`slangc` in the `PATH`) | 2026.18.3 |
| SPIRV-Cross (`spirv-cross` in the `PATH`) | 1.4.363.0 (Homebrew) |
| Python 3 with the package `capstone` (only for `make test`) | capstone 5.0.7 |

The SHA-256 of `slang-2026.18.3-macos-aarch64.tar.gz` is `6c8bf066a4254e8d053f864a52ea18388702d409ed9f20b3d6da66e8d772c906`.

### Third-party sources

Put each source in the folder of this table. The folders are in `Recomp-Framework/third_party`.

| Source | Version | Folder |
|---|---|---|
| LLVM | 23.1.6: the folders `llvm`, `clang`, `lld`, `cmake`, `third-party` and `libunwind/include` of `llvm-project-23.1.6.src.tar.xz` | `llvm-project-23.1.6.src` |
| Capstone | 5.0.7: https://github.com/capstone-engine/capstone/archive/refs/tags/5.0.7.tar.gz | `capstone-5.0.7` |
| FFmpeg | 7.1.5: commit `3a0867c2bfda4a4d4309ca1a8cbdc6175e67f587` of https://github.com/FFmpeg/FFmpeg | `ffmpeg` |
| NRD | 4.18.0: commit `fca9486957dececb7a7d5b5646d0829c667a01cf` of https://github.com/NVIDIA-RTX/NRD | `nrd` |

The SHA-256 values of the archives are:

- `llvm-project-23.1.6.src.tar.xz`: `d3b86ab29cfb4445a6652e5c2642ccc75e04e38084dde3701d323320f35a31da`
- `capstone-5.0.7.tar.gz`: `6427a724726d161d1e05fb49fff8cd0064f67836c04ffca3c11d6d859e719caa`

### Procedure

1. Put the folders `CoC-Recomp` and `Recomp-Framework` of the repository in the game folder, adjacent to the `Engine` folder. The build reads the game executable, the GOG icon and the shaders of the game from the game folder.
2. Go to the `CoC-Recomp` folder.
3. Make a link to the game executable:

   ```
   ln -s "../Engine/CoCMainWin32.exe" orig.exe
   ```

4. Build the app:

   ```
   make app
   ```

   The first build also builds LLVM, Capstone, FFmpeg and NRD. The result is `build/Call of Cthulhu DCoTE.app`. The build also puts the translated game code of this build in `~/Library/Application Support/CoCDCoTE-recomp/Converted`, so that the app starts with no setup on this Mac.
5. Do the tests:

   ```
   make test
   ```

   `make test` translates each Direct3D 9 shader of the game and compiles the result with Metal. Then it compares the output of the two translators of the game code (C and Python). The output must be the same. Then it starts the app two times, headless and muted, with a new empty home folder in `build/test-home.*`. The first start must set up the game code from the game folder. The second start must use that game code, set the screen size of the main display and skip damaged lines in `registry.txt` and `Enhancements.cfg`. `make clean` deletes the `build` folder with the test folders.

## Credits

- Recomp-Framework: NightSightProductions (MIT license).
- FFmpeg (LGPL 2.1): https://ffmpeg.org. The app has the FFmpeg libraries as separate dylibs in `Contents/Frameworks`.
- LLVM (Apache 2.0 with LLVM exception): https://llvm.org. The app uses clang and lld to set up the game on your Mac.
- Capstone (BSD): https://www.capstone-engine.org.
- NVIDIA Real-time Denoisers (NRD): https://github.com/NVIDIA-RTX/NRD.
- SDL3 (zlib license): https://libsdl.org.
- The license texts are in the app, in `Contents/Resources/licenses`.
- *Call of Cthulhu: Dark Corners of the Earth* is the property of its rights holders. This project is not affiliated with them.
