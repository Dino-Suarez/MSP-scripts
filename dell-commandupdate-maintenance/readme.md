# Dell Command Update maintenance
This script is meant to run as a Datto RMM component. It can update DCU if you have it installed, install the latest available version, or remove it altogether. It will go grab the latest available version available for download if needed.

Set two input "variables" on the component config page in Datto (below). I've included the default selections I set for what I think is the most common use case:
- Action (Selection)
  - Update (Default) - Only acts if DCU is already installed; installs the latest release if the installed version is lower
  - Install - Finds the latest DCU release and installs it (skips if the latest or newer is already installed)
  - Uninstall - Removes DCU (Classic and Universal/UWP variants, any version) plus leftover files, registry keys and tasks

If you do not use Datto RMM, change the `$Action` variable on line 434 to `install`/`update`/`uninstall`.