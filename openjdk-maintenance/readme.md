# Eclipse Temurin Update/Install/Uninstall
This script is intended to run as a Datto RMM component. That means you can set up "variables" in the Datto component config to modify how the script runs when you schedule the job. Alternatively, you can adjust the "Runtime preferences" part of the script.

Depending on what action you want the script to take, it will:
- Update all installed instances of Eclipse Temurin (formerly AdoptOpenJDK)
  - E.g., v8 x64 jdk, v17 x86 jre, & v25 x64 jdk
  - Other runtime preferences are ignored
- Install whatever version you specify using the other runtime options
  - If you try to install JRE for a version that doesn't have it, you will get JDK instead
- Uninstall all installed instances of Eclipse Temurin
  - Other runtime preferences are ignored
- Uninstall all installed versions of Java before performing any of the above

The variables to configure in DattoRMM are below. I've included the default selections I set for what I think are the most common use cases:
- Action (Selection)
  - Update (Default)
  - Install
  - Uninstall
- Version (Selection)
  - 8 (Default)
  - 11
  - 17
  - 21
  - 25
- Architecture (Selection)
  - x64 (Default)
  - x86
  - x64 and x86
- Edition (Selection)
  - jdk
  - jre (Default)
- RemoveJava (Boolean)
  - True
  - False (Default)

The script queries the Adoptium API to find the latest Windows MSI for a given feature version, architecture, and edition. It handles legacy builds like "AdoptOpenJDK" by migrating them to the new "Eclipse Temurin" branding during updates. For installation, it uses standard MSI features like `FeatureMain`, `FeatureEnvironment`, and `FeatureJavaHome` to set up JAVA_HOME and PATH variables automatically.