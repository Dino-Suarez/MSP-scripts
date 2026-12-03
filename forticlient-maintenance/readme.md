# Forticlient maintenance
This script is meant to run as a Datto RMM component. It can update FortiClient Free VPN if you have it installed, or install the latest available version if you do not. In both cases, it will find the latest available version available for download. If you do have it installed, this script will preserve your existing config and control the reboot process so you don't DoS your users while they're working.

Set two input "variables" on the component config page in Datto. That way you can run it in install or update mode, and decide whether you want to automatically suspend BitLocker and reboot now - politely or forcefully.

The variables to configure in DattoRMM are below. I've included the default selections I set for what I think is the most common use case:
- Action (Selection)
  - Update (Default)
  - Install
- RebootOnSuccess (Selection)
  - Yes (Default)
  - No
  - Force

If you do not use Datto RMM, change the `$Action` variable on line 144 to `install` or `update`, and change `$ENV:RebootOnSuccess` to refer to maybe another variable you set at the beginning of the script to `yes`/`no`/`force`.