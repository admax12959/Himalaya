# Third-Party Notices

Himalaya is licensed under the MIT License.

## sing-box (Optional External Subprocess)
- Project: https://github.com/SagerNet/sing-box
- License: GNU General Public License v3.0 (GPL-3.0) with Additional Terms
- Usage: Himalaya does NOT bundle, statically link, or dynamically link `sing-box`. When requested by the user, Himalaya downloads or copies a standalone `sing-box` executable into `~/Library/Application Support/Himalaya/sing-box/bin/sing-box` and communicates with it strictly as an independent subprocess over local configuration files and standard sockets/signals.
