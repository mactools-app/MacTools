---
release: plugin
type: changed
area: Disk Cleanup
---

Speed up Disk Cleanup repository scans and whitelist checks by skipping unnecessary process-group waits on clean exits, inspecting Git repositories concurrently, and precompiling whitelist rules.
