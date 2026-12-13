# Run from the repository root. Writes docs\evidence\environment.txt.
$aeron  = (Select-String -Path cluster\build.gradle.kts -Pattern 'val aeronVersion').Line.Trim()
$sbe    = (Select-String -Path codec\build.gradle.kts -Pattern 'val sbeVersion').Line.Trim()
$agrona = (Select-String -Path codec\build.gradle.kts -Pattern 'org.agrona:agrona').Line.Trim()
$lines = @(
    "commit: $(git rev-parse --short HEAD)",
    "uncommitted files: $((git status --short | Measure-Object).Count)",
    "OS: $([System.Environment]::OSVersion.VersionString)",
    "CPU: $((Get-CimInstance Win32_Processor).Name)",
    "power plan: $(powercfg /getactivescheme)",
    "gradle: $((gradle --version | Select-String '^Gradle ').Line)",
    "aeron: $aeron", "sbe: $sbe", "agrona: $agrona"
) + (& java -version 2>&1 | ForEach-Object { "$_" })
$lines | Set-Content -Encoding utf8 docs\evidence\environment.txt
