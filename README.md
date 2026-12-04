# Jira MCP

Lets **Claude** read and work with your **Jira** issues. It runs on your Mac and adds a small menu bar app where you enter your Jira details once.

- **Works with Claude Desktop and Claude Code.** Connecting takes one click (Desktop) or one pasted command (Code).
- **Read-only by default.** Claude can search and read, but can't change anything until you choose **Read & write** in the menu bar. Deleting needs its own separate opt-in.
- **Your token stays secret.** It's stored in the macOS Keychain, not in a config file, and only ever sent to your own Jira site.
- **Jira Cloud and Jira Server/Data Center** are both supported.
- **Runs entirely on your Mac.** It talks directly to your Jira site; nothing goes through a third-party service.

> Jira MCP is an independent project. It is not made by, or affiliated with, Atlassian or Anthropic.

---

## Contents

1. [Install](#1-install)
2. [Get a Jira token](#2-get-a-jira-token)
3. [Enter your settings](#3-enter-your-settings)
4. [Connect Claude](#4-connect-claude)
5. [Using it](#5-using-it)
6. [Read-only vs read & write](#read-only-vs-read--write)
7. [Troubleshooting](#troubleshooting)
8. [Uninstalling](#uninstalling)

More detail: [What Claude can do (tools)](docs/TOOLS.md) · [Security & privacy](docs/SECURITY.md) · [Troubleshooting](docs/TROUBLESHOOTING.md) · [Advanced setup & development](docs/DEVELOPMENT.md)

---

## 1. Install

You need **macOS 13 (Ventura) or later**.

### Option A: Download the app

1. Download `JiraMCP-x.y.z.zip` from the [Releases](../../releases) page and double-click it to unzip.
2. Drag **JiraMCP** into your **Applications** folder.
3. Open it from Applications.

   If macOS says the app *"can't be opened because Apple cannot check it"*, that's because it isn't signed with an Apple Developer certificate:
   - Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to the message about JiraMCP. Then confirm.
   - You only need to do this once.
   - Or, in **Terminal**: `xattr -dr com.apple.quarantine /Applications/JiraMCP.app`, then open the app again.
   - On macOS 14 and earlier you can instead right-click the app, choose **Open**, then click **Open**. (macOS 15 removed this shortcut.)

### Option B: Build it yourself (one command)

Open **Terminal**, then run:

```bash
git clone https://github.com/garymackenzie/Jira-MCP-local.git
cd Jira-MCP-local
./install.sh
```

If you don't have Apple's developer tools yet, the script asks macOS to install them. Click **Install**, wait for it to finish, then run `./install.sh` again. The script builds the app, puts it in Applications and opens it. You won't get any Gatekeeper warning.

When it's running you'll see a **ticket icon** 🎫 in the menu bar at the top-right of your screen. The Settings window opens automatically the first time.

> **Tip:** If you can't see the icon (some Macs hide menu bar icons when space is tight), open **JiraMCP** from Applications again and the Settings window will appear.

## 2. Get a Jira token

**Jira Cloud** (your address ends in `.atlassian.net`):

1. Go to **<https://id.atlassian.com/manage-profile/security/api-tokens>**. The Settings window's **Create an API Token…** button takes you there.
2. Click **Create API token**. Use the plain option, *not* "Create API token with scopes".
3. Give it a name like `Claude`, choose an expiry date, and click **Create**.
4. Click **Copy**. You'll paste this in the next step. (Atlassian won't show it again, but you can always make a new one.)

**Jira Server / Data Center** (your company's own Jira, version 8.14 or later):

1. In Jira, click your profile picture → **Profile** → **Personal Access Tokens**. The Settings window's **Create a Personal Access Token…** button takes you there.
2. Click **Create token**, name it, and copy it.

If your Jira is too old for personal access tokens, choose **Username + password** in the Settings window instead.

## 3. Enter your settings

In the **Jira MCP Settings** window:

| Field | What to enter |
|---|---|
| **Jira address** | Your Jira's web address, e.g. `https://your-company.atlassian.net`. You can paste the address of any Jira page and it will be tidied up. |
| **Jira type** | Picked automatically from the address. Change it only if it guessed wrong. |
| **Email** (Cloud) | The email address you log in to Jira with. |
| **API token / Personal access token** | Paste the token from step 2. |
| **What Claude may do** | Leave on **Only read** to start. You can change it later from the menu bar. |

Click **Save**. Jira MCP checks the connection and shows **Connected as *your name*** when everything is right. If something is wrong, it says what to fix.

## 4. Connect Claude

### Claude Desktop

Click **Connect** in section 4 of the Settings window, or **Connect to Claude Desktop…** in the menu bar. Then let Jira MCP **restart Claude** when it asks.

In Claude, open the **Search and tools** menu (the sliders icon in the message box). **jira** should be listed there.

### Claude Code

Click **Copy Command** in the Settings window (or **Copy Claude Code Setup Command** in the menu bar), then paste it into Terminal and press Return. It looks like this:

```bash
claude mcp add --scope user jira -- /Applications/JiraMCP.app/Contents/MacOS/JiraMCP mcp
```

Run `claude mcp list` to check that it shows **jira: ✓ Connected**.

### Other MCP apps

Any app that supports local (stdio) MCP servers can use Jira MCP. Point it at this command:

```
/Applications/JiraMCP.app/Contents/MacOS/JiraMCP mcp
```

## 5. Using it

Just ask Claude, for example:

- *"What Jira issues are assigned to me that aren't done?"*
- *"Summarise ABC-123 and its comments."*
- *"What's in the current sprint for the Mobile board, and what's blocked?"*
- *"Find bugs created this week in project WEB that mention login."*
- *(read & write)* *"Create a bug in WEB: the login button does nothing on Safari. Assign it to me."*
- *(read & write)* *"Move ABC-123 to In Progress and add a comment that I'm looking at it."*

The menu bar app **doesn't need to stay open**: Claude starts Jira MCP by itself when it needs it. Settings you change in the menu bar take effect straight away, with no restart needed.

## Read-only vs read & write

Click the 🎫 icon in the menu bar:

| Setting | What Claude can do |
|---|---|
| **Read-only** *(default)* | Search, read issues, comments, projects, boards and sprints. Nothing can be changed. |
| **Read & write** | All of the above, plus create and edit issues, comment, change status, assign, link issues, log work and move issues between sprints. |
| **Allow deleting** *(extra opt-in)* | Also delete issues and comments. These can't be undone, so leave this off unless you need it. |

How the setting is enforced:

- In read-only mode, Claude isn't even shown the tools that make changes.
- Every request to Jira is checked against your setting before it is sent. A request that would change something is blocked, even if Claude tries it some other way.
- Jira's own permissions always apply on top: Claude can never do more than your Jira account can.

The icon is an outline 🎫 in read-only mode and filled in read & write mode. It shows a ⚠️ if Jira MCP isn't set up or can't connect.

The icon pulses while Claude is using Jira (any request in the last two minutes). The menu shows when the last request was, and **Recent Requests** lists the last 10 with the tool used.

## Updating

Jira MCP looks for a new version once a day. When there is one it asks whether to install it; click **Install and Restart**, and afterwards let it restart Claude Desktop so Claude uses the new version too. You can also choose **Check for Updates…** from the menu bar icon at any time, or turn off **Check for Updates Automatically** there.

Version 1.1.0 and earlier can't update themselves: download the latest version once from the [releases page](https://github.com/garymackenzie/Jira-MCP-local/releases/latest) and replace the app in Applications. What the update check sends and how a download is verified is described in [docs/SECURITY.md](docs/SECURITY.md#updates).

## Troubleshooting

First, click the menu bar icon and choose **Check Setup…**. It checks every step and tells you what's wrong in plain language.

| Problem | Fix |
|---|---|
| **"Jira did not accept the login (HTTP 401)"** | The token is wrong, expired or revoked, or (Cloud) the email doesn't match the account that made the token. Create a new token and paste it into Settings. On Cloud, make sure you used **Create API token**, not the "with scopes" option. |
| **Claude doesn't list "jira"** | Use **Connect to Claude Desktop…** again, then fully quit Claude (⌘Q) and reopen it. |
| **"Can't connect" / "Could not find the server"** | Check the Jira address. If your Jira is only reachable on a company network, connect to the VPN. |
| **"Jira returned a web page instead of data"** | The address probably points at a login (SSO) page or the wrong site. Use the address you see in your browser when you're looking at Jira. |
| **macOS asks whether JiraMCP may use the Keychain** | Click **Always Allow**. This can happen once after an update. |
| **Claude says it's read-only but you want changes** | Choose **Read & write** in the menu bar. |

More help, including where the log files are: [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

## Uninstalling

1. Menu bar icon → **Connected to Claude Desktop ✓ — Remove…** (if you connected Claude Desktop). For Claude Code, run `claude mcp remove jira --scope user`.
2. Open **Settings…** → remove your token (or delete the **Jira MCP API token** item in the **Keychain Access** app).
3. Quit Jira MCP and drag it from Applications to the Bin.
4. Optionally delete `~/Library/Application Support/JiraMCP` and `~/Library/Logs/JiraMCP`.

## License

Apache License 2.0. See [LICENSE](LICENSE).
