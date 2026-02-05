# QuestPing — Copilot instructions

This file gives focused, actionable information so an AI coding agent can be productive quickly in this repository.

- Big picture
  - QuestPing is a small World of Warcraft addon (Lua) that routes the currently "super-tracked" quest destination to TomTom and optionally shares that destination with party members.
  - Major files:
    - `QuestPing.lua` — core logic: decision rules, TomTom integration, UI popups, `/qp` commands, event wiring.
    - `QuestPing_Share.lua` — party-share module: addon message format, UI party panel, send/receive logic.
    - `QuestPing.toc` — metadata (Interface, SavedVariables, OptionalDeps=TomTom).
    - `README.md` / `LICENSE` — docs & license.

- Important runtime hooks & events
  - Key events wired: `SUPER_TRACKING_CHANGED`, `USER_WAYPOINT_UPDATED`, `QUEST_LOG_UPDATE`, `PLAYER_ENTERING_WORLD`, `GROUP_ROSTER_UPDATE`, and `CHAT_MSG_ADDON` (for party share).
  - There is no separate build step — changes are tested by reloading the UI in-game (`/reload`) or by reloading the addon folder.

- Commands, debug & developer shortcuts
  - Slash command: `SLASH_QUESTPING1 = "/qp"` with options printed in `QuestPing.lua`. Useful commands:
    - `/qp status` — prints status and opens copyable status popup (`QuestPingStatusPopup`).
    - `/qp popup` — reopen the last status popup.
    - `/qp debug` — toggle `state.debug` (enables dprint output).
    - `/qp clear` — remove current TomTom waypoint (calls `RemoveWaypoint`).
    - `/qp party show|hide|clear|toggle` — control party panel behavior.

- Integration points & patterns to watch
  - TomTom integration is lazy: code checks `TomTom` and `TomTom.AddWaypoint`. The optional dependency is declared in `QuestPing.toc`.
  - Addon comms use a short prefix: `COMM_PREFIX = "QP_S1"` (also `S.PREFIX` in `QuestPing_Share.lua`). Messages are sent with `C_ChatInfo.SendAddonMessage(prefix, payload, channel)`.
  - Map conversions use `C_Map` APIs and a `ConvertMapPos(fromMapID, x, y, toMapID)` function defined in the code. Conversions attempt player-ancestry chains (`GetParentChainIncludingSelf`) and diagnostics fields on `state` capture conversion reasons — use those when debugging coordinate issues.
  - UI frames to inspect/modify: `QuestPingStatusPopup` (status/edit box) and `QuestPingPartyPanel` (party list rows).

- Data & config
  - SavedVariables: `QuestPingDB` (declared in .toc).
  - Throttles and timeouts are constants: `PARTY_SEND_THROTTLE`, `PARTY_STALE_AFTER`, and in `QuestPing_Share.lua` `THROTTLE`/`STALE_AFTER`.

- Troubleshooting tips (code-level)
  - Use `state.debug` to enable `dprint()` output; the code wraps risky logic with `RunSafely(label, fn)` which records `state.lastError` and shows the `QuestPingStatusPopup` on error.
  - For TomTom issues, check `IsTomTomInstalled()`, and `WarnTomTomMissingOnce()` is used to notify the user. Test TomTom calls by setting a simple waypoint in-game or adding a mock `TomTom` table in the Lua environment during unit-like runs.
  - To exercise party sharing: join a party or simulate `CHAT_MSG_ADDON` messages. Example payload sender snippet (run in the game Lua console):
    - /run C_ChatInfo.SendAddonMessage("QP_S1","Q|123|TestQuest|0|0|0|"..tostring(GetTime()),"PARTY")

- Where to change things
  - Change the comm prefix in `QuestPing_Share.lua` (`S.PREFIX`) and `QuestPing.lua` (`COMM_PREFIX`) — keep both consistent.
  - To adjust UI layout, modify creation code in `QuestPing.lua` (status popup) and `QuestPing_Share.lua` (party panel rows and positions).

- Conventions & small pitfalls
  - Code targets Retail 12.x+; pay attention to API signatures that changed in 12.x (e.g., world-space -> map conversions). The code handles the signature differences — preserve that logic when refactoring map utilities.
  - Keep addon messages short (payload uses `|` delimited compact fields). Do not expand payloads without checking network/message size limits.
  - The addon uses a single global-like table pattern (`local ADDON, QP = ...`) in `QuestPing_Share.lua`; the main file exposes `QP:SetExternalTarget` hook for the share UI to hand off tracking.

If any of the above is unclear or you'd like me to expand examples (e.g., a short walkthrough for adding a unit test harness or mocking TomTom), tell me which area to iterate on.
