# Troubleshooting

## Start here: Check Setup

Click the 🎫 icon in the menu bar → **Check Setup…**. It checks your settings, token, Jira connection and the Claude Desktop setup, and says what to fix.

You can run the same check in Terminal:

```bash
/Applications/JiraMCP.app/Contents/MacOS/JiraMCP doctor
```

## Common problems

### I can't find the menu bar icon

macOS hides menu bar icons when there isn't room (for example, on a MacBook with a notch and lots of icons). Open **JiraMCP** from Applications again and the Settings window will appear. You can also quit some other menu bar apps, or use a menu bar manager.

### "Jira did not accept the login (HTTP 401)"

- **Cloud:** check that the email address is the one you log in to Jira with, and that the token was made by that same Atlassian account. Use **Create API token**, not "Create API token with scopes". Tokens expire, so make a new one if in doubt.
- **Server/DC:** the personal access token may have expired or been revoked. Make a new one in your Jira profile.
- Paste the new token into **Settings…** and click **Save**.

### "Jira has temporarily blocked logins… (HTTP 403)"

After several failed logins, Jira may require a CAPTCHA. Log in to Jira once in your web browser, then try again.

### "Your Jira account does not have permission to do this (HTTP 403)"

Your Jira account isn't allowed to do that (for example, edit issues in that project). Ask your Jira admin. Jira MCP can never do more than your account can.

### "Could not find the server" / "Could not connect"

Check the Jira address in Settings. If your Jira is only available on your company network, connect to the VPN.

### "Jira returned a web page instead of data"

The address leads to a login page (single sign-on) or a different website. Open Jira in your browser, copy the address from the address bar, and paste it into Settings. Jira MCP strips off the page part automatically.

### "Jira redirected the request to another address"

Jira MCP never follows redirects, so that your login can't be sent to a different address. Open **Settings…** and enter the address Jira redirected to (often `https://` instead of `http://`, or a new host name). If the target is a login (SSO) or VPN page, sign in to your VPN first.

### "You changed the Jira address — paste the API token again"

The saved token is only sent to the address it was saved for. After changing the address, paste the token again and save.

### "No Jira user exactly matches…"

Jira MCP won't guess who you mean. Use the exact display name, email address, or the id shown in the list of similar users. Jira Cloud often hides email addresses, so there the `accountId` is the reliable choice.

### "The secure connection failed (certificate problem)"

Your company's Jira uses its own security certificate. Ask IT to install the company's root certificate in **Keychain Access** and mark it trusted. Jira MCP uses the same trust settings as Safari.

### Claude Desktop doesn't show "jira"

1. In the menu bar, check for **Connected to Claude Desktop ✓**. If it isn't there, choose **Connect to Claude Desktop…**.
2. Quit Claude completely (**⌘Q**, not just closing the window) and reopen it.
3. If it's still missing, look at Claude's own log for the server at `~/Library/Logs/Claude/mcp-server-jira.log`.
4. If you moved JiraMCP.app after connecting, use **Fix Claude Desktop Connection…** in the menu.

### Claude Code doesn't show "jira"

Run `claude mcp list`. If `jira` is missing, paste the command from **Copy Claude Code Setup Command** again. If it shows as failing, run the `doctor` command above.

### Claude says it can only read

That's the default. Choose **Read & write** in the menu bar. There's no need to restart Claude: the change applies immediately. Claude may need a new message to notice the extra tools.

If it went back to read-only after an update, or after `config.json` was edited by hand, choose **Read & write** again: the choice is also recorded in your Keychain, and Jira MCP uses the lower of the two. **Check Setup…** tells you when they disagree.

### macOS keeps asking for Keychain access

Click **Always Allow**, not just **Allow**. If you rebuilt or updated the app, macOS asks once for the new version.

That's because builds without an Apple Developer certificate are signed "ad hoc", so every build looks like a new app to macOS. If you build from source, a free self-signed certificate stops this:

1. Open **Keychain Access** and choose **Keychain Access → Certificate Assistant → Create a Certificate…** from the menu bar.
2. Name it `Jira MCP Local`, set **Identity Type** to **Self Signed Root** and **Certificate Type** to **Code Signing**, then click **Create**.
3. Build with it:

   ```bash
   CODESIGN_IDENTITY="Jira MCP Local" ./install.sh
   ```

   The first time, macOS asks whether `codesign` may use the certificate's key. Click **Always Allow**.

4. When Jira MCP next asks for Keychain access, click **Always Allow**. Later builds signed with the same certificate won't ask again.

A self-signed certificate doesn't stop the "Apple cannot check it" warning on other Macs. Only a Developer ID certificate from the paid Apple Developer Program does that.

### "Jira MCP has not been set up yet"

Claude started the server, but no settings were found. Open **Settings…** from the menu bar and save your details.

## Log files

| Log | Location |
|---|---|
| Jira MCP server log | `~/Library/Logs/JiraMCP/server.log` (menu → **Open Log Folder**) |
| Claude Desktop's log for this server | `~/Library/Logs/Claude/mcp-server-jira.log` |
| Claude Desktop's general MCP log | `~/Library/Logs/Claude/mcp.log` |

For more detailed logs, set `JIRA_MCP_DEBUG=1` in the server's environment. In `claude_desktop_config.json`, add `"env": {"JIRA_MCP_DEBUG": "1"}` to the `jira` entry. Logs never contain your token.

## Starting over

1. Menu → **Settings…** → **Remove Saved Token…**
2. Delete `~/Library/Application Support/JiraMCP/config.json`.
3. Open Settings again and enter everything fresh.
