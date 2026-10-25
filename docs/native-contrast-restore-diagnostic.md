# Exact native contrast restoration diagnostic

This diagnostic is an unaccepted investigation for issue #4. It does not change
the catalog helper or establish component acceptance. Run it only on isolated
GitHub-hosted Windows runners; its entry guard refuses other environments.

`scripts/Test-NativeContrastRestore.ps1 -Mode baseline` replays the existing
enable/restore API sequence. `-Mode metadata-empty-registry` adds a second
metadata-only write after the original disabled mode, flags and palette return,
then restores the two captured registry values with their original presence,
kind and unexpanded value. The original scheme string remains the expected
value, including the distinction between null and an empty string.

The new hypothesis differs from the retained metadata-null experiment: it
supplies the original string rather than a null pointer. The documented
[HCF_OPTION_NOTHEMECHANGE](https://learn.microsoft.com/en-us/windows/win32/api/winuser/ns-winuser-highcontrastw)
flag is used only after the mode has already returned; Microsoft prohibits
using it while toggling HCF_HIGHCONTRASTON. Native calls use
[SystemParametersInfoW](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-systemparametersinfow).
This is a hypothesis pending actual x64 and ARM64 results.

Each baseline or candidate needs a fresh runner. A failed baseline can populate
the previously empty default scheme, so reusing its session for a candidate
would replace the required original baseline. The diagnostic records 31 system
color slots, flags, scheme and both typed registry values before mutation, after
each stage, and from fresh processes. Every initial getter must remain stable.
Final equality covers the complete original snapshots; no scheme alias, palette
substitution or tolerance is accepted.

The first failure remains recorded. Native, metadata and each registry cleanup
attempt run independently; cleanup cannot turn a measured failure into a pass.
Both failed controls and candidate results must be retained. A diagnostic branch
may temporarily replace its own dispatch-only CI workflow for these bounded
jobs; the default branch's validation workflow remains unchanged. An eventual
catalog repair still needs actual application-level checks and Clouseau review.
