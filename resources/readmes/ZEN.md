## Zen

**First, the author strongly dislikes the practice of bundling a browser or a massive runtime:**

- NexaCL is a full Electron app, which is the approach the author dislikes the most;
- SJMCL uses Tauri, which is half a browser and pulls up a system WebView at runtime;
- HMCL uses JavaFX. Although the target MCJE itself requires Java, which somewhat avoids bundling a runtime, the resource usage is not great;
- PrismLauncher uses Qt, so installation also carries some Qt components, but the author undoubtedly appreciates its lightweight philosophy;
- CialloMCLauncher uses the Avalonia framework on .NET (yes, you need to install the .NET runtime), and its author uses some tricks to reduce usage on the panel, which the author also somewhat disdains (this kind of score-gaming behavior).

On Windows, the launcher uses [Direct3D 11 and DirectWrite](docs/win/renderer.md) to draw the interface and DirectComposition to display it over the system backdrop.

**Second, the author hopes that the UI/UX "naturally grows out of the system," rather than sharing one standard across platforms (even though that has the potential to be made more beautiful).
Therefore, the author hopes to deeply customize each platform's own interface experience:**

- Windows: Fluent design / WinUI 3 (already implemented)
- Linux: [KDE Plasma / Breeze](../../docs/linux/root.md) (planned)
- Android: Material You 3 & Monet Palette (pie in the sky)

**Finally, the author does not seek to surpass other launchers in flashy features, but is determined to take some action in deep optimization of functionality.**
Therefore, in the backend implementation, the author has carried out (_at least compared with other launchers_) deeper optimizations for some platform-specific characteristics and based on the author's own understanding, for example:

- In the NTFS file system environment on Windows, searching for JREs can be done by directly reading the logical volume's `$MFT` data and looking for folders with a specific structure, **thereby discovering JREs hidden in obscure corners**. (already implemented)
- The plan is to use a unified abstraction and a specific organizational approach so that the launcher can support the instance file organization methods of different launcher families, including the MultiMC family, the PCL/HMCL version isolation family, the official launcher family, and the Relauncher Cleanroom/Outlands family. (Not yet implemented)
