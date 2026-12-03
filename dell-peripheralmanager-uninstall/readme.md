# Dell Peripheral Manager Uninstall
This script scans `HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall` and user profile hives (`HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList`) to find installed instances of Dell Peripheral Manager. It loads temporary registry hives for each user profile, stops associated services, and silently runs the uninstaller via `msiexec` or `Uninstall.exe`. Then it verifies that the registration was removed.

Exit codes 0 and 1 indicate success/failure. 3010/1641 (reboot pending) is treated as success.